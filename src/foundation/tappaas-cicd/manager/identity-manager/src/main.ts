// identity-manager — TAPPaaS Identity → Authentik reconcile manager (ADR-007 P1).
//
// Holds the people→Authentik RECONCILE LOGIC and calls the authentik-controller
// PRIMITIVES (the `authentik-controller` CLI, S2b-2) over a thin spawnSync FFI.
// NO Authentik HTTP is reimplemented here — see src/primitives.ts.
//
// Commands:
//   identity-manager bootstrap --org O --user U --email E [--config-dir DIR]
//                            (the retired user-setup.sh — Phase 8.2)
//   identity-manager reconcile [--apply] [--config-dir DIR]   (alias: sync, deprecated)
//   identity-manager role|org|group|user list|get [<name>] [--config-dir DIR]
//
// Exit codes: ok=0, error=1.

import { BootstrapError, bootstrapPeople } from "./bootstrap";
import { defaultConfigDir, environmentNames, loadPeople, validateRefs } from "./config";
import {
  EntityError,
  addEntity,
  deleteEntity,
  modifyEntity,
  parseFieldArgs,
} from "./entity";
import { CliPrimitiveClient, AuthentikUnreachable } from "./primitives";
import { resetModeOf, resetPassword, validForOf } from "./password";
import { childOrgs, deepGroup, deepOrg, groupsOfOrg, orgRoots, usersOfGroup } from "./queries";
import { applyPlan, computePlan, pushEntityDeletion, snapshot } from "./reconcile";
import { revokeSessions, sessionRevokers, usersLosingAccess } from "./sessions";
import { Action, PeopleModel, PrimitiveClient } from "./types";
import { readFileSync as readFd } from "fs";
import { HelpSpec, checkArgs, renderHelp } from "../../../lib/ts/src/help";
import { onceLine } from "../../../lib/ts/src/once";
import { MODIFY_SHORTCUTS, SetError, expandSet } from "../../../lib/ts/src/setfields";
import { CL, DieError, GN, RD, die, guarded, info, warn } from "../../../lib/ts/src/cli";
import { CmdbObject } from "../../../lib/ts/src/cmdb";
import { reportChange, reportObservation, sendObservation } from "../../../lib/ts/src/cmdb-source";
import { IdentityRead, SOURCE, endsOf, identityDiscovery, identityObservation, touchedBy } from "./cmdb-report";
import { dirname } from "path";
import { DeclaredGroup, declaredGroups, declaredUser, declaredUsers } from "./declared";
import { AkSnapshot } from "./reconcile";

const VERSION = "0.1.0";

// <kind> is the first word of the entity verbs.
const KINDS = "role|org|organization|group|user";

const FIELD_FLAGS = `modify also takes --set <field>=<value> (repeatable) and --unset <field>, by the
schema's field name (user: displayName, primaryEmail, state, roles, memberOf); the
flags below are shortcuts for them, one field each.
Field flags (write the validated config, then push it to the identity service):
  role:  --displayName V  --description V  --environment ENV (a role of that Environment, held on team memberships)
  org:   --displayName V  --type V  --owner USER  --parentOrg ORG
  group: --displayName V  --type V  --ownerOrg ORG  --environment ENV  --roles "a,b"  --add-roles R  --remove-roles R
  user:  --displayName V  --email ADDR  --state planned|active|suspended|terminated
         --roles "a,b"  --groups "g1,g2"  --add-roles R  --remove-roles R  --add-groups G  --remove-groups G
         --add-rolesIn "<team>=<role>[@<for>][,<role>...]"  (the roles held in one team; nothing after = is none)
         --remove-rolesIn <team>  --rolesIn '<json object>' (all of them)`;

export const HELP: HelpSpec = {
  name: "identity-manager",
  version: VERSION,
  tagline: "TAPPaaS Identity → Authentik manager",
  verbs: [
    {
      usage: "bootstrap --org O --user U --email E [--minimal-org DIR]\n" +
        "                        [--force] [--skip-validate]", effect: { noPreview: "seeds config/identities from the minimal org; nothing reaches Authentik until reconcile --apply" },
      name: "bootstrap",
      options: [
        ["--org O", "organization slug (= the TAPPaaS installation name)"],
        ["--user U", "the installer's username (slug)"],
        ["--email E", "the installer's primary email address"],
        ["--minimal-org DIR", "template source (default: the component's minimal-org/)"],
        ["--force", "overwrite a non-empty destination"],
        ["--skip-validate", "skip the post-copy reference validation"],
      ],
      note: "(seeds config/identities from minimal-org/ — the retired user-setup.sh)",
    },
    {
      usage: "reconcile [--apply]",
      note: "(alias: sync, deprecated)",
      aliases: ["sync"],
      options: [
        ["--apply", "push the plan to Authentik (default is PREVIEW)"],
        ["--dry-run", "deprecated no-op (preview is already the default)"],
      ],
    },
    { usage: "validate" },
    {
      usage: "report [--json] [--discover]",
      note: "(send the organizations, roles, groups and users to the CMDB)",
      options: [
        ["--json", "Print the report instead of sending it."],
        ["--discover", "Full depth: also Authentik's providers, applications, outposts and flows, on the identity module's CI."],
      ],
    },
    {
      usage: "<kind> list [--json] [--deep] [--declared]",
      verb: `${KINDS} list`,
      name: "<kind> list",
      options: [
        ["--json", "structured output (default is human-readable)"],
        ["--deep", "org/group only: recurse into groups + user membership"],
        ["--declared", "group/user only: just the groups a module or Authentik declares, or the users Authentik's bootstrap does (no config file), with their origin"],
      ],
      note: "(group: the model's groups and, marked by their origin, the ones a module or Authentik declares; user: the model's users and Authentik's akadmin and outpost accounts)",
    },
    {
      usage: "<kind> show <name> [--json]",
      verb: `${KINDS} show`,
      aliases: KINDS.split("|").map((k) => `${k} get`),
      name: "<kind> show",
      note: "(alias: get, deprecated)",
      options: [["--json", "structured output (default is human-readable)"]],
    },
    {
      usage: "<kind> add <name> [field flags] [--force] [--no-reconcile]", effect: { noPreview: "writes the entity into config/identities and pushes it to Authentik (with --no-reconcile: config only, then reconcile)" },
      verb: `${KINDS} add`,
      name: "<kind> add",
      // Field flags differ per kind; the entity layer refuses one the kind lacks.
      anyOption: true,
      options: [["--force", "overwrite an existing entity"]],
      details: FIELD_FLAGS,
    },
    {
      usage: "<kind> modify <name> [field flags] [--no-reconcile]", effect: { noPreview: "changes the entity in config/identities and pushes it to Authentik (with --no-reconcile: config only, then reconcile)" },
      verb: `${KINDS} modify`,
      name: "<kind> modify",
      anyOption: true,
      details: FIELD_FLAGS,
    },
    {
      usage: "user reset-password <name> [--link [--valid-for <duration>] [--once] | --password-stdin]", effect: { noPreview: "gives the user a new way in: a one-time link to set their own password (printed), or a password read from stdin" },
      options: [
        ["--link", "(default) Print a one-time link where the user sets a password of their own, and when it stops working; the link is the authentication. Needs Authentik's recovery flow (identity's update.sh makes it)."],
        ["--valid-for <duration>", "How long the link works: 3d, 12h, 90m or 1w (default 3d; 1 minute to 30 days). An expired or used link says so and asks for a new one."],
        ["--once", "Print the link as a value to show once: the console shows it to whoever ran this, once, and keeps it in no output, Activity or log."],
        ["--password-stdin", "Set the password that is the first line of stdin: never on a command line, never printed. The console's way; 8 characters or more."],
      ] },
    {
      usage: "<kind> delete <name> [--force] [--no-reconcile]", effect: { noPreview: "removes the entity from config/identities and from Authentik (with --no-reconcile: config only)" },
      verb: `${KINDS} delete`,
      name: "<kind> delete",
      options: [["--force", "delete despite the reference guard"]],
    },
  ],
  common: [
    ["--config-dir DIR", "Identity directory (default: $TAPPAAS_CONFIG/identities)"],
    ["--no-reconcile", "add/modify/delete: write config only, do NOT push to identity"],
  ],
  notes: [
    "where <kind> is one of: role | org (alias organization) | group | user",
    FIELD_FLAGS,
    "add/modify/delete RECONCILE by default — the change is live in the identity service when the command returns. Pass --no-reconcile to stage config only (then push with 'identity-manager reconcile --apply').",
  ],
};

function usage(): void {
  info(renderHelp(HELP));
}

// Pull --config-dir / --apply / --dry-run out of an arg list; return the rest.
interface Opts {
  configDir: string;
  apply: boolean;
  dryRun: boolean;
  json: boolean;
  deep: boolean;
  noReconcile: boolean;
  discover: boolean;
  declared: boolean;
  rest: string[];
}
function parseOpts(args: string[]): Opts {
  let configDir = defaultConfigDir();
  let apply = false;
  let dryRun = false;
  let json = false;
  let deep = false;
  let noReconcile = false;
  let discover = false;
  let declared = false;
  const rest: string[] = [];
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === "--apply") {
      apply = true;
    } else if (a === "--dry-run") {
      // Back-compat no-op: preview is now the DEFAULT (reconcile applies only
      // with --apply, matching the other managers). --dry-run still forces
      // preview, so an old caller keeps working.
      dryRun = true;
    } else if (a === "--discover") {
      discover = true;
    } else if (a === "--json") {
      json = true;
    } else if (a === "--declared") {
      declared = true;
    } else if (a === "--deep") {
      deep = true;
    } else if (a === "--no-reconcile") {
      noReconcile = true;
    } else if (a === "--config-dir") {
      const v = args[i + 1];
      if (!v) die("--config-dir requires a path argument");
      configDir = v;
      i++;
    } else {
      rest.push(a);
    }
  }
  return { configDir, apply, dryRun, json, deep, noReconcile, discover, declared, rest };
}

// `bootstrap` — seed the minimal Identity domain from the minimal-org/ templates
// (the retired user-setup.sh, native — ADR-007 refactor Phase 8.2). Config-only:
// run `identity-manager reconcile --apply` afterwards to push to the identity
// service. Refuses a non-empty destination unless --force (callers guard on
// emptiness, so re-runs never disturb operator-added people). Exit 0 = success,
// 1 = error (matching the bash).
function cmdBootstrap(opts: Opts): void {
  let org = "";
  let user = "";
  let email = "";
  let minimalOrg: string | undefined;
  let force = false;
  let skipValidate = false;
  const args = opts.rest;
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    const need = (label: string): string => {
      const v = args[i + 1];
      if (!v) die(`${label} requires an argument`);
      i++;
      return v;
    };
    switch (a) {
      case "--org":
        org = need("--org");
        break;
      case "--user":
        user = need("--user");
        break;
      case "--email":
        email = need("--email");
        break;
      case "--minimal-org":
        minimalOrg = need("--minimal-org");
        break;
      case "--force":
        force = true;
        break;
      case "--skip-validate":
        skipValidate = true;
        break;
      default:
        die(`bootstrap: unknown argument '${a}'. Use --help for usage.`);
    }
  }

  try {
    // Announce first (mirrors the bash), resolving the template dir the same
    // way bootstrapPeople will.
    info("Bootstrapping Identity domain");
    info(`  org        = ${org}`);
    info(`  user       = ${user}`);
    info(`  email      = ${email}`);
    info(`  to         = ${opts.configDir}`);
    const res = bootstrapPeople({
      peopleDir: opts.configDir,
      org,
      user,
      email,
      minimalOrgDir: minimalOrg,
      force,
      skipValidate,
    });
    for (const w of res.warnings) warn(w);
    info(`Copied minimal-org (${res.minimalOrgDir}) into ${opts.configDir}`);
    info(`  root email = ${res.rootEmail}`);
    if (!skipValidate) info("Validated result (reference integrity)");
    info(`${GN}People bootstrap complete${CL}`);
  } catch (e) {
    if (e instanceof BootstrapError) die(e.message);
    throw e;
  }
}

function loadValidated(configDir: string): PeopleModel {
  const model = loadPeople(configDir);
  const errs = validateRefs(model);
  if (errs.length > 0) {
    for (const e of errs) console.error(`${RD}[Error]${CL} VALIDATION: ${e}`);
    die(`Identity config has ${errs.length} reference error(s) — refusing to sync`);
  }
  return model;
}

// `validate` — load config/identities/ and check reference integrity (the same
// validateRefs gate cmdSync runs), but report-only: no identity service calls.
// Exit 0 = valid, 1 = reference errors. (ADR-007 #4 verb convention.)
function cmdValidate(opts: Opts): number {
  const model = loadPeople(opts.configDir);
  const errs = validateRefs(model, environmentNames(opts.configDir));
  if (errs.length > 0) {
    for (const e of errs) console.error(`${RD}[Error]${CL} VALIDATION: ${e}`);
    console.error(`${RD}[Error]${CL} Identity config has ${errs.length} reference error(s)`);
    return 1;
  }
  info(
    `Identity config valid: ${model.roles.size} roles, ${model.organizations.size} orgs, ` +
      `${model.groups.size} groups, ${model.users.size} users (from ${opts.configDir})`,
  );
  return 0;
}

function cmdSync(opts: Opts, client: PrimitiveClient): void {
  const model = loadValidated(opts.configDir);
  info(
    `Loaded identities: ${model.roles.size} roles, ${model.organizations.size} orgs, ` +
      `${model.groups.size} groups, ${model.users.size} users (from ${opts.configDir})`,
  );

  let snap;
  try {
    snap = snapshot(client);
  } catch (e) {
    if (e instanceof AuthentikUnreachable) {
      die(`Authentik unreachable: ${e.message}`);
    }
    throw e;
  }

  reportObservation(identityObservation(model, readOf(snap), undefined, declaredGroups(cmdbConfigDir(opts)), userDeclarer(opts)), cmdbConfigDir(opts));
  const plan = computePlan(model, snap);

  // Preview by default; commit only with --apply (matches site/network/... managers).
  // --dry-run is a back-compat no-op that also forces preview.
  const doApply = opts.apply && !opts.dryRun;

  // ── Readable plan output ──────────────────────────────────────────────
  info("");
  info(`Reconciling config/identities → Authentik (identity)${doApply ? "" : " — preview"}:`);
  for (const w of plan.warnings) warn(w);

  if (plan.actions.length === 0) {
    info("");
    info(`${GN}In sync — Authentik already matches config. Nothing to do.${CL}`);
    if (doApply && entityChange) reportIdentityChange(opts, model, client, [], snap);
    return;
  }

  // Group the actions by a friendly category (fixed order), each prefixed with a
  // symbol (+ create/grant, - remove, ✗ delete) so the plan reads at a glance
  // instead of a flat list of "ensure-role:"/"assign-role:" jargon.
  const CAT: Record<string, { label: string; sym: string }> = {
    "ensure-role": { label: "Roles", sym: "+" },
    "ensure-group": { label: "Groups", sym: "+" },
    "ensure-user": { label: "Users", sym: "+" },
    "disable-user": { label: "Users", sym: "-" },
    "delete-user": { label: "Users", sym: "✗" },
    "add-member": { label: "Memberships", sym: "+" },
    "remove-member": { label: "Memberships", sym: "-" },
    "assign-role": { label: "Role grants", sym: "+" },
    "unassign-role": { label: "Role grants", sym: "-" },
  };
  const ORDER = ["Roles", "Groups", "Users", "Memberships", "Role grants"];
  const byCat = new Map<string, string[]>();
  for (const a of plan.actions) {
    const c = CAT[a.kind] ?? { label: "Other", sym: "•" };
    if (!byCat.has(c.label)) byCat.set(c.label, []);
    byCat.get(c.label)!.push(`    ${c.sym} ${a.target}`);
  }
  const extra = Array.from(byCat.keys()).filter((l) => !ORDER.includes(l));
  for (const label of [...ORDER, ...extra]) {
    const lines = byCat.get(label);
    if (!lines || lines.length === 0) continue;
    info(`  ${label}`);
    for (const l of lines) info(l);
  }

  info("");
  if (!doApply) {
    info(`${plan.actions.length} change(s) — re-run with --apply to push them to Authentik.`);
    return;
  }
  const res = applyPlan(client, plan);
  endSessions(usersLosingAccess(plan.actions));
  reportIdentityChange(opts, model, client, plan.actions, snap);
  if (res.failures.length > 0) {
    for (const f of res.failures) warn(`failed ${f.target} — ${f.message}`);
    die(`applied ${res.applied} of ${res.total} action(s); ${res.failures.length} failed`);
  }
  info(`${GN}Applied ${res.applied} action(s).${CL}`);
}

// End the sessions of people who just lost access, in every app that keeps its
// own (ADR-032 P4). Authentik is already changed, so a hook that fails is a
// warning to act on, not a failed reconcile.
function endSessions(users: string[]): void {
  if (users.length === 0) return;
  const revokers = sessionRevokers();
  if (revokers.length === 0) return;
  const r = revokeSessions(users, revokers);
  if (r.done.length > 0) info(`Ended app sessions: ${r.done.join(", ")}`);
  for (const f of r.failed) {
    warn(`could not end the app sessions of ${f} — run that module's revoke-sessions.sh by hand`);
  }
}

// ── read-only CRUD: list / get over the JSON config ───────────────────
function entityMap(model: PeopleModel, kind: string): Map<string, unknown> {
  switch (kind) {
    case "role":
      return model.roles as Map<string, unknown>;
    case "org":
    case "organization":
      return model.organizations as Map<string, unknown>;
    case "group":
      return model.groups as Map<string, unknown>;
    case "user":
      return model.users as Map<string, unknown>;
    default:
      die(`Unknown entity kind: ${kind}`);
  }
}

// Pull --force out of an arg list; return it + the remaining args.
function takeForce(args: string[]): { force: boolean; rest: string[] } {
  let force = false;
  const rest: string[] = [];
  for (const a of args) {
    if (a === "--force") force = true;
    else rest.push(a);
  }
  return { force, rest };
}

// A write verb pushes to the identity service by DEFAULT (issue #482): a change
// an operator has made should be live, not staged behind a second command they
// have to remember. --no-reconcile keeps the old config-only behaviour for
// staging several edits, or for editing while Authentik is down.
//
// The push is a full reconcile, not just this entity's actions: config/identities is
// the desired state, so the one moment we are already talking to Authentik is
// the right moment to converge all of it.
//
// Ordering matters for delete. computePlan only knows what config CONTAINS, so
// the just-deleted entity is invisible to it — `push` removes that entity
// explicitly first, then the reconcile converges everything else.
function pushAfterWrite(
  opts: Opts,
  client: PrimitiveClient,
  push?: { kind: string; name: string },
): void {
  info("");
  if (opts.noReconcile) {
    info(
      `Config written (--no-reconcile). Run '${GN}identity-manager reconcile --apply${CL}' ` +
        `to push to the identity service.`,
    );
    // Only what config/ alone names: an organization or role (a user or group
    // is known by the uuid Authentik gives it).
    reportIdentityChange(opts, loadPeople(opts.configDir), null, [], null);
    return;
  }

  try {
    if (push) {
      try {
        deletedBefore = readOf(snapshot(client));
      } catch {
        deletedBefore = null;
      }
      const res = pushEntityDeletion(client, push.kind, push.name);
      if (res.pushed) info(`Removed ${push.kind} '${push.name}' from the identity service.`);
      if (res.pushed && push.kind === "user") endSessions([push.name]);
      else info(`Not removed from the identity service: ${res.reason}.`);
    }
    cmdSync({ ...opts, apply: true, dryRun: false }, client);
  } catch (e) {
    // The config write already succeeded and is on disk — say so plainly, so the
    // operator knows the fix is to re-run the push, NOT to redo the edit.
    // cmdSync already printed its own [Error] line before throwing DieError;
    // anything else (a failing delete primitive) has not been reported yet.
    if (e instanceof AuthentikUnreachable) {
      warn(`identity service unreachable — ${e.message}`);
    } else if (e instanceof Error && !(e instanceof DieError)) {
      warn(e.message);
    }
    die(
      `config was written, but pushing it to the identity service failed. ` +
        `Re-run '${GN}identity-manager reconcile --apply${CL}' once the identity service is reachable.`,
    );
  }
}

// ── --deep output ──────────────────────────────────────────────────────
// The pure relationship queries (groupsOfOrg, usersOfGroup, childOrgs,
// orgRoots, deepGroup, deepOrg) live in queries.ts. Here: the human tree.
function printDeepGroup(model: PeopleModel, group: string, indent: string): void {
  const g = model.groups.get(group);
  const roles = (g?.roles ?? []).join(", ");
  info(`${indent}${GN}${group}${CL}  (${g?.type ?? "group"}${g?.ownerOrg ? ", org: " + g.ownerOrg : ""})${roles ? "  [roles: " + roles + "]" : ""}`);
  const users = usersOfGroup(model, group);
  if (users.length === 0) info(`${indent}    (no members)`);
  for (const u of users) {
    const ur = (model.users.get(u)?.roles ?? []).join(", ");
    info(`${indent}    ${u}${ur ? "  [roles: " + ur + "]" : ""}`);
  }
}
function printDeepOrg(model: PeopleModel, org: string, indent: string): void {
  const o = model.organizations.get(org);
  info(`${indent}${GN}${org}${CL}  (${o?.type ?? "org"}${o?.owner ? ", owner: " + o.owner : ""})`);
  for (const g of groupsOfOrg(model, org)) printDeepGroup(model, g, indent + "  ");
  for (const c of childOrgs(model, org)) printDeepOrg(model, c, indent + "  ");
}

// Human key/value for `show` (default; --json prints the raw object).
function printEntity(kind: string, name: string, v: Record<string, unknown>): void {
  info(`${GN}${kind} ${name}${CL}`);
  for (const [k, val] of Object.entries(v)) {
    if (k === "name") continue;
    const s = Array.isArray(val)
      ? val.length ? val.join(", ") : "(none)"
      : val === "" || val == null ? "(unset)" : String(val);
    info(`  ${k}: ${s}`);
  }
}

function cmdEntity(kind: string, opts: Opts, client: PrimitiveClient): void {
  const sub = opts.rest[0];
  if (!sub) die(`${kind}: expected one of list|show|add|modify|delete${kind === "user" ? "|reset-password" : ""}`);

  if (sub === "reset-password") {
    if (kind !== "user") die(`${kind} reset-password: only a user has a password`);
    const name = opts.rest[1];
    if (!name || name.startsWith("--")) die("user reset-password: expected <name>");
    const mode = resetModeOf(opts.rest.slice(2));
    if (typeof mode !== "string") die(mode.error);
    const valid = validForOf(opts.rest.slice(2));
    const validFor = "error" in valid ? undefined : valid.validFor;
    const model = loadPeople(opts.configDir);
    if (!entityMap(model, "user").has(name)) die(`user '${name}' not found in ${opts.configDir}`);
    let r: ReturnType<typeof resetPassword>;
    try {
      // fd 0, not /dev/stdin: the console hands the password over a socket,
      // which /dev/stdin cannot open (ENXIO).
      r = resetPassword(client, name, mode, () => readFd(0, "utf8"), undefined, validFor);
    } catch (e) {
      die(e instanceof Error ? e.message : String(e));
    }
    // --once: the link on a line of its own a console shows its operator once and never keeps.
    const once = opts.rest.slice(2).includes("--once");
    for (const l of r.lines) info(once && l === r.link ? onceLine(l) : l);
    return;
  }

  // ── read-only verbs ──────────────────────────────────────────────────
  // Default output is human-readable; --json emits the structured form (was
  // always-JSON — the flag is now meaningful, matching site-manager).
  if (sub === "list" || sub === "show" || sub === "get") {
    const model = loadPeople(opts.configDir);
    const map = entityMap(model, kind);
    const isOrg = kind === "org" || kind === "organization";
    // A group a module or Authentik declares, a user the identity module's
    // bootstrap declares: listed beside the model's.
    const extra =
      kind === "group" ? notInModel(opts, model) : kind === "user" ? usersNotInModel(opts, model, client, sub === "list" ? undefined : opts.rest[1]) : new Map<string, DeclaredGroup>();
    const marked = (n: string): string => (extra.has(n) ? `${n}  (${extra.get(n)!.origin})` : n);
    if (sub === "list") {
      if (opts.declared) {
        if (kind !== "group" && kind !== "user") die(`--declared is only meaningful for 'group' and 'user' list`);
        const all = [...extra.values()].sort((a, b) => a.name.localeCompare(b.name));
        if (opts.json) info(JSON.stringify(all, null, 2));
        else if (all.length === 0) info("(no declared groups)");
        else for (const d of all) info(marked(d.name));
        return;
      }
      const modelNames = Array.from(map.keys()).sort();
      const names = [...modelNames, ...extra.keys()].sort();
      // --deep (org/group only): recurse into groups + user membership.
      if (opts.deep && (isOrg || kind === "group")) {
        if (opts.json) {
          const tree = isOrg
            ? orgRoots(model, modelNames).map((n) => deepOrg(model, n))
            : [...modelNames.map((n) => deepGroup(model, n)), ...[...extra.values()]];
          info(JSON.stringify(tree, null, 2));
        } else if (names.length === 0) {
          info(`(no ${isOrg ? "org" : "group"}s)`);
        } else if (isOrg) {
          for (const n of orgRoots(model, modelNames)) printDeepOrg(model, n, "");
        } else {
          for (const n of modelNames) printDeepGroup(model, n, "");
          for (const n of extra.keys()) info(`${GN}${n}${CL}  (${extra.get(n)!.origin})`);
        }
        return;
      }
      if (opts.deep) warn(`--deep is only meaningful for 'org'/'group' list — showing a plain list`);
      if (opts.json) info(JSON.stringify(names, null, 2));
      else if (names.length === 0) info(`(no ${kind}s)`);
      else for (const n of names) info(marked(n));
      return;
    }
    if (sub === "get") warn("'get' is deprecated — use 'show'");
    const name = opts.rest[1];
    if (!name) die(`${kind} ${sub}: expected <name>`);
    const d = extra.get(name);
    const v = map.get(name) ?? (d ? { name: d.name, origin: d.origin, declaredBy: d.declaredBy, editable: false } : undefined);
    if (v === undefined) die(`${kind} '${name}' not found in ${opts.configDir}`);
    if (opts.json) info(JSON.stringify(v, null, 2));
    else printEntity(kind, name, v as Record<string, unknown>);
    return;
  }

  // ── write verbs: write the config, then push it (issue #482) ─────────
  // The write itself is transactional (validate-then-atomic-write); the push
  // happens only after it succeeds, so a rejected edit never reaches Authentik.
  if (sub === "add" || sub === "modify" || sub === "delete") {
    const name = opts.rest[1];
    if (!name) die(`${kind} ${sub}: expected <name>`);
    const { force, rest } = takeForce(opts.rest.slice(2));
    // A declared group or user is changed where it is declared, not here.
    const d =
      sub === "add" ? undefined
      : kind === "group" ? notInModel(opts, loadPeople(opts.configDir)).get(name)
      : kind === "user" && !loadPeople(opts.configDir).users.has(name) ? declaredUser(cmdbConfigDir(opts), name)
      : undefined;
    if (d) die(`${kind} '${name}' is not a config ${kind}: ${d.origin} declares it (${d.declaredBy.file}, ${d.declaredBy.key}); it cannot be ${sub === "modify" ? "modified" : "deleted"} here`);
    let deleted = false;
    try {
      if (sub === "add") {
        const fa = parseFieldArgs(rest);
        const r = addEntity(opts.configDir, kind, name, fa, force);
        info(`Added ${kind} '${name}' → ${r.path}`);
      } else if (sub === "modify") {
        // ADR-020 D11: --set field=value becomes the field's shortcut flag; --unset
        // gives it "" (an emptied list; a required field is refused by validation).
        const table = MODIFY_SHORTCUTS[kind === "organization" ? "org" : (kind as "org" | "group" | "user" | "role")];
        let args = rest;
        try {
          args = expandSet(rest, table, `${kind} modify`, { unset: "empty" });
        } catch (e) {
          if (e instanceof SetError) die(e.message);
          throw e;
        }
        const fa = parseFieldArgs(args);
        const r = modifyEntity(opts.configDir, kind, name, fa);
        info(`Modified ${kind} '${name}' → ${r.path}`);
      } else {
        if (rest.length > 0) die(`${kind} delete: unexpected argument '${rest[0]}'`);
        const r = deleteEntity(opts.configDir, kind, name, force);
        info(`Deleted ${kind} '${name}' (${r.path})`);
        deleted = true;
      }
    } catch (e) {
      if (e instanceof EntityError) die(e.message);
      throw e;
    }
    entityChange = { kind, name, deleted };
    pushAfterWrite(opts, client, deleted ? { kind, name } : undefined);
    return;
  }

  die(`${kind} ${sub}: unknown verb (use list|show|add|modify|delete)`);
}

// The groups a module or Authentik declares that the model has no file for.
function notInModel(opts: Opts, model: PeopleModel): Map<string, DeclaredGroup> {
  const out = new Map<string, DeclaredGroup>();
  for (const [n, d] of declaredGroups(cmdbConfigDir(opts))) if (!model.groups.has(n)) out.set(n, d);
  return out;
}

// The users the identity module's bootstrap declares that the model has no
// file for: akadmin, and (for a list, when Authentik answers) its outpost
// accounts; for one name, that name if it is one.
function usersNotInModel(opts: Opts, model: PeopleModel, client: PrimitiveClient, name?: string): Map<string, DeclaredGroup> {
  const root = cmdbConfigDir(opts);
  if (name !== undefined) {
    const d = model.users.has(name) ? undefined : declaredUser(root, name);
    return new Map(d ? [[name, d]] : []);
  }
  let live: string[] = [];
  try {
    live = client.listUsers().map((u) => u.name);
  } catch {
    // Authentik unreachable: akadmin only
  }
  const out = new Map<string, DeclaredGroup>();
  for (const [n, d] of declaredUsers(root, live)) if (!model.users.has(n)) out.set(n, d);
  return out;
}

// A user the identity module's bootstrap declares, for the report's desired
// (config/ is read only for akadmin's and an outpost's name).
function userDeclarer(opts: Opts): (name: string) => DeclaredGroup | undefined {
  const root = cmdbConfigDir(opts);
  return (name) => declaredUser(root, name);
}

// ── the CMDB (ADR-040 D4) ──────────────────────────────────────────────

// The verb being run, and the entity an add/modify/delete wrote: what its
// change report names.
let changeVerb = "";
let entityChange: { kind: string; name: string; deleted: boolean } | null = null;
// Authentik before an entity's deletion was pushed: the deleted one's uuid.
let deletedBefore: IdentityRead | null = null;

// The spool lives in config/, the identities' parent.
const cmdbConfigDir = (opts: Opts): string => dirname(opts.configDir.replace(/\/+$/, ""));

function readOf(snap: AkSnapshot): IdentityRead {
  return { users: snap.users, groups: snap.groups ?? [], roles: snap.roles ?? [] };
}

// `report`: config/identities, and Authentik where it answers.
function cmdReport(opts: Opts, client: PrimitiveClient): number {
  const model = loadPeople(opts.configDir);
  let live: IdentityRead | null = null;
  try {
    live = readOf(snapshot(client));
  } catch (e) {
    if (!(e instanceof AuthentikUnreachable)) throw e;
    warn(`Authentik unreachable (${e.message}) — reporting organizations and roles only`);
  }
  let report = identityObservation(model, live, undefined, declaredGroups(cmdbConfigDir(opts)), userDeclarer(opts));
  if (opts.discover && live) {
    try {
      report = identityDiscovery(report, client.discover());
    } catch (e) {
      warn(`Authentik's providers and applications were not read: ${e instanceof Error ? e.message : String(e)}`);
    }
  }
  return sendObservation(report, opts.json, cmdbConfigDir(opts), info);
}

// What a write or a reconcile --apply changed: the objects its actions and
// its entity name, as Authentik has them now (client null: config only), and
// the ends of what it deleted.
function reportIdentityChange(opts: Opts, model: PeopleModel, client: PrimitiveClient | null, actions: Action[], before: AkSnapshot | null): void {
  const only = touchedBy(actions);
  const deleted: { kind: string; name: string }[] = actions.filter((a) => a.kind === "delete-user").map((a) => ({ kind: "user", name: a.target.split(" ")[1] }));
  const e = entityChange;
  if (e) {
    const k = e.kind === "organization" ? "org" : e.kind;
    if (e.deleted) deleted.push({ kind: k, name: e.name });
    else ({ org: only.organizations, role: only.roles, group: only.groups, user: only.users } as Record<string, Set<string>>)[k]?.add(e.name);
  }
  let after: IdentityRead | null = null;
  if (client) {
    try {
      after = readOf(snapshot(client));
    } catch {
      after = before ? readOf(before) : null;
    }
  }
  const seen = identityObservation(model, after, only, declaredGroups(cmdbConfigDir(opts)), userDeclarer(opts));
  const objects: CmdbObject[] = [...(seen.objects ?? []), ...endsOf(deleted, deletedBefore ?? (before ? readOf(before) : null))];
  reportChange({ source: SOURCE, verb: changeVerb, objects, relations: seen.relations, configDir: cmdbConfigDir(opts) });
}

export function run(argv: string[], client: PrimitiveClient): number {
  if (argv.length === 0) {
    usage();
    return 0;
  }
  // #644: --help in any position prints that verb's help and runs nothing
  // (`user delete <name> --help` used to delete the user); an option the verb
  // does not take is refused.
  const gate = checkArgs(HELP, argv);
  if (gate !== undefined) return gate;
  const cmd = argv[0];
  const opts = parseOpts(argv.slice(1));
  changeVerb = argv.filter((a) => !a.startsWith("-")).slice(0, 3).join(" ");
  entityChange = null;
  deletedBefore = null;

  return guarded(() => {
    switch (cmd) {
      case "bootstrap":
        cmdBootstrap(opts);
        // The seeded organizations and roles (users and groups get their uuid
        // from Authentik at the first reconcile --apply).
        reportChange({ source: SOURCE, verb: "bootstrap", objects: identityObservation(loadPeople(opts.configDir), null).objects ?? [], configDir: cmdbConfigDir(opts) });
        return 0;
      case "report":
        return cmdReport(opts, client);
      case "reconcile":
        cmdSync(opts, client);
        return 0;
      case "sync": // deprecated alias for reconcile (kept for back-compat)
        warn("'identity-manager sync' is deprecated — use 'identity-manager reconcile'");
        cmdSync(opts, client);
        return 0;
      case "validate":
        return cmdValidate(opts);
      case "role":
      case "org":
      case "organization":
      case "group":
      case "user":
        cmdEntity(cmd, opts, client);
        return 0;
      default:
        usage();
        die(`Unknown command: ${cmd}`);
    }
  });
}

// Entry point (only when run directly, not when imported by tests).
if (require.main === module) {
  const client = new CliPrimitiveClient();
  // exitCode, not exit(): exit() ends the process before a large write to a pipe
  // has drained, cutting --json output at 65536 bytes (found with health-manager, #788).
  process.exitCode = run(process.argv.slice(2), client);
}
