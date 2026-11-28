// module-manager — TAPPaaS module lifecycle manager (ADR-007 #3 verb alignment).
//
// Presents the STANDARDIZED verbs on entity `module`:
//
//   module add <module>      = install-module.sh   (create + provision)
//   module adopt <address>   = adopt-module.sh     (a running machine → a module)
//   module modify <module>   = update-module.sh    (change config + re-apply)
//   module delete <module>   = delete-module.sh    (archive/remove)
//   module list              = enumerate deployed module configs    [NEW, TS]
//   module show <module>     = one deployed module config in detail [NEW, TS]
//   module resolve <module>  = DESIRED state: config + schema defaults [ADR-020]
//   module drift <module>    = DESIRED vs ACTUAL, per service           [ADR-020]
//   module validate [<m>]    = scope/source lint (all, or one)       [TS port]
//   module reconcile <m>     = re-apply this module's config → VM/service [leaf]
//   module test <module>     = test-module.sh
//   module snapshot-vm <m>   = snapshot-vm.sh  (special VM op — stays)
//
// CONFIG-layer verbs (list/show/validate) are pure TS reading config/*.json.
// LIFECYCLE verbs (add/modify/delete/test/snapshot-vm) delegate to the existing
// bash scripts via the injected ModuleClient (the heavy cluster logic stays in
// bash until each script's own retire step — module-manager is a thin
// orchestrator like network-manager). `reconcile` (both the default inspect and
// --apply converge) is NATIVE TS since Phase 7.3 (src/inspect.ts /
// src/reconcile.ts).
//
// Exit codes: ok=0, error / non-zero child rc = that rc (1 for config errors).

import { copyFileSync, existsSync, mkdtempSync, readFileSync, readdirSync } from "fs";
import { tmpdir } from "os";
import { dirname, join } from "path";
import { CliModuleClient } from "./client";
import {
  classifyModuleResolution,
  defaultConfigDir,
  getModuleDir,
  getModuleDirResult,
  listModules,
  loadModule,
  repoCatalogFile,
  resolveEffectiveModuleName,
  resolveProviderModule,
  resolveViaCatalog,
  siteNodeHostnames,
  siteRepositories,
} from "./config";
import { NOT_INSTALLABLE, StackModule, catalogueEntries, deprecated, hasHandSteps, planStack, withoutSkipped } from "./stack";
import { defaultNodeCandidates, queryClusterGuests, reachableNodes as clusterReachableNodes } from "../../../lib/ts/src/cluster";
import { moduleScope } from "../../../lib/ts/src/scope";
import { reportChange, sendObservation } from "../../../lib/ts/src/cmdb-source";
import { SOURCE as REPORT_SOURCE, changeScope, mergeChangeObjects, moduleChangeObjects, moduleEndObjects, moduleObservation, moduleStamps } from "./cmdb-report";
import { HelpSpec, checkArgs, renderHelp } from "../../../lib/ts/src/help";
import { CL, GN, RD, YW, die, guarded, info, preflightGuard, warn } from "../../../lib/ts/src/cli";
import {
  AddOptions,
  AdoptOptions,
  DeleteOptions,
  ModifyOptions,
  ModuleClient,
  ReconcileOptions,
  SnapshotAction,
  TestOptions,
} from "./types";
import { loadModuleFields } from "../../../lib/ts/src/desired";
import { captureResult, stream } from "../../../lib/ts/src/exec";
import { classifySet, cmdDrift, parseSetArg, preGateSet } from "./converge";
import { resolveModuleFromConfig } from "./resolve";
import { CHANGE_CLASS_NAMES } from "../../../lib/ts/src/service-fields";

import { cmdResolve } from "./resolve";
import { realServiceFs } from "./services";
import { validateModules } from "./validate";
import { PlaceFlags, releaseKind, resolvePlace, takePlaceFlags } from "./location";
import { BlueprintTarget, SchemaFacts, checkModule, dirTarget, realBlueprintFs, repoTargets, schemaFacts } from "./blueprint";
import { composeFields } from "../../../lib/ts/src/compose-fields";
import { rmGuarded } from "../../../lib/ts/src/config-io";

const VERSION = "0.1.0";

export const HELP: HelpSpec = {
  name: "module-manager",
  version: VERSION,
  tagline: "TAPPaaS module lifecycle manager",
  verbs: [
    {
      usage: "list [--diff] [--services] [--resolution] [--json]",
      name: "list",
      options: [
        ["--diff", "Per-module three-way (released/desired/running) drift rollup across every module."],
        ["--services", "--diff: also check each module's dependency-service state (one firewall/API round-trip per dependency — OFF by default across the fleet)."],
        ["--resolution", "Which path locates each module's source directory (.moduleSource / repository catalog / neither). Offline; flags modules nothing can resolve."],
      ],
    },
    { usage: "show <module> [--json]", name: "show" },
    {
      usage: "drift <module> [--service <provider:service>] [--json]",
      name: "drift",
      options: [
        ["--service P:S", "One coordinate (e.g. cluster:vm). Default: every dependency that ships a field manifest."],
        ["--json", "The drift RECORD — with --service, exactly what 'update-service.sh --apply-drift' consumes."],
      ],
    },
    {
      usage: "fields <module> [--json]",
      name: "fields",
      note: "(every field the module may set, the service that owns it and its change class)",
      details:
        "What `modify --set` would make of each field before anything is typed: the coordinate whose\n" +
        "manifest classifies it and its change class (in-place, grow-only, in-place-reboot, migrate,\n" +
        "config-only, …), or why it cannot be set (immutable, recreate, a tooling field). Fields of\n" +
        "services the module does not declare are left out. Reads only.",
    },
    {
      usage: "resolve <module> [--json]",
      name: "resolve",
      options: [
        [
          "--json",
          "The resolved document as JSON — what the converge consumes.",
        ],
      ],
    },
    {
      usage: "validate [<module>] [--allow-fork] | validate --blueprint [<module>|<dir>]... [--repo PATH]",
      name: "validate",
      options: [
        ["--allow-fork", "Permit forked/non-canonical module sources (relax scope/source lint)."],
        ["--blueprint", "Check module SOURCE directories against the module blueprint (the files every module ships) instead of linting deployed configs: every module of every registered repository, or the named modules/directories."],
        ["--repo PATH", "With --blueprint: every module in that repository's catalogue (what the release boundary runs)."],
      ],
      details:
        "--blueprint reports what a module is made of: a missing MUST is an error, a\n" +
        "missing SHOULD a warning, the same for every module. Exit 1 on any error. It never runs\n" +
        "at install time — an incomplete module still installs.",
    },
    {
      usage: "add-stack <stack> [--environment ENV] [--skip MODULE]... [--dry-run] [--json] [--allow-fork]",
      name: "add-stack",
      note: "(every module of a stack, in dependsOn order)",
      options: [
        ["--dry-run", "Print the plan — order, what is skipped, outside dependencies missing, hand steps — and change nothing."],
        ["--environment ENV", "Install every module into this environment (passed to each add)."],
        ["--skip MODULE", "Leave this module of the stack out; repeat for each. A module that needs it is then refused."],
        ["--json", "With --dry-run: the plan as JSON, each module with its description, repository, maintainer and status; what would refuse it is in the document."],
        ["--allow-fork", "Passed to each add."],
      ],
      details:
        "The stack's modules are the catalogue entries whose stack it is, deprecated ones aside; the order is the one its\n" +
        "INSTALL.md shows. Installed modules are skipped. A dependency outside the stack must be\n" +
        "installed first, or nothing is. The first module that fails stops the run; run it again to\n" +
        "resume. foundation, template and test are not installable stacks.",
    },
    {
      usage: "add <module> [--environment ENV] [--instance NAME] [--allow-fork] [--reinstall] [--<field> <value>]...", effect: { noPreview: "installs the module: writes config/<module>.json, builds and starts its guest, wires the services it depends on" },
      name: "add",
      options: [
        ["--environment ENV", "Target environment to install into (default: foundation→mgmt, else the org env)."],
        ["--instance NAME", "Name the instance: config/NAME.json instead of the default <module>[-<environment>] — e.g. tappaas2 for one of several nodes."],
        ["--allow-fork", "Permit forked/non-canonical module sources."],
        ["--reinstall", "Delete the existing deployment first, then install fresh — the only way to replace a deployed config."],
        ["--location NAME", "A machine: the site's location it is at (site-manager location list); absent, the primary location."],
        ["--country CC", "A machine: where it is, instead of --location — the site's location at that place, added as a location of kind remote when there is none."],
        ["--city CITY", "With --country: the city."],
        ["--building B", "With --country: the building or data centre, when the city is the site's own."],
        ["--<field> <value>", "Override any config field, passed through to install-module.sh, which checks the name against module-fields.json."],
      ],
    },
    {
      usage: "adopt <address> [--instance NAME] [--zone ZONE] [--location NAME | --country CC [--city C] [--building B]] [--wait SECONDS] [--set field=value]...", effect: { noPreview: "makes a running machine a module: writes its config, turns its SSH key-only" },
      name: "adopt",
      note: "(a machine that already runs becomes a module; its SSH becomes key-only unless --set sshKeyOnly=false — nothing else on it is changed)",
      options: [
        ["--instance NAME", "Name the instance instead of the machine's hostname — when that name is taken by another machine."],
        ["--zone ZONE", "The zone it sits in, when its address is in no active zone (a Location reached through a tunnel)."],
        ["--location NAME", "The site's location it is at (site-manager location list); absent, the primary location."],
        ["--country CC", "Where it is, instead of --location: the site's location at that place, added as a location of kind remote when there is none."],
        ["--city CITY", "With --country: the city."],
        ["--building B", "With --country: the building or data centre, when the city is the site's own."],
        ["--wait SECONDS", "How long to wait for root to accept the mothership's key (default 300); nothing is written until it does."],
        ["--set field=value", "Write a field into the new config before its install runs. --set sshKeyOnly=false keeps password SSH as the machine has it; without it, the machine refuses password logins over SSH, as the cluster nodes do."],
      ],
    },
    {
      usage: "update <module> [--environment ENV] [--force] [--allow-disruption] [--rebuild-os] [--no-snapshot] [--debug] [--silent]", effect: { noPreview: "takes the module to its release: a snapshot, then the converge of its guest and services; a disruptive change waits for --allow-disruption" },
      name: "update",
      note: "(take the release forward; local modifications survive the 3-way merge)",
      options: [
        ["--environment ENV", "Target environment to update."],
        [
          "--force",
          "Proceed although something says no: a pre-update test that failed fatally (exit 2), or an archived/external module. Never reboots, never overwrites the deployed config.",
        ],
        [
          "--allow-disruption",
          "Authorize downtime for this module now — a reboot or an offline migrate. Without it such a change is deferred, not applied.",
        ],
        ["--rebuild-os", "Build and switch a NixOS guest's system and re-apply every dependency service, although nothing that goes into them changed."],
        ["--no-snapshot", "Skip the pre-change VM snapshot."],
        ["--debug", "Verbose diagnostic output."],
        ["--silent", "Suppress non-essential output."],
      ],
    },
    {
      usage: "modify <module> --set field=value... [--unset field]... [--lockdown] [--environment ENV] [--force] [--allow-disruption] [--rebuild-os] [--no-snapshot] [--debug] [--silent]",
      name: "modify",
      note: "(change a declared field, then converge; bare `modify` is the deprecated spelling of `update`)",
      options: [
        [
          "--set field=value",
          "Change a declared field, then converge (repeatable). Rejected up front if the field cannot change in place.",
        ],
        [
          "--set instance=<new>",
          "Rename the instance itself: its config files, and the `node` references other configs make to it. Runs alone. The guest keeps its own name (vmname) and everything keyed on it; a machine is refused (it is named after its host).",
        ],
        [
          "--unset field",
          "Remove a stale undeclared field the merge keeps forever (repeatable). Refused for a declared field and for one the release source still defines.",
        ],
        ["--dry-run", "Run the pre-gate only: print each --set's service and change class (or why it is refused), and change nothing. With `--set instance=<new>`: say what the rename would move and repoint. With --json: the plan as JSON."],
        ["--lockdown", "Run the module's lockdown.sh, alone: for a satellite, make it the unmanaged off-site vault — it pulls the Site's PBS, patches itself, and the mothership's key is removed. One-way."],
        ["--environment ENV", "Target environment to modify."],
        ["--force", "As for `update`: proceed past a fatally failed pre-update test or an archived/external status."],
        ["--allow-disruption", "As for `update`: authorize downtime for this module now."],
        ["--rebuild-os", "Build and switch a NixOS guest's system and re-apply every dependency service, although nothing that goes into them changed."],
        ["--no-snapshot", "Skip the pre-change VM snapshot."],
        ["--debug", "Verbose diagnostic output."],
        ["--silent", "Suppress non-essential output."],
      ],
    },
    {
      usage: "delete <module> [--archive|--remove] [--vmid ID] [--decommission] [--environment ENV] [--yes] [--force]", effect: { noPreview: "stops and destroys the guest and its disks; archives config/<module>.json (--remove deletes it); removes its routes, pinholes and identity application; PBS backups stay until purged" },
      name: "delete",
      hidden: ["-y"],
      options: [
        ["--archive", "Archive the module config (default; mutually exclusive with --remove)."],
        ["--remove", "Fully remove the module config (mutually exclusive with --archive)."],
        ["--vmid ID", "Target a specific VM id."],
        ["--decommission", "A machine only: also run its module's delete.sh, taking the Site's side of it down (a satellite: OPNsense peer, tunnel, edge rules). Removes the config unless --archive is given, so the name is free for the next add; works with the config gone for an instance named after its module. Without it a machine is only unregistered; the machine itself is never touched."],
        ["--environment ENV", "Target environment to delete from."],
        ["--yes", "Skip the VM-destroy confirmation prompt, for automation (also -y)."],
        ["--force", "Proceed despite warnings; also implies --yes + --remove."],
      ],
    },
    {
      usage: "suspend <module> [--no-update]", effect: { noPreview: "stops the guest and keeps it stopped; config, backups, DNS and route stay; the nightly update still patches it" },
      name: "suspend",
      note: "(stop the guest and keep everything else; patched by the nightly update, stopped again after)",
      details:
        "The guest stops — through HA for an HA guest, which then keeps it stopped; otherwise with\n" +
        "onboot cleared, so a node reboot does not start it. Config, backups, DNS and the published\n" +
        "route stay. The config is marked suspended and the health check reports it as suspended, not\n" +
        "down. The nightly update still patches it: after every other module, when it fits on its\n" +
        "node, it is resumed, updated, tested and suspended again. A machine cannot be suspended.",
      options: [["--no-update", "Keep it out of that patch pass too — for a module stopped because it is broken. Resume clears it."]],
    },
    { usage: "resume <module>", effect: { noPreview: "starts a suspended module and clears its mark" }, name: "resume", note: "(start a suspended module and clear the mark)" },
    {
      usage: "migrate <module> [--force]", effect: { noPreview: "moves the guest to the node its config declares" },
      name: "migrate",
      note: "(realizes the DECLARED placement; takes no node argument)",
      options: [
        ["--force", "authorize an OFFLINE move when the guest cannot migrate live"],
      ],
    },
    {
      usage: "reconcile <module> [--apply] [--allow-disruption] [--fail-fast] [--skip-unchanged] [--environment ENV] [--no-snapshot] [--no-services]",
      name: "reconcile",
      options: [
        ["--apply", "Converge the module's config → VM/service. Default is a read-only three-way (released/desired/running) drift INSPECT."],
        ["--allow-disruption", "--apply: authorize a disruptive change (reboot / offline migrate). Without it such a change is deferred, not applied."],
        ["--fail-fast", "--apply: stop at the first dependency that fails to re-apply and skip the module's own update.sh — for a caller that rolls back (module update)."],
        ["--skip-unchanged", "--apply: do not re-apply a dependency whose inputs (both configs, the site files, the code) are the same as at its last apply less than a week ago; it is verified instead, and re-applied on drift. Never with --allow-disruption."],
        ["--environment ENV", "Target environment to reconcile."],
        ["--no-snapshot", "Skip any pre-change VM snapshot (--apply; leaf re-apply is idempotent)."],
        ["--no-services", "INSPECT only: skip the dependency-service drift check (declared firewall/NAT/discovery state), which is ON by default."],
        ["--debug", "--apply: verbose diagnostic output."],
        ["--silent", "--apply: suppress non-essential output."],
      ],
    },
    {
      usage: "test <module> [--deep] [--vmid ID] [--zone0 ZONE]",
      name: "test",
      options: [
        ["--deep", "Run the deep/regression test suite, not just the smoke test."],
        ["--vmid ID", "Target a specific VM id."],
        ["--zone0 ZONE", "Override the primary network zone under test."],
      ],
    },
    {
      usage: "report [--json] [--discover] [--end <module>]",
      name: "report",
      note: "(send every installed instance, its services, dependencies and the control plane's components to the CMDB)",
      options: [
        ["--json", "Print the report instead of sending it."],
        ["--discover", "Accepted for the sweep: what this plane holds is all report sends."],
        ["--end MODULE", "Report the end of this instance instead: delete-module.sh, once its guest is gone."],
      ],
    },
    {
      usage: "snapshot-vm <module> [--list|--cleanup N|--restore N]", effect: { noPreview: "takes a snapshot of the VM (--restore rolls it back, --cleanup prunes old ones)" }, readWhen: ["--list"], destructive: ["--restore", "--cleanup"],
      name: "snapshot-vm",
      options: [
        ["--list", "List existing VM snapshots (default action is to create one)."],
        ["--cleanup N", "Prune snapshots, keeping the N most recent."],
        ["--restore N", "Restore the VM by rolling back N snapshot steps."],
      ],
    },
  ],
  common: [
    ["--config-dir DIR", "Config root (default: $TAPPAAS_CONFIG or /home/tappaas/config)."],
    ["--json", "Machine-readable output (list / show / validate)."],
  ],
  hidden: ["--variant <env>"], // deprecated spelling of --environment (ADR-007 P5)
  notes: [
    "The 'module' entity keyword is OPTIONAL (module is the only entity), so both\n" +
      "'module-manager list' and 'module-manager module list' work.",
    `Verbs map:
  add=install-module  modify=update-module  delete=delete-module
  test=test-module    validate=scope/source lint
  resolve=desired state (config + schema defaults), the one resolver
  drift=that desired state vs the live guest, per service
  reconcile=inspect drift (default) / --apply=leaf re-apply (was health show vm)
  list [--diff] reads config/*.json (+ live drift with --diff). snapshot-vm is special.`,
  ],
};

function usage(): void {
  info(renderHelp(HELP));
}

// ── option parsing ─────────────────────────────────────────────────────
interface Opts {
  configDir: string;
  json: boolean;
  // `report --end <module>`: the instance whose end to report.
  end?: string;
  diff: boolean;
  apply: boolean;
  // `drift --service <provider:service>`: ONE coordinate. Distinct from the
  // boolean --services/--no-services below, which toggle the dependency-service
  // CHECK on inspect — an unfortunate near-collision of names, kept because both
  // spellings are already established.
  service?: string;
  // Dependency-service drift check (#458). TRI-STATE: undefined = the verb's
  // default (on for `reconcile <module>`, off for the `list --diff` rollup),
  // true = --services, false = --no-services.
  services?: boolean;
  // lifecycle flags
  environment?: string;
  allowFork: boolean;
  force: boolean;
  allowDisruption: boolean;
  rebuildOs: boolean;
  failFast: boolean;
  skipUnchanged: boolean;
  reinstall: boolean;
  noSnapshot: boolean;
  debug: boolean;
  silent: boolean;
  yes: boolean;
  deep: boolean;
  vmid?: string;
  zone0?: string;
  archive: boolean;
  remove: boolean;
  decommission: boolean; // delete: a machine's delete.sh runs (ADR-010 §8.4.5)
  blueprint: boolean; // validate: the ADR-027 blueprint check (#674)
  repo?: string; // validate --blueprint: one repository's catalogue
  lockdown: boolean; // modify: run the module's lockdown.sh (ADR-010 §8.4.4)
  noUpdate: boolean; // suspend: out of the update's patch pass for suspended modules (#890)
  dryRun: boolean; // modify --set instance=: preview the rename (#566)
  // list --resolution: which of the three tracking paths locates each module (#460)
  resolution: boolean;
  // `modify --set field=value`, repeatable (ADR-020 D2 step 0).
  sets: string[];
  // `modify --unset field`, repeatable: remove a stale undeclared field the
  // 3-way merge keeps forever (#648).
  unsets: string[];
  skips: string[];
  // snapshot-vm sub-action
  snapList: boolean;
  snapCleanup?: number;
  snapRestore?: number;
  // positionals + unrecognised --field/value pairs (passthrough to add)
  rest: string[];
  passthrough: string[];
}

function parseOpts(args: string[]): Opts {
  const o: Opts = {
    configDir: defaultConfigDir(),
    json: false,
    diff: false,
    apply: false,
    allowFork: false,
    force: false,
    reinstall: false,
    allowDisruption: false,
    rebuildOs: false,
    failFast: false,
    skipUnchanged: false,
    noSnapshot: false,
    debug: false,
    silent: false,
    yes: false,
    deep: false,
    archive: false,
    remove: false,
    decommission: false,
    blueprint: false,
    lockdown: false,
    noUpdate: false,
    dryRun: false,
    resolution: false,
    sets: [],
    unsets: [],
    skips: [],
    snapList: false,
    rest: [],
    passthrough: [],
  };
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    const next = (): string => {
      const v = args[i + 1];
      if (v === undefined) die(`${a} requires an argument`);
      i++;
      return v;
    };
    if (a === "--config-dir") {
      o.configDir = next();
    } else if (a === "--environment" || a === "--variant") {
      if (a === "--variant") warn(`--variant is deprecated; treating as --environment`);
      o.environment = next();
    } else if (a === "--vmid") {
      o.vmid = next();
    } else if (a === "--zone0") {
      o.zone0 = next();
    } else if (a === "--cleanup") {
      o.snapCleanup = parseIntStrict(next(), "--cleanup");
    } else if (a === "--restore") {
      o.snapRestore = parseIntStrict(next(), "--restore");
    } else if (a === "--discover") {
      // D15: the sweep asks every source; this plane has no deeper read.
    } else if (a === "--end") {
      o.end = next();
    } else if (a === "--json") {
      o.json = true;
    } else if (a === "--diff") {
      o.diff = true;
    } else if (a === "--apply") {
      o.apply = true;
    } else if (a === "--allow-fork") {
      o.allowFork = true;
    } else if (a === "--blueprint") {
      o.blueprint = true;
    } else if (a === "--repo") {
      o.repo = next();
    } else if (a === "--force") {
      o.force = true;
    } else if (a === "--allow-disruption") {
      o.allowDisruption = true;
    } else if (a === "--rebuild-os") {
      o.rebuildOs = true;
    } else if (a === "--no-update") {
      o.noUpdate = true;
    } else if (a === "--fail-fast") {
      o.failFast = true;
    } else if (a === "--skip-unchanged") {
      o.skipUnchanged = true;
    } else if (a === "--reinstall") {
      o.reinstall = true;
    } else if (a === "--no-snapshot") {
      o.noSnapshot = true;
    } else if (a === "--set") {
      o.sets.push(next());
    } else if (a === "--unset") {
      o.unsets.push(next());
    } else if (a === "--service") {
      o.service = next();
    } else if (a === "--services") {
      o.services = true;
    } else if (a === "--no-services") {
      o.services = false;
    } else if (a === "--debug") {
      o.debug = true;
    } else if (a === "--silent") {
      o.silent = true;
    } else if (a === "--yes" || a === "-y") {
      o.yes = true;
    } else if (a === "--deep") {
      o.deep = true;
    } else if (a === "--archive") {
      o.archive = true;
    } else if (a === "--remove") {
      o.remove = true;
    } else if (a === "--decommission") {
      o.decommission = true;
    } else if (a === "--lockdown") {
      o.lockdown = true;
    } else if (a === "--skip") {
      o.skips.push(next());
    } else if (a === "--dry-run") {
      o.dryRun = true;
    } else if (a === "--resolution") {
      o.resolution = true;
    } else if (a === "--list") {
      o.snapList = true;
    } else if (a.startsWith("--")) {
      // An unrecognised --<field>; for `add` these are JSON-field overrides that
      // pass straight through to install-module.sh / copy-update-json.sh. Capture
      // it AND its following value (when the next token is not another flag).
      o.passthrough.push(a);
      const v = args[i + 1];
      if (v !== undefined && !v.startsWith("-")) {
        o.passthrough.push(v);
        i++;
      }
    } else {
      o.rest.push(a);
    }
  }
  return o;
}

function parseIntStrict(s: string, flag: string): number {
  const n = parseInt(s, 10);
  if (!Number.isInteger(n)) die(`${flag} requires an integer (got '${s}')`);
  return n;
}

// list --resolution — which of the three INDEPENDENT tracking paths locates
// each deployed module's source directory (#460). Offline: config/*.json plus
// the repository catalogs, no cluster.
//
// site-fields.json described repositories[] as THE way modules are located,
// but install-module.sh takes the current directory first and records it as
// .moduleSource, so a module installed from an unregistered path is located by
// .moduleSource alone. A module reachable by neither used to be invisible until
// some operation finally needed its directory — this reports it up front, and
// exits non-zero so a caller can gate on it.
function cmdListResolution(opts: Opts): number {
  const mods = listModules(opts.configDir);
  const rows = mods.map((m) => classifyModuleResolution(opts.configDir, m.name));
  const unresolvable = rows.filter((r) => r.path === "unresolvable" || r.path === "broken-location");

  if (opts.json) {
    info(JSON.stringify({ modules: rows, unresolvable: unresolvable.map((r) => r.module) }, null, 2));
    return unresolvable.length > 0 ? 1 : 0;
  }

  if (rows.length === 0) {
    info(`(no deployed modules in ${opts.configDir})`);
    return 0;
  }

  const headers = ["NAME", "RESOLVES VIA", "SCOPE", "SCOPE SRC", "CATALOG REPO", "DIRECTORY"];
  const body = rows.map((r) => [
    r.module,
    r.path,
    r.scope ?? "-",
    r.scopeSource ?? "-",
    r.catalogRepo ?? "-",
    r.dir ?? "-",
  ]);
  const widths = headers.map((h, i) =>
    Math.max(h.length, ...body.map((row) => row[i].length)),
  );
  const line = (cells: string[]): string =>
    cells.map((c, i) => c.padEnd(widths[i])).join("  ").trimEnd();
  info(line(headers));
  info(line(widths.map((w) => "-".repeat(w))));
  for (const row of body) info(line(row));

  const counts = new Map<string, number>();
  for (const r of rows) counts.set(r.path, (counts.get(r.path) ?? 0) + 1);
  console.log("");
  info(
    [...counts.entries()]
      .sort((a, b) => a[0].localeCompare(b[0]))
      .map(([k, v]) => `${k}: ${v}`)
      .join("   "),
  );

  // Two distinct failures, reported separately: a recorded-but-gone directory
  // is a repairable checkout problem; "unresolvable" means no mechanism has
  // ever been able to find this module's source.
  const broken = rows.filter((r) => r.path === "broken-location");
  const none = rows.filter((r) => r.path === "unresolvable");
  if (broken.length > 0) {
    console.log("");
    warn(
      `${broken.length} module(s) record a .moduleSource that no longer exists: ` +
        broken.map((r) => `${r.module} (${r.dir})`).join(", "),
    );
    warn("The checkout moved or was removed — restore it, or re-install the module.");
  }
  if (none.length > 0) {
    console.log("");
    warn(
      `${none.length} module(s) cannot be located by any tracking path: ` +
        none.map((r) => r.module).join(", "),
    );
    warn(
      "No .moduleSource recorded and no repository catalog entry. Any operation needing " +
        "the source directory will fail at that point rather than here.",
    );
  }
  return unresolvable.length > 0 ? 1 : 0;
}

// ── CONFIG-layer verbs (pure TS over config/*.json) ────────────────────
// The DEFAULT `list` is now a SUPERSET of the (removed) `health-manager list vm`
// (a live running-guest-vs-config overview) PLUS module-manager's own config
// columns. It merges config/*.json with the LIVE cluster (client.clusterResources
// — best-effort, [] when unreachable) into one table:
//   NAME  ENV  ZONE  NODE  VMID  RUN STATE  DEV STATUS
// where NODE/RUN STATE come from the live guest (matched by vmid) when the VM is
// running, and fall back to the config node / "-" otherwise. DEV STATUS is the
// module's maturity from its JSON (Development | Testing | Production). Proxmox
// TEMPLATES that are running-but-not-in-config are folded into the table with
// RUN STATE "template" (they are expected infra); genuine orphan VMs are flagged
// in a note below, as are CONFIGURED modules whose VM is not running. If the live
// query yields nothing it degrades to the CONFIG-ONLY table (RUN STATE "-") with a
// single warning, still exit 0.
function cmdList(opts: Opts, client: ModuleClient): number {
  if (opts.resolution) return cmdListResolution(opts);
  if (opts.diff) return cmdListDiff(opts, client);
  const mods = listModules(opts.configDir);

  // LIVE cluster state (best-effort). clusterResources() never throws — it
  // returns [] when the cluster is unreachable (e.g. a dev checkout).
  const guests = client.clusterResources();
  const live = guests.length > 0;
  const byVmid = new Map<number, (typeof guests)[number]>();
  for (const g of guests) byVmid.set(g.vmid, g);

  // Resolve, per config module, its live guest (by vmid) → RUN STATE + ACTUAL
  // node when running (else the config node / "-").
  const resolved = mods.map((m) => {
    const g = m.vmid != null ? byVmid.get(m.vmid) : undefined;
    const run = g ? (g.template ? "template" : g.status) : m.vmid != null && live ? "stopped" : "-";
    return { m, running: run, node: g ? g.node : m.node ?? "-" };
  });

  // Orphan guests = running guests whose vmid is in NO module config. Templates
  // are EXPECTED infrastructure → folded into the main table; the rest are
  // genuine anomalies → flagged in a note.
  const configVmids = new Set(mods.map((m) => m.vmid).filter((v): v is number => v != null));
  const orphanGuests = guests.filter((g) => !configVmids.has(g.vmid));
  const templateGuests = orphanGuests.filter((g) => g.template).sort((a, b) => a.vmid - b.vmid);
  const trueOrphans = orphanGuests.filter((g) => !g.template).sort((a, b) => a.vmid - b.vmid);

  // Configured modules (with a vmid) whose VM is not running.
  const notRunning = resolved.filter(
    (r) => r.m.vmid != null && live && !byVmid.has(r.m.vmid),
  );

  if (opts.json) {
    // Machine-readable: KEEP the existing summary fields (the cascade parses
    // these); ADDITIVELY surface the live running/actual-node + the orphans.
    const summary = resolved.map((r) => ({
      name: r.m.name,
      kind: r.m.kind ?? null,
      vmname: r.m.vmname ?? null,
      vmid: r.m.vmid ?? null,
      node: r.m.node ?? null,
      zone0: r.m.zone0 ?? null,
      stack: r.m.stack ?? null,
      scope: moduleScope(r.m),
      status: r.m.status ?? null,
      environment: r.m.environment ?? null,
      // Additive live fields (null when the cluster query was unavailable).
      running: live ? r.running : null,
      actualNode: r.m.vmid != null && byVmid.has(r.m.vmid) ? r.node : null,
    }));
    const out: Record<string, unknown> = { modules: summary };
    if (live) {
      out.orphans = orphanGuests.map((g) => ({
        vmid: g.vmid, name: g.name, node: g.node, status: g.status, template: !!g.template,
      }));
    }
    // Back-compat: the top-level shape historically WAS the module array. Keep
    // that when there is no live data to add, so existing parsers don't break.
    info(JSON.stringify(live ? out : summary, null, 2));
    return 0;
  }

  if (mods.length === 0 && templateGuests.length === 0) {
    info(`(no deployed modules in ${opts.configDir})`);
    if (!live) info(`${YW}[Warning]${CL} live cluster query unavailable — showing config only`);
    return 0;
  }

  // Column-aligned table. Columns: NAME KIND ENV ZONE NODE VMID RUN STATE DEV STATUS.
  // KIND is the workload a module realizes (ADR-022f D1: vm, lxc, machine,
  // application, device) — what tells a machine's row of "-" from a VM's (#669).
  const headers = ["NAME", "KIND", "ENV", "ZONE", "NODE", "VMID", "RUN STATE", "DEV STATUS"];
  const modRows = resolved.map((r) => [
    r.m.name,
    r.m.kind ?? "-",
    r.m.environment ?? "-",
    r.m.zone0 ?? "-",
    r.node,
    r.m.vmid != null ? String(r.m.vmid) : "-",
    r.running,
    r.m.status ?? "-",
  ]);
  // Template guests fold in as rows (no config → env/zone/dev status "-").
  const tmplRows = templateGuests.map((g) => [g.name, "vm", "-", "-", g.node, String(g.vmid), "template", "-"]);
  const rows = [...modRows, ...tmplRows].sort((a, b) => a[0].localeCompare(b[0]));
  const w = headers.map((h, i) => Math.max(h.length, ...rows.map((r) => r[i].length)));
  const fmt = (cells: string[]): string => cells.map((c, i) => c.padEnd(w[i])).join("  ").trimEnd();
  info(`${GN}${fmt(headers)}${CL}`);
  for (const r of rows) info(fmt(r));

  if (!live) {
    info(`${YW}[Warning]${CL} live cluster query unavailable — showing config only`);
    return 0;
  }

  // Configured-but-not-running note (one line per module).
  for (const r of notRunning) {
    info(`${YW}[Note]${CL} ${r.m.name} (vmid ${r.m.vmid}) is configured but not running`);
  }

  // Genuine orphans (non-template running VMs in no module config).
  if (trueOrphans.length > 0) {
    info("");
    info(`${YW}Unexpected VMs (running, not in any module config):${CL}`);
    for (const g of trueOrphans) info(`  ${g.vmid}  ${g.name}  ${g.node}  (${g.status})`);
  }
  return 0;
}

// list --diff — the per-module three-way (Released/Desired/Actual) drift rollup.
// Iterates every deployed module config and runs the same read-only inspect that
// `reconcile <module>` (no --apply) runs — the native TS src/inspect.ts (the
// Phase 7.3 port of the retired inspect-vm.sh) — printing its table per module
// (with a config-only fallback for non-VM modules). This is what used to be
// `health-manager list vm --diff`. Returns non-zero if ANY module's inspect
// exits non-zero (e.g. an unreachable node), so the rollup surfaces failures.
function cmdListDiff(opts: Opts, client: ModuleClient): number {
  const mods = listModules(opts.configDir);
  if (mods.length === 0) {
    info(`(no deployed modules in ${opts.configDir})`);
    return 0;
  }
  info(`${GN}Per-module three-way drift (Released[git] / Desired[~/config] / Actual[running VM]):${CL}`);
  // Dependency-service checks are OFF by default here: one firewall/API
  // round-trip per dependency per module does not belong in a fleet rollup. Say
  // so once, rather than letting every module's report look fully covered (#458).
  const checkServices = opts.services === true;
  if (!checkServices) {
    info(
      `${YW}(dependency-service state NOT checked — pass --services to include it, at one check per dependency per module)${CL}`,
    );
  }
  let worst = 0;
  for (const m of mods) {
    info("");
    info(`${GN}── ${m.name} ──${CL}`);
    const rc = client.inspect(m.name, { checkServices });
    if (rc !== 0) worst = rc;
  }
  return worst;
}

function cmdShow(opts: Opts): number {
  const name = opts.rest[0];
  if (!name) die("show: expected <module>");
  const m = loadModule(opts.configDir, name);
  if (!m) die(`module '${name}' not found in ${opts.configDir}`);
  // The full deployed config IS the JSON, so --json and the human view share the
  // same (pretty-printed, authoritative, machine-parseable) body.
  info(JSON.stringify(m.raw, null, 2));
  return 0;
}

// resolve — the DESIRED-state document (ADR-020 D1). `show` prints the deployed
// config verbatim; `resolve` prints what that config MEANS once the schema
// defaults a module does not declare are filled in, which is the value the
// converge will actually use. The difference between the two is exactly the
// class of bug #550 was: a field that reads "-" in the config but converges to
// 'host' on the cluster.
function cmdResolveVerb(opts: Opts): number {
  const name = opts.rest[0];
  if (!name) die("resolve: expected <module>");
  return cmdResolve(name, { configDir: opts.configDir, json: opts.json });
}

// drift — DESIRED (resolve) vs ACTUAL (the provider's report-service.sh), diffed
// by the one differ (ADR-020 D7). `reconcile <module>` renders a three-way
// report for a human; this renders the two-way record a SERVICE applies, and
// with --service --json it IS that record: `update-service.sh --apply-drift`
// reads exactly this. Same computation either way — that is the point.
function cmdDriftVerb(opts: Opts): number {
  const name = opts.rest[0];
  if (!name) die("drift: expected <module>");
  return cmdDrift(name, { configDir: opts.configDir, json: opts.json, service: opts.service });
}

// The repositories site.json declares, for validateSourceLocation. Returns []
// when site.json is absent or malformed: the check then reports nothing rather
// than reporting everything, because "no declarations" is not evidence that a
// module's source is undeclared.
function readDeclaredRepositories(
  configDir: string,
): { name: string; path: string; branch: string }[] {
  try {
    const raw = JSON.parse(readFileSync(join(configDir, "site.json"), "utf8")) as {
      repositories?: { name?: string; path?: string; branch?: string }[];
    };
    return (raw.repositories ?? [])
      .filter((r) => typeof r.path === "string" && r.path !== "")
      .map((r) => ({ name: r.name ?? "", path: r.path as string, branch: r.branch ?? "" }));
  } catch {
    return [];
  }
}

// ── validate --blueprint (ADR-027, #674) ───────────────────────────────
// Module SOURCE directories against the blueprint. Three ways to say which:
// --repo PATH (every module in that repository's catalogue — what the release
// boundary runs), a
// module name or a directory per argument, or nothing (every module of every
// repository site.json registers).
function cmdBlueprint(opts: Opts): number {
  const fs = realBlueprintFs;
  const targets: BlueprintTarget[] = [];
  let schema: SchemaFacts | null;
  const notes: string[] = [];
  if (opts.repo) {
    const root = opts.repo.replace(/\/+$/, "");
    const r = repoTargets(root, repoCatalogFile(root, ""), fs);
    if (r.problem) die(r.problem);
    targets.push(...r.targets);
    // The repository's own schemas, composed as they stand in the tree — not a
    // site's cache, which describes whatever that site last installed.
    const composed = composeFields(join(root, "src", "foundation"), join(root, ".no-site-config"));
    schema = schemaFacts(composed.schema.fields as Record<string, unknown> | undefined, [join(root, "src", "foundation", "schemas")]);
  } else {
    schema = schemaFacts(
      loadModuleFields(opts.configDir) as Record<string, unknown>,
      siteRepositories(opts.configDir).map((r) => join(r.path, "src", "foundation", "schemas")),
    );
    if (opts.rest.length === 0) {
      for (const repo of siteRepositories(opts.configDir)) {
        if (!repo.path) continue;
        const r = repoTargets(repo.path, repoCatalogFile(repo.path, repo.catalog), fs);
        if (r.problem) notes.push(`${repo.name}: ${r.problem}`);
        targets.push(...r.targets);
      }
    }
    for (const arg of opts.rest) {
      if (fs.isDir(arg)) {
        const t = dirTarget(arg.replace(/\/+$/, ""), fs);
        if (!t) die(`${arg}: no <dir>.json, and not exactly one module JSON, in that directory`);
        targets.push(t);
        continue;
      }
      const hit = resolveViaCatalog(opts.configDir, arg);
      const dir = hit?.moduleJson ? dirname(hit.moduleJson) : getModuleDir(opts.configDir, arg);
      if (!dir) die(`module '${arg}' is in no registered catalogue and not deployed with a moduleSource`);
      const t = dirTarget(dir, fs);
      if (!t) die(`${dir}: no module JSON found`);
      targets.push({ ...t, name: arg });
    }
  }
  if (!schema) notes.push("no field schema available — the two fields.json rules are skipped");

  const findings = targets.flatMap((t) => checkModule(t, fs, schema));
  const errors = findings.filter((f) => f.severity === "error").length;
  const warnings = findings.length - errors;
  if (opts.json) {
    info(JSON.stringify({ modules: targets.map((t) => t.name), findings, errors, warnings, notes }, null, 2));
    return errors > 0 ? 1 : 0;
  }
  for (const n of notes) warn(n);
  for (const f of findings) {
    if (f.severity === "error") console.error(`${RD}[Error]${CL} ${f.module}: ${f.message}`);
    else warn(`${f.module}: ${f.message}`);
  }
  const summary = `${targets.length} module(s), ${errors} error(s), ${warnings} warning(s)`;
  if (errors > 0) die(`blueprint FAILED: ${summary}`);
  info(`${GN}blueprint ok${CL} (${summary})`);
  return 0;
}

function cmdValidate(opts: Opts): number {
  if (opts.blueprint) return cmdBlueprint(opts);
  if (opts.repo) die("--repo belongs to validate --blueprint");
  const name = opts.rest[0];
  let mods;
  if (name) {
    const m = loadModule(opts.configDir, name);
    if (!m) die(`module '${name}' not found in ${opts.configDir}`);
    mods = [m];
  } else {
    mods = listModules(opts.configDir);
  }
  // realServiceFs supplies the dependsOn reference-integrity probe (#495
  // follow-up): reconcile/modify skip an unservable dependency silently, so
  // validate is the one place that reports it.
  const report = validateModules(mods, {
    allowFork: opts.allowFork,
    fs: realServiceFs(opts.configDir),
    repos: readDeclaredRepositories(opts.configDir),
    // module-fields.json drives the ADR-020 field-manifest lint: the schema's
    // `usedBy` is what says which fields a provider service owns, so it is what
    // manifest coverage is measured against.
    schema: loadModuleFields(opts.configDir),
    configDir: opts.configDir,
  });
  if (opts.json) {
    info(JSON.stringify(report, null, 2));
    return report.errors > 0 ? 1 : 0;
  }
  for (const f of report.findings) {
    if (f.severity === "error") {
      console.error(`${RD}[Error]${CL} ${f.module}: ${f.message}`);
    } else {
      warn(`${f.module}: ${f.message}`);
    }
  }
  if (report.errors > 0) {
    die(`validate FAILED: ${report.errors} error(s), ${report.warnings} warning(s) across ${mods.length} module(s)`);
  }
  info(`${GN}validate ok${CL} (${mods.length} module(s), ${report.warnings} warning(s))`);
  return 0;
}

// ── LIFECYCLE verbs (delegate to bash via the ModuleClient) ────────────
function cmdAdd(opts: Opts, client: ModuleClient): number {
  const module = opts.rest[0];
  if (!module) die("add: expected <module>");
  // #453 / ADR-020 v0.10 D5: `add` installs; it never re-writes a deployed
  // config. --force used to skip the already-installed check and let the copy
  // step overwrite the site's own config with the catalog template.
  if (opts.force) {
    die(`add has no --force: take the release forward with 'module-manager module update ${module}' (local modifications survive), change a field with 'module modify ${module} --set field=value', or replace the deployment with 'add ${module} --reinstall'`);
  }
  let place: PlaceFlags;
  let passthrough: string[];
  try {
    ({ place, rest: passthrough } = takePlaceFlags(addFieldOverrides(opts)));
  } catch (e) {
    die(`add: ${(e as Error).message}`);
  }
  if (passthrough.includes("--physicalLocation")) {
    die("add: physicalLocation is retired — give the place with --location <name> (site-manager location list) or --country/--city/--building");
  }
  if (Object.keys(place).length > 0) {
    // Only a machine is somewhere of its own; a guest is where its node is.
    const kind = releaseKind(resolveViaCatalog(opts.configDir, module)?.moduleJson ?? "");
    if (kind !== "" && kind !== "machine") die(`add: ${module} is a ${kind}, not a machine — only a machine names a location`);
    const i = passthrough.indexOf("--instance");
    const at = placeOrDie("add", opts.configDir, place, (i >= 0 ? passthrough[i + 1] : undefined) ?? module);
    if (at) passthrough.push("--location", at);
  }
  const a: AddOptions = {
    environment: opts.environment,
    allowFork: opts.allowFork,
    reinstall: opts.reinstall,
    passthrough,
  };
  return client.add(module, a);
}

// The location a machine's add or adopt names, from --location or
// --country/--city/--building (site.json gains a location of kind remote when
// none is at that place); null when no place was given.
function placeOrDie(verb: string, configDir: string, place: PlaceFlags, fallback: string): string | null {
  try {
    const r = resolvePlace(configDir, place, fallback);
    if (r?.created) info(`${GN}✓${CL} added location '${r.name}' to site.json (site-manager location show ${r.name})`);
    return r?.name ?? null;
  } catch (e) {
    return die(`${verb}: ${(e as Error).message}`);
  }
}

// ── add-stack (#763) ─────────────────────────────────────────────────
// The stack's modules from every repository the site declares (a community
// repository may add to a stack); the first repository to name a module wins.
function loadStackModules(configDir: string, stack: string): { mods: StackModule[]; stacks: Set<string> } {
  const mods: StackModule[] = [];
  const stacks = new Set<string>();
  const seen = new Set<string>();
  for (const r of siteRepositories(configDir)) {
    if (!r.path) continue;
    const cat = join(r.path, r.catalog || "src/module-catalog.json");
    if (!existsSync(cat)) continue;
    let entries: ReturnType<typeof catalogueEntries> = [];
    try {
      entries = catalogueEntries(JSON.parse(readFileSync(cat, "utf8")));
    } catch {
      continue;
    }
    for (const e of entries) {
      const jsonPath = join(r.path, e.moduleJson);
      let mj: Record<string, unknown> = {};
      try {
        mj = JSON.parse(readFileSync(jsonPath, "utf8")) as Record<string, unknown>;
      } catch {
        /* an unreadable JSON still installs or fails in add, which says why */
      }
      // The module's own stack over its catalogue entry's, as the console reads it.
      const own = typeof mj.stack === "string" && mj.stack !== "" ? mj.stack : e.stack;
      if (own && !deprecated(mj.status)) stacks.add(own);
      if (own !== stack || seen.has(e.moduleName)) continue;
      seen.add(e.moduleName);
      if (deprecated(mj.status)) continue;
      const installMd = join(dirname(jsonPath), "INSTALL.md");
      const list = (k: string): string[] => (Array.isArray(mj[k]) ? (mj[k] as unknown[]).map(String) : []);
      const v = Number((mj as { vmid?: unknown }).vmid ?? (e as { vmid?: unknown }).vmid);
      mods.push({
        name: e.moduleName,
        repository: r.name,
        maintainer: typeof mj.maintainer === "string" ? mj.maintainer : undefined,
        status: typeof mj.status === "string" ? mj.status : undefined,
        description: typeof mj.description === "string" ? mj.description : undefined,
        vmid: Number.isInteger(v) && v > 0 ? v : undefined,
        dependsOn: list("dependsOn"),
        integratesWith: list("integratesWith"),
        handSteps: existsSync(installMd) && hasHandSteps(readFileSync(installMd, "utf8")),
      });
    }
  }
  return { mods, stacks };
}

function cmdAddStack(opts: Opts, client: ModuleClient): number {
  const stack = opts.rest[0];
  if (!stack) die("add-stack: expected <stack>");
  if (NOT_INSTALLABLE.has(stack)) {
    die(`add-stack: '${stack}' is not an installable stack — foundation is installed with the site, template and test modules one by one`);
  }
  const { mods: whole, stacks } = loadStackModules(opts.configDir, stack);
  if (whole.length === 0) {
    const known = [...stacks].filter((s) => !NOT_INSTALLABLE.has(s)).sort().join(", ");
    die(`add-stack: no module in stack '${stack}' — the stacks: ${known || "none found in the site's repositories"}`);
  }
  const { mods, unknown } = withoutSkipped(whole, opts.skips);
  if (unknown.length > 0) die(`add-stack: --skip ${unknown.join(", ")}: not in stack '${stack}' — its modules: ${whole.map((m) => m.name).sort().join(", ")}`);
  const env = opts.environment;
  // Taken VMIDs: every deployed config's, and every guest's on the cluster (a
  // guest no config names still owns its VMID).
  const used = new Set<number>();
  for (const f of readdirSync(opts.configDir).filter((n) => n.endsWith(".json"))) {
    try {
      const v = Number((JSON.parse(readFileSync(join(opts.configDir, f), "utf8")) as { vmid?: unknown }).vmid);
      if (Number.isInteger(v) && v > 0) used.add(v);
    } catch {
      /* not a module config */
    }
  }
  const nodes = clusterReachableNodes(defaultNodeCandidates(siteNodeHostnames(opts.configDir)));
  const guests = nodes.length > 0 ? queryClusterGuests(nodes[0]) : null;
  if (guests === null) warn("add-stack: the cluster could not be asked which VMIDs are taken — checking the configs only");
  for (const g of guests ?? []) used.add(g.vmid);
  const plan = planStack(mods, {
    instanceOf: (m) => resolveEffectiveModuleName(opts.configDir, m, env),
    installed: (i) => existsSync(join(opts.configDir, `${i}.json`)),
    providerInstalled: (p) => existsSync(join(opts.configDir, `${resolveProviderModule(opts.configDir, p, env ?? "")}.json`)),
    vmidUsed: (v) => used.has(v),
  });

  if (opts.json) {
    if (!opts.dryRun) die("add-stack: --json is for the plan: add --dry-run");
    const about = new Map(mods.map((m) => [m.name, { description: m.description ?? null, repository: m.repository ?? null, maintainer: m.maintainer ?? null, status: m.status ?? null }]));
    console.log(JSON.stringify({ stack, environment: env ?? null, ...plan, steps: plan.steps.map((s) => ({ ...s, ...about.get(s.module) })) }, null, 2));
    return 0;
  }
  info(`Stack ${stack}${env ? ` into ${env}` : ""}: ${plan.steps.length} module(s), in this order:`);
  plan.steps.forEach((s, i) => {
    const what = s.action === "skip"
      ? `skip — ${s.instance} is installed`
      : `install${s.vmid !== undefined ? ` as VMID ${s.vmid} (its own is taken)` : ""}${s.handSteps ? " — then its INSTALL.md has steps for you" : ""}`;
    info(`  ${i + 1}. ${s.module}: ${what}`);
  });
  if (plan.cycle.length > 0) {
    die(`add-stack: ${plan.cycle.join(", ")} depend on each other in a cycle — no order exists; fix their dependsOn`);
  }
  if (plan.noVmid.length > 0) {
    die(`add-stack: no free VMID in the block of ten of ${plan.noVmid.join(", ")} — install it by hand with 'module-manager add <module> --vmid <n>'`);
  }
  if (plan.missing.length > 0) {
    for (const m of plan.missing) {
      const provider = m.dependency.split(":")[0];
      console.error(`${RD}[Error]${CL} ${m.module} needs ${m.dependency}, which is not installed — ${opts.skips.includes(provider) ? `keep ${provider} in the stack, or skip ${m.module} too` : `module-manager add ${provider}`}`);
    }
    console.error(`${RD}[Error]${CL} nothing was installed: ${plan.missing.every((m) => opts.skips.includes(m.dependency.split(":")[0])) ? "a module you left out is needed by one you kept" : "install what the stack needs from outside it first"}`);
    return 1;
  }
  if (opts.dryRun) {
    info("--dry-run: nothing changed");
    return 0;
  }

  const done: string[] = [];
  const hand: string[] = [];
  for (const s of plan.steps) {
    if (s.action === "skip") continue;
    info(`${GN}── add ${s.module}${CL}`);
    const rc = client.add(s.module, {
      environment: env, allowFork: opts.allowFork, reinstall: false,
      passthrough: s.vmid !== undefined ? ["--vmid", String(s.vmid)] : [],
    });
    if (rc !== 0) {
      console.error(`${RD}[Error]${CL} add ${s.module} failed (rc ${rc}); it rolled itself back. Installed in this run: ${done.join(", ") || "none"}.`);
      console.error(`${RD}[Error]${CL} Fix it and run 'module-manager add-stack ${stack}${env ? ` --environment ${env}` : ""}${opts.skips.map((m) => ` --skip ${m}`).join("")}' again — what is installed is skipped.`);
      return rc;
    }
    done.push(s.module);
    if (s.handSteps) hand.push(s.module);
  }
  const skipped = plan.steps.filter((s) => s.action === "skip").length;
  info(`${GN}Stack ${stack}: ${done.length} installed, ${skipped} already there.${CL}`);
  if (hand.length > 0) info(`  Steps left for you, in each module's INSTALL.md: ${hand.join(", ")}`);
  return 0;
}

// `adopt` hands the machine to adopt-module.sh, which reaches it, learns its
// OS and hostname, and installs the module for that OS (ADR-026 D8.1). Its
// three options arrive as passthrough (parseOpts knows them for no other verb);
// --set field=value (#756) is parsed for every verb and forwarded as it is.
function cmdAdopt(opts: Opts, client: ModuleClient): number {
  const address = opts.rest[0];
  if (!address) die("adopt: expected <address> (an IP address or a DNS name)");
  if (opts.rest.length > 1) die(`adopt: one address only (got ${opts.rest.join(", ")})`);
  const a: AdoptOptions = { sets: [...opts.sets] };
  for (const s of a.sets ?? []) {
    if (!/^[A-Za-z][A-Za-z0-9_.]*=/.test(s)) die(`adopt: --set '${s}' is not field=value`);
  }
  if (opts.unsets.length > 0) die("adopt: --unset has nothing to remove — the config does not exist yet");
  let p: string[];
  let place: PlaceFlags;
  try {
    ({ place, rest: p } = takePlaceFlags(opts.passthrough));
  } catch (e) {
    die(`adopt: ${(e as Error).message}`);
  }
  for (let i = 0; i < p.length; i++) {
    const v = p[i + 1];
    if (v === undefined || v.startsWith("--")) die(`adopt: ${p[i]} requires an argument`);
    if (p[i] === "--instance") a.instance = v;
    else if (p[i] === "--zone") a.zone = v;
    else if (p[i] === "--wait") a.wait = v;
    else die(`adopt: unknown option '${p[i]}'`);
    i++;
  }
  if (a.sets?.some((s) => /^(location|physicalLocation)=/.test(s))) die("adopt: give the place with --location <name> or --country/--city/--building, not --set");
  const at = placeOrDie("adopt", opts.configDir, place, a.instance ?? address);
  if (at) a.sets = [...(a.sets ?? []), `location=${at}`];
  return client.adopt(address, a);
}

// `add` takes `--<field> <value>` JSON overrides, which parseArgs collects into
// opts.passthrough for every flag it does not recognise. Two schema fields are
// ALSO recognised flags — `--vmid` and `--zone0`, both defined for `test`
// (and `--vmid` for `delete`) — so the parser consumed them and the override was
// silently dropped: no error, the install simply used the authored value. That
// cost two failed nextcloud installs before it was spotted (#495 follow-up).
// Of the 71 fields in module-fields.json these are the only two affected;
// `--environment`/`--variant` also shadow fields but are re-forwarded explicitly
// by client.add(), so they already reach install-module.sh.
//
// NOTE: this special-cases the two known collisions. A future option whose name
// matches a schema field would reintroduce the same silent drop — parsing the
// option set per-verb would fix the whole class.
function addFieldOverrides(opts: Opts): string[] {
  const passthrough = [...opts.passthrough];
  if (opts.vmid !== undefined) passthrough.push("--vmid", opts.vmid);
  if (opts.zone0 !== undefined) passthrough.push("--zone0", opts.zone0);
  return passthrough;
}

// modify — ONE verb (ADR-020 D2). Bare, it is the release update
// `update-tappaas` already calls. With `--set field=value` it is the operator
// field change (#557), which adds exactly one step in front: write the value
// into the deployed config, then let the SAME core algorithm realize it —
// snapshot → 3-way merge → converge → test → updateTime. No second apply
// engine to keep in sync with the first.
//
// The write is gated first. `immutable` and `recreate` fields are refused here,
// before a single byte is written, because config that claims something reality
// can never match would drift forever; and a mixed --set is rejected WHOLE, so
// config and cluster always move together (Resolved Questions 4 and 5).
// `update` and `modify` are one engine (ADR-020 v0.10 D5): the difference is
// whether a field is written before the converge. Bare `modify` is the old
// spelling of `update` and is accepted for one release.
function cmdModify(opts: Opts, client: ModuleClient, verb: "update" | "modify"): number {
  const module = opts.rest[0];
  if (!module) die(`${verb}: expected <module>`);

  if (verb === "update" && opts.sets.length > 0) {
    die("update takes no --set — change a field with: module-manager module modify <module> --set field=value");
  }
  if (verb === "update" && opts.unsets.length > 0) {
    die("update takes no --unset — remove a stale field with: module-manager module modify <module> --unset field");
  }
  if (opts.lockdown) return cmdLockdown(module, opts, verb);
  // `--set instance=<new>` renames the instance itself — the config file IS the
  // name (ADR-026 D6.1), so it is not a field in the config and not one the
  // schema gate below can check. Its own script owns the rule (#566).
  const rename = opts.sets.filter((s) => /^instance=/.test(s));
  if (rename.length > 0) return cmdRenameInstance(module, rename, opts, verb);
  if (opts.dryRun) {
    if (verb !== "modify" || (opts.sets.length === 0 && opts.unsets.length === 0)) {
      die("--dry-run previews a change: module-manager module modify <module> --set field=value --dry-run");
    }
    return previewFieldChanges(module, opts);
  }
  if (verb === "modify" && opts.sets.length === 0 && opts.unsets.length === 0) {
    warn("`modify` with no --set is the release update — say `module-manager module update` instead");
  }
  // The update's rollback restores the config it backed up — which, after the
  // write below, already carries the --set. It is handed the copy from before
  // the write instead, so a rolled-back modify leaves the config as it was.
  let preModify: string | undefined;
  if (opts.sets.length > 0 || opts.unsets.length > 0) {
    preModify = savePreModifyConfig(opts.configDir, module);
    const rc = applyFieldChanges(module, opts);
    if (rc !== 0) {
      if (preModify) rmGuarded(preModify, { recursive: true, force: true });
      return rc;
    }
  }

  const m: ModifyOptions = {
    environment: opts.environment,
    force: opts.force,
    allowDisruption: opts.allowDisruption,
    rebuildOs: opts.rebuildOs,
    noSnapshot: opts.noSnapshot,
    debug: opts.debug,
    silent: opts.silent,
  };
  try {
    return client.modify(module, m);
  } finally {
    if (preModify) rmGuarded(preModify, { recursive: true, force: true });
  }
}

// Copy config/<module>.json (and its .orig merge baseline) aside and name the
// copies in TAPPAAS_PRE_MODIFY_CONFIG / _ORIG for update-module.sh. Returns the
// directory to remove afterwards; undefined when there is nothing to copy.
function savePreModifyConfig(configDir: string, module: string): string | undefined {
  const src = join(configDir, `${module}.json`);
  if (!existsSync(src)) return undefined;
  const dir = mkdtempSync(join(tmpdir(), `tappaas-premodify-${module}-`));
  copyFileSync(src, join(dir, "config.json"));
  process.env.TAPPAAS_PRE_MODIFY_CONFIG = join(dir, "config.json");
  if (existsSync(`${src}.orig`)) {
    copyFileSync(`${src}.orig`, join(dir, "config.json.orig"));
    process.env.TAPPAAS_PRE_MODIFY_ORIG = join(dir, "config.json.orig");
  }
  return dir;
}

// `modify <instance> --lockdown` (ADR-010 §8.4.4): a deliberate, one-way change of
// who manages a machine, which only the module knows how to make — so it is the
// module's own lockdown.sh, run alone (no --set in the same call, no converge
// after: the machine no longer admits the mothership). A module without one has
// nothing to lock down.
function cmdLockdown(module: string, opts: Opts, verb: "update" | "modify"): number {
  if (verb !== "modify") die("--lockdown is a change: module-manager module modify <instance> --lockdown");
  if (opts.sets.length > 0 || opts.unsets.length > 0) {
    die("--lockdown runs alone — make the --set/--unset changes first, then lock down");
  }
  const r = getModuleDirResult(opts.configDir, module);
  if (r.kind === "not-installed") die(`--lockdown: '${module}' is not installed (no config/${module}.json)`);
  if (r.kind === "no-location") die(`--lockdown: '${module}' records no moduleSource — cannot find its module`);
  if (r.kind === "missing-dir") die(`--lockdown: '${module}''s module directory is gone: ${r.dir}`);
  const script = join(r.dir, "lockdown.sh");
  if (!existsSync(script)) die(`--lockdown: ${r.dir} has no lockdown.sh — '${module}' has nothing to lock down`);
  return stream(script, [module], { cwd: r.dir });
}

// `modify <instance> --set instance=<new>` (#566): the instance is renamed in
// place — its config files, and the `node` references other configs make to it.
// It runs alone: every other --set writes INTO a config this one is moving, and
// the converge afterwards would run under a name that no longer exists. The
// guest keeps its own name (`vmname`); a machine is refused (ADR-026 D8).
function cmdRenameInstance(module: string, rename: string[], opts: Opts, verb: "update" | "modify"): number {
  if (verb !== "modify") die("--set instance=<new> is a change: module-manager module modify <instance> --set instance=<new>");
  if (rename.length > 1) die("--set instance: give one new name");
  if (opts.sets.length > 1 || opts.unsets.length > 0) {
    die("--set instance=<new> runs alone — rename first, then change fields under the new name");
  }
  const to = rename[0].slice("instance=".length);
  if (!to) die("--set instance=<new>: the new name is missing");
  // Read at call time, not at import: a test sets it after loading this module.
  const args = [module, to];
  if (opts.dryRun) args.push("--dry-run");
  return stream(process.env.MM_RENAME_BIN ?? "rename-instance.sh", args);
}

// `modify --set … --dry-run`: the pre-gate alone — each field's service and
// change class, or why it is refused — and nothing written (ADR-034 D4: the
// console's preview of a modify). Exit 1 when the change would be refused, as
// the modify itself would be.
function previewFieldChanges(module: string, opts: Opts): number {
  const requests = [];
  for (const raw of opts.sets) {
    const parsed = parseSetArg(raw);
    if (!parsed) die(`--set '${raw}' is not field=value`);
    requests.push(parsed);
  }
  const gate = classifySet(opts.configDir, module, requests, loadModuleFields(opts.configDir));
  // What the pre-gate passes, the writer checks too: each value's type and the
  // module's own check-config.sh, with nothing written (set-module-field.sh --check).
  if (gate.rejections.length === 0) {
    const args = [module, "--check"];
    for (const r of requests) args.push("--set", `${r.field}=${r.value}`);
    for (const f of opts.unsets) args.push("--unset", f);
    const w = captureResult(process.env.TAPPAAS_SET_FIELD_BIN ?? "set-module-field.sh", args);
    const said = (w.stderr + w.stdout).replace(/\x1b\[[0-9;]*m/g, "").split("\n").map((l) => l.replace(/^\[\w+\]\s*/, "").trim()).filter(Boolean);
    if (w.rc === 3) gate.rejections.push({ field: requests.map((r) => r.field).join(", ") || opts.unsets.join(", "), reason: said.join(" — ") });
    else if (w.rc !== 0) gate.warnings.push(`the writer's check did not run (set-module-field.sh --check: ${w.ran ? `exit ${w.rc}` : "not found"})`);
  }
  const ok = gate.rejections.length === 0;
  if (opts.json) {
    info(JSON.stringify({ module, ok, plan: gate.plan, rejections: gate.rejections, unsets: opts.unsets, warnings: gate.warnings }, null, 2));
    return ok ? 0 : 1;
  }
  for (const w of gate.warnings) warn(w);
  for (const p of gate.plan) info(`  ${p.field}=${p.value}  (${p.coordinate ? `${p.coordinate}, ${p.class}` : "config-only"})`);
  for (const u of opts.unsets) info(`  unset ${u}  (checked by the writer when applied)`);
  for (const r of gate.rejections) console.error(`${RD}[Error]${CL} --set ${r.field}: ${r.reason}`);
  info(ok ? "--dry-run: the pre-gate passes; nothing changed" : "--dry-run: the pre-gate refuses this change; nothing changed");
  return ok ? 0 : 1;
}

// The class a refusal names (immutable, recreate, manual, a tooling field's own
// class), or "refused" when the reason names none (no class declared at all).
function refusedClass(reason: string): string {
  const w = /^(\S+?)[ ,—]/.exec(reason)?.[1] ?? "";
  return CHANGE_CLASS_NAMES.includes(w) ? w : "refused";
}

// `fields <module>`: every field the module may set through `modify --set`, with
// the service that owns it and its change class, or why it may not be set.
function cmdFields(opts: Opts): number {
  const module = opts.rest[0];
  if (!module) die("fields: expected <module>");
  const desired = resolveModuleFromConfig(module, opts.configDir);
  if (!desired) die(`fields: '${module}' is not deployed (no config/${module}.json)`);
  const schema = loadModuleFields(opts.configDir);
  const requests = Object.keys(schema).sort().map((field) => ({ field, value: "" }));
  const c = classifySet(opts.configDir, module, requests, schema);
  // A field no service of this module uses is not one it can set at all.
  const unused = (r: { reason: string }): boolean => /declares none of the services/.test(r.reason);
  const value = (f: string): unknown => desired.fields[f]?.value ?? null;
  const rows = [
    // The declared class, never the "config-only" label, and the apply mode:
    // what a change to the field does (the console words it).
    ...c.plan.map((p) => ({ field: p.field, coordinate: p.coordinate, class: p.coordinate ? p.class : p.declared ?? p.class, apply: p.apply ?? null, settable: true, reason: null as string | null, value: value(p.field) })),
    ...c.rejections.filter((r) => !unused(r)).map((r) => ({ field: r.field, coordinate: "", class: refusedClass(r.reason), apply: null as string | null, settable: false, reason: r.reason, value: value(r.field) })),
  ].sort((a, b) => a.field.localeCompare(b.field));
  if (opts.json) {
    info(JSON.stringify({ module, fields: rows, warnings: c.warnings }, null, 2));
    return 0;
  }
  for (const r of rows) {
    info(`  ${r.field.padEnd(24)} ${(r.coordinate || "(config)").padEnd(22)} ${r.settable ? r.class : `refused: ${r.reason}`}`);
  }
  return 0;
}

// Pre-gate every --set, then write the whole change — sets and unsets — in one
// call. Returns 0 to continue into the converge, non-zero to stop with nothing
// written. The --unset gate is in set-module-field.sh, which is where the three
// files it compares (config, .orig, schema) are already open (#648).
function applyFieldChanges(module: string, opts: Opts): number {
  const requests = [];
  for (const raw of opts.sets) {
    const parsed = parseSetArg(raw);
    if (!parsed) {
      console.error(`${RD}[Error]${CL} --set '${raw}' is not field=value`);
      return 1;
    }
    requests.push(parsed);
  }

  const gate = preGateSet(opts.configDir, module, requests, loadModuleFields(opts.configDir));
  for (const w of gate.warnings) warn(w);
  if (!gate.ok) {
    for (const r of gate.rejections) {
      console.error(`${RD}[Error]${CL} --set ${r.field}: ${r.reason}`);
    }
    console.error(
      `${RD}[Error]${CL} nothing was written — a modify either applies every --set or none of them`,
    );
    return 1;
  }

  for (const p of gate.plan) {
    const where = p.coordinate ? `${p.coordinate}, ${p.class}` : "config-only";
    info(`  ${p.field}=${p.value}  (${where})`);
  }

  // A zone0 change moves the guest only in the converge; until then it is in
  // its old zone. The update's pre-update gate tests it there (update-module.sh
  // Step 2), so it needs the old value before this write replaces it.
  const zoneMove = gate.plan.find((p) => p.field === "zone0" && p.coordinate !== "");
  if (zoneMove) {
    try {
      const cur = JSON.parse(readFileSync(join(opts.configDir, `${module}.json`), "utf8")) as { zone0?: unknown };
      if (typeof cur.zone0 === "string" && cur.zone0 !== "" && cur.zone0 !== zoneMove.value) {
        process.env.TAPPAAS_PRE_GATE_ZONE0 = cur.zone0;
      }
    } catch {
      // No readable config: the gate falls back to the config's (new) zone, as before.
    }
  }

  // The write itself is bash: it must be Pattern-A aware and must run as the
  // operator, never root (#525). See set-module-field.sh.
  const args = [module];
  for (const p of gate.plan) args.push("--set", `${p.field}=${p.value}`);
  for (const f of opts.unsets) args.push("--unset", f);
  const rc = stream(process.env.TAPPAAS_SET_FIELD_BIN ?? "set-module-field.sh", args);
  // Exit 3 is "refused, and nothing was written" — the writer has already said
  // why, in terms of the field it refused. Adding "the config may be partially
  // updated" to that sends an operator hunting for damage that cannot exist,
  // which is worse than silence (found in T3, 2026-09-16).
  if (rc === 3) return rc;
  if (rc !== 0) {
    console.error(
      `${RD}[Error]${CL} writing the field changes failed — the config may be partially updated; ` +
        `check 'module-manager module show ${module}'`,
    );
    return rc;
  }
  return 0;
}

function cmdDelete(opts: Opts, client: ModuleClient): number {
  const module = opts.rest[0];
  if (!module) die("delete: expected <module>");
  if (opts.archive && opts.remove) die("delete: --archive and --remove are mutually exclusive");
  const d: DeleteOptions = {
    environment: opts.environment,
    mode: opts.remove ? "remove" : opts.archive ? "archive" : undefined,
    vmid: opts.vmid,
    yes: opts.yes,
    force: opts.force,
    decommission: opts.decommission,
  };
  return client.delete(module, d);
}

function cmdTest(opts: Opts, client: ModuleClient): number {
  const module = opts.rest[0];
  if (!module) die("test: expected <module>");
  const t: TestOptions = { deep: opts.deep, vmid: opts.vmid, zone0: opts.zone0 };
  return client.test(module, t);
}

// reconcile — DEFAULT (no --apply) is a READ-ONLY three-way drift INSPECT:
// Released[git/source] / Desired[~/config] / Actual[running VM], PLUS the state
// the module's dependsOn providers hold outside the VM (firewall/NAT/discovery),
// checked via each provider's read-only test-service.sh (#458; --no-services
// opts out). This is the inspect that used to live in `health-manager show vm
// <module>` (and in the retired inspect-vm.sh; now native TS in src/inspect.ts,
// Phase 7.3); for a non-VM module (no vmid) the field diff falls back to
// config-only Released-vs-Desired (there is no running VM) and the
// dependency-service section carries the substance. Detected drift still exits
// 0 — a check that could not RUN exits 1.
//
// WITH --apply it is the LEAF re-apply (current config → VM/service). Per ADR-007
// that is distinct from `modify`: reconcile re-applies the EXISTING config
// (idempotent converge), while modify CHANGES the config first then applies. It
// is the leaf the `reconcile --deep` cascade (site → environment → module)
// depends on, so it must be idempotent.
//
// The converge is native TS (src/reconcile.ts, the Phase 7.3 port of the retired
// reconcile-module.sh) — a purpose-built lighter converge that re-runs the
// module's dependency *-service.sh applies + the module's own
// update.sh/install.sh ONLY: NO snapshot, NO pre/post tests, NO 3-way merge, NO
// updateTime bump. (update-module.sh / `module modify` does all of those.)
function cmdReconcile(opts: Opts, client: ModuleClient): number {
  const module = opts.rest[0];
  if (!module) die("reconcile: expected <module>");
  if (!opts.apply) {
    // Read-only three-way drift report (inspect-vm.sh). No config change. The
    // dependency-service check is ON here — one explicit module, and without it
    // a policy-only module's report covers almost nothing (#458). --no-services
    // opts out (what the fleet rollup and the --deep preview cascade pass).
    return client.inspect(module, { checkServices: opts.services !== false });
  }
  const r: ReconcileOptions = {
    environment: opts.environment,
    debug: opts.debug,
    silent: opts.silent,
    allowDisruption: opts.allowDisruption,
    failFast: opts.failFast,
    skipUnchanged: opts.skipUnchanged,
  };
  return client.reconcile(module, r);
}

// migrate — runtime placement only, within the already-declared {.node,.HANode}.
//
// Deliberately NO node argument (ADR-019). "migrate never invents a
// destination; modify never leaves config and reality disagreeing." A verb that
// took a node would be a second way to place a guest, and the two would drift:
// the config would say one thing and the cluster another, with nothing to say
// which was intended.
function cmdMigrate(opts: Opts, client: ModuleClient): number {
  const module = opts.rest[0];
  if (!module) die("migrate: expected <module>");
  if (opts.rest.length > 1) {
    die(
      `migrate takes no node argument (got '${opts.rest[1]}'). It moves the guest ` +
        `between the .node/.HANode it already declares; to place it elsewhere use ` +
        `'module modify ${module} --set node=${opts.rest[1]}'.`,
    );
  }
  return client.migrate(module, { force: opts.force });
}

function cmdSnapshot(opts: Opts, client: ModuleClient): number {
  const module = opts.rest[0];
  if (!module) die("snapshot-vm: expected <module>");
  let action: SnapshotAction;
  if (opts.snapList) {
    action = { kind: "list" };
  } else if (opts.snapCleanup !== undefined) {
    action = { kind: "cleanup", keep: opts.snapCleanup };
  } else if (opts.snapRestore !== undefined) {
    action = { kind: "restore", steps: opts.snapRestore };
  } else {
    action = { kind: "create" };
  }
  return client.snapshot(module, action);
}

// ── dispatch ───────────────────────────────────────────────────────────
// Entity-first form: `module-manager module <verb> ...`. The `module` entity
// keyword is optional (it is the only entity) so `module-manager list` also
// works — matching how identity-manager/network-manager keep the common verbs
// reachable.
// ── the CMDB (ADR-040 D4) ──────────────────────────────────────────────

// `report`: the instances config/ has, refined by the live cluster where it
// answers (a guest's node, whether it runs).
function cmdReport(opts: Opts, client: ModuleClient): number {
  if (opts.end) {
    const was = listModules(opts.configDir).find((m) => m.name === opts.end);
    if (!was) die(`report --end: no module '${opts.end}'`);
    reportChange({ source: REPORT_SOURCE, verb: `delete ${opts.end}`, ...moduleEndObjects(opts.configDir, was), configDir: opts.configDir });
    return 0;
  }
  return sendObservation(moduleObservation(opts.configDir, client.clusterResources()), opts.json, opts.configDir, info);
}

// The verbs that change an instance: each reports, after it succeeded, its own
// instances (changeScope) among those whose config/<name>.json changed, was
// added or removed while it ran. A dry run writes nothing, so reports nothing.
const CHANGE_VERBS = new Set(["add", "add-stack", "adopt", "update", "modify", "delete", "migrate", "suspend", "resume"]);

function withChangeReport(verb: string, opts: Opts, client: ModuleClient, fn: () => number): number {
  if (!CHANGE_VERBS.has(verb)) return fn();
  const before = moduleStamps(opts.configDir);
  const rc = fn();
  if (rc !== 0) return rc;
  const after = moduleStamps(opts.configDir);
  const touched = new Set<string>();
  for (const [name, a] of after) if (before.get(name)?.mtime !== a.mtime) touched.add(name);
  for (const name of before.keys()) if (!after.has(name)) touched.add(name);
  const guestVerb = (verb === "update" || verb === "modify") && !opts.dryRun;
  if ((verb === "migrate" || verb === "suspend" || verb === "resume" || guestVerb) && opts.rest[0] && after.has(opts.rest[0])) touched.add(opts.rest[0]);
  const ii = opts.passthrough.indexOf("--instance");
  const renamedTo = verb === "modify" ? opts.sets.map((x) => /^instance=(.+)$/.exec(x)?.[1]).find((x) => x) : undefined;
  const own = changeScope(verb, opts.rest[0], { instance: ii >= 0 ? opts.passthrough[ii + 1] : undefined, environment: opts.environment, renamedTo }, before, after, touched);
  // What update and modify applied to a guest (cores, memory, disks, nics) is
  // read back from its config, so the report carries the values as applied.
  const vmids = guestVerb ? own.map((n) => after.get(n)?.m.vmid).filter((v): v is number => typeof v === "number") : [];
  const confs = client.guestConfs(vmids);
  const { objects, relations, complete } = mergeChangeObjects(own.map((name) => moduleChangeObjects(opts.configDir, name, before.get(name)?.m ?? null, confs)));
  reportChange({ source: REPORT_SOURCE, verb: [verb, ...opts.rest].join(" "), objects, relations, complete, configDir: opts.configDir });
  return rc;
}

function dispatch(verb: string, opts: Opts, client: ModuleClient): number {
  return withChangeReport(verb, opts, client, () => dispatchVerb(verb, opts, client));
}

function dispatchVerb(verb: string, opts: Opts, client: ModuleClient): number {
  // --dry-run belongs to one change only: the instance rename (#566). Accepting
  // it silently elsewhere would promise a preview no other verb can give.
  // add-stack's preview is the plan it prints (#763).
  if (opts.dryRun && verb !== "modify" && verb !== "add-stack") {
    die(`${verb} has no --dry-run — it is only for \`modify <instance> --set instance=<new>\` and \`add-stack\``);
  }
  switch (verb) {
    case "list":
      return cmdList(opts, client);
    case "show":
      return cmdShow(opts);
    case "resolve":
      return cmdResolveVerb(opts);
    case "fields":
      return cmdFields(opts);
    case "drift":
      return cmdDriftVerb(opts);
    case "validate":
      return cmdValidate(opts);
    case "add":
      return cmdAdd(opts, client);
    case "add-stack":
      return cmdAddStack(opts, client);
    case "adopt":
      return cmdAdopt(opts, client);
    case "update":
      return cmdModify(opts, client, "update");
    case "modify":
      return cmdModify(opts, client, "modify");
    case "delete":
      return cmdDelete(opts, client);
    case "reconcile":
      return cmdReconcile(opts, client);
    case "test":
      return cmdTest(opts, client);
    case "migrate":
      return cmdMigrate(opts, client);
    case "suspend":
    case "resume": {
      const module = opts.rest[0];
      if (!module) die(`${verb}: expected <module>`);
      if (opts.rest.length > 1) die(`${verb}: one module at a time (got ${opts.rest.join(", ")})`);
      if (verb === "resume" && opts.noUpdate) die("resume: --no-update is a suspend option");
      return client.suspend(module, verb === "resume", opts.noUpdate);
    }
    case "snapshot-vm":
      return cmdSnapshot(opts, client);
    case "report":
      return cmdReport(opts, client);
    default:
      usage();
      die(`Unknown verb: ${verb}`);
  }
}

export function run(argv: string[], client: ModuleClient): number {
  // `--help --json` is the verb manifest: checkArgs prints it (ADR-034 D4).
  if (argv.length === 0 || ((argv[0] === "-h" || argv[0] === "--help") && !argv.includes("--json"))) {
    usage();
    return 0;
  }
  // Allow an optional leading `module` entity keyword.
  let rest = argv;
  if (rest[0] === "module") rest = rest.slice(1);
  if (rest.length === 0) {
    usage();
    return 0;
  }
  const verb = rest[0];
  // #534/#644: a help request must NEVER mutate state, and must be honoured in
  // ANY flag position; an option the verb does not take is refused. Both
  // BEFORE preflightGuard and dispatch.
  const gate = checkArgs(HELP, rest);
  if (gate !== undefined) return gate;
  // guarded() maps THROWN errors the standard way (DieError → 1, already
  // printed; any other Error → a clean `[Error] <msg>` + 1). Child exit codes
  // are RETURNED by dispatch(), not thrown, so they propagate unchanged.
  return guarded(() => {
    preflightGuard(); // #533: refuse root; self-heal config/repo ownership
    const opts = parseOpts(rest.slice(1));
    return dispatch(verb, opts, client);
  });
}

// Entry point (only when run directly, not when imported by tests).
if (require.main === module) {
  // exitCode, not exit(): exit() ends the process before a large write to a pipe
  // has drained, cutting --json output at 65536 bytes (found with health-manager, #788).
  process.exitCode = run(process.argv.slice(2), new CliModuleClient());
}

// Re-export for tests.
export { warn };
