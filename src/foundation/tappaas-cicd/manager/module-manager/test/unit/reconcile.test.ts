// reconcile.test.ts — offline unit tests for the leaf converge
// (`module reconcile --apply`, src/reconcile.ts).
//
// #495 shipped with NO coverage for this path at all, which is why three
// defects in it went unnoticed. Everything here runs against throwaway temp
// fixtures: a config dir (TAPPAAS_CONFIG), a module dir with an update.sh, and
// provider dirs holding recording stub service scripts. No cluster, no VMs.
//
// The stubs record their argv AND their working directory, which is what lets
// the cwd contract (#495) be asserted directly.

import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { providerLock, reconcileModule } from "../../src/reconcile";
import { canonical, configForHash, unchanged, REAPPLY_MAX_AGE_MS } from "../../src/reapply";
import { spawnSync } from "child_process";

// The provider entry point reconcile invokes. Step 3 of the #495 work flips this
// from install-service.sh (create semantics — wrong for an already-installed
// module) to update-service.sh (the converge). Kept as one constant so the
// switch is a single, reviewable line here as well.
const SERVICE_SCRIPT = "update-service.sh";

let passed = 0;
let failed = 0;
function check(cond: boolean, msg: string): void {
  if (cond) {
    passed++;
    console.log(`  ok: ${msg}`);
  } else {
    failed++;
    console.log(`  FAIL: ${msg}`);
  }
}

const ROOT = mkdtempSync(join(tmpdir(), "mm-reconcile-"));
const CONFIG = join(ROOT, "config");
mkdirSync(CONFIG, { recursive: true });

// Every stub appends "<label>|<argv>|<cwd>" to this log.
const LOG = join(ROOT, "calls.log");

function stub(path: string, label: string, exitCode = 0): void {
  mkdirSync(join(path, ".."), { recursive: true });
  writeFileSync(
    path,
    `#!/usr/bin/env bash\nprintf '%s|%s|%s\\n' "${label}" "$*" "$PWD" >> "${LOG}"\nexit ${exitCode}\n`,
  );
  chmodSync(path, 0o755);
}

function calls(): string[] {
  if (!existsSync(LOG)) return [];
  return readFileSync(LOG, "utf8").trim().split("\n").filter(Boolean);
}

function resetLog(): void {
  if (existsSync(LOG)) rmSync(LOG);
}

// A provider module: <root>/providers/<name>, registered in the config dir so
// resolveProviderModule()/getModuleDir() can find it via .location.
function makeProvider(name: string, services: { svc: string; exit?: number; kind?: string }[]): string {
  const dir = join(ROOT, "providers", name);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(CONFIG, `${name}.json`), JSON.stringify({ location: dir }, null, 2));
  for (const s of services) {
    const kind = s.kind ?? SERVICE_SCRIPT;
    stub(join(dir, "services", s.svc, kind), `${name}:${s.svc}:${kind}`, s.exit ?? 0);
  }
  return dir;
}

// A consuming module: <root>/modules/<name> with an update.sh, plus its config.
function makeModule(name: string, dependsOn: string[], opts: { updateExit?: number } = {}): string {
  const dir = join(ROOT, "modules", name);
  mkdirSync(dir, { recursive: true });
  stub(join(dir, "update.sh"), `${name}:update.sh`, opts.updateExit ?? 0);
  writeFileSync(
    join(CONFIG, `${name}.json`),
    JSON.stringify({ location: dir, dependsOn, vmid: 900, vmname: name }, null, 2),
  );
  return dir;
}

const OPTS = { silent: false, debug: false } as const;

// Reconcile reads the config root from TAPPAAS_CONFIG (the canonical override).
process.env.TAPPAAS_CONFIG = CONFIG;
// The skip records (#943) go to a temp dir, never /var/lib/tappaas.
const STATE = join(ROOT, "state");
process.env.TAPPAAS_RECONCILE_STATE_DIR = STATE;

// ── 1. happy path: dependency services then the module's own update.sh ──
{
  resetLog();
  makeProvider("prov", [{ svc: "thing" }]);
  const moduleDir = makeModule("app-a", ["prov:thing"]);
  const rc = reconcileModule("app-a", { ...OPTS });
  const c = calls();
  check(rc === 0, "happy path exits 0");
  check(
    c.some((l) => l.startsWith(`prov:thing:${SERVICE_SCRIPT}|app-a|`)),
    `Step 2 calls the provider's ${SERVICE_SCRIPT} with the consuming module name`,
  );
  check(
    c.some((l) => l.startsWith("app-a:update.sh|app-a|")),
    "Step 3 runs the module's own update.sh",
  );
  const depCall = c.find((l) => l.startsWith("prov:thing:"))!;
  const updCall = c.find((l) => l.startsWith("app-a:update.sh"))!;
  check(c.indexOf(depCall) < c.indexOf(updCall), "Step 2 runs before Step 3");
  // #495: the dependency script must run FROM the module directory, exactly as
  // update-module.sh has always done. Asserting the recorded $PWD is the whole
  // point — the cwd dependency is what broke templates:nixos.
  check(
    depCall.endsWith(`|${moduleDir}`),
    "Step 2 runs dependency services from the module directory (#495)",
  );
  check(updCall.endsWith(`|${moduleDir}`), "Step 3 runs update.sh from the module directory");
}

// ── 2. #495: a failing dependency must NOT skip Step 3 ──────────────────
// The regression that damaged a live instance: templates:nixos rebuilt the VM,
// cluster:vm then failed, and reconcile aborted before the module's update.sh
// could restore what the rebuild dropped.
{
  resetLog();
  makeProvider("badprov", [{ svc: "boom", exit: 1 }]);
  makeModule("app-b", ["badprov:boom"]);
  const rc = reconcileModule("app-b", { ...OPTS });
  const c = calls();
  check(rc === 1, "a failed dependency service still makes reconcile exit 1");
  check(
    c.some((l) => l.startsWith("app-b:update.sh|app-b|")),
    "Step 3 STILL runs after a Step 2 failure (#495 — never leave the module less converged)",
  );
}

// ── 2b. #768: --fail-fast stops at the failed dependency, Step 3 skipped ──
// For `module update`, which took a snapshot and rolls back: running the
// module's update.sh against a guest whose OS switch just failed only delayed
// the rollback (five minutes on hrossen, SSO down throughout).
{
  resetLog();
  makeProvider("badprov2", [{ svc: "boom", exit: 1 }]);
  makeProvider("later", [{ svc: "ok" }]);
  makeModule("app-ff", ["badprov2:boom", "later:ok"]);
  const rc = reconcileModule("app-ff", { ...OPTS, failFast: true });
  const c = calls();
  check(rc === 1, "--fail-fast: a failed dependency exits 1");
  check(!c.some((l) => l.startsWith("app-ff:update.sh|")), "--fail-fast: Step 3 does NOT run");
  check(!c.some((l) => l.startsWith(`later:ok:${SERVICE_SCRIPT}|`)), "--fail-fast: nothing after the failure runs");
  resetLog();
  makeProvider("goodprov", [{ svc: "fine" }]);
  makeModule("app-ff2", ["goodprov:fine"]);
  check(reconcileModule("app-ff2", { ...OPTS, failFast: true }) === 0, "--fail-fast changes nothing when every dependency re-applies");
  check(calls().some((l) => l.startsWith("app-ff2:update.sh|")), "…and Step 3 runs as usual");
}

// ── 3. every dependency is attempted; one failure does not stop the rest ─
{
  resetLog();
  makeProvider("p1", [{ svc: "a", exit: 1 }]);
  makeProvider("p2", [{ svc: "b" }]);
  makeModule("app-c", ["p1:a", "p2:b"]);
  const rc = reconcileModule("app-c", { ...OPTS });
  const c = calls();
  check(rc === 1, "one failing dependency of two exits 1");
  check(
    c.some((l) => l.startsWith(`p2:b:${SERVICE_SCRIPT}|`)),
    "a later dependency still runs after an earlier one failed",
  );
  check(c.some((l) => l.startsWith("app-c:update.sh|")), "Step 3 runs with a partial Step 2 failure");
}

// ── 4. a provider with no service script is skipped, not fatal ─────────
// reconcile must tolerate a dependency whose provider ships no service script
// (several dependsOn entries name providers with no services/ directory at all).
{
  resetLog();
  makeProvider("noservice", []);
  makeModule("app-d", ["noservice:nothing"]);
  const rc = reconcileModule("app-d", { ...OPTS });
  check(rc === 0, `a provider with no ${SERVICE_SCRIPT} is skipped, not a failure`);
  check(
    calls().some((l) => l.startsWith("app-d:update.sh|")),
    "Step 3 still runs when a dependency was skipped",
  );
}

// ── 5. module's own update.sh failing is fatal ──────────────────────────
{
  resetLog();
  makeProvider("okprov", [{ svc: "s" }]);
  makeModule("app-e", ["okprov:s"], { updateExit: 3 });
  const rc = reconcileModule("app-e", { ...OPTS });
  check(rc === 1, "a failing module update.sh exits 1");
}

// ── 6. an uninstalled module is refused before anything runs ────────────
{
  resetLog();
  const rc = reconcileModule("not-installed-at-all", { ...OPTS });
  check(rc === 1, "reconcile of a module with no config exits 1");
  check(calls().length === 0, "nothing is executed for an uninstalled module");
}

// ── 7. no dependsOn: Step 3 alone ───────────────────────────────────────
{
  resetLog();
  makeModule("app-f", []);
  const rc = reconcileModule("app-f", { ...OPTS });
  check(rc === 0, "a module with no dependencies reconciles");
  check(calls().length === 1 && calls()[0].startsWith("app-f:update.sh|"), "only Step 3 runs");
}

// ── 8. #727: --allow-disruption reaches providers without breaking them ─
// It was forwarded as an argument, and a provider that parses strictly — as
// identity:identity's install-service does — exited on it as an unknown option:
// the re-apply failed and the module rolled back to its snapshot. It now travels
// as TAPPAAS_ALLOW_DISRUPTION=1, the contract the module's update.sh already had.
{
  resetLog();
  const dir = join(ROOT, "providers", "strictprov");
  mkdirSync(join(dir, "services", "idp"), { recursive: true });
  writeFileSync(join(CONFIG, "strictprov.json"), JSON.stringify({ location: dir }, null, 2));
  const svc = join(dir, "services", "idp", SERVICE_SCRIPT);
  writeFileSync(
    svc,
    `#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in -*) echo "unknown option: $a" >&2; exit 1 ;; esac; done\n` +
      `printf '%s|%s|env=%s\\n' "strictprov:idp" "$*" "\${TAPPAAS_ALLOW_DISRUPTION:-unset}" >> "${LOG}"\nexit 0\n`,
  );
  chmodSync(svc, 0o755);
  const moduleDir = makeModule("app-g", ["strictprov:idp"]);
  writeFileSync(
    join(moduleDir, "update.sh"),
    `#!/usr/bin/env bash\nprintf '%s|%s|env=%s\\n' "app-g:update.sh" "$*" "\${TAPPAAS_ALLOW_DISRUPTION:-unset}" >> "${LOG}"\n`,
  );
  chmodSync(join(moduleDir, "update.sh"), 0o755);
  delete process.env.TAPPAAS_ALLOW_DISRUPTION;

  const rc = reconcileModule("app-g", { ...OPTS, allowDisruption: true });
  const c = calls();
  check(rc === 0, "#727: --allow-disruption does not fail a strictly-parsing provider");
  check(c.includes("strictprov:idp|app-g|env=1"), "#727: the provider gets only the module name, and the authorization in its environment");
  check(c.includes("app-g:update.sh|app-g|env=1"), "#727: the module's own update.sh gets the same authorization");
  check(process.env.TAPPAAS_ALLOW_DISRUPTION === undefined, "#727: the authorization does not outlive the reconcile");

  resetLog();
  reconcileModule("app-g", { ...OPTS });
  check(calls().every((l) => l.endsWith("env=unset")), "#727: without the flag, nobody sees an authorization");
}

// ── 9. #943: the record's pure parts ────────────────────────────────────
{
  check(canonical({ b: 1, a: [2, { d: 3, c: 4 }] }) === canonical({ a: [2, { c: 4, d: 3 }], b: 1 }),
    "#943: key order is no change");
  check(configForHash({ a: 1, updateTime: "x" }) === configForHash({ a: 1, updateTime: "y" }),
    "#943: updateTime is left out of the config hash");
  check(configForHash({ a: 1 }) !== configForHash({ a: 2 }), "#943: any other field counts");
  const now = Date.parse("2026-11-24T12:00:00Z");
  const rec = { hash: "h", at: "2026-11-24T11:00:00Z" };
  check(unchanged(rec, "h", now), "#943: same hash, recent record → unchanged");
  check(!unchanged(rec, "other", now), "#943: another hash → changed");
  check(!unchanged(undefined, "h", now), "#943: no record → changed");
  check(!unchanged({ hash: "h", at: new Date(now - REAPPLY_MAX_AGE_MS - 1000).toISOString() }, "h", now),
    "#943: a record older than a week → re-applied");
  check(!unchanged({ hash: "h", at: "garbage" }, "h", now), "#943: an unreadable time → re-applied");
}

// ── 10. #943: --skip-unchanged in a git checkout ────────────────────────
// A checkout with tappaas-cicd, a provider whose web service has a verifier,
// the templates provider (never skipped), and the consuming module. The web
// service's verifier reports drift while a DRIFT file exists; its apply
// removes it.
{
  const REPO = join(ROOT, "repo");
  const git = (...a: string[]): void => {
    const r = spawnSync("git", ["-C", REPO, "-c", "user.email=t@t", "-c", "user.name=t", ...a], { encoding: "utf8" });
    if (r.status !== 0) throw new Error(`git ${a.join(" ")}: ${r.stderr}`);
  };
  mkdirSync(join(REPO, "src", "foundation", "tappaas-cicd"), { recursive: true });
  writeFileSync(join(REPO, "src", "foundation", "tappaas-cicd", "lib.sh"), "# lib\n");
  const DRIFT = join(ROOT, "web.drift");
  const sp = join(REPO, "src", "sp");
  for (const [svc, extra] of [["web", `rm -f "${DRIFT}"\n`], ["nov", ""]] as const) {
    mkdirSync(join(sp, "services", svc), { recursive: true });
    writeFileSync(join(sp, "services", svc, "update-service.sh"),
      `#!/usr/bin/env bash\nprintf '%s|%s|%s\\n' "sp:${svc}:apply" "$*" "$PWD" >> "${LOG}"\n${extra}exit 0\n`);
    chmodSync(join(sp, "services", svc, "update-service.sh"), 0o755);
  }
  writeFileSync(join(sp, "services", "web", "reapply-when-changed"), "verified in full\n");
  // nov has a verifier but does not opt in: always re-applied.
  writeFileSync(join(sp, "services", "nov", "test-service.sh"),
    `#!/usr/bin/env bash\nprintf '%s|%s\\n' "sp:nov:verify" "$*" >> "${LOG}"\nexit 0\n`);
  chmodSync(join(sp, "services", "nov", "test-service.sh"), 0o755);
  writeFileSync(join(sp, "services", "web", "test-service.sh"),
    `#!/usr/bin/env bash\nprintf '%s|%s\\n' "sp:web:verify" "$*" >> "${LOG}"\n[[ -e "${DRIFT}" ]] && exit 1\nexit 0\n`);
  chmodSync(join(sp, "services", "web", "test-service.sh"), 0o755);
  const tp = join(REPO, "src", "templates");
  mkdirSync(join(tp, "services", "nixos"), { recursive: true });
  for (const k of ["update-service.sh", "test-service.sh"]) {
    writeFileSync(join(tp, "services", "nixos", k),
      `#!/usr/bin/env bash\nprintf '%s|%s\\n' "templates:nixos:${k}" "$*" >> "${LOG}"\nexit 0\n`);
    chmodSync(join(tp, "services", "nixos", k), 0o755);
  }
  const md = join(REPO, "src", "app-s");
  mkdirSync(md, { recursive: true });
  writeFileSync(join(md, "update.sh"),
    `#!/usr/bin/env bash\nprintf '%s|%s\\n' "app-s:update.sh" "$*" >> "${LOG}"\n[[ -e "${ROOT}/app-s.fail" ]] && exit 1\nexit 0\n`);
  chmodSync(join(md, "update.sh"), 0o755);
  spawnSync("git", ["init", "-q", REPO], { encoding: "utf8" });
  git("add", "-A");
  git("commit", "-qm", "init");

  writeFileSync(join(CONFIG, "sp.json"), JSON.stringify({ location: sp }, null, 2));
  writeFileSync(join(CONFIG, "templates.json"), JSON.stringify({ location: tp }, null, 2));
  const cfg = { location: md, dependsOn: ["sp:web", "templates:nixos", "sp:nov"], vmid: 901, vmname: "app-s", updateTime: "t0" };
  const writeCfg = (extra: Record<string, unknown> = {}): void =>
    writeFileSync(join(CONFIG, "app-s.json"), JSON.stringify({ ...cfg, ...extra }, null, 2));
  writeCfg();
  const SKIP = { ...OPTS, skipUnchanged: true };
  const run = (o: Record<string, unknown> = SKIP): { rc: number; c: string[] } => {
    resetLog();
    const rc = reconcileModule("app-s", o);
    return { rc, c: calls() };
  };
  const applied = (c: string[], svc: string): boolean => c.some((l) => l.startsWith(`sp:${svc}:apply|`));
  const recFile = join(STATE, "app-s.json");
  const readRec = (): Record<string, { hash: string; at: string; seconds?: number }> =>
    existsSync(recFile) ? JSON.parse(readFileSync(recFile, "utf8")) : {};

  let r = run();
  check(r.rc === 0 && applied(r.c, "web"), "#943: first run applies (nothing recorded yet)");
  const rec1 = readRec();
  check(typeof rec1["sp:web"]?.hash === "string" && typeof rec1["sp:web"]?.seconds === "number",
    "#943: the apply is recorded with its hash and duration");
  check(rec1["templates:nixos"] !== undefined, "#943: templates are recorded too (but never skipped)");

  r = run();
  check(r.rc === 0, "#943: an unchanged run succeeds");
  check(!applied(r.c, "web"), "#943: an unchanged coordinate with a verifier is not re-applied");
  check(r.c.some((l) => l.startsWith("sp:web:verify|app-s")), "#943: …but it is verified");
  check(r.c.some((l) => l.startsWith("templates:nixos:update-service.sh|")), "#943: templates:nixos always runs");
  check(applied(r.c, "nov"), "#943: a service that does not opt in (reapply-when-changed) is always re-applied");
  check(readRec()["sp:web"].at === rec1["sp:web"].at, "#943: a skipped coordinate keeps its record's age");

  r = run({ ...OPTS });
  check(applied(r.c, "web"), "#943: without --skip-unchanged everything is re-applied");

  r = run({ ...SKIP, allowDisruption: true });
  check(applied(r.c, "web"), "#943: --allow-disruption re-applies (a deferred change must land)");

  writeCfg({ updateTime: "t1" });
  r = run();
  check(!applied(r.c, "web"), "#943: an updateTime bump alone is no change");

  writeCfg({ updateTime: "t2", memory: 4096 });
  r = run();
  check(applied(r.c, "web"), "#943: a consumer config change re-applies");
  r = run();
  check(!applied(r.c, "web"), "#943: …once");

  writeFileSync(join(CONFIG, "sp.json"), JSON.stringify({ location: sp, port: 1 }, null, 2));
  r = run();
  check(applied(r.c, "web"), "#943: a provider config change re-applies");

  writeFileSync(join(CONFIG, "zones.json"), JSON.stringify({ srv: { vlan: 210 } }));
  r = run();
  check(applied(r.c, "web"), "#943: a site file change re-applies");
  writeFileSync(join(CONFIG, "site.json"), JSON.stringify({ network: { isp: "a" }, updateConcurrency: 2 }));
  r = run();
  check(applied(r.c, "web"), "#943: site.json appearing re-applies");
  writeFileSync(join(CONFIG, "site.json"), JSON.stringify({ network: { isp: "a" }, updateConcurrency: 1, updateSchedule: { hour: 3 } }));
  r = run();
  check(!applied(r.c, "web"), "#943: a site.json field that only steers the update is no change");
  writeFileSync(join(CONFIG, "site.json"), JSON.stringify({ network: { isp: "b" }, updateConcurrency: 1, updateSchedule: { hour: 3 } }));
  r = run();
  check(applied(r.c, "web"), "#943: any other site.json field re-applies");
  writeFileSync(join(CONFIG, "network.json"), JSON.stringify({ location: "x", updateTime: "20261125-14:28:40" }));
  r = run();
  check(applied(r.c, "web"), "#943: network.json appearing re-applies");
  writeFileSync(join(CONFIG, "network.json"), JSON.stringify({ location: "x", updateTime: "20261125-15:01:02" }));
  r = run();
  check(!applied(r.c, "web"), "#943: network.json's updateTime (the network module's own update) is no change");

  writeFileSync(join(sp, "services", "web", "notes.txt"), "dirty\n");
  r = run();
  check(applied(r.c, "web"), "#943: uncommitted changes in the provider's tree → re-applied");
  r = run();
  check(applied(r.c, "web"), "#943: …every time while the tree is dirty");
  git("add", "-A");
  git("commit", "-qm", "provider change");
  r = run();
  check(applied(r.c, "web"), "#943: a committed provider change re-applies");
  r = run();
  check(!applied(r.c, "web"), "#943: …and then is skipped again");

  writeFileSync(join(REPO, "src", "foundation", "tappaas-cicd", "lib.sh"), "# lib v2\n");
  git("commit", "-qam", "cicd change");
  r = run();
  check(applied(r.c, "web"), "#943: a tappaas-cicd change re-applies");

  writeFileSync(DRIFT, "");
  r = run();
  check(r.rc === 0, "#943: drift on a skipped coordinate is repaired");
  const iApply = r.c.findIndex((l) => l.startsWith("sp:web:apply|"));
  const iUpd = r.c.findIndex((l) => l.startsWith("app-s:update.sh|"));
  check(iApply > iUpd, "#943: …by re-applying it after the verify that found it (after Step 3)");
  check(!existsSync(DRIFT), "#943: …and the re-apply ran");

  const old = readRec();
  old["sp:web"].at = new Date(Date.now() - REAPPLY_MAX_AGE_MS - 60000).toISOString();
  writeFileSync(recFile, JSON.stringify(old));
  r = run();
  check(applied(r.c, "web"), "#943: a record older than a week → full re-apply");

  writeFileSync(join(ROOT, "app-s.fail"), "");
  r = run();
  check(r.rc === 1 && !existsSync(recFile), "#943: a failed reconcile leaves no record");
  rmSync(join(ROOT, "app-s.fail"));
  r = run();
  check(applied(r.c, "web") && existsSync(recFile), "#943: …so the next run re-applies everything and records again");
}

// ── 11. #943: provider locks when a sweep runs modules in parallel ───────
{
  const LOCKS = join(ROOT, "locks");
  process.env.TAPPAAS_LOCK_DIR = LOCKS;
  delete process.env.TAPPAAS_PROVIDER_LOCKS;
  check(providerLock("network", "network") === null, "#943: no lock outside a parallel sweep");
  process.env.TAPPAAS_PROVIDER_LOCKS = "1";
  check(providerLock("network", "network") === join(LOCKS, "provider-network.lock"),
    "#943: a lock per provider module in a parallel sweep");
  check(providerLock("templates", "templates") === null, "#943: the OS templates are never locked");
  process.env.TAPPAAS_PROVIDER_LOCK_HELD = "identity,network";
  check(providerLock("network", "network") === null, "#943: a provider's apply does not wait for its own lock");
  delete process.env.TAPPAAS_PROVIDER_LOCK_HELD;

  // A stand-in flock on PATH: records its lock file and runs the command.
  const BIN = join(ROOT, "bin");
  mkdirSync(BIN, { recursive: true });
  writeFileSync(join(BIN, "flock"),
    `#!/usr/bin/env bash\nprintf 'flock|%s|held=%s\\n' "$3" "\${TAPPAAS_PROVIDER_LOCK_HELD:-}" >> "${LOG}"\nshift 3\nexec "$@"\n`);
  chmodSync(join(BIN, "flock"), 0o755);
  const oldPath = process.env.PATH;
  process.env.PATH = `${BIN}:${oldPath}`;
  resetLog();
  makeProvider("lockprov", [{ svc: "s" }]);
  makeModule("app-l", ["lockprov:s"]);
  const rc = reconcileModule("app-l", { ...OPTS });
  const c = calls();
  check(rc === 0, "#943: a locked apply succeeds");
  check(c.some((l) => l === `flock|${join(LOCKS, "provider-lockprov.lock")}|held=lockprov`),
    "#943: the apply runs under the provider's flock, marked as held");
  check(c.some((l) => l.startsWith("lockprov:s:update-service.sh|app-l|")), "#943: …and the apply itself runs");
  check(process.env.TAPPAAS_PROVIDER_LOCK_HELD === undefined, "#943: the held mark does not outlive the apply");
  process.env.PATH = oldPath;
  delete process.env.TAPPAAS_PROVIDER_LOCKS;
}

rmSync(ROOT, { recursive: true, force: true });
console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed > 0 ? 1 : 0);
