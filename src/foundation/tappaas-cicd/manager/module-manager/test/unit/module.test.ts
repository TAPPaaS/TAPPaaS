// module.test.ts — offline unit tests for the module-manager.
//
// No cluster, no bash scripts: a FakeModuleClient records the lifecycle
// invocations, and the CONFIG-layer verbs (list/show/validate) read a fixture
// config tree. Tiny assert harness (no test framework). Run via the test/unit
// tsconfig (see test.sh).

import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import {
  classifyModuleResolution,
  getModuleDir,
  getModuleDirResult,
  listModules,
  loadModule,
  normalizeModuleConfig,
  repoCatalogFile,
  resolveDefaultEnvironment,
  resolveEffectiveModuleName,
  resolveViaCatalog,
} from "../../src/config";
import {
  validateConfigBlock,
  validateDependsOn,
  validateIntegratesWith,
  validateModules,
  validateOrphanFields,
  validateSourceLocation,
} from "../../src/validate";
import { moduleScope } from "../../../../lib/ts/src/scope";
import { AddOptions, AdoptOptions, DeleteOptions, ModifyOptions, ModuleConfig, ValidateFinding, ValidateReport } from "../../src/types";
import { FakeModuleClient } from "./fake-client";
import { HELP, run } from "../../src/main";
import { undocumentedOptions } from "../../../../lib/ts/src/help";
import { moduleSourceOf } from "../../../../lib/ts/src/instance";
import { effectiveKind } from "../../../../lib/ts/src/kind";
import { isModuleConfig } from "../../../../lib/ts/src/module-discovery";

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

// Fixtures live in the SOURCE tree (not copied into dist-test). The test
// tsconfig extends lib/ts/tsconfig.base.json (rootDir = tappaas-cicd/), so the
// compiled location is dist-test/manager/module-manager/test/unit/ — five ".."
// resolve back to module-manager/, then test/fixtures/config. test.sh may
// override via MM_FIXTURES_CONFIG.
const CONFIG =
  process.env.MM_FIXTURES_CONFIG ??
  join(__dirname, "..", "..", "..", "..", "..", "test", "fixtures", "config");

// ── 1. listModules enumerates ONLY module configs (filters state files) ──
{
  const mods = listModules(CONFIG);
  const names = mods.map((m) => m.name);
  check(
    names.includes("nextcloud") && names.includes("identity") && names.includes("legacyapp"),
    "list includes deployed module configs",
  );
  check(!names.includes("zones"), "list EXCLUDES zones.json (non-module state file)");
  check(!names.includes("site"), "list EXCLUDES site.json (non-module state file)");
  check(
    names[0] <= names[names.length - 1] && JSON.stringify(names) === JSON.stringify([...names].sort()),
    "list is sorted by name",
  );
  // Provider-only module: `templates` has NO vmid/vmname but IS a module — it
  // must be enumerated (selected by its provides/location), not filtered out.
  const templates = mods.find((m) => m.name === "templates");
  check(templates !== undefined, "list INCLUDES provider-only module 'templates' (no vmid/vmname)");
  check(
    templates !== undefined && templates.vmid == null && templates.provides!.includes("nixos"),
    "vmid-less module is kept with vmid=null and its provides[]",
  );
  // The kind=="module" tag is the authoritative selector (nextcloud carries it).
  check(mods.find((m) => m.name === "nextcloud")?.kind === "module", "kind=module tag is read");
}

// ── 2. loadModule returns the parsed config; missing → null ─────────────
{
  const nc = loadModule(CONFIG, "nextcloud");
  check(nc !== null && nc.vmid === 340 && nc.zone0 === "srvWork", "show/load reads vmid + zone0");
  check(nc !== null && nc.provides!.includes("fileservice"), "show/load reads provides[]");
  check(loadModule(CONFIG, "does-not-exist") === null, "load of a missing module → null");
}

// ── 3. validate: foundation+official passes, foundation+community fails ──
{
  const all = listModules(CONFIG);
  const report = validateModules(all, {});
  // badfork = foundation + community → error
  check(
    report.findings.some(
      (f) => f.module === "badfork" && f.severity === "error" && /requires source:official/.test(f.message),
    ),
    "foundation+community is a lint ERROR",
  );
  check(report.errors >= 1, "validate reports at least one error (badfork)");
  // identity = foundation + official → no error
  check(
    !report.findings.some((f) => f.module === "identity" && f.severity === "error"),
    "foundation+official passes (no error)",
  );
  // legacyapp = no stack → warning (environment-scoped), no error
  check(
    report.findings.some(
      (f) => f.module === "legacyapp" && f.severity === "warning" && /no 'stack'/.test(f.message),
    ),
    "a stackless legacy app WARNS (environment-scoped)",
  );
  // policyonly still carries the retired tier → warned, never an error (#676)
  check(
    report.findings.some((f) => f.module === "policyonly" && f.severity === "warning" && /'tier' is retired/.test(f.message)) &&
      !report.findings.some((f) => f.module === "policyonly" && f.severity === "error"),
    "a retired tier is warned about, not failed",
  );
}

// ── 3b. scope is derived from the stack (ADR-022e v1.1, #676) ──────────
{
  check(moduleScope({ stack: "foundation" }) === "site", "moduleScope: stack foundation → site");
  check(moduleScope({ stack: "ai" }) === "environment", "moduleScope: any other stack → environment");
  check(moduleScope({ stack: "communication", tier: "foundation" }) === "environment", "moduleScope: the stack outranks a contradicting tier");
  check(moduleScope({ tier: "foundation" }) === "site", "moduleScope: no stack → the retired tier, for one release");
  check(moduleScope({}) === "environment" && moduleScope(null) === "environment", "moduleScope: nothing said → environment");
  // ADR-054 D3: a foundation module may declare one instance per Environment.
  check(moduleScope({ stack: "foundation", scope: "environment" }) === "environment", "moduleScope: foundation + scope:environment → environment");
  check(moduleScope({ stack: "ai", scope: "site" }) === "environment", "moduleScope: a declared scope outside the foundation is ignored");
  const declared = validateModules(
    [
      { name: "env-control", stack: "foundation", scope: "environment", source: "official" } as ModuleConfig,
      { name: "fork-ctl", stack: "foundation", scope: "environment", source: "community" } as ModuleConfig,
      { name: "app-ctl", stack: "ai", scope: "environment", source: "official" } as ModuleConfig,
    ],
    {},
  );
  check(!declared.findings.some((f) => f.module === "env-control" && f.severity === "error"), "validate: foundation + scope:environment + official passes");
  check(declared.findings.some((f) => f.module === "fork-ctl" && f.severity === "error" && /source:official/.test(f.message)), "validate: a per-environment foundation module still requires source:official");
  check(declared.findings.some((f) => f.module === "app-ctl" && f.severity === "error" && /only be declared by a foundation module/.test(f.message)), "validate: only a foundation module may declare a scope");
  // ADR-054 D2/D5: a Stack manager's and a managed module's declarations.
  const sm = validateModules(
    [
      { name: "hm", kind: "application", stack: "home", dependsOn: ["env-control:stackHost"], stackManager: { component: "hm", role: "manager", manages: ["jellyfin"] } } as unknown as ModuleConfig,
      { name: "hm-vm", kind: "vm", stack: "home", dependsOn: [], stackManager: { manages: [] } } as unknown as ModuleConfig,
      { name: "jellyfin", kind: "vm", stack: "home", stackCredential: { kind: "api-key", port: 8096 } } as unknown as ModuleConfig,
      { name: "badcred", kind: "vm", stack: "home", stackCredential: { kind: "password" } } as unknown as ModuleConfig,
    ],
    {},
  );
  check(!sm.findings.some((f) => (f.module === "hm" || f.module === "jellyfin") && f.severity === "error"), "validate: a well-formed Stack manager and managed module pass");
  check(["kind is", "env-control:stackHost", "manages"].every((w) => sm.findings.some((f) => f.module === "hm-vm" && f.severity === "error" && f.message.includes(w))),
    "validate: a Stack manager must be an application on env-control:stackHost that names what it manages");
  check(sm.findings.some((f) => f.module === "badcred" && f.severity === "error" && /api-key or ssh-user/.test(f.message)), "validate: stackCredential.kind is api-key or ssh-user");
  // ADR-054 D14: the foundation-manager is the foundation's one Stack manager, and names no module.
  const fm = validateModules(
    [
      { name: "foundation-manager", kind: "application", stack: "foundation", scope: "environment", source: "official", dependsOn: ["env-control:stackHost"], stackManager: { component: "foundation-manager", role: "manager", manages: [] } } as unknown as ModuleConfig,
      { name: "fm-astray", kind: "application", stack: "home", dependsOn: ["env-control:stackHost"], stackManager: { component: "foundation-manager", manages: [] } } as unknown as ModuleConfig,
      { name: "other-foundation", kind: "application", stack: "foundation", scope: "environment", source: "official", dependsOn: ["env-control:stackHost"], stackManager: { component: "x-manager", manages: ["y"] } } as unknown as ModuleConfig,
    ],
    {},
  );
  check(!fm.findings.some((f) => f.module === "foundation-manager" && f.severity === "error"), "validate: the foundation-manager, of the foundation stack and managing no module, passes");
  check(fm.findings.some((f) => f.module === "fm-astray" && f.severity === "error" && /foundation-manager is the foundation's/.test(f.message)), "validate: a foundation-manager of another stack is refused");
  check(fm.findings.some((f) => f.module === "other-foundation" && f.severity === "error" && /only Stack manager is the foundation-manager/.test(f.message)), "validate: no other Stack manager of the foundation");
  const contra = validateModules([{ name: "mail", stack: "communication", tier: "foundation", source: "community" } as ModuleConfig], {});
  check(
    contra.errors === 0 && contra.findings.some((f) => /is ignored/.test(f.message)),
    "validate: a community module whose tier says foundation but whose stack does not is environment-scoped — the tier is named as ignored",
  );
}

// ── 4. validate --allow-fork downgrades the foundation-fork error → warn ─
{
  const all = listModules(CONFIG);
  const report = validateModules(all, { allowFork: true });
  check(
    !report.findings.some((f) => f.module === "badfork" && f.severity === "error"),
    "--allow-fork removes the foundation-fork error",
  );
  check(
    report.findings.some((f) => f.module === "badfork" && f.severity === "warning"),
    "--allow-fork turns the foundation fork into a warning",
  );
}

// ── 4b. validate: status value is checked against MODULE_STATUS_VALUES (#556)
{
  const mk = (status: string): ModuleConfig =>
    ({ name: "s", tier: "app", source: "official", status } as unknown as ModuleConfig);
  const rep = (status: string): ValidateReport => validateModules([mk(status)], {});
  // A permitted value (archived) produces no status finding.
  check(
    !rep("archived").findings.some((f) => /unknown status/.test(f.message)),
    "known status 'archived' is not flagged",
  );
  // A value outside the set WARNS (not an error — status is descriptive metadata).
  const bad = rep("Archived"); // wrong casing → unknown
  check(
    bad.findings.some((f) => f.severity === "warning" && /unknown status 'Archived'/.test(f.message)),
    "unknown status value WARNS",
  );
  check(bad.errors === 0, "unknown status is a warning, never an error");
}

// ── 5. effective-name resolution (env suffix rules) ─────────────────────
{
  // fixture site.json.name = 'acme' → default env is 'acme'.
  check(resolveDefaultEnvironment(CONFIG) === "acme", "default environment = site.json.name");
  check(resolveEffectiveModuleName(CONFIG, "myapp", undefined) === "myapp", "no env → plain name");
  check(resolveEffectiveModuleName(CONFIG, "myapp", "mgmt") === "myapp", "mgmt env → no suffix");
  check(resolveEffectiveModuleName(CONFIG, "myapp", "acme") === "myapp", "default env → no suffix");
  check(resolveEffectiveModuleName(CONFIG, "myapp", "dev") === "myapp-dev", "non-default env → <module>-<env>");
}

// ── 6. add forwards flags to install-module via the client ──────────────
{
  const c = new FakeModuleClient();
  const rc = run(
    ["module", "add", "nextcloud", "--environment", "dev", "--allow-fork", "--node", "tappaas2"],
    c,
  );
  check(rc === 0, "add returns the client rc (0)");
  check(c.log.length === 1 && c.log[0].verb === "add" && c.log[0].module === "nextcloud", "add invoked once for nextcloud");
  const a = c.log[0].opts as AddOptions;
  check(a.environment === "dev" && a.allowFork === true, "add forwards --environment + --allow-fork");
  check(
    a.passthrough.join(" ") === "--node tappaas2",
    "add captures unknown --field/value as passthrough to copy-update-json",
  );
}

// ── 6a. suspend / resume reach suspend-module.sh (#428) ─────────────────
{
  const c = new FakeModuleClient();
  check(run(["module", "suspend", "jellyfin"], c) === 0 && c.log[0].verb === "suspend" && c.log[0].module === "jellyfin",
    "suspend <m> calls the suspend script for that module");
  check(run(["resume", "jellyfin"], c) === 0 && c.log[1].verb === "resume", "resume <m> calls it with --resume");
}

// ── 6b. update is the release update (#655); --force proceeds and
// --allow-disruption authorizes downtime (ADR-020 v0.10 D8) ──────────────
{
  const c = new FakeModuleClient();
  const rc = run(["module", "update", "nextcloud", "--force"], c);
  check(rc === 0 && c.log.length === 1 && c.log[0].verb === "modify", "update runs the module's update once");
  const m = c.log[0].opts as ModifyOptions;
  check(m.force === true && !m.allowDisruption, "--force is forwarded and does NOT authorize downtime");

  const c2 = new FakeModuleClient();
  run(["module", "update", "nextcloud", "--allow-disruption"], c2);
  const m2 = c2.log[0].opts as ModifyOptions;
  check(m2.allowDisruption === true && !m2.force, "--allow-disruption is forwarded and does NOT imply --force");

  const c3 = new FakeModuleClient();
  run(["module", "update", "nextcloud"], c3);
  const m3 = c3.log[0].opts as ModifyOptions;
  check(!m3.force && !m3.allowDisruption, "a plain update neither proceeds past a refusal nor reboots");

  // update takes no --set; modify without --set is the deprecated spelling.
  const c4 = new FakeModuleClient();
  check(run(["module", "update", "nextcloud", "--set", "cores=4"], c4) !== 0 && c4.log.length === 0,
    "update refuses --set and names modify");
  const c5 = new FakeModuleClient();
  check(run(["module", "modify", "nextcloud"], c5) === 0 && c5.log.length === 1,
    "bare modify still runs the release update (deprecated spelling)");

  // The retired flag is refused like any undeclared option (#644).
  const c6 = new FakeModuleClient();
  check(run(["module", "update", "nextcloud", "--ignore-test-failure"], c6) !== 0 && c6.log.length === 0,
    "--ignore-test-failure is retired into --force and refused");

  const updateHelp = HELP.verbs.find((h) => h.name === "update");
  check(!!updateHelp && updateHelp.usage.includes("--allow-disruption"), "update's usage documents --allow-disruption");
  check(!!updateHelp && (updateHelp.options ?? []).some(([f]) => f === "--force"), "update's options document --force");
  const modifyHelp = HELP.verbs.find((h) => h.name === "modify");
  check(!!modifyHelp && modifyHelp.usage.includes("--set field=value"), "modify's usage leads with --set");
}

// ── 6c. --unset is a modify, never an update (#648) ──────────────────────
{
  const c = new FakeModuleClient();
  check(run(["module", "update", "nextcloud", "--unset", "legacyField"], c) !== 0 && c.log.length === 0,
    "update refuses --unset and names modify");

  const modifyHelp = HELP.verbs.find((h) => h.name === "modify");
  check(!!modifyHelp && (modifyHelp.options ?? []).some(([f]) => f === "--unset field"),
    "modify's options document --unset");
}

// ── 6d. adopt hands the machine to adopt-module.sh (ADR-026 D8.1) ────────
{
  const c = new FakeModuleClient();
  const rc = run(["module", "adopt", "10.0.0.90", "--instance", "dh-b", "--zone", "mgmt", "--wait", "30"], c);
  check(rc === 0 && c.log.length === 1 && c.log[0].verb === "adopt" && c.log[0].module === "10.0.0.90",
    "adopt runs adopt-module once for the address");
  const a = c.log[0].opts as AdoptOptions;
  check(a.instance === "dh-b" && a.zone === "mgmt" && a.wait === "30", "adopt forwards --instance, --zone and --wait");

  const c2 = new FakeModuleClient();
  run(["module", "adopt", "dh-test1"], c2);
  const a2 = c2.log[0].opts as AdoptOptions;
  check(!a2.instance && !a2.zone && !a2.wait, "a bare adopt overrides nothing — the script chooses");

  const c3 = new FakeModuleClient();
  check(run(["module", "adopt"], c3) !== 0 && c3.log.length === 0, "adopt without an address is refused");
  const c4 = new FakeModuleClient();
  check(run(["module", "adopt", "10.0.0.90", "--vmid", "990"], c4) !== 0 && c4.log.length === 0,
    "adopt refuses an option it does not take (--vmid: a machine has none)");
  const c5 = new FakeModuleClient();
  check(run(["module", "adopt", "10.0.0.90", "--zone"], c5) !== 0 && c5.log.length === 0,
    "adopt --zone without a value is refused");

  // #756: --set field=value reaches the script, which writes it before install.
  const c6 = new FakeModuleClient();
  run(["module", "adopt", "10.0.0.90", "--set", "sshKeyOnly=false"], c6);
  const a6 = c6.log[0]?.opts as AdoptOptions | undefined;
  check(a6?.sets?.length === 1 && a6.sets[0] === "sshKeyOnly=false", "adopt forwards --set sshKeyOnly=false");
  check((a2.sets ?? []).length === 0, "a bare adopt sets no field — the module's default stands");
  const c7 = new FakeModuleClient();
  check(run(["module", "adopt", "10.0.0.90", "--set", "nonsense"], c7) !== 0 && c7.log.length === 0,
    "adopt --set that is not field=value is refused");
  const c8 = new FakeModuleClient();
  check(run(["module", "adopt", "10.0.0.90", "--unset", "sshKeyOnly"], c8) !== 0 && c8.log.length === 0,
    "adopt --unset is refused — there is no config to remove a field from");
}

// ── 7. delete maps --remove/--force/--yes; mutual-exclusion guard ───────
{
  const c = new FakeModuleClient();
  run(["module", "delete", "nextcloud", "--remove", "--yes"], c);
  const d = c.log[0].opts as DeleteOptions;
  check(d.mode === "remove" && d.yes === true, "delete maps --remove + --yes");

  const c2 = new FakeModuleClient();
  const rc = run(["module", "delete", "nextcloud", "--archive", "--remove"], c2);
  check(rc === 1 && c2.log.length === 0, "delete --archive + --remove is rejected (no invocation)");
}

// ── 8. reconcile: DEFAULT = read-only inspect; --apply = leaf converge ──────
{
  // DEFAULT (no --apply) is the read-only three-way drift inspect (src/inspect.ts).
  const ci = new FakeModuleClient();
  run(["module", "reconcile", "nextcloud"], ci);
  check(
    ci.log.length === 1 && ci.log[0].verb === "inspect" && ci.log[0].module === "nextcloud",
    "reconcile (no --apply) runs the read-only inspect (NOT reconcile-module)",
  );

  // --apply delegates to the native reconcile (its OWN leaf converge, NOT modify).
  const c = new FakeModuleClient();
  run(["module", "reconcile", "nextcloud", "--apply", "--environment", "foo"], c);
  check(
    c.log.length === 1 && c.log[0].verb === "reconcile",
    "reconcile --apply delegates to reconcile-module (NOT update/modify)",
  );
  check(
    (c.log[0].opts as { environment?: string }).environment === "foo",
    "reconcile --apply forwards --environment",
  );
}

// ── 8b. list --diff runs the per-module inspect rollup ──────────────────────
{
  const c = new FakeModuleClient();
  const rc = run(["module", "list", "--diff", "--config-dir", CONFIG], c);
  check(rc === 0, "list --diff returns 0 when every module inspect passes");
  check(
    c.log.length > 0 && c.log.every((l) => l.verb === "inspect"),
    "list --diff runs an inspect per deployed module",
  );
  const modsInDiff = c.log.map((l) => l.module);
  check(
    modsInDiff.includes("nextcloud") && modsInDiff.includes("templates"),
    "list --diff covers VM and provider-only modules alike",
  );
}

// ── 9. snapshot-vm sub-actions map to the right flag ────────────────────
{
  const c = new FakeModuleClient();
  run(["module", "snapshot-vm", "nextcloud", "--cleanup", "3"], c);
  check(c.log[0].verb === "snapshot", "snapshot-vm delegates to the snapshot client");
  const act = c.log[0].opts as { kind: string; keep?: number };
  check(act.kind === "cleanup" && act.keep === 3, "snapshot-vm --cleanup 3 → cleanup action keep=3");

  const c2 = new FakeModuleClient();
  run(["module", "snapshot-vm", "nextcloud"], c2);
  check((c2.log[0].opts as { kind: string }).kind === "create", "bare snapshot-vm → create action");
}

// ── 10. the leading `module` entity keyword is optional ─────────────────
{
  const c = new FakeModuleClient();
  const rc = run(["test", "nextcloud", "--deep"], c); // no `module` prefix
  check(rc === 0 && c.log[0].verb === "test", "verbs work without the `module` entity keyword");
  check((c.log[0].opts as { deep?: boolean }).deep === true, "test forwards --deep");
}

// ── 11. a client failure rc propagates as the process exit code ─────────
{
  const c = new FakeModuleClient();
  c.rc = 2; // simulate install-module.sh failing
  const rc = run(["module", "add", "nextcloud"], c);
  check(rc === 2, "a non-zero script rc propagates back out of run()");
}

// ── 12. list --json emits a machine-readable summary the cascade parses ─
{
  // Capture stdout for the duration of the call.
  const real = console.log;
  let captured = "";
  console.log = (...a: unknown[]): void => {
    captured += a.map(String).join(" ") + "\n";
  };
  let rc: number;
  try {
    rc = run(["module", "list", "--json", "--config-dir", CONFIG], new FakeModuleClient());
  } finally {
    console.log = real;
  }
  check(rc === 0, "list --json returns 0");
  let parsed: Array<{ name: string; vmid: number | null; kind: string | null }> = [];
  let ok = true;
  try {
    parsed = JSON.parse(captured);
  } catch {
    ok = false;
  }
  check(ok && Array.isArray(parsed), "list --json output is a JSON array");
  check(
    parsed.some((m) => m.name === "nextcloud" && m.vmid === 340),
    "list --json carries name + vmid per module",
  );
  check(
    parsed.some((m) => m.name === "templates" && m.vmid === null),
    "list --json includes vmid-less provider modules (vmid:null)",
  );
  check(
    parsed.some((m) => m.name === "nextcloud" && m.kind === "module"),
    "list --json carries kind per module (#669)",
  );
}

// ── 13. default list folds LIVE running-vs-config state (superset view) ──
// The default `list` merges config with the live cluster: columns
// NAME KIND ENV ZONE NODE VMID "RUN STATE" "DEV STATUS", the ACTUAL node for running
// guests, running TEMPLATES folded into the table with RUN STATE "template",
// genuine orphans in an "Unexpected VMs" note, and a graceful config-only
// fallback when the cluster is unreachable.
function captureList(client: FakeModuleClient, extraArgs: string[] = []): string {
  const real = console.log;
  let out = "";
  console.log = (...a: unknown[]): void => {
    out += a.map(String).join(" ") + "\n";
  };
  try {
    run(["module", "list", "--config-dir", CONFIG, ...extraArgs], client);
  } finally {
    console.log = real;
  }
  return out;
}
{
  // Live cluster: nextcloud(340) running on tappaas2 (migrated from config
  // tappaas1), identity(140) running, a running TEMPLATE (8080), plus a genuine
  // ORPHAN guest 999 in no config.
  const c = new FakeModuleClient();
  c.guests = [
    { vmid: 340, name: "nextcloud", node: "tappaas2", status: "running", type: "qemu" },
    { vmid: 140, name: "identity", node: "tappaas1", status: "running", type: "qemu" },
    { vmid: 8080, name: "tappaas-nixos", node: "tappaas1", status: "stopped", type: "qemu", template: true },
    { vmid: 999, name: "mystery", node: "tappaas3", status: "running", type: "qemu" },
  ];
  const out = captureList(c);
  check(/RUN STATE/.test(out) && /DEV STATUS/.test(out), "default list has RUN STATE + DEV STATUS columns");
  // #669: KIND is the second column, as the config declares it ("-" when absent).
  check(/^\S*NAME\s+KIND\s+ENV\b/m.test(out), "KIND is the second column");
  check(/^nextcloud\s+module\s/m.test(out), "a module's row shows its declared kind");
  check(/^tappaas-nixos\s+vm\s/m.test(out), "a template guest (no config) is a vm");
  // Column order NAME KIND ENV ZONE NODE VMID RUN STATE: node tappaas2 then vmid 340 then running.
  check(
    /nextcloud(\s+\S+){3}\s+tappaas2\s+340\s+running/.test(out),
    "running guest shows live status + ACTUAL node (tappaas2, not config tappaas1)",
  );
  // legacyapp(250) has a vmid but is NOT in the live set → configured-but-not-running.
  check(
    /legacyapp[\s\S]*not running/.test(out) || /not running[\s\S]*250/.test(out),
    "a configured VM absent from the live set is noted as not running",
  );
  // templates has no vmid → VMID + RUN STATE "-".
  check(/templates(\s+\S+){3}\s+-\s+-\s+-/.test(out), "vmid-less module shows VMID + RUN STATE '-'");
  // Running template folds INTO the table with RUN STATE "template" (not an orphan note).
  check(/tappaas-nixos(\s+\S+){3}\s+tappaas1\s+8080\s+template/.test(out), "running template folded into table as 'template'");
  // Genuine (non-template) orphan → Unexpected VMs note.
  check(/Unexpected VMs/.test(out) && /999\s+mystery\s+tappaas3/.test(out), "genuine orphan listed under Unexpected VMs");
}
{
  // Cluster unreachable (guests = []): config-only fallback, RUN STATE '-', warn.
  const c = new FakeModuleClient(); // guests defaults to []
  const out = captureList(c);
  check(
    /live cluster query unavailable/.test(out),
    "unreachable cluster → single graceful-degrade warning",
  );
  check(/nextcloud(\s+\S+){3}\s+\S+\s+340/.test(out), "config-only fallback still lists modules");
  check(!/Unexpected VMs/.test(out), "no orphan section when there is no live data");
}

// ── effectiveKind: authored, adopted, or the Community default (#669) ──
// Against a repository built here, so the answer never depends on what the
// machine running the test has checked out.
{
  const root = mkdtempSync(join(tmpdir(), "kind-"));
  const mod = (rel: string, json: Record<string, unknown>): string => {
    const dir = join(root, rel);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, `${rel.split("/").pop()}.json`), JSON.stringify(json));
    return dir;
  };
  mkdirSync(join(root, "src"), { recursive: true });
  // An official repository says so once, at the top of its catalogue (#463) —
  // the entries carry no `source`, and nor do most module JSONs.
  writeFileSync(join(root, "src", "module-catalog.json"), JSON.stringify({ source: "official", modules: [
    { moduleName: "cluster", moduleJson: "src/foundation/cluster/cluster.json" },
    { moduleName: "oldfound", moduleJson: "src/foundation/oldfound/oldfound.json" },
    { moduleName: "fork", moduleJson: "src/foundation/fork/fork.json" },
  ] }));
  const cluster = mod("src/foundation/cluster", { kind: "application" });
  const oldfound = mod("src/foundation/oldfound", {});
  const fork = mod("src/foundation/fork", { source: "community" });
  check(effectiveKind({ moduleSource: cluster }) === "application", "an authored kind is reported before the update adopts it");
  check(effectiveKind({ moduleSource: oldfound }) === null, "an official module without a kind gets no default");
  check(effectiveKind({ moduleSource: fork }) === "vm", "a module's own source beats its repository's: a fork in an official repo is not official");

  // A community repository states no source, and a pre-#463 catalogue states it
  // per entry — both must keep answering.
  const crt = mkdtempSync(join(tmpdir(), "kind-c-"));
  mkdirSync(join(crt, "src"), { recursive: true });
  writeFileSync(join(crt, "src", "module-catalog.json"), JSON.stringify({ applicationModules: [
    { moduleName: "hue", moduleJson: "src/lars/iot/hue/hue.json" },
    { moduleName: "oldstyle", moduleJson: "src/lars/iot/oldstyle/oldstyle.json", source: "official" },
  ] }));
  const cmod = (rel: string, json: Record<string, unknown>): string => {
    const dir = join(crt, rel);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, `${rel.split("/").pop()}.json`), JSON.stringify(json));
    return dir;
  };
  const hue = cmod("src/lars/iot/hue", {});
  const oldstyle = cmod("src/lars/iot/oldstyle", {});
  check(effectiveKind({ kind: "lxc", moduleSource: hue }) === "lxc", "a deployed kind wins");
  check(effectiveKind({ moduleSource: hue }) === "vm", "a Community module without a kind is a vm");
  check(effectiveKind({ moduleSource: oldstyle }) === null, "a pre-#463 catalogue's per-entry source is still read");
  check(effectiveKind({ vmname: "legacy" }) === null, "a config with no moduleSource gets no default");
  rmSync(crt, { recursive: true, force: true });
  rmSync(root, { recursive: true, force: true });
}

// ── Module resolution: the three tracking paths (#459, #460) ────────────
// Self-contained temp tree so the shared fixtures stay untouched.
{
  const tmp = mkdtempSync(join(tmpdir(), "mm-resolution-"));
  const cfg = join(tmp, "config");
  const legacyRepo = join(tmp, "legacyrepo");
  const elsewhere = join(tmp, "elsewhere", "thermostat");
  mkdirSync(cfg, { recursive: true });
  mkdirSync(join(legacyRepo, "src", "apps", "catmod"), { recursive: true });
  mkdirSync(elsewhere, { recursive: true });

  // A repository whose catalog carries the LEGACY name. `repository add`
  // records catalog="src/modules.json"; before #459 nothing read that back.
  writeFileSync(
    join(legacyRepo, "src", "modules.json"),
    JSON.stringify({
      applicationModules: [
        { moduleName: "catmod", moduleJson: "src/apps/catmod/catmod.json", tier: "app" },
      ],
    }),
  );
  writeFileSync(join(legacyRepo, "src", "apps", "catmod", "catmod.json"), "{}");
  writeFileSync(
    join(cfg, "site.json"),
    JSON.stringify({
      repositories: [
        { name: "Legacy", url: "x", path: legacyRepo, managed: "full", catalog: "src/modules.json" },
      ],
    }),
  );

  // One deployed config per tracking path.
  writeFileSync(join(cfg, "thermostat.json"), JSON.stringify({ kind: "module", tier: "app", location: elsewhere }));
  writeFileSync(join(cfg, "catmod.json"), JSON.stringify({ kind: "module", dependsOn: ["network:rules"] }));
  writeFileSync(join(cfg, "stale.json"), JSON.stringify({ kind: "module", tier: "app", location: "/gone/moved-away" }));
  writeFileSync(join(cfg, "shelly-fleet.json"), JSON.stringify({ kind: "module", installTime: "20260101-10:00:00", dependsOn: ["network:rules"] }));

  // getModuleDirResult keeps the three failures apart.
  check(
    getModuleDirResult(cfg, "thermostat").kind === "found",
    "getModuleDirResult: existing .location → found",
  );
  check(
    getModuleDirResult(cfg, "shelly-fleet").kind === "no-location",
    "getModuleDirResult: no .location recorded → no-location",
  );
  check(
    getModuleDirResult(cfg, "nosuchmodule").kind === "not-installed",
    "getModuleDirResult: no deployed config → not-installed",
  );
  const stale = getModuleDirResult(cfg, "stale");
  check(
    stale.kind === "missing-dir" && stale.dir === "/gone/moved-away",
    "getModuleDirResult: recorded directory gone → missing-dir, carrying the path",
  );

  // The legacy string|null wrapper is unchanged for every existing caller.
  check(
    getModuleDir(cfg, "stale") === "/gone/moved-away",
    "getModuleDir: still returns the recorded path when the directory is gone (back-compat)",
  );
  check(getModuleDir(cfg, "shelly-fleet") === null, "getModuleDir: still null with no .location");

  // #609: .moduleSource is the name; .location is still read until migration
  // 0006 has run, and a stale .location never outranks .moduleSource.
  writeFileSync(join(cfg, "renamed.json"), JSON.stringify({ kind: "vm", tier: "app", moduleSource: elsewhere }));
  writeFileSync(join(cfg, "both.json"), JSON.stringify({ kind: "vm", moduleSource: elsewhere, location: "/gone/old" }));
  const rn = getModuleDirResult(cfg, "renamed");
  check(rn.kind === "found" && rn.dir === elsewhere, "getModuleDirResult: .moduleSource → found");
  const bo = getModuleDirResult(cfg, "both");
  check(bo.kind === "found" && bo.dir === elsewhere, "getModuleDirResult: .moduleSource wins over a stale .location");
  check(moduleSourceOf({ location: { country: "DK" } }) === "", "moduleSourceOf: a place-shaped location is not a directory");
  check(isModuleConfig({ moduleSource: "/x" }) && isModuleConfig({ location: "/x" }) && !isModuleConfig({ location: { country: "DK" } }),
    "discovery: moduleSource (or a legacy string location) marks a module; a place does not");

  // repoCatalogFile precedence: declared > convention > legacy.
  check(
    repoCatalogFile(legacyRepo, "src/modules.json") === join(legacyRepo, "src", "modules.json"),
    "repoCatalogFile: a declared catalog path is used",
  );
  check(
    repoCatalogFile(legacyRepo, "") === join(legacyRepo, "src", "modules.json"),
    "repoCatalogFile: falls back to the legacy name when the conventional one is absent",
  );
  check(
    repoCatalogFile(legacyRepo, "does/not/exist.json") === join(legacyRepo, "src", "modules.json"),
    "repoCatalogFile: a declared-but-absent catalog falls through, it does not dead-end",
  );
  // A catalog at the root (TAPPaaSBiz/TAPPaaSBiz: modules in <kind>/<module>/),
  // declared or not; the src/ convention still wins over it.
  const rootRepo = join(tmp, "biz-repo");
  mkdirSync(join(rootRepo, "managers", "devops-manager"), { recursive: true });
  writeFileSync(join(rootRepo, "module-catalog.json"), JSON.stringify({ modules: [] }));
  check(
    repoCatalogFile(rootRepo, "module-catalog.json") === join(rootRepo, "module-catalog.json") &&
      repoCatalogFile(rootRepo, "") === join(rootRepo, "module-catalog.json"),
    "repoCatalogFile: a catalog at the root is found, declared or not",
  );

  const hit = resolveViaCatalog(cfg, "catmod");
  check(
    hit !== null && hit.repo === "Legacy" && hit.scope === "environment",
    "resolveViaCatalog: a legacy-named catalog resolves (#459)",
  );
  check(resolveViaCatalog(cfg, "shelly-fleet") === null, "resolveViaCatalog: absent module → null");

  // The four verdicts.
  check(classifyModuleResolution(cfg, "thermostat").path === "location", "classify: .location outside any repo → location");
  check(classifyModuleResolution(cfg, "catmod").path === "catalog", "classify: no .location but catalogued → catalog");
  check(classifyModuleResolution(cfg, "stale").path === "broken-location", "classify: recorded directory gone → broken-location");
  check(classifyModuleResolution(cfg, "shelly-fleet").path === "unresolvable", "classify: neither path → unresolvable");

  // Scope (ADR-022e, #676): the deployed config outranks the catalog, and is
  // the ONLY source for a module located via .location (#460).
  check(
    classifyModuleResolution(cfg, "thermostat").scopeSource === "config",
    "classify: scope comes from the deployed config when it says (a retired tier, for one release)",
  );
  const catmodRes = classifyModuleResolution(cfg, "catmod");
  check(
    catmodRes.scope === "environment" && catmodRes.scopeSource === "catalog",
    "classify: scope falls back to the catalog when the config says nothing",
  );
  check(
    classifyModuleResolution(cfg, "shelly-fleet").scope === null,
    "classify: an unresolvable module reports no scope rather than a wrong one",
  );

  rmSync(tmp, { recursive: true, force: true });
}



// ── source-ref derivability ─────────────────────────────────────────────
// .location records WHERE a module's source is, never WHICH REF it came from.
// A ref exists one level up, on site.json .repositories[].branch, so it is
// derivable only while .location resolves inside a declared repository. When it
// does not, an absent ref means two opposite things -- deliberately deployed
// from a branch, or left on a stale checkout -- and nothing tells them apart.
// Invisible in a single-environment estate where path and ref coincide.
{
  const REPOS = [
    { name: "TAPPaaS", path: "/home/tappaas/TAPPaaS", branch: "main" },
    { name: "Community", path: "/home/tappaas/Community", branch: "main" },
  ];
  const locFindings = (m: Record<string, unknown>) => {
    const out: { module: string; severity: string; message: string }[] = [];
    validateSourceLocation(m as never, REPOS, out as never);
    return out;
  };

  {
    const f = locFindings({ name: "in", raw: { location: "/home/tappaas/TAPPaaS/src/apps/x" } });
    check(f.length === 0, "source-ref: a location inside a declared repository produces no finding");
  }
  {
    const f = locFindings({ name: "out", raw: { location: "/home/tappaas/repos/other/src/apps/x" } });
    check(f.length === 1, "source-ref: a location outside every declared repository is reported");
    check(f[0].severity === "warning", "source-ref: it is a WARNING — the module still resolves and works");
    check(
      f[0].message.includes("/home/tappaas/repos/other/src/apps/x"),
      "source-ref: the finding names the offending path, not just the module",
    );
  }
  {
    const f = locFindings({ name: "nocatalog", raw: {} });
    check(f.length === 0, "source-ref: a module with no .location is catalog-resolved, not a finding");
  }
  {
    const f = locFindings({ name: "exact", raw: { location: "/home/tappaas/TAPPaaS" } });
    check(f.length === 0, "source-ref: a location equal to the repository root is inside it");
  }
  {
    // The prefix trap: TAPPaaSX is not inside TAPPaaS.
    const f = locFindings({ name: "prefix", raw: { location: "/home/tappaas/TAPPaaSX/src/apps/x" } });
    check(f.length === 1, "source-ref: a sibling path sharing a prefix is NOT inside the repository");
  }
}

// ── dependsOn reference integrity (#495 follow-up) ──────────────────────
// reconcile/modify SKIP an unservable dependency at runtime, so validate is the
// only place a dangling declaration is reported. Fake ServiceFs — no real tree.
{
  const mkFs = (providers: Record<string, string | null>, files: Set<string>) => ({
    providerDir(provider: string, environment: string) {
      // Mirror the environment-aware resolution: <provider>-<env> wins if known.
      const scoped = environment ? `${provider}-${environment}` : "";
      const name = scoped && scoped in providers ? scoped : provider;
      return { module: name, dir: providers[name] ?? null };
    },
    exists: (p: string) => files.has(p),
    readFile: () => null,
  });

  const findings = (m: Record<string, unknown>, fs: ReturnType<typeof mkFs>) => {
    const out: { module: string; severity: string; message: string }[] = [];
    validateDependsOn(m as never, fs, out as never);
    return out;
  };

  // 1. Fully satisfied dependency — no finding.
  {
    const fs = mkFs({ cluster: "/src/cluster" }, new Set(["/src/cluster/services/vm/update-service.sh"]));
    const f = findings({ name: "app", dependsOn: ["cluster:vm"] }, fs);
    check(f.length === 0, "validate: a satisfiable dependsOn produces no finding");
  }

  // 2. Provider deployed but ships no update-service.sh — the sonos/alfen case.
  {
    const fs = mkFs({ sonos: "/src/sonos" }, new Set());
    const f = findings({ name: "app", dependsOn: ["sonos:audio"] }, fs);
    check(f.length === 1 && f[0].severity === "error", "validate: provider with no update-service.sh is an error");
    check(
      f[0].message.includes("audio/update-service.sh") && f[0].message.includes("SKIP"),
      "validate: the finding names the missing script and says it is skipped silently",
    );
  }

  // 3. Provider not deployed at all.
  {
    const fs = mkFs({}, new Set());
    const f = findings({ name: "app", dependsOn: ["ghost:thing"] }, fs);
    check(f.length === 1 && f[0].message.includes("not deployed"), "validate: undeployed provider is an error");
  }

  // 4. Malformed entry with no ':service'.
  {
    const fs = mkFs({ cluster: "/src/cluster" }, new Set());
    const f = findings({ name: "app", dependsOn: ["cluster"] }, fs);
    check(f.length === 1 && f[0].message.includes("no ':<service>'"), "validate: a bare provider with no service is an error");
  }

  // 5. Environment-aware resolution: a consumer in 'test' pairs with <provider>-test.
  {
    const fs = mkFs(
      { nextcloud: "/src/nc", "nextcloud-test": "/src/nc" },
      new Set(["/src/nc/services/fileservice/update-service.sh"]),
    );
    const f = findings(
      { name: "euro-office-test", environment: "test", dependsOn: ["nextcloud:fileservice"] },
      fs,
    );
    check(f.length === 0, "validate: provider resolution is environment-aware");
  }

  // 6. Every dependency is reported, not just the first.
  {
    const fs = mkFs({ a: "/src/a", b: "/src/b" }, new Set());
    const f = findings({ name: "app", dependsOn: ["a:one", "b:two"] }, fs);
    check(f.length === 2, "validate: each unsatisfiable dependency is reported");
  }

  // 7. Omitting fs skips the check entirely (tier/source lint stays pure).
  {
    const report = validateModules(
      [{ name: "app", tier: "app", source: "official", dependsOn: ["ghost:thing"] } as never],
      {},
    );
    check(report.errors === 0, "validate: without an fs probe, reference integrity is skipped");
  }
}


// ── validateIntegratesWith: the SOFT counterpart to dependsOn (#501) ────
{
  const mkFs = (providers: Record<string, string>, files: Set<string>) => ({
    providerDir(provider: string, environment: string) {
      const scoped = environment ? `${provider}-${environment}` : "";
      const name = scoped && scoped in providers ? scoped : provider;
      return { module: name, dir: providers[name] ?? null };
    },
    exists: (p: string) => files.has(p),
    readFile: () => null,
  });
  const findings = (m: Record<string, unknown>, fs: ReturnType<typeof mkFs>): ValidateFinding[] => {
    const out: ValidateFinding[] = [];
    validateIntegratesWith(m as never, fs, out as never);
    return out;
  };

  // 1. Provider NOT installed → the whole point: silent, no finding.
  {
    const f = findings({ name: "litellm", integratesWith: ["vllm-amd:inference"] }, mkFs({}, new Set()));
    check(f.length === 0, "validate: integratesWith with an absent provider is silent (no finding)");
  }
  // 2. Provider installed but ships no update-service.sh → soft WARNING, not error.
  {
    const fs = mkFs({ "vllm-amd": "/src/vllm" }, new Set());
    const f = findings({ name: "litellm", integratesWith: ["vllm-amd:inference"] }, fs);
    check(
      f.length === 1 && f[0].severity === "warning",
      "validate: installed integrator with no update-service.sh WARNS (soft)",
    );
  }
  // 3. Provider installed and wireable → no finding.
  {
    const fs = mkFs({ "vllm-amd": "/src/vllm" }, new Set(["/src/vllm/services/inference/update-service.sh"]));
    const f = findings({ name: "litellm", integratesWith: ["vllm-amd:inference"] }, fs);
    check(f.length === 0, "validate: a wireable integration produces no finding");
  }
  // 4. Same coordinate in BOTH dependsOn and integratesWith → error.
  {
    const f = findings(
      { name: "x", dependsOn: ["vllm-amd:inference"], integratesWith: ["vllm-amd:inference"] },
      mkFs({}, new Set()),
    );
    check(
      f.length === 1 && f[0].severity === "error" && /both dependsOn and integratesWith/.test(f[0].message),
      "validate: a coordinate in both lists is an error",
    );
  }
  // 5. Malformed (no ':service') → error.
  {
    const f = findings({ name: "x", integratesWith: ["vllm-amd"] }, mkFs({}, new Set()));
    check(f.length === 1 && f[0].message.includes("no ':<service>'"), "validate: a bare integratesWith coordinate is an error");
  }
}

// ── validateConfigBlock: the config ↔ dependsOn schema rules (#549) ─────
// module-fields.json declares these rules and common-install-routines.sh (hence
// reconcile) enforced them, but validate did not; now both agree.
{
  const findings = (raw: Record<string, unknown>): ValidateFinding[] => {
    const out: ValidateFinding[] = [];
    const m = {
      name: typeof raw.name === "string" ? raw.name : "app",
      dependsOn: Array.isArray(raw.dependsOn) ? raw.dependsOn : [],
      raw,
    } as never;
    validateConfigBlock(m, out as never);
    return out;
  };

  // Rule 1: a config block for a provider not in dependsOn is an error — the
  // exact defect #549 measured (validate passed it, reconcile failed it).
  {
    const f = findings({ dependsOn: ["cluster:vm"], config: { "cluster:lxc": { cores: 4 } } });
    check(
      f.length === 1 &&
        f[0].severity === "error" &&
        f[0].message.includes("cluster:lxc") &&
        f[0].message.includes("not a declared dependency"),
      "validate: a config block for an undeclared dependency is an error (#549)",
    );
  }
  // Rule 1: a config block for a declared dependency passes.
  {
    const f = findings({ dependsOn: ["cluster:vm"], config: { "cluster:vm": { cores: 4 } } });
    check(f.length === 0, "validate: a config block for a declared dependency passes");
  }
  // Rule 2: a field in both the header and a config block is ambiguous.
  {
    const f = findings({ dependsOn: ["cluster:vm"], cores: 2, config: { "cluster:vm": { cores: 4 } } });
    check(
      f.some((x) => x.message.includes("cores") && x.message.includes("ambiguous")),
      "validate: a field set in both header and a config block is ambiguous (#549)",
    );
  }
  // Rule 2: the same field in two config blocks is ambiguous.
  {
    const f = findings({
      dependsOn: ["a:one", "b:two"],
      config: { "a:one": { memory: 1 }, "b:two": { memory: 2 } },
    });
    check(
      f.some((x) => x.message.includes("memory") && x.message.includes("ambiguous")),
      "validate: a field set in two config blocks is ambiguous (#549)",
    );
  }
  // `backup` belongs at the top level. A copy an older release left in a block
  // (alone or beside a top-level one) is a warning, never "ambiguous": the top
  // level wins on flatten and the next update moves it.
  {
    const both = findings({
      dependsOn: ["backup:vm"],
      backup: { retention: "30d" },
      config: { "backup:vm": { backup: { retention: "7y" } } },
    });
    check(!both.some((x) => x.severity === "error"), "validate: backup in header and block is not an error");
    check(both.some((x) => x.severity === "warning" && x.message.includes("'backup'") && x.message.includes("top level")),
      "validate: backup in a config block warns that it belongs at the top level");
    const blockOnly = findings({ dependsOn: ["backup:vm"], config: { "backup:vm": { backup: { retention: "7y" } } } });
    check(blockOnly.length === 1 && blockOnly[0].severity === "warning", "validate: a block-only backup is a single warning");
    check(findings({ dependsOn: ["backup:vm"], backup: { retention: "7y" }, config: { "backup:vm": {} } }).length === 0,
      "validate: a top-level backup is clean");
  }
  // normalizeModuleConfig: the top-level backup wins key by key over a block copy.
  {
    const n = normalizeModuleConfig({
      dependsOn: ["backup:vm"],
      backup: { retention: "30d" },
      config: { "backup:vm": { backup: { enabled: true, retention: "7y" } } },
    });
    const nb = n.backup as Record<string, unknown>;
    check(nb.retention === "30d" && nb.enabled === true && Object.keys(nb).length === 2 && !("config" in n),
      `normalize: top-level backup wins over a block copy (got ${JSON.stringify(n.backup)})`);
    const b = normalizeModuleConfig({ config: { "backup:vm": { backup: { retention: "1y" } } } });
    check(JSON.stringify(b.backup) === JSON.stringify({ retention: "1y" }), "normalize: a block-only backup lands at the top level");
  }
  // No config block → the rule is inapplicable (no finding), and a hand-built
  // config without `raw` must not crash.
  {
    check(findings({ dependsOn: ["cluster:vm"], cores: 2 }).length === 0,
      "validate: a module with no config block is unaffected");
    const out: ValidateFinding[] = [];
    validateConfigBlock({ name: "x", dependsOn: [] } as never, out as never);
    check(out.length === 0, "validate: a ModuleConfig without raw is a safe no-op");
  }

  // #683 — a declared field whose consumer is not wired has no effect, and the
  // report belongs here rather than in every three-way merge.
  {
    const SCHEMA = {
      ports:   { usedBy: ["network:rules"], unwired: "documentation" },
      ingress: { usedBy: ["network:rules"] },
      cores:   { usedBy: ["cluster:vm"] },
      zone0:   { usedBy: ["general"] },
      mystery: {},
    };
    const orphans = (raw: Record<string, unknown>): ValidateFinding[] => {
      const out: ValidateFinding[] = [];
      const m = {
        name: "app",
        dependsOn: Array.isArray(raw.dependsOn) ? raw.dependsOn : [],
        integratesWith: Array.isArray(raw.integratesWith) ? raw.integratesWith : [],
        provides: Array.isArray(raw.provides) ? raw.provides : [],
        raw,
      } as never;
      validateOrphanFields(m, SCHEMA as never, out as never);
      return out;
    };

    // ingress is owned by network:rules; with only network:proxy wired it does nothing.
    const f = orphans({ dependsOn: ["network:proxy"], ingress: [{ from: "home", ports: [443] }] });
    check(
      f.length === 1 && f[0].severity === "warning" &&
        f[0].message.includes("ingress") && f[0].message.includes("network:rules") &&
        f[0].message.includes("no effect"),
      "validate: a field whose consumer is not wired warns (#683)",
    );
    // The reported case: ports on a proxy-only module documents what it listens on.
    check(orphans({ dependsOn: ["network:proxy"], ports: [9443, 8000] }).length === 0,
      "validate: a field marked unwired=documentation is silent without its consumer (#683)");
    // A warning, never an error — the field may be honest documentation, and
    // failing validate on makerfloss's modules would be wrong.
    check(f.every((x) => x.severity !== "error"), "validate: an unwired field is a warning, not an error (#683)");

    check(orphans({ dependsOn: ["network:rules"], ports: [443] }).length === 0,
      "validate: the consumer being wired is silent (#683)");
    check(orphans({ dependsOn: ["cluster:vm"], cores: 4 }).length === 0,
      "validate: an ordinary wired field is silent (#683)");
    // Self-consumed: network declares ports and PROVIDES rules. Without this the
    // provider of a service is told off for using its own field.
    check(orphans({ dependsOn: ["cluster:vm"], provides: ["rules"], ports: [443] }).length === 0,
      "validate: a self-consumed field is silent — the provider must not depend on itself (#683)");
    // integratesWith counts as wired (#501): same coordinates, optional.
    check(orphans({ integratesWith: ["network:rules"], ports: [443] }).length === 0,
      "validate: integratesWith wires the consumer too (#683)");
    check(orphans({ dependsOn: [], zone0: "rossen" }).length === 0,
      "validate: a usedBy=[general] field is never an orphan (#683)");
    // A field with no ownership, or none in the schema, is the converter's
    // `unknown` case and stays there — this check must not double-report it.
    check(orphans({ dependsOn: [], mystery: 1 }).length === 0,
      "validate: a field with no usedBy is not this check's business (#683)");
    check(orphans({ dependsOn: [], notInSchemaAtAll: 1 }).length === 0,
      "validate: a field absent from the schema is left to the converter (#683)");
    check(orphans({ dependsOn: ["network:proxy"], config: { "network:proxy": { x: 1 } } }).length === 0,
      "validate: the config block itself is never treated as a field (#683)");
  }
  // End-to-end: validateModules now surfaces the config-block error.
  {
    const report = validateModules(
      [
        {
          name: "bad",
          tier: "app",
          source: "official",
          dependsOn: ["cluster:vm"],
          raw: { dependsOn: ["cluster:vm"], config: { "network:rules": {} } },
        } as never,
      ],
      {},
    );
    check(report.errors >= 1, "validate: validateModules surfaces the config-block error (#549)");
  }
}


// ── add: --vmid / --zone0 reach install-module.sh as field overrides ────
// These two are the ONLY schema fields that are also recognised flags, so the
// parser used to swallow them on `add` and the override vanished with no error
// (#495 follow-up — it cost two failed nextcloud installs).
{
  const addOpts = (argv: string[]): AddOptions => {
    const fake = new FakeModuleClient();
    run(argv, fake);
    const entry = fake.log.find((l) => l.verb === "add");
    return entry!.opts as AddOptions;
  };

  {
    const p = addOpts(["add", "nextcloud", "--zone0", "rossen"]).passthrough;
    check(
      p.includes("--zone0") && p[p.indexOf("--zone0") + 1] === "rossen",
      "add: --zone0 reaches install-module.sh as a field override",
    );
  }
  {
    const p = addOpts(["add", "demo", "--vmid", "412"]).passthrough;
    check(
      p.includes("--vmid") && p[p.indexOf("--vmid") + 1] === "412",
      "add: --vmid reaches install-module.sh as a field override",
    );
  }
  {
    // Ordinary (non-colliding) overrides must still work, and coexist.
    const p = addOpts(["add", "demo", "--memory", "16384", "--zone0", "srvHome"]).passthrough;
    check(
      p.includes("--memory") && p[p.indexOf("--memory") + 1] === "16384" &&
        p.includes("--zone0") && p[p.indexOf("--zone0") + 1] === "srvHome",
      "add: a colliding and a non-colliding override coexist",
    );
  }
  {
    // Absent flags must not inject empty overrides.
    const p = addOpts(["add", "demo"]).passthrough;
    check(!p.includes("--zone0") && !p.includes("--vmid"), "add: no spurious overrides when the flags are absent");
  }
}

// ── 15. --help/-h in ANY position prints usage and NEVER writes (#534) ──
// The flag used to be swallowed by parseOpts once a verb occupied argv[0], so a
// help probe ran the verb as a real write. Every mutating verb must now short-
// circuit to help (rc 0) with ZERO client invocations, for both spellings and
// with the flag before OR after the module positional.
{
  const captureRun = (argv: string[]): { rc: number; out: string; log: number } => {
    const real = console.log;
    let out = "";
    console.log = (...a: unknown[]): void => {
      out += a.map(String).join(" ") + "\n";
    };
    const c = new FakeModuleClient();
    let rc: number;
    try {
      rc = run(argv, c);
    } finally {
      console.log = real;
    }
    return { rc, out, log: c.log.length };
  };

  // Every mutating verb × both spellings × flag after the module positional.
  const mutating = ["modify", "delete", "reconcile", "test", "snapshot-vm", "add"];
  for (const verb of mutating) {
    for (const flag of ["--help", "-h"]) {
      const r = captureRun([verb, "nextcloud", flag]);
      check(
        r.rc === 0 && r.log === 0,
        `${verb} nextcloud ${flag}: exits 0 and performs NO client invocation (no write)`,
      );
      check(r.out.includes(verb), `${verb} ${flag}: prints ${verb}'s usage`);
    }
  }

  // Flag BEFORE the module positional must be honoured too (`-h` would otherwise
  // become the module name).
  {
    const r = captureRun(["modify", "--help", "nextcloud"]);
    check(r.rc === 0 && r.log === 0, "modify --help <module> (flag first): exits 0, no write");
  }
  {
    const r = captureRun(["modify", "-h"]);
    check(r.rc === 0 && r.log === 0, "modify -h with NO module: exits 0, no write (not a module named -h)");
  }

  // The optional `module` entity keyword must not defeat the guard.
  {
    const r = captureRun(["module", "delete", "nextcloud", "--remove", "--help"]);
    check(
      r.rc === 0 && r.log === 0,
      "module delete <m> --remove --help: help wins over the destructive verb",
    );
  }

  // A bare help token with no verb still prints the full help, rc 0.
  {
    const r = captureRun(["--help"]);
    check(r.rc === 0 && r.log === 0 && r.out.includes("Usage:"), "bare --help prints full help, no write");
  }

  // Verb-specific help shows THAT verb's options, not another verb's.
  {
    const r = captureRun(["modify", "nextcloud", "--help"]);
    check(
      r.out.includes("--no-snapshot") && !r.out.includes("--reinstall"),
      "modify --help renders modify's options (not add's)",
    );
  }

  // #644: an option the verb does not take is refused before anything runs —
  // `delete --dry-run` is not a dry run, it is a typo for a real delete.
  const captureErr = (argv: string[]): { rc: number; err: string; log: number } => {
    const real = console.error;
    let err = "";
    console.error = (...a: unknown[]): void => {
      err += a.map(String).join(" ") + "\n";
    };
    try {
      const r = captureRun(argv);
      return { rc: r.rc, err, log: r.log };
    } finally {
      console.error = real;
    }
  };
  for (const argv of [
    ["delete", "nextcloud", "--dry-run"],
    ["modify", "nextcloud", "--reinstall"],
    ["reconcile", "nextcloud", "--aply"],
    ["module", "test", "nextcloud", "--vmid=399"],
  ]) {
    const r = captureErr(argv);
    check(r.rc === 1 && r.log === 0 && r.err.includes("unknown option"), `${argv.join(" ")}: refused, no write`);
  }
  {
    const r = captureErr(["delete", "nextcloud", "-y", "--variant", "home", "--archive"]);
    check(!r.err.includes("unknown option"), "delete -y / --variant: legacy spellings still pass the gate");
  }
  {
    const r = captureErr(["add", "litellm", "--memory", "8192", "--zone0", "srvDev"]);
    check(!r.err.includes("unknown option"), "add --<field> <value>: field overrides still pass through");
  }
  check(undocumentedOptions(HELP).length === 0, `every usage option is described (${undocumentedOptions(HELP).join(", ")})`);
}

console.log("");
console.log(`Results: ${passed} passed, ${failed} failed`);
process.exit(failed === 0 ? 0 : 1);
