// peer.ts — the foundation peer (ADR-054 D14): the mothership's API for an
// Environment's foundation-manager, on its own TLS listener in the site
// console's process. It is not the console's API behind a filter: it has its own
// few routes, each deciding by one Environment alone.
//
// Who calls is known by mutual TLS: a client certificate from the site's
// internal CA (ca-manager), whose DNS name is an env-control instance of the
// site's config (env-control-<env>.<zone>.internal). The Environment is that
// instance's, read from the site's own record, never taken from the request.
//
//   GET  /api/v1/versions                 the API versions this peer serves
//   GET  /api/v1/environment              the Environment, its groups
//   GET  /api/v1/modules                  its modules: kind, VM, state, health, findings (the console's own reads);
//                                         catalogue name, who may sign in, the modules of its own it depends on;
//                                         the open conditions of its objects, as the site's module summary has them
//   GET  /api/v1/users                    the members of its groups, with name, address and state
//   GET  /api/v1/roles                    its groups and the roles they carry
//   GET  /api/v1/modules/<name>           one of its modules as the site console's page reads it: summary and
//                                         badges, what the checks found, its record (no config), its backup
//   GET  /api/v1/modules/<name>/sections  its Overview sections, without their operations
//   GET  /api/v1/modules/<name>/performance        what is measured of it: its object, the web names it publishes
//   GET  /api/v1/modules/<name>/performance/<id>?range=24h|7d|30d|90d   one of those objects' numbers
//   POST /api/v1/users                    {name, displayName, email, groups}: a new user, in its groups
//   POST /api/v1/users/<name>/groups      {add?: [], remove?: []}: in or out of its groups
//   PATCH /api/v1/users/<name>            {displayName?, email?}: a user who is only its own
//   DELETE /api/v1/users/<name>           a user who is only its own
//   POST /api/v1/users/<name>/recovery-link  {validFor?}: a one-time link for a user who is only its own
//                                         to set a password (3 days unless validFor says, 1m to 30d); the
//                                         link is in the answer's `once` alone, never in a job's output
//   POST /api/v1/groups                   {name, displayName}: a group of its own, named <environment>-<name>
//   DELETE /api/v1/groups/<name>          one of its own groups, not <environment>-admins or -users
//   GET  /api/v1/duties                   its roles (ADR-057: a role of the Environment, held on a team
//                                         membership), each with who holds it in which team
//   POST /api/v1/duties                   {name, displayName, about}: a role of its own
//   DELETE /api/v1/duties/<name>          one of its roles nobody holds
//   POST /api/v1/teams                    {name, displayName}: a team, a group of kind team named <environment>-<name>
//   DELETE /api/v1/teams/<name>           one of its teams nobody is in
//   POST /api/v1/teams/<team>/members     {user, roles: [] | "none", for?} puts the user in the team with exactly
//                                         those roles; {user, remove: true} takes them out, and their roles there
//   GET  /api/v1/requests                 what it asked the site for, and where each stands (itsm-manager's records)
//   POST /api/v1/requests                 {module, name, set?, why}: ask the site for a module its definition lets an
//                                         Environment ask for (environmentMayRequest); recorded by itsm-manager, it waits
//                                         for a site administrator. What can never be granted is refused at once.
//
// An Environment's role is a site Role record named <environment>-<role>, with
// its environment; the Environment sees and names it by <role> alone, so two
// Environments may each have a reviewer. A user's rolesIn names it so too (an
// older entry with the prefix is still read).
//
// A change is a site job (jobs.ts): the foundation's own verb, with its
// preview and validation, recorded in the site's Activity as `env:<environment>`,
// with the Environment administrator who asked as the name it gives.

import { TLSSocket } from "tls";
import { Server as HttpsServer, createServer as createHttpsServer } from "https";
import { IncomingMessage, ServerResponse } from "http";
import { existsSync, readFileSync } from "fs";
import { join, basename } from "path";
import { Me, SetupState } from "./access";
import { Jobs } from "./jobs";
import { moduleSummaries, withConditions } from "./badges";
import { ModuleHealth } from "./health";
import { ModuleRow } from "./model";
import { readJsonBody, sendJson } from "./httputil";
import { forEnvironment, readRequests, refusal } from "../../lib/ts/src/requests";
import { Entry } from "./cache";
import { PerfCi, PerfLevelRow, PerfLevels, RANGES, PerfRange } from "../web/src/perftypes";

export const PEER_PORT = 9443;
export const PEER_VERSIONS = [1];

type Rec = Record<string, unknown>;

// ── who is calling ──────────────────────────────────────────────────────

/** The DNS names of a client certificate's subjectAltName ("DNS:a, DNS:b"). */
export function dnsNamesOf(subjectaltname: string | undefined): string[] {
  return (subjectaltname ?? "")
    .split(",")
    .map((s) => s.trim())
    .filter((s) => s.startsWith("DNS:"))
    .map((s) => s.slice(4));
}

/** The Environment of the env-control instance a certificate names, from the
 *  site's config: its host's record must be an env-control instance in that
 *  zone. Null for anything else (a module's certificate, a stale instance). */
export function environmentOfPeer(dnsNames: string[], configDir: string): string | null {
  for (const n of dnsNames) {
    const m = /^([a-z0-9-]+)\.([a-z0-9-]+)\.internal$/.exec(n);
    if (!m) continue;
    const [, host, zone] = m;
    if (host !== "env-control" && !host.startsWith("env-control-")) continue;
    const f = join(configDir, `${host}.json`);
    if (!existsSync(f)) continue;
    let c: Rec;
    try {
      c = JSON.parse(readFileSync(f, "utf8")) as Rec;
    } catch {
      continue;
    }
    const src = String(c.moduleSource ?? c.location ?? "").replace(/\/+$/, "");
    const isEnvControl = basename(src) === "env-control" || host === "env-control";
    const env = typeof c.environment === "string" ? c.environment : "";
    if (!isEnvControl || !env || String(c.status ?? "").toLowerCase() === "archived") continue;
    if ((typeof c.zone0 === "string" ? c.zone0 : "srv") !== zone) continue;
    return env;
  }
  return null;
}

// ── what an Environment may see ─────────────────────────────────────────

export interface IdentityRecords {
  group?: Rec[];
  user?: Rec[];
  role?: Rec[];
}

export interface EnvGroup {
  name: string;
  displayName: string | null;
  roles: string[];
  kind: string; // team (the default), or admins / users: the Environment's own two
}

/** A role held in a team, as the Environment names it. */
export type EnvRoleHeld = string | { role: string; for: string };

export interface EnvDuty {
  name: string; // as the Environment names it, without the <environment>- of its record
  displayName: string | null;
  about: string | null;
  held: { user: string; team: string; for?: string }[];
}

export interface EnvUser {
  name: string;
  groups: string[]; // its groups in this Environment
  shared: boolean; // also in a group that is not this Environment's: changed from here only in its membership of this Environment's groups
  displayName?: string;
  email?: string;
  state?: string;
  rolesIn?: Record<string, EnvRoleHeld[]>; // the roles they hold in each of its teams
}

const strs = (v: unknown): string[] => (Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : []);

export function envGroups(rec: IdentityRecords, env: string): EnvGroup[] {
  return (rec.group ?? [])
    .filter((g) => g.environment === env && typeof g.name === "string")
    .map((g) => ({ name: String(g.name), displayName: typeof g.displayName === "string" ? g.displayName : null, roles: strs(g.roles),
      kind: g.name === `${env}-admins` ? "admins" : g.name === `${env}-users` ? "users" : typeof g.type === "string" ? g.type : "team" }))
    .sort((a, b) => a.name.localeCompare(b.name));
}

export function envUsers(rec: IdentityRecords, env: string): EnvUser[] {
  const mine = new Set(envGroups(rec, env).map((g) => g.name));
  const out: EnvUser[] = [];
  for (const u of rec.user ?? []) {
    if (typeof u.name !== "string") continue;
    const member = strs(u.memberOf);
    const here = member.filter((g) => mine.has(g));
    if (here.length === 0) continue;
    const shared = member.some((g) => !mine.has(g));
    // Who they are is shown for everyone in the Environment's groups; `shared`
    // only limits what may be changed from here (their membership of its groups).
    out.push({
      name: u.name,
      groups: here,
      shared,
      ...(typeof u.displayName === "string" ? { displayName: u.displayName } : {}),
      ...(typeof u.primaryEmail === "string" ? { email: u.primaryEmail } : {}),
      ...(typeof u.state === "string" ? { state: u.state } : {}),
      ...rolesInOf(u, env, mine),
    });
  }
  return out.sort((a, b) => a.name.localeCompare(b.name));
}

/** The short name of one of the Environment's roles: its record is <env>-<role>. */
const shortRole = (env: string, n: string): string => (n.startsWith(`${env}-`) ? n.slice(env.length + 1) : n);

/** A user's roles in this Environment's teams, by the Environment's names; nothing of another's. */
function rolesInOf(u: Rec, env: string, mine: Set<string>): { rolesIn?: Record<string, EnvRoleHeld[]> } {
  const r = u.rolesIn;
  if (!r || typeof r !== "object" || Array.isArray(r)) return {};
  const out: Record<string, EnvRoleHeld[]> = {};
  for (const [team, xs] of Object.entries(r as Rec)) {
    if (!mine.has(team) || !Array.isArray(xs)) continue;
    out[team] = xs.flatMap((x): EnvRoleHeld[] => {
      if (typeof x === "string") return [shortRole(env, x)];
      if (isRec(x) && typeof x.role === "string") return [typeof x.for === "string" ? { role: shortRole(env, x.role), for: x.for } : shortRole(env, x.role)];
      return [];
    });
  }
  return Object.keys(out).length ? { rolesIn: out } : {};
}

/** The Environment's roles (ADR-057 D3), and who holds each in which team. */
export function envDuties(rec: IdentityRecords, env: string): EnvDuty[] {
  const users = envUsers(rec, env);
  return (rec.role ?? [])
    .filter((r) => r.environment === env && typeof r.name === "string")
    .map((r) => {
      const name = shortRole(env, String(r.name));
      const held: EnvDuty["held"] = [];
      for (const u of users) for (const [team, xs] of Object.entries(u.rolesIn ?? {})) for (const x of xs) {
        if (typeof x === "string" ? x === name : x.role === name) held.push({ user: u.name, team, ...(typeof x === "string" ? {} : { for: x.for }) });
      }
      return { name, displayName: typeof r.displayName === "string" ? r.displayName : null, about: typeof r.description === "string" && r.description ? r.description : null, held };
    })
    .sort((a, b) => a.name.localeCompare(b.name));
}

export type ModuleAccess = "everyone" | "groups" | "none";

export interface EnvModule {
  name: string;
  module: string; // its catalogue name: nextcloud, jellyfin …
  kind: string;
  stack: string | null;
  vmname: string | null;
  running: string;
  health: string;
  backup: string;
  access: ModuleAccess; // everyone: its sign-in admits every user of the site; groups: gated; none: no sign-in of the site's
  groups: string[]; // the Environment's groups its sign-in admits (access groups); never another's
  dependsOn: string[]; // the modules of this Environment it depends on or integrates with
  findings: { gate: string; status: string; text: string }[];
  condition: EnvCondition | null; // the conditions of its objects, when the site's CMDB holds any (null: its checks' findings are all there is)
}

// A module's conditions as its Environment is told them: the site console's
// module summary (badges.ts withConditions) without the site's object ids, root
// causes, health rules or who held a condition, which name what the
// Environment cannot open.
export interface EnvConditionIssue {
  label: string; // what it is about: the module's object, by its name
  type: string;
  status: string;
  message: string | null;
  reason: string | null;
  since: string | null;
  acknowledged: boolean;
  maintenance: boolean;
}

export interface EnvCondition {
  status: string; // the worst that counts (as the site's colour)
  acknowledged: boolean; // the colour is only what an acknowledgement silenced
  maintenance: boolean;
  flapping: boolean;
  objects: number; // its objects the site judges
  issues: EnvConditionIssue[];
}

export function conditionForEnvironment(c: unknown): EnvCondition | null {
  if (!isRec(c)) return null;
  const s = (v: unknown): string | null => (typeof v === "string" ? v : null);
  return {
    status: s(c.status) ?? "unknown",
    acknowledged: c.acknowledged === true,
    maintenance: c.maintenance === true,
    flapping: c.flapping === true,
    objects: typeof c.objects === "number" ? c.objects : 0,
    issues: (Array.isArray(c.issues) ? c.issues : []).filter(isRec).map((i) => ({
      label: s(i.label) ?? "",
      type: s(i.type) ?? "",
      status: s(i.status) ?? "unknown",
      message: s(i.message),
      reason: s(i.reason),
      since: s(i.since),
      acknowledged: i.acknowledged === true,
      maintenance: i.maintenance === true,
    })),
  };
}

const isRec = (v: unknown): v is Rec => typeof v === "object" && v !== null && !Array.isArray(v);

/** The site's own record of each module (config/<name>.json); one that is
 *  missing or unreadable is an empty record. */
export function moduleRecords(configDir: string, names: string[]): Record<string, Rec> {
  const out: Record<string, Rec> = {};
  for (const n of names) {
    try {
      const c = JSON.parse(readFileSync(join(configDir, `${n}.json`), "utf8")) as unknown;
      out[n] = isRec(c) ? c : {};
    } catch {
      out[n] = {};
    }
  }
  return out;
}

/** A module's catalogue name: its source directory's, else its own name. */
export function catalogueNameOf(name: string, rec: Rec | undefined): string {
  const src = String(rec?.moduleSource ?? rec?.location ?? "").replace(/\/+$/, "");
  return src ? basename(src) : name;
}

/** Who may sign in to a module, as identity's services bind it: none without
 *  identity:accessControl or identity:identity; the groups of gateGroups when
 *  set (`{environment}` is the module's Environment); every user of the site
 *  (Authentik's `users`) when not. */
export function accessOf(rec: Rec, env: string): { access: ModuleAccess; gate: string[] } {
  const services = [...strs(rec.dependsOn), ...strs(rec.integratesWith)];
  if (!services.some((s) => s === "identity:accessControl" || s === "identity:identity")) return { access: "none", gate: [] };
  const cfg = isRec(rec.config) ? rec.config : {};
  const of = (k: string): string[] => (isRec(cfg[k]) ? strs((cfg[k] as Rec).gateGroups) : []);
  const gate = [...new Set([...strs(rec.gateGroups), ...of("identity:accessControl"), ...of("identity:identity")].map((g) => g.replace(/\{environment\}/g, env)))];
  return gate.length ? { access: "groups", gate } : { access: "everyone", gate: [] };
}

/** The instance a dependency (`<module>:<service>`) means for a module of
 *  `env`, as module-manager resolves it (resolveProviderModule): the
 *  Environment's own <module>-<env>, else <module>, else the first instance of
 *  that catalogue module. */
export function providerOf(dep: string, env: string, names: Set<string>, catalogueOf: (n: string) => string): string | null {
  const m = dep.split(":")[0];
  if (!m) return null;
  if (names.has(`${m}-${env}`)) return `${m}-${env}`;
  if (names.has(m)) return m;
  const alias = m === "network" ? "firewall" : m === "firewall" ? "network" : "";
  if (alias && names.has(alias)) return alias;
  return [...names].filter((n) => !n.startsWith(`${m}-`)).sort().find((n) => catalogueOf(n) === m) ?? null;
}

/** Its modules, as the site console's Modules page summarises them (badges.ts),
 *  with what the site's records say of each: its catalogue name, who may sign
 *  in (only the Environment's own groups are named), and the modules of this
 *  same Environment it depends on or integrates with. */
export function envModules(rows: ModuleRow[], env: string, health: Parameters<typeof moduleSummaries>[1], backup: Parameters<typeof moduleSummaries>[2], records: Record<string, Rec> = {}, envGroupNames: string[] = [], conditions: Map<string, ModuleHealth> = new Map()): EnvModule[] {
  const mine = rows.filter((m) => m.environment === env);
  const mineNames = new Set(mine.map((m) => m.name));
  const all = new Set(rows.map((m) => m.name));
  const catalogueOf = (n: string): string => catalogueNameOf(n, records[n]);
  const groups = new Set(envGroupNames);
  // The health badge from its conditions where the site has them, as on the site's Modules page.
  return withConditions(moduleSummaries(mine, health, backup), conditions)
    .map((s) => {
      const rec = records[s.name] ?? {};
      const { access, gate } = accessOf(rec, env);
      const deps = new Set<string>();
      for (const d of [...strs(rec.dependsOn), ...strs(rec.integratesWith)]) {
        const p = providerOf(d, env, all, catalogueOf);
        if (p && p !== s.name && mineNames.has(p)) deps.add(p);
      }
      return {
        name: s.name,
        module: catalogueOf(s.name),
        kind: s.kind,
        stack: s.stack,
        vmname: s.vmname,
        running: s.badges.run,
        health: s.badges.health,
        backup: s.badges.backup,
        access,
        groups: gate.filter((g) => groups.has(g)).sort(),
        dependsOn: [...deps].sort(),
        findings: s.findings.map((f) => ({ gate: f.gate, status: f.status, text: f.text })),
        condition: conditionForEnvironment(s.condition),
      };
    })
    .sort((a, b) => a.name.localeCompare(b.name));
}

// ── what an Environment may change ──────────────────────────────────────

export type Change = { ok: true; argv: string[]; confirm?: string } | { ok: false; status: number; error: string };

const USER_NAME = /^[a-z0-9][a-z0-9._-]{0,63}$/;
const EMAIL = /^[^\s@<>"]+@[^\s@<>"]+\.[^\s@<>"]+$/;
const TEXT = /^[^\x00-\x1f]{1,120}$/;

const refuse = (status: number, error: string): Change => ({ ok: false, status, error });

/** A new user, made in this Environment's groups only. */
export function addUser(rec: IdentityRecords, env: string, body: Rec): Change {
  const name = String(body.name ?? "");
  const displayName = String(body.displayName ?? "");
  const email = String(body.email ?? "");
  const groups = strs(body.groups);
  if (!USER_NAME.test(name)) return refuse(400, "name: lower-case letters, digits, dots, dashes and underscores");
  if (!TEXT.test(displayName)) return refuse(400, "displayName: a name, up to 120 characters");
  if (!EMAIL.test(email)) return refuse(400, "email: an address");
  const mine = new Set(envGroups(rec, env).map((g) => g.name));
  if (groups.length === 0) return refuse(400, `groups: one or more of ${env}'s groups (${[...mine].join(", ") || "it has none"})`);
  const foreign = groups.filter((g) => !mine.has(g));
  if (foreign.length) return refuse(403, `${foreign.join(", ")}: not ${env}'s groups`);
  if ((rec.user ?? []).some((u) => u.name === name)) return refuse(409, `a user ${name} exists: put them in one of ${env}'s groups instead`);
  return { ok: true, argv: ["identity-manager", "user", "add", name, "--displayName", displayName, "--email", email, "--memberOf", groups.join(","), "--state", "active"] };
}

function userOf(rec: IdentityRecords, env: string, name: string): EnvUser | null {
  return envUsers(rec, env).find((u) => u.name === name) ?? null;
}

/** In or out of this Environment's groups; any user may be put in, only its
 *  own groups are touched. */
export function changeGroups(rec: IdentityRecords, env: string, name: string, body: Rec): Change {
  if (!USER_NAME.test(name)) return refuse(400, "not a user name");
  const exists = (rec.user ?? []).find((u) => u.name === name);
  if (!exists) return refuse(404, `no user ${name}`);
  const mine = new Set(envGroups(rec, env).map((g) => g.name));
  const add = strs(body.add);
  const remove = strs(body.remove);
  if (add.length + remove.length === 0) return refuse(400, "add or remove: one or more of the Environment's groups");
  const foreign = [...add, ...remove].filter((g) => !mine.has(g));
  if (foreign.length) return refuse(403, `${foreign.join(", ")}: not ${env}'s groups`);
  const member = new Set(strs(exists.memberOf));
  const argv = ["identity-manager", "user", "modify", name];
  const toAdd = add.filter((g) => !member.has(g));
  const toRemove = remove.filter((g) => member.has(g));
  if (toAdd.length) argv.push("--add-memberOf", toAdd.join(","));
  if (toRemove.length) argv.push("--remove-memberOf", toRemove.join(","));
  if (argv.length === 4) return refuse(409, `${name} is already as asked`);
  return { ok: true, argv };
}

/** A user's own fields: only one who is this Environment's alone. */
export function modifyUser(rec: IdentityRecords, env: string, name: string, body: Rec): Change {
  const u = userOf(rec, env, name);
  if (!u) return refuse(404, `${name} is not one of ${env}'s users`);
  if (u.shared) return refuse(403, `${name} is also in groups that are not ${env}'s: changed only where all their groups are`);
  const argv = ["identity-manager", "user", "modify", name];
  if (body.displayName !== undefined) {
    if (!TEXT.test(String(body.displayName))) return refuse(400, "displayName: a name, up to 120 characters");
    argv.push("--displayName", String(body.displayName));
  }
  if (body.email !== undefined) {
    if (!EMAIL.test(String(body.email))) return refuse(400, "email: an address");
    argv.push("--email", String(body.email));
  }
  if (argv.length === 4) return refuse(400, "displayName or email");
  return { ok: true, argv };
}

const GROUP_TAIL = /^[a-z0-9][a-z0-9-]{0,40}$/;

/** The organization that owns the Environment, from its record. */
export function ownerOrgOf(configDir: string, env: string): string {
  try {
    const e = JSON.parse(readFileSync(join(configDir, "environments", `${env}.json`), "utf8")) as Rec;
    return typeof e.ownerOrg === "string" ? e.ownerOrg : "";
  } catch {
    return "";
  }
}

/** A group of the Environment's own: named <env>-<name>, owned by its
 *  organization, naming it in its record. */
export function addGroup(rec: IdentityRecords, env: string, ownerOrg: string, body: Rec): Change {
  const name = String(body.name ?? "");
  const displayName = String(body.displayName ?? "");
  if (!name.startsWith(`${env}-`) || !GROUP_TAIL.test(name.slice(env.length + 1))) return refuse(400, `name: ${env}-<name>, lower-case letters, digits and dashes`);
  if (!TEXT.test(displayName)) return refuse(400, "displayName: a name, up to 120 characters");
  if (!ownerOrg) return refuse(409, `${env} has no owning organization: its groups cannot be made`);
  if ((rec.group ?? []).some((g) => g.name === name)) return refuse(409, `a group ${name} exists`);
  return { ok: true, argv: ["identity-manager", "group", "add", name, "--ownerOrg", ownerOrg, "--environment", env, "--displayName", displayName] };
}

/** Removing one of its own groups: never <env>-admins or <env>-users, which
 *  the Environment itself has (environment-manager); identity refuses one
 *  someone is still in. */
export function removeGroup(rec: IdentityRecords, env: string, name: string): Change {
  const g = envGroups(rec, env).find((x) => x.name === name);
  if (!g) return refuse(404, `${name} is not one of ${env}'s groups`);
  if (name === `${env}-admins` || name === `${env}-users`) return refuse(409, `${name} is the Environment's own: it goes with the Environment`);
  if ((rec.user ?? []).some((u) => strs(u.memberOf).includes(name))) return refuse(409, `someone is still in ${name}: take them out first`);
  return { ok: true, argv: ["identity-manager", "group", "delete", name], confirm: name };
}

const VALID_FOR = /^[1-9][0-9]{0,4}[mhdw]$/;

/** A one-time link to set a password (identity-manager's reset-password
 *  --link): only for a user who is this Environment's alone, never for one
 *  who is also in another Environment's or a site group. identity-manager
 *  checks the length (one minute to 30 days). */
export function recoveryLink(rec: IdentityRecords, env: string, name: string, body: Rec): Change {
  const u = userOf(rec, env, name);
  if (!u) return refuse(404, `${name} is not one of ${env}'s users`);
  if (u.shared) return refuse(403, `${name} is also in groups that are not ${env}'s: only the site's administrator sends them a link`);
  if ((u.state ?? "active") !== "active") return refuse(409, `${name} is ${u.state}: a link would not let them in`);
  const argv = ["identity-manager", "user", "reset-password", name, "--link", "--once"];
  if (body.validFor !== undefined) {
    if (typeof body.validFor !== "string" || !VALID_FOR.test(body.validFor)) return refuse(400, "validFor: a length such as 3d, 12h or 90m");
    argv.push("--valid-for", body.validFor);
  }
  return { ok: true, argv };
}

/** Removing a user: only one who is this Environment's alone; one in other
 *  groups too is taken out of this Environment's groups instead. */
export function removeUser(rec: IdentityRecords, env: string, name: string): Change {
  const u = userOf(rec, env, name);
  if (!u) return refuse(404, `${name} is not one of ${env}'s users`);
  if (u.shared) return refuse(409, `${name} is also in groups that are not ${env}'s: take them out of ${env}'s groups instead`);
  return { ok: true, argv: ["identity-manager", "user", "delete", name], confirm: name };
}

const ROLE_NAME = /^[a-z0-9][a-z0-9-]{0,40}$/;
const PART = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;

/** A role of the Environment's own (ADR-057 D3): the record <env>-<name>. */
export function addDuty(rec: IdentityRecords, env: string, body: Rec): Change {
  const name = String(body.name ?? "");
  const displayName = String(body.displayName ?? "");
  const about = body.about === undefined ? "" : String(body.about);
  if (!ROLE_NAME.test(name)) return refuse(400, "name: lower-case letters, digits and dashes");
  if (!TEXT.test(displayName)) return refuse(400, "displayName: a name, up to 120 characters");
  if (about && !/^[^\x00-\x1f]{1,300}$/.test(about)) return refuse(400, "about: a sentence, up to 300 characters");
  if (envDuties(rec, env).some((d) => d.name === name)) return refuse(409, `${env} has a role ${name}`);
  const full = `${env}-${name}`;
  if ((rec.role ?? []).some((r) => r.name === full)) return refuse(409, `the site has a role ${full} that is not ${env}'s`);
  return { ok: true, argv: ["identity-manager", "role", "add", full, "--displayName", displayName, "--environment", env, ...(about ? ["--description", about] : [])] };
}

/** One of its roles, once nobody holds it. */
export function removeDuty(rec: IdentityRecords, env: string, name: string): Change {
  const d = envDuties(rec, env).find((x) => x.name === name);
  if (!d) return refuse(404, `${name} is not one of ${env}'s roles`);
  if (d.held.length) return refuse(409, `${name} is held by ${[...new Set(d.held.map((h) => `${h.user} in ${h.team}`))].join(", ")}: take it from them first`);
  return { ok: true, argv: ["identity-manager", "role", "delete", `${env}-${name}`], confirm: name };
}

/** A team of the Environment: a group of kind team, named <env>-<name>. */
export function addTeam(rec: IdentityRecords, env: string, ownerOrg: string, body: Rec): Change {
  const c = addGroup(rec, env, ownerOrg, body);
  return c.ok ? { ok: true, argv: [...c.argv, "--type", "team"] } : c;
}

/** A module asked of the site (itsm-manager's queue): refused at once when it
 *  can never be granted, by the same checks itsm-manager makes; otherwise
 *  recorded as waiting for a site administrator. The Environment is the
 *  peer's, never the body's. */
export function requestModule(configDir: string, env: string, actor: string | null, body: Rec): Change {
  const module = typeof body.module === "string" ? body.module : "";
  const name = typeof body.name === "string" ? body.name : "";
  const why = typeof body.why === "string" ? body.why : "";
  if (!/^[a-z][a-z0-9-]{0,40}$/.test(module)) return refuse(400, "module: a module's catalogue name");
  const set: Record<string, string> = {};
  if (body.set !== undefined) {
    if (!isRec(body.set)) return refuse(400, "set: an object of fields and values");
    for (const [k, v] of Object.entries(body.set)) {
      if (typeof v !== "string") return refuse(400, `set.${k}: a value`);
      set[k] = v;
    }
  }
  const no = refusal(configDir, { environment: env, module, instance: name, set, why });
  if (no) return refuse(/already|asked for|a name of the Environment/.test(no) ? 409 : /no such module/.test(no) ? 404 : /not a module|not a field|the most/.test(no) ? 403 : 400, no);
  const argv = ["itsm-manager", "request", "add", module, "--environment", env, "--name", name, ...Object.entries(set).flatMap(([k, v]) => ["--set", `${k}=${v}`]), "--why", why];
  return { ok: true, argv: actor ? [...argv, "--by", actor] : argv };
}

/** One of its teams, once nobody is in it; never the Environment's own two. */
export function removeTeam(rec: IdentityRecords, env: string, name: string): Change {
  const g = envGroups(rec, env).find((x) => x.name === name);
  if (!g || g.kind !== "team") return refuse(404, `${name} is not one of ${env}'s teams`);
  return removeGroup(rec, env, name);
}

/** A person in one of its teams with exactly the roles given (ADR-057 D5);
 *  or out of it. Only the Environment's own roles: a site role is refused. */
export function teamMember(rec: IdentityRecords, env: string, team: string, body: Rec): Change {
  const g = envGroups(rec, env).find((x) => x.name === team);
  if (!g || g.kind !== "team") return refuse(404, `${team} is not one of ${env}'s teams`);
  const user = String(body.user ?? "");
  if (!USER_NAME.test(user)) return refuse(400, "user: a user name");
  const u = (rec.user ?? []).find((x) => x.name === user);
  if (!u) return refuse(404, `no user ${user}`);
  const inTeam = strs(u.memberOf).includes(team);
  if (body.remove === true) {
    if (!inTeam) return refuse(409, `${user} is not in ${team}`);
    return { ok: true, argv: ["identity-manager", "user", "modify", user, "--remove-memberOf", team] };
  }
  const roles = body.roles === "none" ? [] : strs(body.roles);
  if (body.roles !== "none" && !Array.isArray(body.roles)) return refuse(400, `roles: a list of ${env}'s roles, or "none"`);
  const part = body.for === undefined || body.for === null || body.for === "" ? null : String(body.for);
  if (part !== null && !PART.test(part)) return refuse(400, "for: a name (a project, a part of the team's work)");
  if (part !== null && roles.length === 0) return refuse(400, "for: names the part some roles are held for");
  const duties = new Set(envDuties(rec, env).map((d) => d.name));
  const site = roles.filter((r) => !duties.has(r));
  if (site.length) {
    const theSite = site.filter((r) => (rec.role ?? []).some((x) => x.name === r && !x.environment));
    if (theSite.length) return refuse(403, `${theSite.join(", ")}: a role of the site, never given from an environment`);
    return refuse(404, `${site.join(", ")}: not ${env}'s roles (role add makes one)`);
  }
  // Named as the Environment names them; the site resolves them in the team's Environment.
  const spec = `${team}=${roles.map((r) => `${r}${part ? `@${part}` : ""}`).join(",")}`;
  return { ok: true, argv: ["identity-manager", "user", "modify", user, ...(inTeam ? [] : ["--add-memberOf", team]), "--add-rolesIn", spec] };
}

// ── what an Environment may see of one of its modules ───────────────────
//
// The site console's own answers (server.ts moduleDetail, moduleSectionsDetail;
// perf.ts), with what is the site's alone left out: the module's config and
// where its source is, the site's jobs and activity, every operation, the
// managers' names, links into the site's views, and anything that names
// another module than the Environment's own.

// What About shows of a module's record; never its config, source or placement.
export const SHOW_FIELDS = ["displayName", "description", "version", "appVersion", "releaseDate", "status", "maintainer", "installTime", "updateTime", "kind", "vmname", "environment", "stack"];
const POLICY_FIELDS = ["enabled", "optedIn", "inPbsJob", "schedule", "retention", "residency", "target", "offsite"];

const pick = (r: unknown, keys: string[]): Rec => {
  const out: Rec = {};
  if (!isRec(r)) return out;
  for (const k of keys) if (r[k] !== undefined) out[k] = r[k];
  return out;
};

/** The module's page document for its Environment: summary (its conditions as
 *  conditionForEnvironment tells them), findings, its
 *  record's description (SHOW_FIELDS), its backup policy and PBS coverage. */
export function moduleForEnvironment(doc: Rec): Rec {
  const show = isRec(doc.show) ? doc.show : {};
  const backup = isRec(doc.backup) ? doc.backup : null;
  const bdata = backup && isRec(backup.data) ? backup.data : {};
  const cov = isRec(bdata.coverage) ? bdata.coverage : {};
  const summary = isRec(doc.summary) ? { ...doc.summary, condition: doc.summary.condition === undefined ? undefined : conditionForEnvironment(doc.summary.condition) ?? undefined } : null;
  return {
    summary,
    findings: Array.isArray(doc.findings) ? doc.findings : [],
    show: { data: show.data === null || show.data === undefined ? null : pick(show.data, SHOW_FIELDS), at: show.at ?? null, error: show.error ?? null },
    backup: backup
      ? {
          data: {
            policy: pick(bdata.policy, POLICY_FIELDS),
            coverage: {
              ...pick(cov, ["reachable", "error"]),
              ...(Array.isArray(cov.jobs) ? { jobs: cov.jobs.map((j) => pick(j, ["jobId", "how", "storage", "schedule", "enabled"])) } : {}),
            },
          },
          at: backup.at ?? null,
          error: backup.error ?? null,
        }
      : null,
  };
}

/** Its Overview sections for its Environment: no operations, no Operate, no
 *  manager's name as a source, and a value that names a module only as a link
 *  when that module is one of the Environment's own. */
export function sectionsForEnvironment(sections: unknown, own: Set<string>): Rec[] {
  if (!Array.isArray(sections)) return [];
  const plainUnlessOwn = (v: unknown, format: unknown): Rec => (format === "module" && !own.has(String(v)) ? {} : format !== undefined ? { format } : {});
  const block = (b: Rec): Rec => {
    if (b.kind === "kv" && Array.isArray(b.rows)) return { ...b, rows: (b.rows as Rec[]).map(({ format, ...r }) => ({ ...r, ...plainUnlessOwn(r.value, format) })) };
    if (b.kind === "table" && Array.isArray(b.columns) && Array.isArray(b.rows)) {
      const cols = b.columns as Rec[];
      const linkCols = cols.filter((c) => c.format === "module").map((c) => String(c.key));
      if (linkCols.length === 0) return b;
      // A column of module links stays one only when every value in it is the Environment's own.
      const keep = new Set(linkCols.filter((k) => (b.rows as Rec[]).every((r) => r[k] === null || r[k] === undefined || r[k] === "" || own.has(String(r[k])))));
      return { ...b, columns: cols.map(({ format, ...c }) => ({ ...c, ...(format === "module" && !keep.has(String(c.key)) ? {} : format !== undefined ? { format } : {}) })) };
    }
    return b;
  };
  return sections
    .filter((x): x is Rec => isRec(x) && x.id !== "operate")
    .map((x) => ({ ...x, source: null, operations: [], operationErrors: [], blocks: Array.isArray(x.blocks) ? (x.blocks as unknown[]).filter(isRec).map(block) : [] }));
}

/** The objects of a module whose numbers its Environment may read: its own
 *  VM, container or machine, and each web name it publishes. */
export function measuredIdsOf(row: Pick<PerfLevelRow, "ciId" | "routes"> | null): Set<string> {
  return new Set([...(row?.ciId ? [row.ciId] : []), ...(row?.routes ?? []).map((r) => r.id)]);
}

/** One object's numbers for its Environment: no links into the site's views,
 *  a root cause only when it is the module's own, no name of who raised it. */
export function perfForEnvironment(ci: PerfCi, own: Set<string>): PerfCi {
  const root = ci.links.rootCause && own.has(ci.links.rootCause.id) ? ci.links.rootCause : null;
  return { ...ci, level: { ...ci.level, by: null }, links: { grafana: null, traces: null, rootCause: root } };
}

const PEER_OBJECT_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const isRange = (s: string | null): s is PerfRange => s !== null && (RANGES as string[]).includes(s);

// ── the server ──────────────────────────────────────────────────────────

export interface PeerConfig {
  configDir: string;
  key: string; // its own certificate's key and chain (ca-manager)
  cert: string;
  ca: string; // the CA a caller's certificate must come from: the internal CA alone
  log: (line: string) => void;
}

export interface PeerReads {
  identity: () => Promise<IdentityRecords>;
  refreshIdentity: () => Promise<void>;
  // conditions: the worst condition per module (health.ts moduleHealth); absent: the site's CMDB holds none.
  modules: () => Promise<{ rows: ModuleRow[]; health: Parameters<typeof moduleSummaries>[1]; backup: Parameters<typeof moduleSummaries>[2]; conditions?: Map<string, ModuleHealth> }>;
  // The site console's own module reads (server.ts, perf.ts); absent: not served.
  moduleDetail?: (name: string) => Promise<{ status: number; body: Rec }>;
  moduleSections?: (name: string) => Promise<{ status: number; body: Rec }>;
  perfLevels?: () => Promise<Entry<PerfLevels>>;
  perfCi?: (id: string, range: PerfRange) => Promise<Entry<PerfCi>>;
}

const PEER_SETUP: SetupState = { active: false, tokenPresent: false, identityInstalled: true };
const DONE_WAIT_MS = 10 * 60_000;

export class FoundationPeer {
  private server: HttpsServer | null = null;

  constructor(
    private readonly cfg: PeerConfig,
    private readonly reads: PeerReads,
    private readonly jobs: Jobs | null,
    private readonly sleep: (ms: number) => Promise<void> = (ms) => new Promise((r) => setTimeout(r, ms)),
  ) {}

  listen(host: string, port: number): Promise<HttpsServer> {
    return new Promise((resolve, reject) => {
      const s = createHttpsServer(
        {
          key: readFileSync(this.cfg.key),
          cert: readFileSync(this.cfg.cert),
          ca: readFileSync(this.cfg.ca),
          requestCert: true,
          rejectUnauthorized: true,
          minVersion: "TLSv1.2",
        },
        (req, res) => void this.handle(req, res),
      );
      s.on("tlsClientError", (e) => this.cfg.log(`peer: a TLS handshake refused: ${e.message}`));
      s.on("error", reject);
      s.listen(port, host, () => {
        this.server = s;
        resolve(s);
      });
    });
  }

  close(): void {
    this.server?.close();
  }

  /** The Environment of the connection's verified client certificate, or null. */
  environmentOf(req: IncomingMessage): string | null {
    const sock = req.socket as TLSSocket;
    if (!sock.authorized) return null;
    const c = sock.getPeerCertificate();
    return environmentOfPeer(dnsNamesOf(c?.subjectaltname), this.cfg.configDir);
  }

  async handle(req: IncomingMessage, res: ServerResponse, env: string | null = this.environmentOf(req)): Promise<void> {
    const url = new URL(req.url ?? "/", "https://peer.invalid");
    const method = req.method ?? "GET";
    try {
      if (!env) return sendJson(res, 403, { error: "no Environment's control plane: a client certificate of an env-control instance is needed" });
      const parts = url.pathname.replace(/\/+$/, "").split("/").slice(1).map((p) => decodeURIComponent(p));
      if (parts[0] !== "api") return sendJson(res, 404, { error: "the peer's API is under /api/v<version>/" });
      if (parts[1] === "versions" || (parts[1] === "v1" && parts[2] === "versions")) return sendJson(res, 200, { data: { versions: PEER_VERSIONS } });
      if (parts[1] !== "v1") return sendJson(res, 404, { error: `API ${parts[1]} is not served; versions: ${PEER_VERSIONS.map((v) => `v${v}`).join(", ")}` });
      const [, , what, name, sub] = parts;
      const actor = typeof req.headers["x-tappaas-actor"] === "string" ? String(req.headers["x-tappaas-actor"]).slice(0, 64) : null;
      if (method === "GET") {
        if (what === "environment" && !name) {
          const rec = await this.reads.identity();
          return sendJson(res, 200, { data: { name: env, groups: envGroups(rec, env) } });
        }
        if (what === "users" && !name) return sendJson(res, 200, { data: envUsers(await this.reads.identity(), env) });
        if (what === "roles" && !name) return sendJson(res, 200, { data: envGroups(await this.reads.identity(), env) });
        if (what === "duties" && !name) return sendJson(res, 200, { data: envDuties(await this.reads.identity(), env) });
        if (what === "modules" && !name) {
          const [m, rec] = await Promise.all([this.reads.modules(), this.reads.identity()]);
          const records = moduleRecords(this.cfg.configDir, m.rows.map((r) => r.name));
          return sendJson(res, 200, { data: envModules(m.rows, env, m.health, m.backup, records, envGroups(rec, env).map((g) => g.name), m.conditions) });
        }
        if (what === "modules" && name) return await this.module(res, env, name, sub, parts[5], parts.length, url);
        if (what === "requests" && !name) return sendJson(res, 200, { data: readRequests(this.cfg.configDir).filter((r) => r.environment === env).map(forEnvironment) });
        return sendJson(res, 404, { error: `GET /api/v1/${what ?? ""}: environment | modules | users | roles | duties | requests` });
      }
      if (what === "requests") {
        if (method !== "POST" || name) return sendJson(res, 405, { error: `${method} ${url.pathname}` });
        const change = requestModule(this.cfg.configDir, env, actor, await readJsonBody(req));
        if (!change.ok) return sendJson(res, change.status, { error: change.error });
        return await this.run(res, env, actor, change);
      }
      if (!["users", "groups", "teams", "duties"].includes(what ?? "")) return sendJson(res, 404, { error: "a change is to /api/v1/users, groups, teams, duties or requests" });
      const rec = await this.reads.identity();
      let change: Change;
      if (what === "teams" || what === "duties") {
        if (what === "teams" && method === "POST" && !name) change = addTeam(rec, env, ownerOrgOf(this.cfg.configDir, env), await readJsonBody(req));
        else if (what === "teams" && method === "DELETE" && name && !sub) change = removeTeam(rec, env, name);
        else if (what === "teams" && method === "POST" && name && sub === "members") change = teamMember(rec, env, name, await readJsonBody(req));
        else if (what === "duties" && method === "POST" && !name) change = addDuty(rec, env, await readJsonBody(req));
        else if (what === "duties" && method === "DELETE" && name && !sub) change = removeDuty(rec, env, name);
        else return sendJson(res, 405, { error: `${method} ${url.pathname}` });
        if (!change.ok) return sendJson(res, change.status, { error: change.error });
        return await this.run(res, env, actor, change);
      }
      if (what === "groups") {
        if (method === "POST" && !name) change = addGroup(rec, env, ownerOrgOf(this.cfg.configDir, env), await readJsonBody(req));
        else if (method === "DELETE" && name && !sub) change = removeGroup(rec, env, name);
        else return sendJson(res, 405, { error: `${method} ${url.pathname}` });
        if (!change.ok) return sendJson(res, change.status, { error: change.error });
        return await this.run(res, env, actor, change);
      }
      if (method === "POST" && !name) change = addUser(rec, env, await readJsonBody(req));
      else if (method === "POST" && name && sub === "groups") change = changeGroups(rec, env, name, await readJsonBody(req));
      else if (method === "POST" && name && sub === "recovery-link") change = recoveryLink(rec, env, name, await readJsonBody(req));
      else if (method === "PATCH" && name && !sub) change = modifyUser(rec, env, name, await readJsonBody(req));
      else if (method === "DELETE" && name && !sub) change = removeUser(rec, env, name);
      else return sendJson(res, 405, { error: `${method} ${url.pathname}` });
      if (!change.ok) return sendJson(res, change.status, { error: change.error });
      return await this.run(res, env, actor, change);
    } catch (e) {
      this.cfg.log(`peer ${env ?? "?"} ${method} ${url.pathname}: ${(e as Error).message}`);
      if (!res.headersSent) sendJson(res, 500, { error: (e as Error).message });
    }
  }

  // One of its modules: refused as unknown (404) when it is not the
  // Environment's, whatever the site has; a performance object only of its own.
  private async module(res: ServerResponse, env: string, name: string, sub: string | undefined, id: string | undefined, depth: number, url: URL): Promise<void> {
    const m = await this.reads.modules();
    const own = new Set(m.rows.filter((r) => r.environment === env).map((r) => r.name));
    if (!own.has(name)) return sendJson(res, 404, { error: `no module ${name} in ${env}` });
    const r = this.reads;
    const failed = (status: number, body: Rec): void => sendJson(res, status, { error: typeof body.error === "string" ? body.error : `HTTP ${status}` });
    if (depth === 4) {
      if (!r.moduleDetail) return sendJson(res, 503, { error: "this site does not answer for a module's page" });
      const d = await r.moduleDetail(name);
      if (d.status !== 200) return failed(d.status, d.body);
      if (!isRec(d.body.data)) return sendJson(res, 502, { error: typeof d.body.error === "string" ? d.body.error : `the site has not read ${name} yet` });
      return sendJson(res, 200, { data: moduleForEnvironment(d.body.data), at: d.body.at ?? null, error: d.body.error ?? null });
    }
    if (depth === 5 && sub === "sections") {
      if (!r.moduleSections) return sendJson(res, 503, { error: "this site does not answer for a module's sections" });
      const d = await r.moduleSections(name);
      if (d.status !== 200) return failed(d.status, d.body);
      return sendJson(res, 200, { data: sectionsForEnvironment(d.body.data, own), at: d.body.at ?? null, error: d.body.error ?? null });
    }
    if (sub === "performance" && (depth === 5 || depth === 6)) {
      if (!r.perfLevels || !r.perfCi) return sendJson(res, 503, { error: "this site reads no performance data" });
      const lv = await r.perfLevels();
      if (!lv.value) return sendJson(res, 502, { error: lv.error ?? "the site has not read its performance levels yet" });
      const row = lv.value.rows.find((x) => x.scope === "module" && x.name === name) ?? null;
      if (depth === 5) return sendJson(res, 200, { data: row, at: lv.at === null ? null : new Date(lv.at).toISOString(), error: lv.error });
      if (!id || !PEER_OBJECT_ID.test(id)) return sendJson(res, 400, { error: "not an object id" });
      const ids = measuredIdsOf(row);
      if (!ids.has(id)) return sendJson(res, 403, { error: `${id} is not one of the objects measured for ${name}` });
      const range = url.searchParams.get("range") ?? "24h";
      if (!isRange(range)) return sendJson(res, 400, { error: "range is 24h, 7d, 30d or 90d" });
      const ci = await r.perfCi(id, range);
      if (!ci.value) return sendJson(res, 502, { error: ci.error ?? "the site has not read its numbers yet" });
      return sendJson(res, 200, { data: perfForEnvironment(ci.value, ids), at: ci.at === null ? null : new Date(ci.at).toISOString(), error: ci.error });
    }
    return sendJson(res, 404, { error: `GET /api/v1/modules/${name}/${sub ?? ""}: sections | performance | performance/<id>` });
  }

  // The change as a site job, waited for: its outcome is the answer.
  private async run(res: ServerResponse, env: string, actor: string | null, change: { argv: string[]; confirm?: string }): Promise<void> {
    if (!this.jobs) return sendJson(res, 503, { error: "this console runs no jobs" });
    const me: Me = { user: `env:${env}`, name: actor, email: null, groups: [], role: "installer", via: "peer", route: "console" };
    const r = await this.jobs.create(me, PEER_SETUP, { argv: change.argv, apply: true, confirm: change.confirm });
    if (!r.job) return sendJson(res, r.status, { error: r.error ?? "refused" });
    const id = r.job.id;
    const until = Date.now() + DONE_WAIT_MS;
    let j = this.jobs.get(id);
    while (j && j.state !== "done" && j.state !== "refused" && Date.now() < until) {
      await this.sleep(250);
      j = this.jobs.get(id);
    }
    await this.reads.refreshIdentity().catch(() => undefined);
    const out = this.jobs.output(id).split("\n").slice(-20).join("\n");
    const ok = j?.state === "done" && j.exit === 0;
    // A value its verb made to be shown once (a password link): in the answer
    // alone, for the Environment's manager to show its operator once.
    const once = this.jobs.takeOnceFor(id);
    this.cfg.log(`peer ${env}${actor ? ` (${actor})` : ""}: ${change.argv.slice(0, 3).join(" ")} → ${ok ? "done" : j?.state === "refused" ? "refused" : `exit ${j?.exit ?? "?"}`} (job ${id})`);
    return sendJson(res, ok ? 200 : j?.state === "refused" ? 409 : j && j.state !== "done" ? 202 : 422, { data: { job: id, state: j?.state ?? "unknown", exit: j?.exit ?? null, output: out, ...(once ? { once } : {}) }, ...(ok ? {} : { error: j?.refused ?? `the change did not apply (exit ${j?.exit ?? "?"})` }) });
  }
}
