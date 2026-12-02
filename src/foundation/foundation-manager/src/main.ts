// main.ts — the foundation-manager (ADR-054 D14): the foundation as one more
// Stack in an Environment. It runs on its Environment's env-control as its own
// user, like every Stack manager, and its only way to the foundation is the
// foundation peer on the mothership: mutual TLS with env-control's client
// certificate (ca-manager, delivered by stackHost into peer/). The peer decides
// what this Environment may see and change; nothing here is trusted by it.
//
//   status [--json]                         the Environment, and whether the peer answers
//   report [--discover] [--json]            its modules, users and roles, and who may use what, to the Environment CMDB
//   drift [--json]                          none: the foundation keeps its desired state on the mothership
//   module list [--json]                    its modules: state, health, findings, open conditions
//   module show <name> [--json]             one of its modules as the site console's page reads it
//   module sections <name> --json           its Overview sections
//   module performance <name> [--id <id>] [--range 24h|7d|30d|90d] --json
//                                           what is measured of it; with --id, that object's numbers
//   user list [--json]                      the members of its groups
//   group list [--json]                     its groups and the roles they carry
//   team list [--json]                      its teams: who is in each, and as what (ADR-057)
//   role list [--json]                      its roles: who holds each in which team, which Stacks use it
//   user add <name> --display-name N --email E --groups G[,G] [--apply]
//   user groups <name> [--join G[,G]] [--leave G[,G]] [--apply]
//   user modify <name> [--display-name N] [--email E] [--apply]
//   user remove <name> [--apply]
//   group add <environment>-<name> --display-name N [--apply]
//   group remove <environment>-<name> [--apply]
//   team add <environment>-<name> --display-name N [--apply]
//   team remove <environment>-<name> [--apply]
//   team member <team> <person> --roles R[,R]|none [--for <name>] [--apply]
//   team member <team> <person> --remove [--apply]
//   role add <name> --display-name N --about S [--apply]
//   role remove <name> [--apply]
//   role make --stack <stack> [--apply]        every role that Stack's model names, not made yet
//
// A change is a plan by default and exits 2 when there is something to do;
// --apply asks the peer, which makes it a job on the mothership.

import { existsSync, readFileSync, readdirSync } from "fs";
import { join } from "path";
import { DieError, die, info, warn } from "../../../lib/ts/src/cli";
import { HelpSpec, checkArgs, renderHelp } from "../../../lib/ts/src/help";
import { captureResult } from "../../../lib/ts/src/exec";
import { changeFields } from "../../../lib/ts/src/job";
import { driftDocument } from "../../../lib/ts/src/stack-rules";

export const COMPONENT = "foundation-manager";
export const VERSION = "0.1.0";
export const PEER_API = "v1";

const apply = (what: string): [string, string] => ["--apply", `${what} (default: show what would be done).`];
export const HELP: HelpSpec = {
  name: COMPONENT,
  version: VERSION,
  tagline: "the foundation of this environment: its modules, its users and its roles, through the foundation peer",
  verbs: [
    { usage: "status [--json]", note: "The environment, and whether the foundation answers.", options: [["--json", "Print it as JSON."]] },
    { usage: "report [--discover] [--json]", note: "Send its modules, users and roles to the Environment CMDB.", options: [["--discover", "Read everything (the same here: the foundation answers in full)."], ["--json", "Print the report instead of sending it."]] },
    { usage: "drift [--json]", note: "None: the foundation keeps its desired state on the mothership.", options: [["--json", "Print it as JSON."]] },
    { usage: "module list [--json]", note: "Its modules: kind, VM, state, health, what the checks found and the conditions open on them.", options: [["--json", "Print them as JSON."]] },
    { usage: "module show <name> [--json]", note: "One of its modules as the site shows it: its state, health, what the checks found, what it is and its backup.", options: [["--json", "Print it as JSON."]], effect: "read" },
    { usage: "module sections <name> --json", note: "What the site shows on a module's overview: its resources, backups and what the module itself brings.", options: [["--json", "Print them as JSON."]], effect: "read" },
    { usage: "module performance <name> [--id <id>] [--range <range>] --json", note: "What is measured of a module: its VM or container and the web names it publishes; with --id, that one's numbers over the range.", options: [["--id ID", "One of the objects measured for it."], ["--range R", "24h (default), 7d, 30d or 90d."], ["--json", "Print it as JSON."]], effect: "read" },
    { usage: "user list [--json]", note: "The members of its groups. Someone also in a group that is not this environment's is marked: only their membership here is changed from here.", options: [["--json", "Print them as JSON."]] },
    { usage: "group list [--json]", note: "Its groups, and the roles they carry.", options: [["--json", "Print them as JSON."]] },
    { usage: "team list [--json]", note: "Its teams: who is in each, and the roles they hold there.", options: [["--json", "Print them as JSON."]] },
    { usage: "role list [--json]", note: "Its roles: who holds each in which team, and which Stacks use it; a role a Stack uses that is not made yet is listed so.", options: [["--json", "Print them as JSON."]] },
    { usage: "user add <name> --display-name <name> --email <address> --groups <group>[,<group>] [--apply]", note: "A new user, in this environment's groups.", options: [["--display-name N", "Their name as people read it."], ["--email E", "Their e-mail address."], ["--groups G", "This environment's groups to put them in, comma-separated."], apply("Make them")] },
    { usage: "user groups <name> [--join <group>[,<group>]] [--leave <group>[,<group>]] [--apply]", note: "Put someone in this environment's groups, or take them out.", options: [["--join G", "Groups to put them in."], ["--leave G", "Groups to take them out of."], apply("Change it")] },
    { usage: "user modify <name> [--display-name <name>] [--email <address>] [--apply]", note: "Change a user who is only this environment's.", options: [["--display-name N", "Their new name."], ["--email E", "Their new address."], apply("Change it")] },
    { usage: "user remove <name> [--apply]", note: "Remove a user who is only this environment's; anyone else is taken out of its groups instead.", options: [apply("Remove them")] },
    { usage: "group add <name> --display-name <name> [--apply]", note: "A group of this environment's own, named <environment>-<name> (a team to share with).", options: [["--display-name N", "Its name as people read it."], apply("Make it")] },
    { usage: "group remove <name> [--apply]", note: "Remove one of this environment's own groups once no one is in it (not its -admins or -users).", options: [apply("Remove it")] },
    { usage: "team add <name> --display-name <name> [--apply]", note: "A team of this environment, named <environment>-<name>: people who work together, each with roles of their own in it.", options: [["--display-name N", "Its name as people read it."], apply("Make it")] },
    { usage: "team remove <name> [--apply]", note: "Remove one of this environment's teams once no one is in it.", options: [apply("Remove it")] },
    { usage: "team member <team> <person> [--roles <role>[,<role>]] [--for <name>] [--remove] [--apply]", note: "Put someone in a team with exactly these roles there (none: in the team with no role), or take them out of it with --remove.", options: [["--roles R", "The roles they hold in this team, comma-separated, or none."], ["--for NAME", "Hold these roles for one part of the team's work only, such as one project."], ["--remove", "Take them out of the team, and their roles there with it."], apply("Change it")] },
    { usage: "role add <name> --display-name <name> --about <sentence> [--apply]", note: "A role of this environment, to give on a team membership.", options: [["--display-name N", "Its name as people read it, for example Release manager."], ["--about S", "What it is about, in a sentence."], apply("Make it")] },
    { usage: "role remove <name> [--apply]", note: "Remove one of this environment's roles once no one holds it.", options: [apply("Remove it")] },
    { usage: "role make --stack <stack> [--apply]", note: "Make every role a Stack's manager says it uses and that this environment has not made yet, with the name and words its model gives.", options: [["--stack S", "The Stack whose roles to make, for example devops."], apply("Make them")] },
  ],
};

// ── where things are, each overridable for tests ────────────────────────

const stackDir = (): string => process.env.FOUNDATION_STACK_DIR ?? join("/var/lib/tappaas/stack", COMPONENT);
const peerDir = (): string => process.env.FOUNDATION_PEER_DIR ?? join(stackDir(), "peer");
const peerUrl = (): string => (process.env.FOUNDATION_PEER_URL ?? "https://tappaas-cicd.mgmt.internal:9443").replace(/\/+$/, "");

// ── the peer ────────────────────────────────────────────────────────────

export interface PeerAnswer {
  status: number;
  data?: unknown;
  error?: string;
}

// curl, wherever this runs from. The Environment Console runs a manager with
// its own service's PATH, which has no curl: the system's is named outright,
// and PATH is the fallback (a development machine).
const SYSTEM_CURL = "/run/current-system/sw/bin/curl";
export const curlBin = (env: Record<string, string | undefined> = process.env, has: (f: string) => boolean = existsSync): string => env.FOUNDATION_CURL ?? (has(SYSTEM_CURL) ? SYSTEM_CURL : "curl");

/** One call to the foundation peer: curl with env-control's client certificate,
 *  the site's CA from the system's trust (every guest has it). */
export function callPeer(method: string, path: string, body?: unknown): PeerAnswer {
  const dir = peerDir();
  const cert = join(dir, "peer.pem");
  const key = join(dir, "peer.key");
  if (!existsSync(cert) || !existsSync(key)) {
    return { status: 0, error: `no client certificate in ${dir} yet: env-control's update puts it there` };
  }
  const args = ["-sS", "--max-time", "60", "--cert", cert, "--key", key, "-X", method, "-H", "Accept: application/json", "-w", "\n%{http_code}"];
  const ca = join(dir, "ca.pem");
  if (existsSync(ca)) args.push("--cacert", ca);
  if (body !== undefined) args.push("-H", "Content-Type: application/json", "--data-binary", JSON.stringify(body));
  args.push(`${peerUrl()}/api/${PEER_API}/${path}`);
  const r = captureResult(curlBin(), args);
  if (!r.ran) return { status: 0, error: `curl did not run: ${r.stderr}` };
  const nl = r.stdout.lastIndexOf("\n");
  const status = Number(r.stdout.slice(nl + 1).trim()) || 0;
  if (status === 0) return { status: 0, error: `the foundation peer did not answer: ${r.stderr.trim() || `curl exit ${r.rc}`}` };
  let parsed: { data?: unknown; error?: string } = {};
  try {
    parsed = JSON.parse(r.stdout.slice(0, nl)) as { data?: unknown; error?: string };
  } catch {
    parsed = { error: r.stdout.slice(0, nl).slice(0, 200) };
  }
  return { status, data: parsed.data, error: parsed.error };
}

const MODULE_NAME = /^[a-z0-9][a-z0-9-]{0,62}$/;
const OBJECT_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const RANGES = ["24h", "7d", "30d", "90d"];

/** A refusal or a failure of the peer, in words. */
export function refusalOf(a: PeerAnswer, name: string): string {
  if (a.status === 0 && /no client certificate/.test(a.error ?? "")) return `this environment has no certificate for the site yet: ${a.error}`;
  if (a.status === 0) return `the site could not be reached: ${a.error ?? "no answer"}`;
  if (a.status === 404 && /^no module /.test(a.error ?? "")) return `the site has no module ${name} in this environment`;
  if (a.status === 404) return `the site does not answer for a module's page yet: its console is older than this environment's`;
  if (a.status === 403) return `the site refused: ${a.error ?? "not this environment's"}`;
  return `the site did not answer for ${name}: ${a.error ?? `HTTP ${a.status}`}`;
}

function read<T>(path: string): T {
  const a = callPeer("GET", path);
  if (a.status !== 200) die(`the foundation peer: GET ${path}: ${a.error ?? `HTTP ${a.status}`}`);
  return a.data as T;
}

// ── what the peer answers ───────────────────────────────────────────────

export interface Group {
  name: string;
  displayName: string | null;
  roles: string[];
  kind?: string; // team, or admins / users (a peer before 2026-12 does not say)
}
/** A role held in a team: its name, or the name and the part it is held for. */
export type RoleHeld = string | { role: string; for: string };
export interface User {
  name: string;
  groups: string[];
  shared: boolean;
  displayName?: string;
  email?: string;
  state?: string;
  rolesIn?: Record<string, RoleHeld[]>;
}
/** A role of the Environment (ADR-057 D3), as the peer answers it. */
export interface Duty {
  name: string;
  displayName: string | null;
  about: string | null;
  held: { user: string; team: string; for?: string }[];
}
/** A role a Stack's model names (its `roles`), and the Stacks that name it. */
export interface StackRole { name: string; label: string | null; about: string | null; stacks: string[] }

/** The roles the installed Stack managers' models name (ADR-057 D3): two
 *  Stacks naming the same role mean the same role. */
export function stackRolesOf(root: string = process.env.FOUNDATION_STACKS_ROOT ?? "/var/lib/tappaas/stack"): StackRole[] {
  const by = new Map<string, StackRole>();
  let dirs: string[] = [];
  try {
    dirs = readdirSync(root);
  } catch {
    return [];
  }
  for (const d of dirs.sort()) {
    try {
      const desc = JSON.parse(readFileSync(join(root, d, "descriptor.json"), "utf8")) as { stack?: string; cmdbModel?: string };
      if (typeof desc.cmdbModel !== "string" || desc.cmdbModel.includes("/")) continue;
      const model = JSON.parse(readFileSync(join(root, d, desc.cmdbModel), "utf8")) as { roles?: unknown };
      for (const r of Array.isArray(model.roles) ? model.roles : []) {
        const o = r as { name?: unknown; label?: unknown; about?: unknown };
        if (typeof o.name !== "string" || !/^[a-z0-9][a-z0-9-]{0,40}$/.test(o.name)) continue;
        const had = by.get(o.name) ?? { name: o.name, label: typeof o.label === "string" ? o.label : null, about: typeof o.about === "string" ? o.about : null, stacks: [] };
        const stack = typeof desc.stack === "string" && desc.stack ? desc.stack : d;
        if (!had.stacks.includes(stack)) had.stacks.push(stack);
        by.set(o.name, had);
      }
    } catch {
      // a manager without a readable model names no roles
    }
  }
  return [...by.values()];
}

/** The peer's roles; an older peer that does not answer for them has none. */
function readDuties(): Duty[] {
  const a = callPeer("GET", "duties");
  if (a.status === 404) return [];
  if (a.status !== 200) die(`the foundation peer: GET duties: ${a.error ?? `HTTP ${a.status}`}`);
  return (a.data as Duty[]) ?? [];
}

const heldWords = (h: RoleHeld): string => (typeof h === "string" ? h : `${h.role} for ${h.for}`);
export interface Module {
  name: string;
  module?: string; // its catalogue name (a peer before 2026-11-26 does not say)
  kind: string;
  stack: string | null;
  vmname: string | null;
  running: string;
  health: string;
  backup: string;
  access?: "everyone" | "groups" | "none";
  groups?: string[]; // the Environment's groups its sign-in admits
  dependsOn?: string[]; // the modules of this Environment it depends on
  findings: { gate: string; status: string; text: string }[];
  condition?: Condition | null; // the conditions of its objects, as the site's module summary has them (a peer before 2026-11-28 does not say; null: none)
}

export interface Condition {
  status: string;
  acknowledged: boolean;
  maintenance: boolean;
  flapping: boolean;
  objects: number;
  issues: { label: string; type: string; status: string; message: string | null; reason: string | null; since: string | null; acknowledged: boolean; maintenance: boolean }[];
}

/** How many conditions are open on a module, in a table cell: "-" for none,
 *  "2", "2 (1 acknowledged)"; "?" when the site does not say. */
export function openOf(m: Module): string {
  if (m.condition === undefined) return "?";
  const issues = m.condition?.issues ?? [];
  if (issues.length === 0) return "-";
  const acked = issues.filter((i) => i.acknowledged).length;
  return acked ? `${issues.length} (${acked} acknowledged)` : String(issues.length);
}

export interface Report {
  objects: unknown[];
  relations: unknown[];
  complete: unknown[];
}

// The report: foundation.module, foundation.user and foundation.role (its
// cmdb-model.json); a user member-of the roles (groups) it is in here, a role
// that may-use a module, a module that depends-on another. A relation only to
// an object it reports, and each named in full from its object (complete): one
// that is gone is closed.
export function reportOf(modules: Module[], users: User[], roles: Group[], duties: Duty[] = [], stackRoles: StackRole[] = []): Report {
  const objects: unknown[] = [];
  const relations: unknown[] = [];
  const complete: unknown[] = [];
  const moduleNames = new Set(modules.map((m) => m.name));
  const roleNames = new Set(roles.map((g) => g.name));
  const mod = (name: string) => ({ class: "foundation.module", name });
  const role = (name: string) => ({ class: "foundation.role", name });
  for (const m of modules) {
    const attrs: Record<string, unknown> = { kind: m.kind, stack: m.stack, vmname: m.vmname, running: m.running, health: m.health, backup: m.backup };
    if (m.module !== undefined) attrs.module = m.module;
    if (m.access !== undefined) attrs.access = m.access;
    objects.push({ class: "foundation.module", name: m.name, attributes: attrs });
    if (m.dependsOn === undefined) continue;
    complete.push({ type: "depends-on", from: mod(m.name) });
    for (const d of m.dependsOn) if (d !== m.name && moduleNames.has(d)) relations.push({ type: "depends-on", from: mod(m.name), to: mod(d) });
  }
  for (const g of roles) {
    objects.push({ class: "foundation.role", name: g.name, attributes: { displayName: g.displayName, roles: g.roles, ...(g.kind !== undefined ? { kind: g.kind } : {}) } });
    // A peer that does not say who may sign in leaves may-use as it is.
    if (modules.some((m) => m.groups !== undefined)) complete.push({ type: "may-use", from: role(g.name) });
    for (const m of modules) if (m.groups?.includes(g.name)) relations.push({ type: "may-use", from: role(g.name), to: mod(m.name) });
  }
  for (const u of users) {
    const attrs: Record<string, unknown> = { shared: u.shared };
    if (u.displayName !== undefined) attrs.displayName = u.displayName;
    if (u.email !== undefined) attrs.email = u.email;
    if (u.state !== undefined) attrs.state = u.state;
    objects.push({ class: "foundation.user", name: u.name, attributes: attrs });
    complete.push({ type: "member-of", from: { class: "foundation.user", name: u.name } });
    // The roles held in a team are the membership's own attributes (ADR-057 D4).
    for (const g of u.groups) {
      if (!roleNames.has(g)) continue;
      const held = u.rolesIn?.[g];
      relations.push({ type: "member-of", from: { class: "foundation.user", name: u.name }, to: role(g), ...(held !== undefined ? { attributes: { roles: held } } : {}) });
    }
  }
  for (const d of duties) {
    const s = stackRoles.find((x) => x.name === d.name);
    objects.push({ class: "foundation.duty", name: d.name, attributes: { displayName: d.displayName, about: d.about, stacks: s?.stacks ?? [] } });
  }
  return { objects, relations, complete };
}

// ── the changes, as plans ───────────────────────────────────────────────

const opt = (args: string[], name: string): string | undefined => {
  const i = args.indexOf(name);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : undefined;
};
const csv = (v: string | undefined): string[] => (v ?? "").split(",").map((s) => s.trim()).filter(Boolean);

export interface Plan {
  method: string;
  path: string;
  body?: Record<string, unknown>;
  says: string;
}

/** The request a change verb makes, checked against what the peer answered;
 *  the peer checks it again when it is applied. */
export function planOf(args: string[], users: User[], roles: Group[]): Plan {
  const name = args[2];
  if (!name || name.startsWith("--")) die(`${args.slice(0, 2).join(" ")} <name>`);
  const mine = new Set(roles.map((g) => g.name));
  const foreign = (gs: string[]): void => {
    const bad = gs.filter((g) => !mine.has(g));
    if (bad.length) die(`${bad.join(", ")}: not this environment's groups (${[...mine].join(", ") || "it has none"})`);
  };
  const u = users.find((x) => x.name === name);
  switch (args[1]) {
    case "add": {
      const displayName = opt(args, "--display-name");
      const email = opt(args, "--email");
      const groups = csv(opt(args, "--groups"));
      if (!displayName || !email || groups.length === 0) die("user add <name> --display-name <name> --email <address> --groups <group>[,<group>]");
      foreign(groups);
      if (u) die(`${name} is already one of this environment's users: user groups ${name} --join … instead`);
      return { method: "POST", path: "users", body: { name, displayName, email, groups }, says: `add ${name} (${displayName}, ${email}) to ${groups.join(", ")}` };
    }
    case "groups": {
      const join = csv(opt(args, "--join"));
      const leave = csv(opt(args, "--leave"));
      if (join.length + leave.length === 0) die(`user groups ${name} --join <group> | --leave <group>`);
      foreign([...join, ...leave]);
      return { method: "POST", path: `users/${encodeURIComponent(name)}/groups`, body: { add: join, remove: leave }, says: `${join.length ? `put ${name} in ${join.join(", ")}` : ""}${join.length && leave.length ? "; " : ""}${leave.length ? `take ${name} out of ${leave.join(", ")}` : ""}` };
    }
    case "modify": {
      if (!u) die(`${name} is not one of this environment's users`);
      if (u.shared) die(`${name} is also in groups that are not this environment's: only their membership here is changed from here (user groups)`);
      const body: Record<string, unknown> = {};
      const dn = opt(args, "--display-name");
      const em = opt(args, "--email");
      if (dn !== undefined) body.displayName = dn;
      if (em !== undefined) body.email = em;
      if (Object.keys(body).length === 0) die(`user modify ${name} --display-name <name> | --email <address>`);
      return { method: "PATCH", path: `users/${encodeURIComponent(name)}`, body, says: `change ${name}: ${Object.entries(body).map(([k, v]) => `${k} ${String(v)}`).join(", ")}` };
    }
    case "remove": {
      if (!u) die(`${name} is not one of this environment's users`);
      if (u.shared) die(`${name} is also in groups that are not this environment's: user groups ${name} --leave ${u.groups.join(",")} instead`);
      return { method: "DELETE", path: `users/${encodeURIComponent(name)}`, says: `remove ${name}` };
    }
  }
  return die(`unknown verb: ${args.join(" ")}`);
}

/** The request a group verb makes. */
export function groupPlanOf(args: string[], env: string, users: User[], roles: Group[]): Plan {
  const name = args[2];
  if (!name || name.startsWith("--")) die(`${args.slice(0, 2).join(" ")} <name>`);
  if (args[1] === "add") {
    const displayName = opt(args, "--display-name");
    if (!displayName) die(`group add ${name} --display-name <name>`);
    if (!name.startsWith(`${env}-`)) die(`${name}: this environment's groups are named ${env}-<name>`);
    if (roles.some((g) => g.name === name)) die(`${name} exists`);
    return { method: "POST", path: "groups", body: { name, displayName }, says: `make the group ${name} (${displayName})` };
  }
  if (!roles.some((g) => g.name === name)) die(`${name} is not one of this environment's groups`);
  if (name === `${env}-admins` || name === `${env}-users`) die(`${name} is the environment's own: it goes with the environment`);
  const inIt = users.filter((u) => u.groups.includes(name)).map((u) => u.name);
  if (inIt.length) die(`${inIt.join(", ")} still in ${name}: user groups <name> --leave ${name} first`);
  return { method: "DELETE", path: `groups/${encodeURIComponent(name)}`, says: `remove the group ${name}` };
}

// ── the verbs ───────────────────────────────────────────────────────────

const table = (rows: string[][]): void => {
  const w = rows[0]?.map((_, i) => Math.max(...rows.map((r) => (r[i] ?? "").length))) ?? [];
  for (const r of rows) info(r.map((c, i) => (i === r.length - 1 ? c : c.padEnd(w[i] + 2))).join(""));
};

// The Environment CMDB on env-control, with the token stackHost gave it (D13).
// A report after an applied verb is a change with the verb and the console's
// job and actor (`change`), so the CMDB does not take it for drift.
async function sendReport(doc: Report, quiet = false, change?: Record<string, unknown>): Promise<boolean> {
  const url = process.env.CMDB_URL ?? "http://127.0.0.1:9098";
  const tokenFile = join(stackDir(), "credentials", "cmdb-token");
  try {
    if (!existsSync(tokenFile)) throw new Error(`no token at ${tokenFile} yet`);
    const token = readFileSync(tokenFile, "utf8").trim();
    const headers = { "Content-Type": "application/json", Authorization: `Bearer ${token}` };
    // What has left the Environment (a person out of its groups, a module
    // removed, a group deleted) is ended, not left live: the objects of its own
    // classes the CMDB still holds that this report no longer names. A
    // placeholder another Stack made is left to its own rules.
    const named = new Set((doc.objects as { class: string; name: string }[]).map((o) => `${o.class}/${o.name}`));
    const gone: unknown[] = [];
    for (const cls of ["foundation.module", "foundation.user", "foundation.role", "foundation.duty"]) {
      const q = await fetch(`${url}/v1/query`, { method: "POST", headers, body: JSON.stringify({ class: cls }), signal: AbortSignal.timeout(15_000) });
      const rows = (((await q.json().catch(() => ({}))) as { data?: { class: string; name: string; attributes?: Record<string, unknown> }[] }).data ?? []);
      for (const o of rows) if (o.class === cls && !named.has(`${o.class}/${o.name}`) && o.attributes?.placeholder !== true) gone.push({ class: o.class, name: o.name, end: true });
    }
    const r = await fetch(`${url}/v1/report`, { method: "POST", headers, body: JSON.stringify({ source: COMPONENT, ...doc, ...(change ?? {}), objects: [...doc.objects, ...gone] }), signal: AbortSignal.timeout(15_000) });
    if (!r.ok) throw new Error(`answered ${r.status}: ${((await r.json().catch(() => ({}))) as { error?: string }).error ?? ""}`);
    if (!quiet) info(`reported ${doc.objects.length} object(s) to the Environment CMDB`);
    return true;
  } catch (e) {
    warn(`the Environment CMDB at ${url} did not take the report (${(e as Error).message}); --json prints it`);
    return false;
  }
}

// After a change: the CMDB has it now, not at the next sweep, so the other
// Stack managers can grant to a new person or group at once. It is reported
// as the change it is, with the verb and the console's job and actor.
async function reportAfterChange(verb: string): Promise<void> {
  try {
    await sendReport(reportOf(read<Module[]>("modules"), read<User[]>("users"), read<Group[]>("roles"), readDuties(), stackRolesOf()), true, changeFields(verb));
  } catch {
    warn("the Environment CMDB has the change at the next sweep");
  }
}

export async function run(args: string[]): Promise<number> {
  if (args.length === 0 || ((args[0] === "--help" || args[0] === "-h") && !args.includes("--json"))) {
    info(renderHelp(HELP));
    return 0;
  }
  const rc = checkArgs(HELP, args);
  if (rc !== undefined) return rc;
  const json = args.includes("--json");

  if (args[0] === "status") {
    const v = callPeer("GET", "environment");
    const doc = { component: COMPONENT, peer: peerUrl(), answers: v.status === 200, environment: (v.data as { name?: string } | undefined)?.name ?? null, groups: ((v.data as { groups?: Group[] } | undefined)?.groups ?? []).map((g) => g.name), error: v.status === 200 ? null : v.error ?? `HTTP ${v.status}` };
    if (json) info(JSON.stringify(doc, null, 2));
    else if (doc.answers) info(`the foundation answers for ${doc.environment}: groups ${doc.groups.join(", ") || "none yet"}`);
    else warn(`the foundation peer at ${doc.peer} did not answer: ${doc.error}`);
    return doc.answers ? 0 : 1;
  }

  if (args[0] === "drift") {
    if (json) info(JSON.stringify(driftDocument({ component: COMPONENT, stack: "foundation" }), null, 2));
    else info("no drift here: the foundation keeps its desired state on the mothership, and checks it there");
    return 0;
  }

  if (args[0] === "module" && args[1] === "list") {
    const ms = read<Module[]>("modules");
    if (json) info(JSON.stringify(ms, null, 2));
    else if (ms.length === 0) info("no modules in this environment");
    else table([["MODULE", "KIND", "STATE", "HEALTH", "BACKUP", "OPEN"], ...ms.map((m) => [m.name, m.kind, m.running, m.health, m.backup, openOf(m)])]);
    return 0;
  }

  if (args[0] === "module" && (args[1] === "show" || args[1] === "sections" || args[1] === "performance")) {
    const name = args[2];
    if (!name || name.startsWith("--") || !MODULE_NAME.test(name)) die(`module ${args[1]} <name>: the name of one of this environment's modules`);
    let path = `modules/${encodeURIComponent(name)}`;
    if (args[1] === "sections") path += "/sections";
    if (args[1] === "performance") {
      const id = opt(args, "--id");
      const range = opt(args, "--range") ?? "24h";
      if (!RANGES.includes(range)) die(`--range ${range}: 24h, 7d, 30d or 90d`);
      path += "/performance";
      if (id !== undefined) {
        if (!OBJECT_ID.test(id)) die(`--id ${id}: not an object id`);
        path += `/${encodeURIComponent(id)}?range=${range}`;
      }
    }
    const a = callPeer("GET", path);
    if (a.status !== 200) die(refusalOf(a, name));
    if (json || args[1] !== "show") {
      info(JSON.stringify(a.data ?? null, null, 2));
      return 0;
    }
    const d = (a.data ?? {}) as { summary?: { kind?: string; badges?: Record<string, string> }; findings?: { gate: string; status: string; text: string }[]; show?: { data?: { description?: string; version?: string } | null } };
    const b = d.summary?.badges ?? {};
    info(`${name}: ${d.summary?.kind ?? "?"}, ${b.run ?? "?"}, health ${b.health ?? "?"}, backup ${b.backup ?? "?"}`);
    if (d.show?.data?.description) info(`  ${d.show.data.description}${d.show.data.version ? ` (version ${d.show.data.version})` : ""}`);
    for (const f of d.findings ?? []) info(`  ${f.status.padEnd(7)} ${f.gate}: ${f.text.replace(/\s+/g, " ")}`);
    return 0;
  }

  if (args[0] === "team" && args[1] === "list") {
    const teams = read<Group[]>("roles").filter((g) => (g.kind ?? "team") === "team" && !/-(admins|users)$/.test(g.name));
    const us = read<User[]>("users");
    const doc = teams.map((t) => ({ name: t.name, displayName: t.displayName, members: us.filter((u) => u.groups.includes(t.name)).map((u) => ({ user: u.name, roles: u.rolesIn?.[t.name] ?? [] })) }));
    if (json) info(JSON.stringify(doc, null, 2));
    else if (doc.length === 0) info("this environment has no teams yet: team add makes one");
    else for (const t of doc) {
      info(`${t.name}${t.displayName ? ` (${t.displayName})` : ""}: ${t.members.length ? "" : "nobody yet"}`);
      for (const m of t.members) info(`  ${m.user}: ${m.roles.length ? m.roles.map(heldWords).join(", ") : "no role"}`);
    }
    return 0;
  }

  if (args[0] === "role" && args[1] === "list") {
    const duties = readDuties();
    const used = stackRolesOf();
    const doc = [
      ...duties.map((d) => ({ name: d.name, displayName: d.displayName, about: d.about, made: true, stacks: used.find((s) => s.name === d.name)?.stacks ?? [], held: d.held })),
      ...used.filter((s) => !duties.some((d) => d.name === s.name)).map((s) => ({ name: s.name, displayName: s.label, about: s.about, made: false, stacks: s.stacks, held: [] })),
    ].sort((a, b) => a.name.localeCompare(b.name));
    if (json) info(JSON.stringify(doc, null, 2));
    else if (doc.length === 0) info("this environment has no roles yet, and no Stack here uses one: role add makes one");
    else for (const r of doc) {
      const where = r.held.map((h) => `${h.user} in ${h.team}${h.for ? ` for ${h.for}` : ""}`);
      const by = r.stacks.length ? `used by ${r.stacks.join(", ")}` : "used by no Stack yet: a label until one says what it may do";
      info(`${r.name}${r.displayName ? ` (${r.displayName})` : ""}: ${r.made ? (where.length ? `held by ${where.join(", ")}` : "held by nobody") : "not made yet"}; ${by}`);
    }
    return 0;
  }

  if (args[0] === "group" && args[1] === "list") {
    const gs = read<Group[]>("roles");
    if (json) info(JSON.stringify(gs, null, 2));
    else if (gs.length === 0) info("this environment has no groups yet: environment-manager reconcile --apply makes them");
    else table([["GROUP", "NAME", "ROLES"], ...gs.map((g) => [g.name, g.displayName ?? "", g.roles.join(", ")])]);
    return 0;
  }

  if (args[0] === "user" && args[1] === "list") {
    const us = read<User[]>("users");
    if (json) info(JSON.stringify(us, null, 2));
    else if (us.length === 0) info("no one is in this environment's groups yet");
    else table([["USER", "NAME", "E-MAIL", "GROUPS"], ...us.map((u) => [u.name, `${u.displayName ?? ""}${u.shared ? " (also elsewhere)" : ""}`.trim(), u.email ?? "", u.groups.join(", ")])]);
    return 0;
  }

  if (args[0] === "report") {
    const doc = reportOf(read<Module[]>("modules"), read<User[]>("users"), read<Group[]>("roles"), readDuties(), stackRolesOf());
    if (json) {
      info(JSON.stringify(doc, null, 2));
      return 0;
    }
    return (await sendReport(doc)) ? 0 : 1;
  }

  if (args[0] === "user" && ["add", "groups", "modify", "remove"].includes(args[1])) {
    const plan = planOf(args, read<User[]>("users"), read<Group[]>("roles"));
    if (!args.includes("--apply")) {
      info(`would ${plan.says}`);
      return 2;
    }
    const a = callPeer(plan.method, plan.path, plan.body);
    const out = (a.data as { output?: string } | undefined)?.output;
    if (a.status !== 200) die(`the foundation did not ${plan.says}: ${a.error ?? `HTTP ${a.status}`}${out ? `\n${out}` : ""}`);
    if (out) info(out.trimEnd());
    info(`done: ${plan.says} (job ${(a.data as { job?: string }).job ?? "?"} on the mothership)`);
    await reportAfterChange(`user ${args[1]}`);
    return 0;
  }

  if (args[0] === "group" && (args[1] === "add" || args[1] === "remove")) {
    const env = (read<{ name: string }>("environment")).name;
    const plan = groupPlanOf(args, env, read<User[]>("users"), read<Group[]>("roles"));
    if (!args.includes("--apply")) {
      info(`would ${plan.says}`);
      return 2;
    }
    const a = callPeer(plan.method, plan.path, plan.body);
    const out = (a.data as { output?: string } | undefined)?.output;
    if (a.status !== 200) die(`the foundation did not ${plan.says}: ${a.error ?? `HTTP ${a.status}`}${out ? `\n${out}` : ""}`);
    info(`done: ${plan.says} (job ${(a.data as { job?: string }).job ?? "?"} on the mothership)`);
    await reportAfterChange(`group ${args[1]}`);
    return 0;
  }

  if (args[0] === "role" && args[1] === "make") {
    const stack = opt(args, "--stack");
    if (!stack) die("role make --stack <stack>");
    const duties = readDuties();
    const used = stackRolesOf().filter((r) => r.stacks.includes(stack));
    if (!used.length) die(`no installed Stack manager of ${stack} names a role`);
    const todo = used.filter((r) => !duties.some((d) => d.name === r.name));
    if (!todo.length) {
      info(`every role ${stack} uses is made: ${used.map((r) => r.name).join(", ")}`);
      return 0;
    }
    if (!args.includes("--apply")) {
      info(`would make ${todo.length} role(s) ${stack} uses:`);
      for (const r of todo) info(`  ${r.name} (${r.label ?? r.name})${r.about ? `: ${r.about}` : ""}`);
      return 2;
    }
    for (const r of todo) {
      const a = callPeer("POST", "duties", { name: r.name, displayName: r.label ?? r.name, about: r.about ?? `A role the ${stack} Stack uses.` });
      const out = (a.data as { output?: string } | undefined)?.output;
      if (a.status !== 200) die(`the foundation did not make the role ${r.name}: ${a.error ?? `HTTP ${a.status}`}${out ? `\n${out}` : ""}`);
      info(`made the role ${r.name} (job ${(a.data as { job?: string }).job ?? "?"} on the mothership)`);
    }
    await reportAfterChange("role make");
    return 0;
  }

  if ((args[0] === "team" && ["add", "remove", "member"].includes(args[1])) || (args[0] === "role" && (args[1] === "add" || args[1] === "remove"))) {
    const env = (read<{ name: string }>("environment")).name;
    const plan = args[0] === "team" ? teamPlanOf(args, env, read<User[]>("users"), read<Group[]>("roles"), readDuties()) : rolePlanOf(args, readDuties());
    if (!args.includes("--apply")) {
      info(`would ${plan.says}`);
      return 2;
    }
    const a = callPeer(plan.method, plan.path, plan.body);
    const out = (a.data as { output?: string } | undefined)?.output;
    if (a.status !== 200) die(`the foundation did not ${plan.says}: ${a.error ?? `HTTP ${a.status}`}${out ? `\n${out}` : ""}`);
    info(`done: ${plan.says} (job ${(a.data as { job?: string }).job ?? "?"} on the mothership)`);
    await reportAfterChange(`${args[0]} ${args[1]}`);
    return 0;
  }

  return die(`unknown verb: ${args.join(" ")}`);
}

/** The request a team verb makes (ADR-057 D5), checked against what the peer
 *  answered; the peer checks it again. */
export function teamPlanOf(args: string[], env: string, users: User[], groups: Group[], duties: Duty[]): Plan {
  const name = args[2];
  if (!name || name.startsWith("--")) die(`${args.slice(0, 2).join(" ")} <team>`);
  const team = groups.find((g) => g.name === name);
  const isTeam = !!team && (team.kind ?? "team") === "team" && name !== `${env}-admins` && name !== `${env}-users`;
  if (args[1] === "add") {
    const displayName = opt(args, "--display-name");
    if (!displayName) die(`team add ${name} --display-name <name>`);
    if (!name.startsWith(`${env}-`)) die(`${name}: this environment's teams are named ${env}-<name>`);
    if (team) die(`${name} exists`);
    return { method: "POST", path: "teams", body: { name, displayName }, says: `make the team ${name} (${displayName})` };
  }
  if (!isTeam) die(`${name} is not one of this environment's teams`);
  if (args[1] === "remove") {
    const inIt = users.filter((u) => u.groups.includes(name)).map((u) => u.name);
    if (inIt.length) die(`${inIt.join(", ")} still in ${name}: team member ${name} <person> --remove first`);
    return { method: "DELETE", path: `teams/${encodeURIComponent(name)}`, says: `remove the team ${name}` };
  }
  const person = args[3];
  if (!person || person.startsWith("--")) die(`team member ${name} <person> --roles <role>[,<role>]|none [--for <name>]`);
  const u = users.find((x) => x.name === person);
  if (args.includes("--remove")) {
    if (!u || !u.groups.includes(name)) die(`${person} is not in ${name}`);
    return { method: "POST", path: `teams/${encodeURIComponent(name)}/members`, body: { user: person, remove: true }, says: `take ${person} out of ${name}, and the roles they hold there` };
  }
  const rv = opt(args, "--roles");
  if (rv === undefined) die(`team member ${name} ${person} --roles <role>[,<role>]|none (or --remove)`);
  const roles = rv === "none" ? [] : csv(rv);
  const part = opt(args, "--for");
  if (part !== undefined && roles.length === 0) die("--for names the part some roles are held for");
  const mine = new Set(duties.map((d) => d.name));
  const unknown = roles.filter((r) => !mine.has(r));
  if (unknown.length) die(`${unknown.join(", ")}: not one of this environment's roles (${[...mine].join(", ") || "it has none yet: role add makes one"})`);
  const words = roles.length ? roles.map((r) => (part ? `${r} for ${part}` : r)).join(", ") : "no role";
  return { method: "POST", path: `teams/${encodeURIComponent(name)}/members`, body: { user: person, roles: rv === "none" ? "none" : roles, ...(part ? { for: part } : {}) },
    says: `${u?.groups.includes(name) ? "make" : "put"} ${person}${u?.groups.includes(name) ? "" : ` in ${name}`} ${u?.groups.includes(name) ? `in ${name} ` : "as "}${words}` };
}

/** The request a role verb makes (ADR-057 D5). */
export function rolePlanOf(args: string[], duties: Duty[]): Plan {
  const name = args[2];
  if (!name || name.startsWith("--") || !/^[a-z0-9][a-z0-9-]{0,40}$/.test(name)) die(`${args.slice(0, 2).join(" ")} <name>: lower-case letters, digits and dashes`);
  const d = duties.find((x) => x.name === name);
  if (args[1] === "add") {
    const displayName = opt(args, "--display-name");
    const about = opt(args, "--about");
    if (!displayName || !about) die(`role add ${name} --display-name <name> --about <sentence>`);
    if (d) die(`${name} exists`);
    return { method: "POST", path: "duties", body: { name, displayName, about }, says: `make the role ${name} (${displayName})` };
  }
  if (!d) die(`${name} is not one of this environment's roles`);
  if (d.held.length) die(`${name} is held by ${[...new Set(d.held.map((h) => `${h.user} in ${h.team}`))].join(", ")}: take it from them first`);
  const users = stackRolesOf().find((s) => s.name === name)?.stacks ?? [];
  return { method: "DELETE", path: `duties/${encodeURIComponent(name)}`, says: `remove the role ${name}${users.length ? ` (used by ${users.join(", ")})` : ""}` };
}

if (require.main === module) {
  void run(process.argv.slice(2)).then(
    (rc) => process.exit(rc),
    (e: Error) => {
      if (!(e instanceof DieError)) console.error(`[Error] ${e.message}`);
      process.exit(1);
    },
  );
}
