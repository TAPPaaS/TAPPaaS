// types.ts — the module-manager entity model + the ModuleClient interface (the
// bash-script boundary the manager orchestrates through) + the validate result
// shapes.
//
// Mirrors identity-manager / network-manager: the CONFIG-layer verbs (list / show
// / validate) operate on this in-process model; the LIFECYCLE verbs (add /
// modify / delete / reconcile / test / snapshot-vm) delegate to the existing
// bash scripts via the injected ModuleClient (production = CliModuleClient,
// tests = a fake). The heavy cluster logic stays in bash for this first-pass
// port — module-manager is a thin orchestration boundary.

// ── Module config entity (a deployed config/<module>.json) ────────────
// A deployed module config. The shape is open (modules carry many bespoke
// fields per module-fields.json); these are the ones list/show/validate read.
// Permitted `status` values — the single TS-side source of truth, mirroring the
// `status.values` set in schemas/module-fields.json (#556). `archived` = VM
// removed via delete-module.sh --archive, config kept as the archive record
// (#215); `external` = guest managed outside TAPPaaS (#216).
export const MODULE_STATUS_VALUES = [
  "Development",
  "Testing",
  "Production",
  "Deprecated",
  "archived",
  "external",
] as const;
export type ModuleStatus = (typeof MODULE_STATUS_VALUES)[number];

// `name` is the config basename (the deployed/effective module name).
export interface ModuleConfig {
  name: string; // basename of config/<name>.json (effective module name)
  kind?: string; // "module" once tagged by install-module.sh (ADR-007 #3)
  description?: string;
  vmname?: string;
  vmid?: number | null;
  node?: string | null;
  zone0?: string | null;
  zone1?: string | null;
  stack?: string | null; // the one stack (#463); `foundation` makes it site-scoped (ADR-022e)
  stackManager?: { component?: string; role?: string; manages?: unknown } | null; // ADR-054 D2/D5
  stackCredential?: { kind?: string; port?: number; contract?: string } | null; // ADR-054 D5
  scope?: string | null; // declared only by a foundation module, and only "environment" (ADR-054 D3)
  tier?: string | null; // RETIRED (#676): read only to warn, and as moduleScope's fallback for one release
  source?: string | null; // official | community | private | local (default official)
  status?: ModuleStatus | null; // permitted set: MODULE_STATUS_VALUES (validated in validate.ts)
  environment?: string | null;
  moduleSource?: string | null; // module source dir (was .location, #609) (where install/update/test.sh live)
  installTime?: string | null;
  updateTime?: string | null;
  dependsOn?: string[];
  integratesWith?: string[]; // optional deps: same wiring, silently skipped when absent (#501)
  provides?: string[];
  // Preserve any other fields so a load can round-trip / show in full.
  raw: Record<string, unknown>;
}

// ── A running guest as Proxmox reports it (pvesh /cluster/resources) ───
// Ported from health-manager so `module list` can fold the LIVE cluster state
// (running guest vs config) into its config table — the superset of what
// `health-manager list vm` used to show.
export interface RunningGuest {
  vmid: number;
  name: string;
  node: string;
  status: string; // running | stopped | ...
  type: "qemu" | "lxc";
  template?: boolean; // true for a Proxmox template (pvesh template=1)
}

// ── Lifecycle verb options (parsed from the CLI, forwarded to the bins) ─
export interface AddOptions {
  environment?: string;
  allowFork?: boolean;
  reinstall?: boolean;
  // Arbitrary --<field> <value> overrides passed straight through to
  // install-module.sh / copy-update-json.sh (e.g. --node, --vmid, --zone0,
  // --proxyDomain, --proxyTls). Kept as a flat arg vector.
  passthrough: string[];
}

// `module adopt <address>` (ADR-026 D8.1): the machine is reached and learned by
// adopt-module.sh; these only override what it would choose.
export interface AdoptOptions {
  instance?: string;
  zone?: string;
  wait?: string;
  // field=value written into the config before the module's install.sh runs —
  // e.g. sshKeyOnly=false, so the machine is never hardened (#756).
  sets?: string[];
}

export interface ModifyOptions {
  environment?: string;
  // ADR-020 v0.10 D8: force = proceed (failed pre-update test, archived/external);
  // allowDisruption = authorize downtime (reboot / offline migrate) for this module.
  force?: boolean;
  allowDisruption?: boolean;
  // Build and switch a NixOS guest's system although nothing that goes into it changed.
  rebuildOs?: boolean;
  noSnapshot?: boolean;
  debug?: boolean;
  silent?: boolean;
}

export interface DeleteOptions {
  environment?: string;
  mode?: "archive" | "remove"; // default archive
  vmid?: string;
  yes?: boolean;
  force?: boolean;
  decommission?: boolean; // a machine: run its delete.sh (ADR-010 §8.4.5)
}

export interface TestOptions {
  deep?: boolean;
  vmid?: string;
  zone0?: string;
}

export interface ReconcileOptions {
  environment?: string;
  debug?: boolean;
  silent?: boolean;
  // AUTHORIZE DISRUPTION (ADR-020 v0.10 D8): let a converge reboot the guest or
  // migrate it offline to apply a change whose class needs downtime. Forwarded
  // to each provider's update-service.sh as --allow-disruption. Without it such
  // a change is DEFERRED — applied nowhere, reported, and the converge exits 0.
  //
  // `--force` is a different lever and is never this one: it means proceed past
  // a refusal (a failed pre-update test, an archived module), never downtime.
  allowDisruption?: boolean;
  // STOP AT THE FIRST FAILED DEPENDENCY (#768): skip Step 3 and fail at once.
  // Only for a caller that rolls back — `module update`, which took a snapshot.
  // Without it Step 3 always runs after a Step 2 failure (#495).
  failFast?: boolean;
  // SKIP UNCHANGED DEPENDENCIES (#943): a coordinate whose inputs match its
  // last successful apply is verified, not re-applied (src/reapply.ts). Passed
  // by update-module.sh unless the operator asked for a full re-apply.
  skipUnchanged?: boolean;
}

// Options for the READ-ONLY inspect (`reconcile` without --apply, and each
// module of `list --diff`).
export interface InspectOptions {
  // Check the state each dependsOn provider provisions outside the VM (firewall
  // rules, NAT rules, discovery relays) by running its read-only
  // test-service.sh (#458). Costs one child process — usually one firewall API
  // round-trip — per dependency, hence ON for a single-module reconcile and OFF
  // for the `list --diff` rollup / the reconcile --deep preview cascade.
  checkServices?: boolean;
}

export type SnapshotAction =
  | { kind: "create" }
  | { kind: "list" }
  | { kind: "cleanup"; keep: number }
  | { kind: "restore"; steps: number };

// ── ModuleClient — one method per lifecycle bash script ────────────────
// The orchestration layer depends ONLY on this interface. Each method shells
// out to the existing on-PATH script and returns its exit code. NO cluster
// logic is reimplemented in TS for this first-pass port.
export interface MigrateOptions {
  // Authorizes an OFFLINE migration when the guest cannot move live. Never
  // implied: a stop is downtime, and downtime is the operator's call (ADR-019).
  force?: boolean;
}

export interface ModuleClient {
  // install-module.sh <module> [...]
  add(module: string, opts: AddOptions): number;
  // adopt-module.sh <address> [...]  (a running machine becomes a module)
  adopt(address: string, opts: AdoptOptions): number;
  // update-module.sh [opts] <module>  (release update: snapshot + test + merge)
  modify(module: string, opts: ModifyOptions): number;
  // delete-module.sh <module> [...]
  delete(module: string, opts: DeleteOptions): number;
  // src/reconcile.ts (native TS, in-process)  (the LEAF converge: re-apply
  // current config — NO snapshot/test/merge/updateTime; distinct from modify)
  reconcile(module: string, opts: ReconcileOptions): number;
  // src/inspect.ts (native TS, in-process)  (READ-ONLY three-way drift report:
  // Released[git] / Desired[~/config] / Actual[running VM]; config-only fallback
  // when the module has no vmid, plus the dependency-service state on both
  // paths). Backs `reconcile` WITHOUT --apply and, per module, the `list --diff`
  // rollup.
  inspect(module: string, opts?: InspectOptions): number;
  // test-module.sh [opts] <module>
  test(module: string, opts: TestOptions): number;
  // snapshot-vm.sh <module> [action]
  snapshot(module: string, action: SnapshotAction): number;
  // migrate-vm.sh <module> [--force]  (ADR-019: realize the CURRENT declared
  // placement — no node argument. On .node it moves to .HANode, on .HANode it
  // moves back. Anywhere else is `modify --set node=…`, which changes intent.)
  migrate(module: string, opts: MigrateOptions): number;
  // suspend-module.sh <module> [--resume]  (#428: stop and mark, or start and clear)
  suspend(module: string, resume: boolean, noUpdate?: boolean): number;
  // Cluster-wide running guests (pvesh /cluster/resources --type vm), used to
  // fold LIVE running-vs-config state into the default `list`. BEST-EFFORT: it
  // returns [] (never throws) when the cluster is unreachable, so `list` can
  // gracefully degrade to a config-only view.
  clusterResources(): RunningGuest[];
  // The given guests' /etc/pve configs, by vmid (best-effort, may be empty).
  guestConfs(vmids: number[]): Map<number, string>;
}

// ── validate result ───────────────────────────────────────────────────
export type ValidateSeverity = "error" | "warning";

export interface ValidateFinding {
  module: string; // config basename
  severity: ValidateSeverity;
  message: string;
}

export interface ValidateReport {
  findings: ValidateFinding[];
  errors: number;
  warnings: number;
}
