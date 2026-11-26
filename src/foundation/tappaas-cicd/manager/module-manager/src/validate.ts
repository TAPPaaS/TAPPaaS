// validate.ts — the module-manager `validate` verb engine.
//
// Ports the ADR-007b scope/source lint (validate-module-tier-source.sh) into
// pure, in-process TS so `module validate` can lint a single module config or
// EVERY deployed module config without shelling out. This is the real validator
// the bash `validate-module.sh` stub never filled in (see DESIGN.md "Pending").
//
// Lint rules (per validate-module-tier-source.sh):
//   - scope  : DERIVED from `stack` (ADR-022e v1.1) — the foundation stack is
//              site-scoped. No stack → warning (falls back to a retired `tier`
//              for one release, else environment). A `tier` still present is
//              warned about, and named as ignored where it contradicts the stack.
//   - source : default 'official' when absent. Must be one of:
//              official | community | private | local.
//   - RULE   : a site-scoped module REQUIRES source:official, unless allowFork.
//   - WARN   : source:community is valid but unsupported (🟡).
//
// Pure: depends only on the loaded ModuleConfig(s).

import { existsSync, readFileSync } from "fs";
import { join } from "path";
import {
  ManifestFinding,
  lintServiceFieldManifest,
  manifestRelPath,
  ownedFieldsFor,
  parseServiceFieldManifest,
} from "../../../lib/ts/src/service-fields";
import { ServiceFs, parseDependency } from "./services";
import { checkMounts } from "./nfs";
import { moduleSourceOf } from "../../../lib/ts/src/instance";
import { MODULE_STATUS_VALUES, ModuleConfig, ValidateFinding, ValidateReport } from "./types";
import { moduleScope } from "../../../lib/ts/src/scope";
import { locationFindings } from "./location";
import { perfDeclarationFindings } from "../../../lib/ts/src/perf-declaration";

export const VALID_SOURCES = ["official", "community", "private", "local"] as const;

export interface ValidateOptions {
  allowFork?: boolean;
  // Filesystem probe for the dependsOn reference-integrity check (#495 follow-up).
  // Omit it and that check is SKIPPED — the scope/source lint stays pure and
  // usable without a tree. main.ts always supplies realServiceFs(configDir).
  fs?: ServiceFs;
  // Declared repositories from site.json. Optional so a hand-built call still
  // works; main.ts supplies them, and without them the source-ref check is a
  // no-op rather than a false pass.
  repos?: readonly { name: string; path: string; branch: string }[];
  // module-fields.json `.fields` — needed by the ADR-020 service field-manifest
  // lint, which checks a manifest against the schema's `usedBy` ownership.
  // Omitted (or empty) and that check is SKIPPED: without the schema there is
  // no ownership to check coverage against, and inventing one would report
  // every field as unowned.
  schema?: Record<string, { usedBy?: string[] } | undefined>;
  // The config directory, for the location a machine names (site.json's
  // locations, ADR-036 D2). Omitted and that check is SKIPPED.
  configDir?: string;
}

// Lint one module config; append findings to `out`.
export function validateModule(
  m: ModuleConfig,
  opts: ValidateOptions,
  out: ValidateFinding[],
): void {
  const err = (message: string): void =>
    void out.push({ module: m.name, severity: "error", message });
  const warn = (message: string): void =>
    void out.push({ module: m.name, severity: "warning", message });

  // scope — derived from the stack (ADR-022e v1.1, #676). Warnings only: a
  // module without a stack still installs, environment-scoped, and a `tier` is
  // read for one more release.
  const scope = moduleScope(m);
  if (!m.stack) {
    warn(
      `no 'stack' — ${scope}-scoped; a module states its stack, and the foundation stack is what makes it site-scoped`,
    );
  }
  if (m.tier) {
    const tierSays = m.tier === "foundation" ? "site" : "environment";
    warn(
      m.stack && tierSays !== scope
        ? `'tier: ${m.tier}' is ignored — scope follows the stack, and stack '${m.stack}' is ${scope}-scoped`
        : `'tier' is retired — scope follows the stack; the next update removes it`,
    );
  }

  // scope — declared only by a foundation module, and only as "environment"
  // (ADR-054 D3: one instance per Environment, like env-control).
  if (m.scope != null) {
    if (m.stack !== "foundation") {
      err(`'scope' may only be declared by a foundation module (stack is '${m.stack ?? "-"}'); scope follows the stack`);
    } else if (m.scope !== "environment") {
      err(`'scope: ${m.scope}' is not allowed — a foundation module is site-scoped unless it declares 'scope: environment'`);
    }
  }

  // Stack managers and the modules they manage (ADR-054 D2, D5).
  if (m.stackManager != null) {
    const sm = m.stackManager;
    const manages = Array.isArray(sm.manages) ? sm.manages : [];
    if (m.kind !== "application") err(`stackManager: a Stack manager is an application module (kind is '${m.kind ?? "-"}')`);
    // The foundation-manager (ADR-054 D14) is the foundation's one Stack manager:
    // it holds no module's credential, it reaches the foundation through the peer.
    const foundationManager = sm.component === "foundation-manager";
    if (foundationManager && m.stack !== "foundation") err(`stackManager: the foundation-manager is the foundation's (stack foundation)`);
    if (!foundationManager && m.stack === "foundation") err(`stackManager: the foundation's managers run on the mothership; its only Stack manager is the foundation-manager`);
    if (!(m.dependsOn ?? []).includes("env-control:stackHost")) err(`stackManager: a Stack manager depends on env-control:stackHost`);
    if (!foundationManager && (manages.length === 0 || !manages.every((x) => typeof x === "string" && x !== ""))) {
      err(`stackManager.manages: name the modules it manages (a non-empty list of module names)`);
    }
    if (sm.role != null && sm.role !== "manager" && sm.role !== "controller") err(`stackManager.role: '${sm.role}' is not manager or controller`);
  }
  if (m.stackCredential != null) {
    const k = m.stackCredential.kind;
    if (k !== "api-key" && k !== "ssh-user") err(`stackCredential.kind: '${k ?? "-"}' is not api-key or ssh-user`);
    if (m.stackManager != null) err(`stackCredential: a Stack manager does not issue credentials to other managers`);
  }

  // source — default 'official' when absent (always valid).
  const source = m.source ?? "official";
  if (!(VALID_SOURCES as readonly string[]).includes(source)) {
    err(`invalid source '${source}' (must be one of: ${VALID_SOURCES.join(" ")})`);
  }

  // RULE: a foundation module requires source:official (unless --allow-fork),
  // site-scoped or declared per Environment (ADR-054 D3).
  if ((scope === "site" || m.stack === "foundation") && source !== "official") {
    if (opts.allowFork) {
      warn(`site-scoped (stack foundation) with source:'${source}' permitted by --allow-fork (foundation fork)`);
    } else {
      err(
        `site-scoped (stack foundation) requires source:official (got '${source}'). Pass --allow-fork to permit a foundation fork.`,
      );
    }
  }

  // community is valid but unsupported — surface a warning.
  if (source === "community") {
    warn(`source:community — peer-reviewed but not officially supported (🟡)`);
  }

  // status — descriptive, so an out-of-range value is a WARNING (not an error
  // like scope/source): erroring would fail-validate legacy fleets with variant
  // casing. Before #556 the permitted set lived only in a code comment, so no
  // check on the VALUE was possible; MODULE_STATUS_VALUES now makes it one.
  const status = m.status ?? "";
  if (status && !(MODULE_STATUS_VALUES as readonly string[]).includes(status)) {
    warn(`unknown status '${status}' — expected one of: ${MODULE_STATUS_VALUES.join(" ")}`);
  }

  // config-block structural rules (#161/#549) — pure, no fs needed.
  validateConfigBlock(m, out);

  // dependsOn / integratesWith reference integrity — see the two functions.
  if (opts.fs) validateDependsOn(m, opts.fs, out);
  if (opts.fs) validateIntegratesWith(m, opts.fs, out);

  // source-ref derivability — see validateSourceLocation.
  if (opts.repos) validateSourceLocation(m, opts.repos, out);

  // ADR-020 service field manifests — see validateFieldManifests.
  if (opts.fs && opts.schema) validateFieldManifests(m, opts.fs, opts.schema, out);

  // storage:nfs (ADR-029 v0.9): a consumer's mounts checked against the shares
  // in config/shares.json and their grants — before any install runs.
  validateNfs(m, opts.fs, out);

  // A performance declaration (ADR-046 D5): foundation modules only, well formed.
  {
    const f = perfDeclarationFindings({ name: m.name, source: m.source, performance: m.raw?.performance });
    for (const e of f.errors) err(e);
    for (const w of f.warnings) warn(w);
  }

  // A machine's location names one of the site's (ADR-036 D2).
  if (opts.configDir) {
    const f = locationFindings(opts.configDir, m.raw);
    for (const e of f.errors) err(e);
    for (const w of f.warnings) warn(w);
    const z = zoneEnvironmentRefusal(opts.configDir, m);
    if (z) err(z);
  }

  // #683 — a declared field whose consumer is not wired. Needs the schema's
  // `usedBy` ownership, so it is SKIPPED without it rather than guessing.
  if (opts.schema) validateOrphanFields(m, opts.schema, out);

  // TODO(question): the bash stub also intended a SCHEMA check (every field
  // against module-fields.json). PARKED — see main.ts. The reference-integrity
  // half of that TODO is now implemented above.
}

// A shared service zone (#876) — a Service zone whose `environment` is a list —
// is a place for the modules of the environments it lists, and only theirs.
// Why `m`'s zone0 refuses its environment, or null. The environment's own zone
// and every other zone pass here; install-module.sh checks the rest.
export function zoneEnvironmentRefusal(configDir: string, m: ModuleConfig): string | null {
  const zone = m.zone0;
  const env = m.environment;
  if (!zone || !env) return null;
  const f = join(configDir, "zones.json");
  if (!existsSync(f)) return null;
  let z: Record<string, unknown> | undefined;
  try {
    const doc = JSON.parse(readFileSync(f, "utf8")) as Record<string, unknown>;
    const v = doc[zone];
    z = v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : undefined;
  } catch {
    return null;
  }
  if (!z || z.type !== "Service" || !Array.isArray(z.environment)) return null;
  const serves = (z.environment as unknown[]).filter((e): e is string => typeof e === "string");
  if (serves.includes(env)) return null;
  return (
    `zone0 '${zone}' is a shared service zone serving ${serves.join(", ") || "no environment"} — not ` +
    `environment '${env}'. Install into the environment's own zone, or add it: ` +
    `network-manager bind ${zone} --environment ${env} --add`
  );
}

// A module's source REF, derived rather than stored.
//
// `.moduleSource` is set automatically by copy-update-json.sh and records WHERE the
// module directory is — an absolute path, never which ref it came from. A ref
// exists one level up, on site.json `.repositories[].branch`, so it is
// derivable exactly while `.moduleSource` resolves inside a declared repository,
// and unknowable when it does not.
//
// That distinction is invisible in a single-environment estate: one repository,
// one branch, so path and ref coincide and the omission costs nothing. It
// surfaces the moment a site runs dev or test alongside production, because a
// module deployed from a feature branch into a test environment is CORRECT
// behaviour that the model cannot express. The absent ref then carries two
// opposite meanings — deliberately on a branch, or left on a stale checkout —
// and nothing distinguishes them. Same shape as an absent `tier` meaning both
// "deliberately app" and "never considered" (#561).
//
// Severity follows validate-module-tier-source.sh's rule — "can the tool
// proceed correctly?". It can: the module resolves through `.moduleSource` and
// works. So this is a WARNING, and the error level stays reserved for a
// location that resolves to nothing at all.
export function validateSourceLocation(
  m: ModuleConfig,
  repos: readonly { name: string; path: string; branch: string }[],
  out: ValidateFinding[],
): void {
  const raw = m.raw as Record<string, unknown> | undefined;
  const loc = moduleSourceOf(raw);
  // No .moduleSource at all: the module resolved through a repository catalog, and
  // the catalog entry's repository supplies the ref. Not a finding.
  if (!loc) return;

  const inside = repos.some((r) => {
    if (!r.path) return false;
    const root = r.path.replace(/\/+$/, "");
    // Equality OR a path SEPARATOR boundary: "/x/TAPPaaSX" must not count as
    // inside "/x/TAPPaaS". A bare startsWith would say it does.
    return loc === root || loc.startsWith(root + "/");
  });
  if (inside) return;

  void out.push({
    module: m.name,
    severity: "warning",
    message:
      `source at '${loc}' is outside every repository declared in site.json — ` +
      `its ref cannot be derived, so a deliberate deploy-from-a-branch is ` +
      `indistinguishable from a checkout left behind. Declare the repository ` +
      `(site-manager repository add) or redeploy the module from a declared path.`,
  });
}

// Fields nothing will ever read (#683).
//
// `usedBy` in module-fields.json says which provider:service consumes a field.
// A module can declare one and wire no consumer — `ports` is the case that
// prompted this: it is owned by `network:rules`, so a module that depends on
// `network:proxy` but not `network:rules` gets no ingress validation and no
// firewall rules from it. Nothing said so: `validate` reported ok, and the only
// signal was the three-way merge repeating the same warning on EVERY update,
// which an operator reading a sweep log can neither act on nor silence.
//
// So the report moves here, where a module author can act, and the converter
// stops repeating it. Deliberately a WARNING, not an error. A field whose
// definition says `unwired: "documentation"` is meant to be declared without
// its consumer — `ports` on a module published through the proxy only says what
// it listens on, and opens nothing — so it is not reported at all.
export function validateOrphanFields(
  m: ModuleConfig,
  schema: Record<string, { usedBy?: string[]; unwired?: string } | undefined>,
  out: ValidateFinding[],
): void {
  const raw = m.raw as Record<string, unknown> | undefined;
  if (!raw || typeof raw !== "object") return;

  const deps = new Set([
    ...(Array.isArray(m.dependsOn) ? m.dependsOn : []),
    ...(Array.isArray(m.integratesWith) ? m.integratesWith : []),
  ]);
  const provides = new Set(Array.isArray(m.provides) ? m.provides : []);

  for (const field of Object.keys(raw)) {
    if (field === "config") continue;
    const usedBy = schema[field]?.usedBy;
    // Not in the schema, or no ownership recorded: not this check's business.
    // An unknown field is the converter's `unknown` warning, which stays there.
    if (!usedBy || usedBy.length === 0) continue;
    if (usedBy.includes("general")) continue;
    if (schema[field]?.unwired === "documentation") continue;
    if (usedBy.some((u) => deps.has(u))) continue;
    // Self-consumed: a coordinate "<mod>:<svc>" whose <svc> this module itself
    // provides. It reads the field from the flattened top level and must not
    // depend on its own service — network declares `ports` and provides
    // `rules`, and is correct. Without this the provider of a service would be
    // told off for using it.
    if (usedBy.some((u) => provides.has(u.split(":")[1] ?? ""))) continue;

    out.push({
      module: m.name,
      severity: "warning",
      message:
        `field '${field}' is read only by ${usedBy.join(", ")}, none of which this module wires — ` +
        `it has no effect. Add the dependency, or drop the field`,
    });
  }
}

// config-block structural rules (#549). module-fields.json declares these as
// schema rules for the `config` field and common-install-routines.sh enforces
// them (so `reconcile` reports them), but `validate` did not — a module could
// violate a documented schema rule and still pass validation, the weaker of the
// two enforcing the same file (#549). The same missing declaration also gated
// update-module.sh's pre-update snapshot (dependsOn must contain cluster:vm), so
// one undeclared config block silently skipped snapshots for weeks. These two
// checks mirror common-install-routines.sh's Pattern-C validation exactly, so
// validate and reconcile now agree.
export function validateConfigBlock(m: ModuleConfig, out: ValidateFinding[]): void {
  // `raw` is the full parsed JSON on every loaded module; guard the field so a
  // hand-built ModuleConfig (tests, callers that skip the loader) is a no-op
  // rather than a crash.
  const raw = m.raw as Record<string, unknown> | undefined;
  if (!raw || typeof raw !== "object") return;
  const config = raw.config;
  if (config === null || typeof config !== "object" || Array.isArray(config)) return;
  const blocks = config as Record<string, unknown>;
  // A config block may key off a hard dependency OR an optional integration
  // (#501) — both are "declared" for the purpose of Rule 1.
  const deps = new Set([
    ...(Array.isArray(m.dependsOn) ? m.dependsOn : []),
    ...(Array.isArray(m.integratesWith) ? m.integratesWith : []),
  ]);

  // Rule 1: every config-block key must be a declared dependency. A config block
  // for a provider not in dependsOn is dropped on flatten and never applied.
  for (const key of Object.keys(blocks)) {
    if (!deps.has(key)) {
      out.push({
        module: m.name,
        severity: "error",
        message: `config block '${key}' is not a declared dependency — add it to dependsOn`,
      });
    }
  }

  // Rule 2: no field may appear in both the header and a config block, nor in
  // two config blocks — it is ambiguous once flattened to the top level. Count
  // every header key (except `config`) plus every field across all config
  // blocks; any name seen more than once collides.
  const counts = new Map<string, number>();
  for (const k of Object.keys(raw)) {
    if (k !== "config") counts.set(k, (counts.get(k) ?? 0) + 1);
  }
  for (const block of Object.values(blocks)) {
    if (block === null || typeof block !== "object" || Array.isArray(block)) continue;
    for (const f of Object.keys(block as Record<string, unknown>)) {
      counts.set(f, (counts.get(f) ?? 0) + 1);
    }
  }
  // `backup` belongs at the top level. A copy left in a block by an older
  // release is not ambiguous — the top-level value wins on flatten and the next
  // update or `backup-manager modify` moves it there — so it only warns.
  for (const block of Object.values(blocks)) {
    if (block !== null && typeof block === "object" && !Array.isArray(block) && "backup" in block) {
      out.push({
        module: m.name,
        severity: "warning",
        message: "field 'backup' is in a config block — it belongs at the top level; the next update moves it there",
      });
      counts.delete("backup");
      break;
    }
  }
  for (const [field, n] of counts) {
    if (n > 1) {
      out.push({
        module: m.name,
        severity: "error",
        message: `field '${field}' is set in both the header and a config block (or in two config blocks) — ambiguous`,
      });
    }
  }
}

// dependsOn reference integrity (#495 follow-up).
//
// Both `reconcile --apply` and `modify` SKIP a dependency whose provider ships no
// services/<service>/update-service.sh, rather than aborting. That skip is the
// right runtime behaviour — one module's broken declaration must not block a
// converge — but it means a dependency that can never be satisfied produces no
// runtime signal at all. Several deployed modules declare providers that have no
// services/ directory whatsoever (sonos:audio, sonos:airplay, reolink:rtsp,
// alfen:ui, alfen:modbus, alfen:discovery), so the declaration silently does
// nothing. `validate` is where that belongs: a dependsOn naming a provider that
// cannot serve it is a CONFIG error, reported once, at the time you ask.
//
// Provider resolution is environment-aware, exactly as reconcile does it, so a
// consumer in environment 'test' pairs with <provider>-test when that exists.
export function validateDependsOn(
  m: ModuleConfig,
  fs: ServiceFs,
  out: ValidateFinding[],
): void {
  const deps = Array.isArray(m.dependsOn) ? m.dependsOn : [];
  const environment = typeof m.environment === "string" ? m.environment : "";

  for (const dep of deps) {
    if (typeof dep !== "string" || dep === "") continue;
    const { provider, service } = parseDependency(dep);

    // A bare "provider" with no ":service" cannot name a service script at all.
    if (!dep.includes(":")) {
      out.push({
        module: m.name,
        severity: "error",
        message: `dependsOn '${dep}' has no ':<service>' — a dependency must name a provider AND a service (e.g. '${provider}:vm')`,
      });
      continue;
    }

    const { module: providerModule, dir } = fs.providerDir(provider, environment);
    if (!dir) {
      out.push({
        module: m.name,
        severity: "error",
        message: `dependsOn '${dep}' names provider '${providerModule}', which is not deployed (or its config has no .moduleSource) — this dependency is never applied`,
      });
      continue;
    }

    const svcScript = join(dir, "services", service, "update-service.sh");
    if (!fs.exists(svcScript)) {
      out.push({
        module: m.name,
        severity: "error",
        message: `dependsOn '${dep}' cannot be converged: provider '${providerModule}' ships no ${service}/update-service.sh (${svcScript}) — reconcile and modify SKIP it silently`,
      });
    }
  }
}

// integratesWith reference integrity (#501) — the SOFT counterpart to
// validateDependsOn. The defining difference: a provider that is NOT installed
// is expected and produces NO finding (that is the whole point of an optional
// integration). Only genuine misconfigurations are reported: a malformed
// coordinate, a coordinate that also appears in dependsOn (a coordinate is hard
// OR soft, never both), and — when the provider IS installed — a missing
// update-service.sh, which is a soft warning rather than the hard error
// dependsOn raises.
export function validateIntegratesWith(
  m: ModuleConfig,
  fs: ServiceFs,
  out: ValidateFinding[],
): void {
  const integ = Array.isArray(m.integratesWith) ? m.integratesWith : [];
  if (integ.length === 0) return;
  const hard = new Set(
    (Array.isArray(m.dependsOn) ? m.dependsOn : []).filter((d): d is string => typeof d === "string"),
  );
  const environment = typeof m.environment === "string" ? m.environment : "";

  for (const dep of integ) {
    if (typeof dep !== "string" || dep === "") continue;
    const { provider, service } = parseDependency(dep);

    if (!dep.includes(":")) {
      out.push({
        module: m.name,
        severity: "error",
        message: `integratesWith '${dep}' has no ':<service>' — an integration must name a provider AND a service (e.g. '${provider}:inference')`,
      });
      continue;
    }
    if (hard.has(dep)) {
      out.push({
        module: m.name,
        severity: "error",
        message: `'${dep}' is listed in both dependsOn and integratesWith — a coordinate is hard OR optional, not both`,
      });
      continue;
    }

    const { module: providerModule, dir } = fs.providerDir(provider, environment);
    // A provider that is not installed is the expected optional case — no finding.
    if (!dir) continue;

    // Installed but unable to wire the integration is worth a soft heads-up.
    const svcScript = join(dir, "services", service, "update-service.sh");
    if (!fs.exists(svcScript)) {
      out.push({
        module: m.name,
        severity: "warning",
        message: `integratesWith '${dep}': provider '${providerModule}' is installed but ships no ${service}/update-service.sh — the integration cannot converge`,
      });
    }
  }
}

// ADR-020 service field manifests — the P0 coverage lint.
//
// A provider service declares the change semantics of every field it owns in
// `services/<service>/fields.json` (ADR-020 D3/D4). That file is the ONLY home
// for "what does changing field X cost", so a gap in it is a gap nothing else
// can report: before this ADR the same knowledge lived inside one imperative
// drift loop, where a field nobody had thought about simply fell through.
//
// WHAT IS CHECKED, and what deliberately is not:
//
//   - A provider service that owns NO declared field needs no manifest and is
//     skipped silently. 14 of the 25 services are in that position: they do
//     registration, wiring and app configuration, none of which is field drift,
//     so there is nothing for a manifest to classify. Absence there is correct,
//     not incomplete.
//   - A service that DOES own fields (module-fields.json `usedBy` names it) and
//     ships no manifest is an ERROR. That is ADR-020 P5's exit criterion made
//     enforceable: the whole point is that no field's change semantics live
//     only inside an imperative loop, and a missing manifest is exactly that
//     state. Before P5 this was a silent skip, because erroring on the
//     un-migrated majority would have made `validate` useless mid-rollout.
//   - A fields.json that EXISTS must be complete and well-formed: every field
//     module-fields.json says the coordinate owns must be classified, every
//     class must be one the taxonomy defines, and the apply wiring must be
//     coherent. Those are ERRORS. Opting in is opting in fully.
//
// Reported once per (module, coordinate): a manifest is a property of the
// PROVIDER, so the same fault surfaces on every consumer that declares the
// dependency. That is intentional — a broken cluster:vm manifest genuinely
// affects every module on cluster:vm — but the message names the provider, so
// the repeated lines point at one file to fix.
export function validateFieldManifests(
  m: ModuleConfig,
  fs: ServiceFs,
  schema: Record<string, { usedBy?: string[] } | undefined>,
  out: ValidateFinding[],
): void {
  const declaredFields = Object.keys(schema);
  // Nothing to check ownership against — see ValidateOptions.schema.
  if (declaredFields.length === 0) return;

  const environment = typeof m.environment === "string" ? m.environment : "";
  const deps = [
    ...(Array.isArray(m.dependsOn) ? m.dependsOn : []),
    ...(Array.isArray(m.integratesWith) ? m.integratesWith : []),
  ];

  const seen = new Set<string>();
  for (const dep of deps) {
    if (typeof dep !== "string" || !dep.includes(":")) continue;
    const { provider, service } = parseDependency(dep);
    const { module: providerModule, dir } = fs.providerDir(provider, environment);
    // A provider that cannot be located is already reported by
    // validateDependsOn; do not report the same absence twice in two voices.
    if (!dir) continue;

    // The manifest is keyed by the coordinate as the SCHEMA spells it — the
    // canonical provider name, not the environment-scoped deployment. A
    // 'network-test:proxy' consumer and a 'network:proxy' one share one
    // manifest and one ownership set.
    const coordinate = `${provider}:${service}`;
    if (seen.has(coordinate)) continue;
    seen.add(coordinate);

    const owned = ownedFieldsFor(coordinate, schema);
    const path = join(dir, manifestRelPath(service));
    const text = fs.readFile(path);
    if (text === null) {
      if (owned.length > 0) {
        out.push({
          module: m.name,
          severity: "error",
          message:
            `${coordinate} owns ${owned.length} declared field(s) (${owned.join(", ")}) but ships no ` +
            `${path} — their change semantics are undeclared, so nothing can say what changing one costs; add the manifest`,
        });
      }
      // Owns nothing: no manifest needed, and none expected.
      continue;
    }

    const findings: ManifestFinding[] = [];
    let doc: unknown;
    try {
      doc = JSON.parse(text);
    } catch (e) {
      out.push({
        module: m.name,
        severity: "error",
        message: `${providerModule} '${path}' is not valid JSON: ${(e as Error).message}`,
      });
      continue;
    }
    const manifest = parseServiceFieldManifest(doc, findings);
    if (manifest) {
      lintServiceFieldManifest(manifest, { coordinate, ownedFields: owned, declaredFields }, findings);
    }
    for (const f of findings) {
      out.push({
        module: m.name,
        severity: f.severity,
        message: `${coordinate} field manifest (${path}): ${f.message}`,
      });
    }
  }
}

// Validate a set of module configs; returns the aggregated report.
export function validateModules(
  modules: ModuleConfig[],
  opts: ValidateOptions,
): ValidateReport {
  const findings: ValidateFinding[] = [];
  for (const m of modules) validateModule(m, opts, findings);
  const errors = findings.filter((f) => f.severity === "error").length;
  const warnings = findings.filter((f) => f.severity === "warning").length;
  return { findings, errors, warnings };
}

// ADR-029 (v0.9): a consumer's mounts against config/shares.json — read through
// fs.readConfig (config/shares.json is read like any config). Without the reader the
// check is skipped, not failed.
export function validateNfs(m: ModuleConfig, fs: ServiceFs | undefined, out: ValidateFinding[]): void {
  if (!fs?.readConfig) return;
  const raw = (m.raw ?? {}) as Record<string, unknown>;
  const read = (i: string): Record<string, unknown> | null => fs.readConfig!(i);
  for (const f of checkMounts(m.name, raw, read)) out.push({ module: m.name, severity: f.severity, message: f.message });
}
