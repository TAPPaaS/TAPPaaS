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
//   GET  /api/v1/modules                  its modules: kind, VM, state, health, findings (the console's own reads)
//   GET  /api/v1/users                    the members of its groups; one also in a group not its own: by name only
//   GET  /api/v1/roles                    its groups and the roles they carry
//   POST /api/v1/users                    {name, displayName, email, groups}: a new user, in its groups
//   POST /api/v1/users/<name>/groups      {add?: [], remove?: []}: in or out of its groups
//   PATCH /api/v1/users/<name>            {displayName?, email?}: a user who is only its own
//   DELETE /api/v1/users/<name>           a user who is only its own
//   POST /api/v1/groups                   {name, displayName}: a group of its own, named <environment>-<name>
//   DELETE /api/v1/groups/<name>          one of its own groups, not <environment>-admins or -users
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
import { moduleSummaries } from "./badges";
import { ModuleRow } from "./model";
import { readJsonBody, sendJson } from "./httputil";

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
}

export interface EnvUser {
  name: string;
  groups: string[]; // its groups in this Environment
  shared: boolean; // also in a group that is not this Environment's: shown by name only, changed only in its membership here
  displayName?: string;
  email?: string;
  state?: string;
}

const strs = (v: unknown): string[] => (Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : []);

export function envGroups(rec: IdentityRecords, env: string): EnvGroup[] {
  return (rec.group ?? [])
    .filter((g) => g.environment === env && typeof g.name === "string")
    .map((g) => ({ name: String(g.name), displayName: typeof g.displayName === "string" ? g.displayName : null, roles: strs(g.roles) }))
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
    out.push(
      shared
        ? { name: u.name, groups: here, shared }
        : {
            name: u.name,
            groups: here,
            shared,
            ...(typeof u.displayName === "string" ? { displayName: u.displayName } : {}),
            ...(typeof u.primaryEmail === "string" ? { email: u.primaryEmail } : {}),
            ...(typeof u.state === "string" ? { state: u.state } : {}),
          },
    );
  }
  return out.sort((a, b) => a.name.localeCompare(b.name));
}

export interface EnvModule {
  name: string;
  kind: string;
  stack: string | null;
  vmname: string | null;
  running: string;
  health: string;
  backup: string;
  findings: { gate: string; status: string; text: string }[];
}

/** Its modules, as the site console's Modules page summarises them (badges.ts). */
export function envModules(rows: ModuleRow[], env: string, health: Parameters<typeof moduleSummaries>[1], backup: Parameters<typeof moduleSummaries>[2]): EnvModule[] {
  return moduleSummaries(rows.filter((m) => m.environment === env), health, backup)
    .map((s) => ({ name: s.name, kind: s.kind, stack: s.stack, vmname: s.vmname, running: s.badges.run, health: s.badges.health, backup: s.badges.backup, findings: s.findings.map((f) => ({ gate: f.gate, status: f.status, text: f.text })) }))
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

/** Removing a user: only one who is this Environment's alone; one in other
 *  groups too is taken out of this Environment's groups instead. */
export function removeUser(rec: IdentityRecords, env: string, name: string): Change {
  const u = userOf(rec, env, name);
  if (!u) return refuse(404, `${name} is not one of ${env}'s users`);
  if (u.shared) return refuse(409, `${name} is also in groups that are not ${env}'s: take them out of ${env}'s groups instead`);
  return { ok: true, argv: ["identity-manager", "user", "delete", name], confirm: name };
}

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
  modules: () => Promise<{ rows: ModuleRow[]; health: Parameters<typeof moduleSummaries>[1]; backup: Parameters<typeof moduleSummaries>[2] }>;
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
        if (what === "modules" && !name) {
          const m = await this.reads.modules();
          return sendJson(res, 200, { data: envModules(m.rows, env, m.health, m.backup) });
        }
        return sendJson(res, 404, { error: `GET /api/v1/${what ?? ""}: environment | modules | users | roles` });
      }
      if (what !== "users" && what !== "groups") return sendJson(res, 404, { error: "a change is to /api/v1/users or /api/v1/groups" });
      const rec = await this.reads.identity();
      let change: Change;
      if (what === "groups") {
        if (method === "POST" && !name) change = addGroup(rec, env, ownerOrgOf(this.cfg.configDir, env), await readJsonBody(req));
        else if (method === "DELETE" && name && !sub) change = removeGroup(rec, env, name);
        else return sendJson(res, 405, { error: `${method} ${url.pathname}` });
        if (!change.ok) return sendJson(res, change.status, { error: change.error });
        return await this.run(res, env, actor, change);
      }
      if (method === "POST" && !name) change = addUser(rec, env, await readJsonBody(req));
      else if (method === "POST" && name && sub === "groups") change = changeGroups(rec, env, name, await readJsonBody(req));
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
    this.cfg.log(`peer ${env}${actor ? ` (${actor})` : ""}: ${change.argv.slice(0, 3).join(" ")} → ${ok ? "done" : j?.state === "refused" ? "refused" : `exit ${j?.exit ?? "?"}`} (job ${id})`);
    return sendJson(res, ok ? 200 : j?.state === "refused" ? 409 : j && j.state !== "done" ? 202 : 422, { data: { job: id, state: j?.state ?? "unknown", exit: j?.exit ?? null, output: out }, ...(ok ? {} : { error: j?.refused ?? `the change did not apply (exit ${j?.exit ?? "?"})` }) });
  }
}
