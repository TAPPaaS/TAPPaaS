// reconcile.ts — the LEAF re-apply (`module reconcile --apply`), the native TS
// port of the retired reconcile-module.sh (ADR-007 post-implementation
// refactor, Phase 7.3).
//
// Re-applies an already-installed module's CURRENT config to its VM/service,
// idempotently, WITHOUT changing the config. This is the leaf the
// `reconcile --deep` cascade depends on (site → environment → module), so it
// MUST be safe to run anytime and converge to the same state.
//
// Since #495 this IS the apply for both verbs: update-module.sh (= `module
// modify`) merges the release source into the config, then calls
// `module-manager reconcile --apply` for the apply itself, wrapped in the
// safety machinery a config CHANGE needs and a re-apply does not:
//
//   reconcile (this)               update-module.sh (= `module modify`)
//   ────────────────               ────────────────────────────────────
//   NO snapshot                    pre-update VM snapshot + rollback
//   NO pre/post tests              pre + post test-module.sh
//   NO 3-way merge of config       3-way merge release source into config
//   NO updateTime bump             bumps updateTime
//   re-apply current config only   release update, then delegates here
//
// What it DOES (in order), exactly as the bash did:
//   1. Validate the module config exists (and is well-formed JSON — the full
//      module-fields.json schema lint stays with install/modify; deliberate
//      delta vs the bash check_json call).
//   2. Call each dependsOn provider's update-service.sh <module> — the converge
//      scripts (VM hardware reconciled, proxy wired, rules swept, backup
//      registered, …), run FROM the module directory. Re-running them converges
//      the live plane to the module's current config. This is the SAME entry
//      point update-module.sh uses, so `modify` and `reconcile --apply` apply
//      identically (#495).
//   3. Run the module's own update.sh (preferred) or install.sh as the in-VM
//      converge step, against the existing config, from the module directory.
//      Step 3 runs even when Step 2 reported failures — some providers perform
//      destructive re-applies (a NixOS rebuild) that only the module's own
//      update.sh repairs, so skipping it left instances WORSE than before (#495).
//
// Exit codes: 0 = converged; 1 = a converge step failed.

import { existsSync, readFileSync, readdirSync, statSync } from "fs";
import { join } from "path";
import { chmodGuarded, mkdirGuarded, readJsonObject } from "../../../lib/ts/src/config-io";
import { captureResult, stream } from "../../../lib/ts/src/exec";
import {
  defaultConfigDir,
  getModuleDir,
  getModuleDirResult,
  normalizeModuleConfig,
  resolveEffectiveModuleName,
  resolveProviderModule,
} from "./config";
import { ReconcileOptions } from "./types";
import { OutLine } from "./inspect";
import {
  checkDependencyServices,
  planServiceChecks,
  realServiceFs,
  runServiceChecks,
  serviceSummaryLines,
} from "./services";
import {
  REAPPLY_SITE_FILES,
  ReapplyRecords,
  SITE_FIELDS_IGNORED,
  cicdDirFor,
  coordinateHash,
  fileForHash,
  gitTrees,
  readRecords,
  removeRecords,
  unchanged,
  writeRecords,
} from "./reapply";
import { BL, BOLD, CL, GN, debug, error, info, warn } from "./shlog";

// Whether the operator suspended this deployed module (`suspended: true` in its
// config). A config that cannot be read is not suspended.
function providerSuspended(configDir: string, module: string): boolean {
  try {
    return readJsonObject(join(configDir, `${module}.json`))?.suspended === true;
  } catch {
    return false;
  }
}

// die-equivalent: thrown to unwind to reconcileModule(), printed once there.
class ReconcileFailure extends Error {}

function fail(msg: string): never {
  throw new ReconcileFailure(msg);
}

// The tracked-100755 .sh basenames directly in `d` (git pathspec is scoped to
// `d`, and the no-slash filter keeps only its immediate children). Returns null
// when `d` is not a git checkout, so the caller falls back to shebang-presence
// — mirroring the bash tappaas_should_be_executable (#565).
function trackedExecutables(d: string): Set<string> | null {
  const r = captureResult("git", ["-C", d, "ls-files", "-s", "--", "*.sh"]);
  if (!r.ran || r.rc !== 0) return null;
  const out = new Set<string>();
  for (const line of r.stdout.split("\n")) {
    if (!line.startsWith("100755 ")) continue; // tracked executable only
    const tab = line.indexOf("\t");
    if (tab === -1) continue;
    const path = line.slice(tab + 1);
    if (path.includes("/")) continue; // immediate children of `d` only
    out.add(path);
  }
  return out;
}

function hasShebang(p: string): boolean {
  try {
    return readFileSync(p).subarray(0, 2).toString() === "#!";
  } catch {
    return false;
  }
}

// Port of ensure_scripts_executable: set +x on the root-level *.sh and every
// services/*/*.sh a module directory tracks as executable. #565: honour the
// tracked git mode — a sourced library committed 100644 must NOT be widened,
// or it shows as spurious mode drift on the control-plane checkout (the bash
// path gates the same way). Falls back to shebang-presence for a non-repo dir.
function ensureScriptsExecutable(dir: string): void {
  const chmodShFiles = (d: string): void => {
    let entries: string[];
    try {
      entries = readdirSync(d);
    } catch {
      return;
    }
    const tracked = trackedExecutables(d); // null = not a git checkout
    for (const f of entries) {
      if (!f.endsWith(".sh")) continue;
      const p = join(d, f);
      try {
        if (!statSync(p).isFile()) continue;
        const wants = tracked ? tracked.has(f) : hasShebang(p);
        if (wants) chmodGuarded(p, 0o755);
      } catch {
        // best-effort, exactly like the bash loop
      }
    }
  };
  let isDir = false;
  try {
    isDir = statSync(dir).isDirectory();
  } catch {
    return;
  }
  if (!isDir) return;
  chmodShFiles(dir);
  const services = join(dir, "services");
  let svcDirs: string[] = [];
  try {
    svcDirs = readdirSync(services);
  } catch {
    return;
  }
  for (const s of svcDirs) chmodShFiles(join(services, s));
}

// Spawn a converge script, streaming its output; a spawn failure (missing /
// non-executable file) is reported like a failed step rather than crashing.
function runScript(bin: string, args: string[], cwd?: string): number {
  try {
    const rc = stream(bin, args, cwd ? { cwd } : undefined);
    return rc === -1 ? 1 : rc;
  } catch (e) {
    error(`${bin}: ${e instanceof Error ? e.message : String(e)}`);
    return 127;
  }
}

// Run fn with TAPPAAS_ALLOW_DISRUPTION=1 when the operator authorized downtime,
// and put the variable back exactly as it was afterwards: it authorizes this
// one step, not whatever runs next in this process.
function withDisruption<T>(allow: boolean | undefined, fn: () => T): T {
  const prev = process.env.TAPPAAS_ALLOW_DISRUPTION;
  if (allow) process.env.TAPPAAS_ALLOW_DISRUPTION = "1";
  try {
    return fn();
  } finally {
    if (prev === undefined) delete process.env.TAPPAAS_ALLOW_DISRUPTION;
    else process.env.TAPPAAS_ALLOW_DISRUPTION = prev;
  }
}

// #943: when a sweep updates several modules at once (TAPPAAS_PROVIDER_LOCKS=1,
// set by update-tappaas for updateConcurrency > 1), one provider's apply runs
// for one consumer at a time — the proxy, the rules, the identity provider and
// the cluster each have one shared state that two writers would race on. Run
// under flock, per provider module. Not the OS templates: a guest's build and
// switch touch only that guest, and serializing them would undo the point.
// A provider's apply that reconciles something under the same provider again
// does not wait for itself (TAPPAAS_PROVIDER_LOCK_HELD).
export function providerLock(providerModule: string, providerName: string): string | null {
  if (process.env.TAPPAAS_PROVIDER_LOCKS !== "1" || providerName === "templates") return null;
  const held = (process.env.TAPPAAS_PROVIDER_LOCK_HELD ?? "").split(",").filter(Boolean);
  if (held.includes(providerModule)) return null;
  const dir = process.env.TAPPAAS_LOCK_DIR ?? "/var/lib/tappaas/locks";
  try {
    mkdirGuarded(dir, { recursive: true });
  } catch {
    return null;
  }
  return join(dir, `provider-${providerModule}.lock`);
}

function withLockHeld<T>(providerModule: string, fn: () => T): T {
  const prev = process.env.TAPPAAS_PROVIDER_LOCK_HELD;
  process.env.TAPPAAS_PROVIDER_LOCK_HELD = [prev, providerModule].filter(Boolean).join(",");
  try {
    return fn();
  } finally {
    if (prev === undefined) delete process.env.TAPPAAS_PROVIDER_LOCK_HELD;
    else process.env.TAPPAAS_PROVIDER_LOCK_HELD = prev;
  }
}

export function reconcileModule(moduleArg: string, opts: ReconcileOptions): number {
  // The bash exported these so every child script inherited the verbosity; the
  // TS port does the same (exec.configEnv() spreads process.env), and shlog's
  // own --silent gate reads TAPPAAS_SILENT too.
  if (opts.debug) process.env.TAPPAAS_DEBUG = "1";
  if (opts.silent) process.env.TAPPAAS_SILENT = "1";

  try {
    doReconcile(moduleArg, opts);
    return 0;
  } catch (e) {
    if (e instanceof ReconcileFailure) {
      error(e.message);
      return 1;
    }
    throw e;
  }
}

function doReconcile(moduleArg: string, opts: ReconcileOptions): void {
  const configDir = defaultConfigDir();
  let module = moduleArg;

  // ADR-007 P5: map a base module + --environment to the installed config name
  // (<module>-<env> for a non-default/non-mgmt env), only when the base name is
  // not itself deployed — mirroring the bash resolve_effective_module_name.
  if (opts.environment) {
    const eff = resolveEffectiveModuleName(configDir, module, opts.environment);
    if (eff !== module && !existsSync(join(configDir, `${module}.json`))) {
      module = eff;
    }
  }

  const moduleJson = join(configDir, `${module}.json`);

  info(`${BOLD}╔══════════════════════════════════════════════╗${CL}`);
  info(`${BOLD}║  TAPPaaS Module Reconcile: ${BL}${module}${CL}`);
  info(`${BOLD}╚══════════════════════════════════════════════╝${CL}`);

  // ── Step 1: Validate module config ───────────────────────────────
  info(`${BOLD}Reconcile Step 1: Validate module configuration${CL}`);
  if (!existsSync(moduleJson)) {
    fail(
      `Module config not found: ${moduleJson} — is the module installed? ` +
        `(reconcile re-applies an EXISTING module; use install-module.sh to create one)`,
    );
  }
  let raw: Record<string, unknown> | null = null;
  try {
    raw = readJsonObject(moduleJson);
  } catch {
    fail(`JSON validation failed for ${module}`);
  }
  if (!raw) fail(`JSON validation failed for ${module}`);
  debug(`  ${GN}✓${CL} ${moduleJson}`);

  // The module directory is resolved BEFORE Step 2, not just for Step 3: the
  // dependency service scripts must run FROM it (#495). update-module.sh has
  // always cd'd there first ("so service scripts can find module files"), and
  // the TS port dropped that, which is why templates:nixos could not find the
  // module's .nix unless reconcile happened to be invoked from the module's own
  // directory. The underlying resolver is fixed too (update-os.sh
  // resolve_nixos_config now searches .moduleSource), but a converge must not depend
  // on the caller's cwd in the first place.
  const moduleDirResult = getModuleDirResult(configDir, module);
  const moduleDir = moduleDirResult.kind === "found" ? moduleDirResult.dir : null;

  // ── Step 2: Re-apply dependency services (idempotent ensure/apply) ──
  info(`${BOLD}Reconcile Step 2: Re-apply dependency services${CL}`);

  const cfg = normalizeModuleConfig(raw);
  const asStrings = (v: unknown): string[] =>
    Array.isArray(v) ? v.filter((d): d is string => typeof d === "string") : [];
  const dependsOn = asStrings(cfg.dependsOn);
  // Optional integrations (#501): same converge path as dependsOn, but a provider
  // that is not installed is skipped silently rather than warned about.
  const integratesWith = asStrings(cfg.integratesWith);

  // The CONSUMING module's environment drives provider resolution below (#438).
  // Read it from the DEPLOYED config rather than opts.environment: reconcile is
  // routinely invoked without --environment on an already-suffixed module name,
  // and the persisted field is the authority either way.
  const moduleEnvironment = typeof cfg.environment === "string" ? cfg.environment : "";

  // Step 2 failures are ACCUMULATED, not thrown (#495). Aborting here used to
  // skip Step 3 entirely, and that is actively destructive: a provider such as
  // templates:nixos performs a rebuild that rewrites in-VM state which only the
  // module's own update.sh restores. Bailing out after the rebuild left the
  // instance LESS converged than before the command ran. A re-apply must never
  // do that, so Step 3 always gets its chance and the failure is reported after.
  const depFailures: string[] = [];
  // Coordinates whose apply script exited 0 — the ones Step 4 must then VERIFY.
  const applied: string[] = [];

  // #943: what each coordinate's last successful apply was made from (see
  // reapply.ts). The record is removed now and written back only when this
  // reconcile succeeds, so a failed or interrupted run re-applies everything.
  const records = readRecords(module);
  removeRecords(module);
  const skipped: { dep: string; optional: boolean }[] = [];
  const where = new Map<string, { providerModule: string; providerDir: string }>();
  const applySeconds = new Map<string, number>();
  const treeCache = new Map<string, string | null>();
  const hashFor = (dep: string): string | null => {
    const w = where.get(dep);
    if (!w || !moduleDir) return null;
    let trees = treeCache.get(w.providerDir);
    if (trees === undefined) {
      const cicd = cicdDirFor(w.providerDir);
      trees = gitTrees([w.providerDir, moduleDir, ...(cicd ? [cicd] : [])]);
      treeCache.set(w.providerDir, trees);
    }
    if (trees === null) return null;
    const read = (f: string): Record<string, unknown> | null => {
      try {
        return readJsonObject(f);
      } catch {
        return null;
      }
    };
    return coordinateHash({
      dep,
      consumer: read(moduleJson),
      provider: read(join(configDir, `${w.providerModule}.json`)),
      site: REAPPLY_SITE_FILES.map((f) =>
        fileForHash(join(configDir, f), f === "site.json" ? SITE_FIELDS_IGNORED : [])),
      trees,
    });
  };

  // Converge one coordinate via its provider's update-service.sh. `optional`
  // (integratesWith) downgrades a not-installed provider from a warning to an
  // info line and never records it as a failure — the whole point of the soft
  // guard (#501). update-service.sh is THE converge entry point for an
  // already-installed module — the same one update-module.sh (`module modify`)
  // calls (#495). reconcile used to call install-service.sh instead, which has
  // CREATE semantics: cluster:vm's went straight to Create-TAPPaaS-VM.sh, which
  // exits 1 on an existing VMID, so reconcile failed on every VM-backed module.
  // There is deliberately NO fallback to install-service.sh: a service that
  // cannot converge is a contract violation caught by test.sh. Skip cleanly when
  // a provider ships no service script at all.
  const applyConverge = (dep: string, optional: boolean, force = false): void => {
    const colon = dep.indexOf(":");
    const providerName = colon === -1 ? dep : dep.slice(0, colon); // ${dep%%:*}
    const serviceName = dep.slice(dep.lastIndexOf(":") + 1); // ${dep##*:}

    const providerModule = resolveProviderModule(configDir, providerName, moduleEnvironment);
    const providerDir = getModuleDir(configDir, providerModule);
    if (!providerDir) {
      if (optional) debug(`  ${dep}: provider '${providerModule}' not installed — skipping optional integration`);
      else warn(`  Cannot find provider '${providerModule}' location — skipping ${dep}`);
      return;
    }
    // A provider the operator suspended is stopped on purpose: re-applying its
    // service would write the consumer's side against a guest that is not
    // there (litellm's endpoint with no key), and Step 4 would fail the
    // consumer for it. Skipped, and said.
    if (providerSuspended(configDir, providerModule)) {
      warn(`  ${dep}: provider '${providerModule}' is suspended — not re-applied`);
      return;
    }
    ensureScriptsExecutable(providerDir);

    const svcScript = join(providerDir, "services", serviceName, "update-service.sh");
    if (!existsSync(svcScript)) {
      debug(`  ${dep}: no update-service.sh — skipping`);
      return;
    }
    where.set(dep, { providerModule, providerDir });

    // #943: unchanged since its last apply → verified after Step 3 instead.
    // Only for a service that opts in with a `reapply-when-changed` file: its
    // test-service.sh checks everything its update applies, and the update does
    // nothing that depends on time rather than config (a disk that grows, an
    // address looked up again, a rotated secret fetched). Never for the OS
    // templates, never when the operator authorized disruption (a change
    // deferred earlier must apply now).
    const svcDir = join(providerDir, "services", serviceName);
    if (!force && opts.skipUnchanged && !opts.allowDisruption && providerName !== "templates" &&
        existsSync(join(svcDir, "reapply-when-changed")) && existsSync(join(svcDir, "test-service.sh"))) {
      const h = hashFor(dep);
      if (h !== null && unchanged(records[dep], h, Date.now())) {
        debug(`  ${dep}: unchanged since its last apply (${records[dep].at}) — verified after the module's re-apply`);
        skipped.push({ dep, optional });
        return;
      }
    }

    debug(`  Re-applying ${BL}${dep}${CL} for '${module}'...`);
    // --allow-disruption authorizes downtime (ADR-020 v0.10 D8), and is not
    // "ignore errors": without it a change that needs a reboot or an offline
    // migrate is deferred rather than applied. The decision is made once, by
    // the operator, and every provider sees it — as TAPPAAS_ALLOW_DISRUPTION=1
    // in its environment, the same contract the module's own update.sh gets
    // below. NOT as an argument (#727): most services parse none, and those
    // that parse strictly (identity:identity, litellm:models, cluster:ha, and
    // any third-party provider) exited on it as an unknown option — which
    // failed the re-apply and rolled a healthy module back to its snapshot.
    const svcArgs = [module];
    // Run from the module directory (#495) — same cwd update-module.sh uses.
    const lock = providerLock(providerModule, providerName);
    const t0 = Date.now();
    const svcRc = withDisruption(opts.allowDisruption, () =>
      lock
        ? withLockHeld(providerModule, () =>
            runScript("flock", ["-w", "3600", lock, svcScript, ...svcArgs], moduleDir ?? undefined))
        : runScript(svcScript, svcArgs, moduleDir ?? undefined));
    applySeconds.set(dep, Math.round((Date.now() - t0) / 1000));
    if (svcRc === 0) {
      // "re-applied", NOT "converged" (#583). All this measures is that the
      // apply script exited 0. Whether the live plane actually reached the
      // declared state is what the provider's test-service.sh answers, and that
      // runs in Step 4 — alfen:nat printed "converged" here while its own
      // verifier reported both rules MISSING in the same run.
      debug(`  ${GN}✓${CL} ${dep} re-applied`);
      applied.push(dep);
    } else {
      // #711: the bare mark said only that something went wrong — not what
      // exited, with what status, or where to look. The child streams straight
      // to this console (stdio: "inherit"), so when it printed nothing there is
      // nothing more to quote; naming the script and the status at least gives
      // the operator something to re-run.
      error(`  ✗ ${dep} re-apply failed: ${svcScript} exited ${svcRc}`);
      error(`    re-run with TAPPAAS_DEBUG=1 for its per-step narration`);
      depFailures.push(dep);
      // #768: a caller that rolls back (`module update`, with its snapshot) gains
      // nothing from Step 3 after a failure — on hrossen it waited five minutes
      // for an API the failed OS switch had taken down, SSO down all along, and
      // could act on Caddy/Authentik for a guest about to be reverted. Without
      // --fail-fast, #495 stands: Step 3 runs.
      if (opts.failFast) {
        fail(`${dep} failed to re-apply — stopping before the module's own re-apply ` +
             `(--fail-fast: the caller rolls '${module}' back)`);
      }
    }
  };

  if (dependsOn.length === 0) {
    debug("  No dependency services to re-apply");
  } else {
    for (const dep of dependsOn) applyConverge(dep, false);
  }
  // Optional integrations converge with the same code path (#501); a provider
  // that is simply not installed is expected here, not an error.
  if (integratesWith.length > 0) {
    debug("  Optional integrations (integratesWith):");
    for (const dep of integratesWith) applyConverge(dep, true);
  }

  // ── Step 3: Re-apply the module itself (in-VM converge) ───────────
  info(`${BOLD}Reconcile Step 3: Re-apply the module${CL}`);

  if (moduleDir) {
    ensureScriptsExecutable(moduleDir);
    // Prefer update.sh (the steady-state converge) over install.sh. NO
    // updateTime bump, NO snapshot, NO test — that is what makes this a
    // reconcile, not an update. Run from the module directory, as bash did.
    if (existsSync(join(moduleDir, "update.sh"))) {
      debug(`  Running ${moduleDir}/update.sh (converge)...`);
      // The module's own update.sh gets the authorization the same way the
      // dependency services do: TAPPAAS_ALLOW_DISRUPTION=1, so a module that
      // needs downtime to finish — a machine that must reboot after its upgrade
      // (debianhost, ADR-026 D3) — can honour it (ADR-020 D8).
      const rc = withDisruption(opts.allowDisruption, () =>
        runScript("./update.sh", [module], moduleDir));
      if (rc !== 0) {
        fail(stepFailure("Module update.sh failed during reconcile", depFailures));
      }
      debug(`  ${GN}✓${CL} module update.sh converged`);
    } else if (existsSync(join(moduleDir, "install.sh"))) {
      debug(`  No update.sh — running ${moduleDir}/install.sh (idempotent re-apply)...`);
      if (runScript("./install.sh", [module], moduleDir) !== 0) {
        fail(stepFailure("Module install.sh failed during reconcile", depFailures));
      }
      debug(`  ${GN}✓${CL} module install.sh converged`);
    } else {
      debug("  No update.sh/install.sh in module directory — nothing to re-apply in-VM");
    }
  } else if (moduleDirResult.kind === "missing-dir") {
    // #460: recorded but gone — a moved/removed checkout, not a module that
    // never had a directory. Naming the path is the difference between a
    // fixable report and a shrug.
    warn(`Module directory recorded but missing: ${moduleDirResult.dir} — skipping in-VM re-apply`);
  } else {
    warn("Cannot find module directory (no .moduleSource in config) — skipping in-VM re-apply");
  }

  // ── Step 4: Verify the planes that were re-applied (#583) ─────────
  //
  // A converge that is not measured is a claim, not a result. `--apply` used to
  // print "converged" off the apply script's exit code alone and never run the
  // provider's verifier at all, so `reconcile <m> --apply` said converged and
  // `reconcile <m>` immediately after said DRIFT — for the same coordinate, from
  // the same state. Two services showed that shape (alfen:nat, network:proxy),
  // which makes it a reconcile-level defect rather than a per-service one.
  //
  // Deliberately AFTER Step 3, not inside Step 2: several verifiers legitimately
  // need the module itself to be up (network:proxy curls its endpoint), so
  // checking between the service apply and the in-VM converge would fail modules
  // that are converging correctly.
  //
  // Same verifier inspect uses — checkDependencyServices — so a coordinate
  // cannot be clean under one verb and drifted under the other.
  let verifyDrift = 0;
  let verifyUnknown = 0;
  if (applied.length > 0 || skipped.length > 0) {
    info(`${BOLD}Reconcile Step 4: Verify the re-applied services${CL}`);
  }
  // #943: the coordinates skipped as unchanged are verified first; one that
  // drifted is re-applied now and joins the applied ones verified below.
  const keptRecords: ReapplyRecords = {};
  if (skipped.length > 0) {
    const outcomes = runServiceChecks(
      module, planServiceChecks(skipped.map((s) => s.dep), moduleEnvironment, realServiceFs(configDir)));
    const clean = new Set(outcomes.filter((o) => o.status === "clean").map((o) => o.check.dep));
    for (const s of skipped) if (clean.has(s.dep)) keptRecords[s.dep] = records[s.dep];
    if (clean.size > 0) {
      info(`  ${clean.size} dependency service(s) unchanged since their last apply: verified, not re-applied`);
    }
    for (const s of skipped) {
      if (clean.has(s.dep)) continue;
      info(`  ${s.dep} drifted since its last apply — re-applying`);
      applyConverge(s.dep, s.optional, true);
    }
  }
  if (applied.length > 0) {
    const svc = checkDependencyServices(configDir, module, applied, moduleEnvironment);
    // All clean: the per-service ticks are detail. Drift or an unknown prints in
    // full — that report is what the failure below points at.
    const clean = svc.drift === 0 && svc.unknown === 0;
    for (const l of svc.lines as OutLine[]) {
      if (l.kind === "raw") {
        if (!clean) console.log(l.text);
        else if (l.text.trim() !== "") debug(l.text.trim());
      } else if (l.kind === "info") debug(l.text);
      else if (l.kind === "warn") warn(l.text);
      else error(l.text);
    }
    for (const l of serviceSummaryLines(module, svc)) {
      if (l.kind === "error") error(l.text);
      // A missing test-service.sh is coverage, not drift: the post-update test
      // step warns about it (and `module inspect` reports it), so here it is
      // detail, as is the clean count.
      else debug(l.text);
    }
    verifyDrift = svc.drift;
    verifyUnknown = svc.unknown;
  }

  if (verifyDrift > 0 || verifyUnknown > 0) {
    // The apply ran and returned 0; the plane still does not match. Reporting
    // this as success is the whole of #583, so it is a failure — and it names
    // the drift rather than the apply, because the apply is not what went wrong.
    const parts: string[] = [];
    if (verifyDrift > 0) parts.push(`${verifyDrift} drifted`);
    if (verifyUnknown > 0) parts.push(`${verifyUnknown} unverifiable`);
    fail(
      `re-applied, but ${parts.join(" and ")} after the fact — reconcile of ` +
        `'${module}' did NOT converge. The apply scripts returned success; the ` +
        `providers' own test-service.sh disagree. A known cause for a NAT/proxy ` +
        `plane is a firewall-wide precondition the apply cannot see (` +
        `source-NAT rules are inert while OPNsense snat_mode is 'automatic').`,
    );
  }
  if (depFailures.length > 0) {
    // Step 3 ran regardless, so the module's own converge has had its chance —
    // but the dependency planes did not converge, so this is still a failure.
    //
    // #711 asked whether this should stand when the module's OWN rebuild
    // succeeded in the same run — it looks like discarding healthy work, and
    // it rolls the guest back to its pre-update snapshot. It should stand
    // (operator decision 2026-09-25): a module whose dependency planes did not
    // converge is not correct just because its own update.sh exited 0. Step 3
    // runs to let a provider repair itself (#495), NOT to earn a pass. Do not
    // "fix" this by passing when depFailures are non-empty; if the rollback is
    // too blunt for a specific provider, narrow THAT provider's failure, not
    // this verdict.
    fail(
      `${depFailures.length} dependency service(s) failed to re-apply ` +
        `(${depFailures.join(", ")}) — reconcile of '${module}' did not converge. ` +
        `The module's own re-apply (Step 3) was still run.`,
    );
  }
  // #943: record what each applied coordinate was applied from, for the next
  // update's skip. Skipped ones keep their record (and its age).
  const at = new Date().toISOString();
  const recs: ReapplyRecords = { ...keptRecords };
  for (const dep of applied) {
    const h = hashFor(dep);
    if (h !== null) recs[dep] = { hash: h, at, ...(applySeconds.has(dep) ? { seconds: applySeconds.get(dep) } : {}) };
  }
  if (Object.keys(recs).length > 0 && !writeRecords(module, recs)) {
    debug("  could not record the applied services' inputs — the next update re-applies them");
  }
  info(`${GN}${BOLD}Module '${module}' reconciled (converged to current config)${CL}`);
}

// Compose a Step 3 failure message that does not hide Step 2 failures behind it.
function stepFailure(msg: string, depFailures: string[]): string {
  if (depFailures.length === 0) return msg;
  return `${msg} (and ${depFailures.length} dependency service(s) had already failed: ${depFailures.join(", ")})`;
}
