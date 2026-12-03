// peer.test.ts — the foundation peer (ADR-054 D14): who calls (the env-control
// instance a client certificate names, from the site's own record), what one
// Environment sees (its modules, the members of its own groups, a user shared
// with other groups marked), and what it may change, each change a site
// job. The TLS itself is exercised by ui/test.sh with real certificates.

import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { IncomingMessage, ServerResponse } from "http";
import { FoundationPeer, IdentityRecords, addDuty, addTeam, envDuties, removeDuty, removeTeam, teamMember, conditionForEnvironment, addGroup, moduleForEnvironment, sectionsForEnvironment, perfForEnvironment, measuredIdsOf, removeGroup, addUser, changeGroups, dnsNamesOf, envGroups, envModules, envUsers, environmentOfPeer, modifyUser, recoveryLink, removeUser } from "../../src/peer";
import { Jobs } from "../../src/jobs";
import { ModuleRow } from "../../src/model";
import { ModuleHealth } from "../../src/health";
import { PerfCi, PerfLevels } from "../../web/src/perftypes";
import { check, done } from "./check";

async function main(): Promise<void> {
  // ── who calls ──────────────────────────────────────────────────────
  const cfg = mkdtempSync(join(tmpdir(), "peer-"));
  const conf = (n: string, o: Record<string, unknown>): void => writeFileSync(join(cfg, `${n}.json`), JSON.stringify(o));
  conf("env-control-home", { moduleSource: "/x/src/foundation/env-control", environment: "home", zone0: "home" });
  conf("env-control", { moduleSource: "/x/src/foundation/env-control", environment: "rossen", zone0: "srv" });
  conf("env-control-old", { moduleSource: "/x/src/foundation/env-control", environment: "old", zone0: "old", status: "archived" });
  conf("env-control-fake", { moduleSource: "/x/src/apps/nextcloud", environment: "home", zone0: "home" });
  check(JSON.stringify(dnsNamesOf("DNS:env-control-home.home.internal, IP Address:10.0.0.1, DNS:x")) === '["env-control-home.home.internal","x"]', "a certificate's DNS names");
  check(environmentOfPeer(["env-control-home.home.internal"], cfg) === "home", "an env-control instance's certificate: its Environment, from the site's own record");
  check(environmentOfPeer(["env-control.srv.internal"], cfg) === "rossen", "…the default Environment's instance too");
  check(environmentOfPeer(["env-control-home.srv.internal"], cfg) === null, "…not when the name's zone is not the instance's");
  check(environmentOfPeer(["env-control-old.old.internal"], cfg) === null, "…not an archived instance");
  check(environmentOfPeer(["env-control-fake.home.internal"], cfg) === null, "…not a module that is no env-control, whatever it is called");
  check(environmentOfPeer(["nextcloud.home.internal"], cfg) === null && environmentOfPeer(["env-control-gone.x.internal"], cfg) === null, "…not any other certificate, nor an instance the site no longer has");

  // ── what an Environment sees ───────────────────────────────────────
  const rec: IdentityRecords = {
    group: [
      { name: "home-admins", displayName: "Home administrators", environment: "home", roles: ["admin"] },
      { name: "home-users", environment: "home" },
      { name: "lab-admins", environment: "lab" },
      { name: "installer" },
    ],
    user: [
      { name: "anna", displayName: "Anna", primaryEmail: "anna@x.dk", state: "active", memberOf: ["home-users"] },
      { name: "lars", displayName: "Lars", primaryEmail: "lars@x.dk", memberOf: ["home-admins", "installer"] },
      { name: "erik", primaryEmail: "erik@x.dk", memberOf: ["lab-admins"] },
    ],
  };
  check(envGroups(rec, "home").map((g) => g.name).join() === "home-admins,home-users", "its groups: those naming it, no other's, no site group");
  const users = envUsers(rec, "home");
  check(users.map((u) => u.name).join() === "anna,lars", "its users: the members of its groups");
  check(users[0].email === "anna@x.dk" && !users[0].shared, "…one who is only its own, in full");
  check(users[1].shared && users[1].email === "lars@x.dk" && users[1].displayName === "Lars" && users[1].groups.join() === "home-admins", "…one also in another group: who they are too, marked shared, with only its own groups");
  const rows = [
    { name: "jellyfin", kind: "vm", vmname: "jellyfin", environment: "home", stack: "home", running: "running" },
    { name: "nextcloud-lab", kind: "vm", vmname: "nextcloud-lab", environment: "lab", stack: "productivity", running: "running" },
  ] as unknown as ModuleRow[];
  const mods = envModules(rows, "home", null, null);
  check(mods.length === 1 && mods[0].name === "jellyfin" && mods[0].running === "running", "its modules: its own only, summarised as the site console's Modules page does");
  check(mods[0].module === "jellyfin" && mods[0].access === "none" && mods[0].groups.length === 0 && mods[0].dependsOn.length === 0, "…a module with no record: its own name, no sign-in, no dependencies");

  // ── what the site's records say of each module ─────────────────────
  const site = [
    { name: "nextcloud-home", kind: "vm", vmname: "nextcloud-home", environment: "home", stack: "productivity", running: "running" },
    { name: "postgres-home", kind: "vm", vmname: "postgres-home", environment: "home", stack: "home", running: "running" },
    { name: "immich", kind: "vm", vmname: "immich", environment: "home", stack: "home", running: "running" },
    { name: "jellyfin", kind: "vm", vmname: "jellyfin", environment: "home", stack: "home", running: "running" },
    { name: "env-control-home", kind: "vm", vmname: "env-control-home", environment: "home", stack: "foundation", running: "running" },
    { name: "redis", kind: "vm", vmname: "redis", environment: "mgmt", stack: "foundation", running: "running" },
    { name: "identity", kind: "vm", vmname: "identity", environment: "mgmt", stack: "foundation", running: "running" },
    { name: "nextcloud-lab", kind: "vm", vmname: "nextcloud-lab", environment: "lab", stack: "productivity", running: "running" },
  ] as unknown as ModuleRow[];
  const records: Record<string, Record<string, unknown>> = {
    "nextcloud-home": { moduleSource: "/x/src/apps/nextcloud/", environment: "home", dependsOn: ["cluster:vm", "network:proxy", "identity:identity", "postgres:db", "redis:cache"], integratesWith: ["logging:logs", "jellyfin:media"] },
    "postgres-home": { moduleSource: "/x/src/apps/postgres", environment: "home", dependsOn: ["cluster:vm"] },
    immich: { moduleSource: "/x/src/home/immich", environment: "home", dependsOn: ["identity:accessControl", "postgres:db"], config: { "identity:accessControl": { gateGroups: ["{environment}-users", "admin", "lab-admins"] } } },
    jellyfin: { moduleSource: "/x/src/home/jellyfin", environment: "home", dependsOn: ["identity:accessControl"], config: { "identity:accessControl": { gateGroups: ["admin"] } } },
    "env-control-home": { moduleSource: "/x/src/foundation/env-control", environment: "home", dependsOn: ["identity:accessControl"], config: { "identity:accessControl": { gateGroups: ["{environment}-admins"] } } },
  };
  const byName = Object.fromEntries(envModules(site, "home", null, null, records, ["home-admins", "home-users"]).map((m) => [m.name, m]));
  check(Object.keys(byName).join() === "env-control-home,immich,jellyfin,nextcloud-home,postgres-home", "its modules, none of another Environment's or the site's own");
  check(byName["nextcloud-home"].module === "nextcloud" && byName["postgres-home"].module === "postgres", "…each with its catalogue name, from its source");
  check(byName["nextcloud-home"].access === "everyone" && byName["nextcloud-home"].groups.length === 0, "…single sign-on with no gateGroups: every user of the site");
  check(byName.immich.access === "groups" && byName.immich.groups.join() === "home-users", "…gated: the groups it admits, {environment} as its own, only the Environment's (no site role, no other Environment's group)");
  check(byName.jellyfin.access === "groups" && byName.jellyfin.groups.length === 0, "…gated on groups none of which are the Environment's: groups, and no group named");
  check(byName["env-control-home"].groups.join() === "home-admins" && byName["postgres-home"].access === "none", "…the console on its -admins; a module with no sign-in: none");
  check(byName["nextcloud-home"].dependsOn.join() === "jellyfin,postgres-home", "depends on: the Environment's own instance (<module>-<env>) and what it integrates with; never the site's (redis, identity)");
  check(byName.immich.dependsOn.join() === "postgres-home" && byName["postgres-home"].dependsOn.length === 0, "…another module's too; one with only the site's services depends on none here");
  const lab = envModules(site, "lab", null, null, records, ["lab-admins"]);
  check(lab.length === 1 && lab[0].name === "nextcloud-lab" && lab[0].dependsOn.length === 0, "another Environment sees its own module only, and never home's");

  // ── what it may change ─────────────────────────────────────────────
  let c = addUser(rec, "home", { name: "bo", displayName: "Bo", email: "bo@x.dk", groups: ["home-users"] });
  check(c.ok && c.argv.join(" ") === "identity-manager user add bo --displayName Bo --email bo@x.dk --memberOf home-users --state active", "add: a new user, in its groups, through identity-manager");
  c = addUser(rec, "home", { name: "bo", displayName: "Bo", email: "bo@x.dk", groups: ["installer"] });
  check(!c.ok && c.status === 403, "add: into a group not its own: refused");
  c = addUser(rec, "home", { name: "erik", displayName: "E", email: "e@x.dk", groups: ["home-users"] });
  check(!c.ok && c.status === 409 && /put them in one of home's groups/.test(c.error), "add: an existing user is not made again (put in its group instead)");
  c = addUser(rec, "home", { name: "Bo Ld", displayName: "x", email: "bad", groups: ["home-users"] });
  check(!c.ok && c.status === 400, "add: a name that is no user name refused");
  c = changeGroups(rec, "home", "erik", { add: ["home-users"] });
  check(c.ok && c.argv.join(" ") === "identity-manager user modify erik --add-memberOf home-users", "groups: any user may be put in its groups");
  c = changeGroups(rec, "home", "lars", { remove: ["installer"] });
  check(!c.ok && c.status === 403, "groups: another group is never touched");
  c = modifyUser(rec, "home", "anna", { email: "a2@x.dk" });
  check(c.ok && c.argv.join(" ") === "identity-manager user modify anna --email a2@x.dk", "modify: a user who is only its own");
  c = modifyUser(rec, "home", "lars", { email: "l2@x.dk" });
  check(!c.ok && c.status === 403, "modify: a user also in other groups is not changed from here");
  c = modifyUser(rec, "home", "erik", { email: "x@x.dk" });
  check(!c.ok && c.status === 404, "modify: another Environment's user is not even named");
  c = recoveryLink(rec, "home", "anna", {});
  check(c.ok && c.argv.join(" ") === "identity-manager user reset-password anna --link --once", "recovery link: for a user who is only its own, three days by default, the link to be shown once");
  c = recoveryLink(rec, "home", "anna", { validFor: "12h" });
  check(c.ok && c.argv.slice(-2).join(" ") === "--valid-for 12h", "recovery link: …or as long as asked");
  c = recoveryLink(rec, "home", "anna", { validFor: "3 days; rm" });
  check(!c.ok && c.status === 400, "recovery link: a length that is not one refused");
  c = recoveryLink(rec, "home", "lars", {});
  check(!c.ok && c.status === 403 && /site's administrator/.test(c.error), "recovery link: never for a user also in other groups");
  c = recoveryLink(rec, "home", "erik", {});
  check(!c.ok && c.status === 404, "recovery link: another Environment's user is not even named");
  c = removeUser(rec, "home", "anna");
  check(c.ok && c.argv.join(" ") === "identity-manager user delete anna" && c.confirm === "anna", "remove: a user who is only its own, with the name typed as the jobs ask");
  c = removeUser(rec, "home", "lars");
  check(!c.ok && c.status === 409 && /take them out/.test(c.error), "remove: one in other groups too is taken out of its groups instead");

  // ── its own groups ─────────────────────────────────────────────────
  c = addGroup(rec, "home", "rossen", { name: "home-kids", displayName: "Kids" });
  check(c.ok && c.argv.join(" ") === "identity-manager group add home-kids --ownerOrg rossen --environment home --displayName Kids", "group add: <env>-<name>, owned by its organization, naming it");
  check(!addGroup(rec, "home", "rossen", { name: "kids", displayName: "K" }).ok && !addGroup(rec, "home", "rossen", { name: "lab-kids", displayName: "K" }).ok, "group add: a name without its prefix, or another's, refused");
  check(!addGroup(rec, "home", "", { name: "home-kids", displayName: "K" }).ok, "group add: no owning organization, no group");
  check(!addGroup(rec, "home", "rossen", { name: "home-users", displayName: "K" }).ok, "group add: one that exists refused");
  const rec2: IdentityRecords = { group: [...(rec.group ?? []), { name: "home-kids", environment: "home" }, { name: "home-empty", environment: "home" }], user: [...(rec.user ?? []), { name: "kid", memberOf: ["home-kids"] }] };
  c = removeGroup(rec2, "home", "home-empty");
  check(c.ok && c.argv.join(" ") === "identity-manager group delete home-empty" && c.confirm === "home-empty", "group remove: an empty group of its own");
  check(!removeGroup(rec2, "home", "home-kids").ok && !removeGroup(rec2, "home", "home-admins").ok && !removeGroup(rec2, "home", "lab-admins").ok && !removeGroup(rec2, "home", "installer").ok,
    "group remove: not one with members, not the Environment's own two, not another's or a site group");

  // ── teams and roles (ADR-057) ──────────────────────────────────────
  const tr: IdentityRecords = {
    group: [...(rec.group ?? []), { name: "home-web", environment: "home", type: "team" }, { name: "home-shop", environment: "home", type: "team" }, { name: "lab-web", environment: "lab", type: "team" }],
    role: [{ name: "admin" }, { name: "home-reviewer", displayName: "Reviewer", environment: "home", description: "Reviews changes." }, { name: "home-developer", environment: "home" }, { name: "home-release-manager", environment: "home" }, { name: "lab-reviewer", environment: "lab" }],
    user: [
      { name: "carla", memberOf: ["home-web", "home-shop", "lab-web"], rolesIn: { "home-web": ["reviewer"], "home-shop": ["home-developer", { role: "release-manager", for: "billing" }], "lab-web": ["reviewer"] } },
      { name: "dan", memberOf: ["home-web"], rolesIn: { "home-web": ["home-developer"] } },
    ],
  };
  check(envGroups(tr, "home").map((g) => `${g.name}:${g.kind}`).join() === "home-admins:admins,home-shop:team,home-users:users,home-web:team", "groups: each with its kind, the Environment's own two named so");
  const carla = envUsers(tr, "home").find((u) => u.name === "carla")!;
  check(JSON.stringify(carla.rolesIn) === JSON.stringify({ "home-web": ["reviewer"], "home-shop": ["developer", { role: "release-manager", for: "billing" }] }) && carla.shared,
    "a person's roles in its teams, by its own names; nothing of what they hold in another Environment");
  const dut = envDuties(tr, "home");
  check(dut.map((d) => `${d.name}:${d.held.length}`).join() === "developer:2,release-manager:1,reviewer:1" && dut.find((d) => d.name === "reviewer")!.about === "Reviews changes.", "its roles: by its names, who holds each, what it is about; none of another's or the site's");
  check(dut.find((d) => d.name === "release-manager")!.held[0].for === "billing", "…a role held for a part says so");
  let t = addDuty(tr, "home", { name: "operator", displayName: "Operator", about: "Installs." });
  check(t.ok && t.argv.join(" ") === "identity-manager role add home-operator --displayName Operator --environment home --description Installs.", "role add: a site Role named <environment>-<role>, of the Environment");
  check(!addDuty(tr, "home", { name: "reviewer", displayName: "R" }).ok && !addDuty(tr, "home", { name: "Bad Name", displayName: "R" }).ok, "role add: one it has, or a bad name, refused");
  check(!removeDuty(tr, "home", "reviewer").ok && (removeDuty(tr, "home", "reviewer") as { error: string }).error.includes("carla in home-web"), "role remove: refused while held, saying by whom");
  t = removeDuty({ ...tr, user: [] }, "home", "reviewer");
  check(t.ok && t.argv.join(" ") === "identity-manager role delete home-reviewer" && t.confirm === "reviewer", "role remove: one nobody holds");
  t = addTeam(tr, "home", "rossen", { name: "home-ops", displayName: "Ops" });
  check(t.ok && t.argv.slice(-2).join(" ") === "--type team" && t.argv.includes("--environment"), "team add: a group of kind team of the Environment");
  check(!removeTeam(tr, "home", "home-admins").ok && !removeTeam(tr, "home", "lab-web").ok && !removeTeam(tr, "home", "home-web").ok, "team remove: not its own two, not another's, not one with people");
  t = teamMember(tr, "home", "home-shop", { user: "dan", roles: ["developer", "reviewer"], for: "billing" });
  check(t.ok && t.argv.join(" ") === "identity-manager user modify dan --add-memberOf home-shop --add-rolesIn home-shop=developer@billing,reviewer@billing", "team member: into the team with exactly those roles, for a part");
  t = teamMember(tr, "home", "home-web", { user: "carla", roles: "none" });
  check(t.ok && t.argv.join(" ") === "identity-manager user modify carla --add-rolesIn home-web=", "team member --roles none: in the team, no role");
  t = teamMember(tr, "home", "home-web", { user: "carla", remove: true });
  check(t.ok && t.argv.join(" ") === "identity-manager user modify carla --remove-memberOf home-web", "team member --remove: out of the team, and its roles with it");
  const adm = teamMember(tr, "home", "home-web", { user: "dan", roles: ["admin"] });
  check(!adm.ok && adm.status === 403 && adm.error.includes("a role of the site"), "giving admin is refused");
  check(!teamMember(tr, "home", "home-web", { user: "dan", roles: ["lab-reviewer"] }).ok && !teamMember(tr, "home", "lab-web", { user: "dan", roles: ["reviewer"] }).ok, "another Environment's role or team is refused");
  check(envDuties(tr, "lab").map((d) => `${d.name}:${d.held.map((h) => h.user).join("+")}`).join() === "reviewer:carla" && !JSON.stringify(envUsers(tr, "lab")).includes("home-"), "a second Environment shows none of the first's teams or roles");

  // ── the routes, a change as a site job ─────────────────────────────
  const created: { argv: unknown; who: string | null; name: string | null; confirm: unknown }[] = [];
  const fakeJobs = {
    create: async (me: { user: string | null; name: string | null }, _s: unknown, req: { argv: unknown; confirm?: unknown }) => {
      created.push({ argv: req.argv, who: me.user, name: me.name, confirm: req.confirm });
      return { status: 201, job: { id: "j1" } };
    },
    get: () => ({ state: "done", exit: 0 }),
    output: () => "added\n[console] a value to show once, kept for env:home alone and not written here",
    takeOnceFor: () => ((created.at(-1)?.argv as string[] | undefined)?.includes("--once") ? ["https://id.example/recovery/s3cr3t"] : null),
  } as unknown as Jobs;
  let refreshed = 0;
  const peer = new FoundationPeer(
    { configDir: cfg, key: "", cert: "", ca: "", log: () => undefined },
    { identity: async () => rec, refreshIdentity: async () => void refreshed++, modules: async () => ({ rows, health: null, backup: null }) },
    fakeJobs,
    async () => undefined,
  );
  const call = async (method: string, url: string, env: string | null, body?: unknown, headers: Record<string, string> = {}) => {
    let out = "";
    const res = { statusCode: 200, headersSent: false, setHeader: () => undefined, write: () => true, on: () => undefined, end(d?: string) { out = d ?? ""; } };
    const payload = body === undefined ? "" : JSON.stringify(body);
    const req = { method, url, headers: { "content-type": "application/json", ...headers }, socket: {}, on: (ev: string, f: (c?: unknown) => void) => { if (ev === "data" && payload) f(Buffer.from(payload)); if (ev === "end") f(); return req; } };
    await peer.handle(req as unknown as IncomingMessage, res as unknown as ServerResponse, env);
    return { status: res.statusCode, json: () => JSON.parse(out) as { data?: unknown; error?: string } };
  };
  let r = await call("GET", "/api/v1/users", null);
  check(r.status === 403, "no Environment (no certificate of an env-control instance): refused");
  r = await call("GET", "/api/versions", "home");
  check(r.status === 200 && JSON.stringify((r.json().data as { versions: number[] }).versions) === "[1]", "GET /api/versions: the versions it serves");
  r = await call("GET", "/api/v2/users", "home");
  check(r.status === 404 && /v1/.test(r.json().error ?? ""), "a version it does not serve: 404, naming those it does");
  r = await call("GET", "/api/v1/users", "home");
  check(r.status === 200 && (r.json().data as unknown[]).length === 2, "GET /users: its users");
  r = await call("GET", "/api/v1/modules", "home");
  check(r.status === 200 && (r.json().data as { name: string }[])[0].name === "jellyfin", "GET /modules: its modules");
  conf("jellyfin", { moduleSource: "/x/src/home/jellyfin", environment: "home", dependsOn: ["identity:accessControl"], config: { "identity:accessControl": { gateGroups: ["{environment}-users", "installer"] } } });
  r = await call("GET", "/api/v1/modules", "home");
  const jf = (r.json().data as { module: string; access: string; groups: string[] }[])[0];
  check(jf.module === "jellyfin" && jf.access === "groups" && jf.groups.join() === "home-users", "GET /modules: from the site's own record, who may sign in, by its own groups only");
  // Its conditions, as the site's module summary has them, without what names the site.
  const issue = (o: Record<string, unknown>) => ({ type: "reachability", status: "critical", reason: "timeout", message: "no answer on 8096", since: "2026-11-28T08:00:00Z", derived: false, rootCause: ["node-1"], acknowledged: false, maintenance: false, flapping: false, quiet: "rule-x", heldBy: "lars", hits: { n: 3 }, object: "ci-jf", label: "jellyfin", ...o });
  const conds = new Map<string, ModuleHealth>([
    ["jellyfin", { status: "critical", type: "reachability", reason: "no answer on 8096", since: "2026-11-28T08:00:00Z", acknowledged: false, maintenance: false, flapping: false, objects: 2, issues: [issue({}), issue({ type: "disk", status: "warning", message: null, reason: "82% used", acknowledged: true, object: "ci-jf-disk", label: "jellyfin data" })] } as unknown as ModuleHealth],
    ["nextcloud-lab", { status: "critical", objects: 1, issues: [issue({ label: "nextcloud-lab" })] } as unknown as ModuleHealth],
  ]);
  const withC = envModules(rows, "home", { generated: "x", gates: [] } as never, null, {}, [], conds);
  const jc = withC[0].condition!;
  check(withC.length === 1 && jc.objects === 2 && jc.issues.length === 2 && jc.status === "critical", "GET /modules: each of its modules with its conditions, the objects counted and every issue; never another Environment's");
  check(jc.issues[0].label === "jellyfin" && jc.issues[0].type === "reachability" && jc.issues[0].message === "no answer on 8096" && jc.issues[0].since === "2026-11-28T08:00:00Z" && jc.issues[1].acknowledged && jc.issues[1].reason === "82% used", "…each issue: what it is about, its type, what it says, since when, whether it is acknowledged");
  const leaked = JSON.stringify(jc);
  check(!/ci-jf|node-1|rule-x|"lars"|hits/.test(leaked), "…without the site's object ids, root causes, health rules or who held it");
  check(withC[0].health === "fail", "…its health from its conditions, as the site's Modules page has it");
  check(envModules(rows, "home", null, null)[0].condition === null, "…a module the site has no conditions for: none (its checks' findings are all there is)");

  // ── asking the site for a module (itsm-manager's queue) ─────────────
  const repo = join(cfg, "repo");
  mkdirSync(join(repo, "src", "t"), { recursive: true });
  writeFileSync(join(cfg, "site.json"), JSON.stringify({ name: "acme", repositories: [{ name: "TAPPaaS", path: repo }] }));
  writeFileSync(join(repo, "src", "module-catalog.json"), JSON.stringify({ modules: [{ moduleName: "static-target", moduleJson: "src/t/static-target.json" }, { moduleName: "jellyfin", moduleJson: "src/t/jellyfin.json" }] }));
  writeFileSync(join(repo, "src", "t", "static-target.json"), JSON.stringify({ environmentMayRequest: { fields: ["staticTargetSite"], most: 3 } }));
  writeFileSync(join(repo, "src", "t", "jellyfin.json"), JSON.stringify({}));
  created.length = 0;
  r = await call("POST", "/api/v1/requests", "home", { module: "static-target", name: "home-app-staging", set: { staticTargetSite: "app" }, why: "to try the app" }, { "x-tappaas-actor": "carla" });
  check(r.status === 200 && JSON.stringify(created[0]?.argv) === JSON.stringify(["itsm-manager", "request", "add", "static-target", "--environment", "home", "--name", "home-app-staging", "--set", "staticTargetSite=app", "--why", "to try the app", "--by", "carla"]) && created[0].who === "env:home", "POST /requests: recorded by itsm-manager as a site job, in the peer's Environment, with who asked");
  created.length = 0;
  r = await call("POST", "/api/v1/requests", "home", { module: "jellyfin", name: "home-jf2", why: "more films" });
  check(r.status === 403 && /not a module an Environment may ask for/.test(r.json().error ?? "") && created.length === 0, "…a module without environmentMayRequest: 403 at once, no job");
  r = await call("POST", "/api/v1/requests", "home", { module: "made-up", name: "home-x", why: "x" });
  check(r.status === 404 && created.length === 0, "…a made-up module: 404, no job");
  r = await call("POST", "/api/v1/requests", "home", { module: "static-target", name: "lab-app", why: "x" });
  check(r.status === 400 && /home-<name>/.test(r.json().error ?? "") && created.length === 0, "…an instance outside its own prefix: refused, no job");
  r = await call("POST", "/api/v1/requests", "home", { module: "static-target", name: "home-app", set: { vmid: "1" }, why: "x" });
  check(r.status === 403 && created.length === 0, "…a field the module does not let an Environment set: 403");
  r = await call("POST", "/api/v1/requests", "home", { module: "static-target", name: "home-app", set: { staticTargetSite: "--vmid=1" }, why: "x" });
  check(r.status === 400 && /does not start with '-'/.test(r.json().error ?? "") && created.length === 0, "…a value that would read as an option: 400, no job");
  const envDir = join(cfg, "environments");
  const hadEnvDir = existsSync(envDir);
  mkdirSync(envDir, { recursive: true });
  writeFileSync(join(envDir, "home-a.json"), "{}");
  r = await call("POST", "/api/v1/requests", "home", { module: "static-target", name: "home-a-web", why: "x" });
  check(r.status === 409 && /Environment home-a/.test(r.json().error ?? "") && created.length === 0, "…a name of the Environment home-a, asked by home: 409, no job");
  rmSync(join(envDir, "home-a.json"));
  if (!hadEnvDir) rmSync(envDir, { recursive: true });
  mkdirSync(join(cfg, "requests"), { recursive: true });
  const rq = (id: string, environment: string, state: string) => writeFileSync(join(cfg, "requests", `${id}.json`), JSON.stringify({ id, kind: "module", environment, module: "static-target", instance: id.slice(16), set: {}, why: "w", by: "carla", at: "2026-12-03T10:00:00Z", state, decidedBy: "siteadmin", decidedAt: null, reason: null }));
  rq("20261203-100000-home-app-staging", "home", "waiting");
  rq("20261203-100001-lab-web", "lab", "waiting");
  r = await call("GET", "/api/v1/requests", "home");
  const mine = r.json().data as { instance: string; state: string; decidedBy?: unknown }[];
  check(r.status === 200 && mine.length === 1 && mine[0].instance === "home-app-staging" && mine[0].state === "waiting" && mine[0].decidedBy === undefined, "GET /requests: its own requests and their state, never another Environment's, without who at the site decided");
  r = await call("POST", "/api/v1/requests", "home", { module: "static-target", name: "home-app-staging", why: "again" });
  check(r.status === 409, "…the same instance asked again while it waits: 409");
  created.length = 0;
  refreshed = 0;
  check(conditionForEnvironment(undefined) === null && conditionForEnvironment({ issues: [{}] })!.issues[0].status === "unknown", "…a malformed condition: none, or its issues with what they say");
  const peerC = new FoundationPeer({ configDir: cfg, key: "", cert: "", ca: "", log: () => undefined }, { identity: async () => rec, refreshIdentity: async () => undefined, modules: async () => ({ rows, health: null, backup: null, conditions: conds }) }, null);
  {
    let out = "";
    const res = { statusCode: 200, headersSent: false, setHeader: () => undefined, write: () => true, on: () => undefined, end(d?: string) { out = d ?? ""; } };
    await peerC.handle({ method: "GET", url: "/api/v1/modules", headers: {}, socket: {} } as unknown as IncomingMessage, res as unknown as ServerResponse, "home");
    const data = (JSON.parse(out) as { data: { name: string; condition: { issues: unknown[] } | null }[] }).data;
    check(data.length === 1 && data[0].condition?.issues.length === 2 && !out.includes("nextcloud-lab") && !out.includes("ci-jf"), "GET /modules through the peer: its own modules' conditions only, filtered");
  }
  r = await call("GET", "/api/v1/environment", "home");
  check(r.status === 200 && (r.json().data as { name: string }).name === "home", "GET /environment: the certificate's Environment");
  r = await call("POST", "/api/v1/users", "home", { name: "bo", displayName: "Bo", email: "bo@x.dk", groups: ["home-users"], environment: "lab" }, { "x-tappaas-actor": "erik" });
  check(r.status === 200 && created.length === 1 && created[0].who === "env:home" && created[0].name === "erik", "POST /users: a site job, recorded as env:home, the administrator who asked as its name");
  check(refreshed === 1, "…and the identity read is refreshed after it");
  r = await call("DELETE", "/api/v1/users/anna", "home");
  check(r.status === 200 && created[1].confirm === "anna", "DELETE /users/<name>: the job gets the typed name");
  r = await call("POST", "/api/v1/users/lars/groups", "home", { remove: ["installer"] });
  check(r.status === 403 && created.length === 2, "a refused change never becomes a job");
  r = await call("POST", "/api/v1/users/anna/recovery-link", "home", { validFor: "3d" });
  {
    const d = r.json().data as { output: string; once?: string[] };
    check(r.status === 200 && JSON.stringify(d.once) === JSON.stringify(["https://id.example/recovery/s3cr3t"]) && !d.output.includes("s3cr3t"), "POST /users/<name>/recovery-link: the link in the answer's once alone, not its output");
  }
  r = await call("PUT", "/api/v1/modules", "home", {});
  check(r.status === 404, "nothing but users changes");
  // ── one of its modules, as the site console's page reads it ────────
  const JF_VM = "8efd3a92-3e11-4aa4-a2ff-ba32e72ebf4b";
  const JF_WEB = "2a32fa87-4fbd-486d-9bee-4d8a681aa1c0";
  const LAB_VM = "11111111-2222-4333-8444-555555555555";
  const NODE = "99999999-2222-4333-8444-555555555555";
  const detail = {
    summary: { name: "jellyfin", kind: "vm", environment: "home", badges: { run: "running" } },
    findings: [{ gate: "guest-memory", status: "pass", text: "jellyfin 2.0G" }],
    show: { data: { description: "Media", version: "0.3.0", maintainer: "@x", moduleSource: "/home/tappaas/TAPPaaS/src/home/jellyfin", config: { "identity:identity": { secret: "s" } }, node: "tappaas1" }, at: "2026-11-01T00:00:00Z", error: null },
    resolve: { data: { config: { db: { password: "p" } } } },
    backup: { data: { policy: { enabled: true, schedule: "daily", membershipSource: "job" }, coverage: { reachable: true, jobs: [{ jobId: "j", how: "explicit", storage: "pbs", schedule: "21:00", enabled: true, managed: true }] } }, at: null, error: null },
    activity: [{ line: { text: "x" } }],
    jobs: [{ id: "site-job" }],
  };
  const withCond = moduleForEnvironment({ ...detail, summary: { ...detail.summary, condition: conds.get("jellyfin") } });
  const sc = (withCond.summary as { condition: { issues: Record<string, unknown>[] } }).condition;
  check(sc.issues.length === 2 && sc.issues[0].object === undefined && sc.issues[0].rootCause === undefined && sc.issues[0].label === "jellyfin", "a module's page: its conditions as GET /modules tells them, no site object ids or root causes");
  const env1 = moduleForEnvironment(detail);
  const show1 = (env1.show as { data: Record<string, unknown> }).data;
  check(show1.description === "Media" && show1.version === "0.3.0" && show1.moduleSource === undefined && show1.config === undefined && show1.node === undefined, "a module's record: what About shows, not its config, source or node");
  check(env1.resolve === undefined && env1.activity === undefined && env1.jobs === undefined, "…not its resolved config, nor the site's activity and jobs");
  const bk = env1.backup as { data: { policy: Record<string, unknown>; coverage: { jobs: Record<string, unknown>[] } } };
  check(bk.data.policy.schedule === "daily" && bk.data.policy.membershipSource === undefined && bk.data.coverage.jobs[0].storage === "pbs" && bk.data.coverage.jobs[0].managed === undefined, "…its backup policy and coverage");
  const secs = sectionsForEnvironment([
    { id: "health", generic: true, blocks: [] },
    { id: "resources", source: "CMDB · health-manager guests", blocks: [{ kind: "kv", rows: [{ label: "node", value: "tappaas1", format: "module" }, { label: "db", value: "postgres-home", format: "module" }, { label: "run state", value: "running", format: "status" }] }, { kind: "table", columns: [{ key: "m", label: "m", format: "module" }], rows: [{ m: "identity" }] }], operations: [{ bin: "module-manager", verb: "snapshot-vm" }], operationErrors: ["x"] },
    { id: "operate", generic: true, blocks: [] },
  ], new Set(["jellyfin", "postgres-home"]));
  check(secs.map((x) => x.id).join() === "health,resources", "its sections: no Operate");
  const kv = (secs[1].blocks as { rows: { format?: string }[] }[])[0].rows;
  check(secs[1].source === null && (secs[1].operations as unknown[]).length === 0 && (secs[1].operationErrors as unknown[]).length === 0, "…no operations, no manager's name as their source");
  check(kv[0].format === undefined && kv[1].format === "module" && kv[2].format === "status", "…a site's module (a node) is no link; the Environment's own module stays one");
  check(((secs[1].blocks as { columns: { format?: string }[] }[])[1].columns[0].format) === undefined, "…a table column naming a site module is no link");
  check([...measuredIdsOf({ ciId: JF_VM, routes: [{ id: JF_WEB, label: "jellyfin.x" }] })].join() === `${JF_VM},${JF_WEB}`, "measured: its object and its web names");
  const ci = { ci: { id: JF_VM, class: "vm", name: "jellyfin", label: "Jellyfin" }, range: "24h", store: "on", storeError: null, level: { level: "basic", resolution: "normal", from: "investigation", until: "x", by: "erik", cascaded: "basic" }, series: [], annotations: [], links: { grafana: "https://logging.x/d", traces: "https://t", rootCause: { id: NODE, label: "tappaas1" } }, note: null } as unknown as PerfCi;
  const ci1 = perfForEnvironment(ci, new Set([JF_VM]));
  check(ci1.links.grafana === null && ci1.links.traces === null && ci1.links.rootCause === null && ci1.level.by === null, "its numbers: no links into the site's views, no root cause of the site's, not who raised its level");

  const levels = { rows: [{ scope: "module", name: "jellyfin", environment: "home", ciId: JF_VM, routes: [{ id: JF_WEB, label: "jellyfin.x" }] }, { scope: "module", name: "nextcloud-lab", environment: "lab", ciId: LAB_VM, routes: [] }] } as unknown as PerfLevels;
  const asked: string[] = [];
  const peer2 = new FoundationPeer(
    { configDir: cfg, key: "", cert: "", ca: "", log: () => undefined },
    {
      identity: async () => rec, refreshIdentity: async () => undefined,
      modules: async () => ({ rows: [...rows, { name: "nextcloud-lab", kind: "vm", environment: "lab" } as unknown as ModuleRow], health: null, backup: null }),
      moduleDetail: async (n) => (asked.push(`show ${n}`), { status: 200, body: { data: detail, at: "2026-11-01T00:00:00Z", error: null } }),
      moduleSections: async (n) => (asked.push(`sections ${n}`), { status: 200, body: { data: [{ id: "resources", blocks: [], operations: [{ bin: "x" }] }], at: null, error: null } }),
      perfLevels: async () => ({ value: levels, at: 1, error: null, loading: false }),
      perfCi: async (id, range) => (asked.push(`ci ${id} ${range}`), { value: { ...ci, ci: { ...ci.ci, id } }, at: 1, error: null, loading: false }),
    },
    null,
  );
  const call2 = async (url: string, env: string) => {
    let out = "";
    const res = { statusCode: 200, headersSent: false, setHeader: () => undefined, write: () => true, on: () => undefined, end(d?: string) { out = d ?? ""; } };
    await peer2.handle({ method: "GET", url, headers: {}, socket: {} } as unknown as IncomingMessage, res as unknown as ServerResponse, env);
    return { status: res.statusCode, json: () => JSON.parse(out) as { data?: Record<string, unknown> | null; error?: string } };
  };
  let q = await call2("/api/v1/modules/jellyfin", "home");
  check(q.status === 200 && (q.json().data?.summary as { name: string }).name === "jellyfin" && q.json().data?.resolve === undefined, "GET /modules/<name>: its own module's page, without its config");
  q = await call2("/api/v1/modules/nextcloud-lab", "home");
  const unknown = await call2("/api/v1/modules/nothing", "home");
  check(q.status === 404 && unknown.status === 404 && !asked.includes("show nextcloud-lab"), "…another Environment's module: 404, as an unknown one, and the site's page is never read");
  q = await call2("/api/v1/modules/nextcloud-lab/sections", "home");
  check(q.status === 404 && !asked.includes("sections nextcloud-lab"), "…nor its sections");
  q = await call2("/api/v1/modules/jellyfin/sections", "home");
  check(q.status === 200 && ((q.json().data as unknown as { operations: unknown[] }[])[0].operations.length === 0), "GET /modules/<name>/sections: its sections, without operations");
  q = await call2("/api/v1/modules/jellyfin/performance", "home");
  check(q.status === 200 && q.json().data?.ciId === JF_VM, "GET /modules/<name>/performance: what is measured of it");
  q = await call2(`/api/v1/modules/jellyfin/performance/${JF_WEB}?range=7d`, "home");
  check(q.status === 200 && asked.includes(`ci ${JF_WEB} 7d`) && (q.json().data?.links as { grafana: unknown }).grafana === null, "GET /modules/<name>/performance/<id>: one of its web names, over the range asked");
  q = await call2(`/api/v1/modules/jellyfin/performance/${LAB_VM}?range=24h`, "home");
  check(q.status === 403 && !asked.includes(`ci ${LAB_VM} 24h`), "…another Environment's object through its own module: 403, never read");
  q = await call2(`/api/v1/modules/jellyfin/performance/${NODE}`, "home");
  check(q.status === 403, "…a site's object (its node): 403");
  q = await call2(`/api/v1/modules/nextcloud-lab/performance/${LAB_VM}`, "home");
  check(q.status === 404, "…another Environment's module's own object: 404, the module is unknown to it");
  q = await call2(`/api/v1/modules/nextcloud-lab/performance/${LAB_VM}`, "lab");
  check(q.status === 200, "…which that Environment reads");
  q = await call2(`/api/v1/modules/jellyfin/performance/${JF_VM}?range=1y`, "home");
  check(q.status === 400, "…a range it does not know: 400");
  done("peer");
}

void main();
