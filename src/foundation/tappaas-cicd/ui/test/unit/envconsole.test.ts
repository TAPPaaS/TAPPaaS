// envconsole.test.ts — an Environment Console (ADR-054 D7): the Stack managers
// found in the stack directory, their verbs run as their own user, sign-in by
// the environment administrators' group, the jobs API shared with the site console.

import { chmodSync, mkdirSync, mkdtempSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { IncomingMessage, ServerResponse } from "http";
import { AccessConfig, roleOf } from "../../src/access";
import { EnvConsoleServer } from "../../src/envserver";
import { parseEnvironment } from "../../src/envmain";
import { Jobs } from "../../src/jobs";
import { loadManifests } from "../../src/manifest";
import { Runner, Streamer } from "../../src/run";
import { readDescriptor, scanStack, stackArgv, stackRunner } from "../../src/stack";
import { check, done } from "./check";
import { HelpSpec, renderManifest } from "../../../lib/ts/src/help";
import { gateHeaders, testGate } from "./gate-fixture";
import { EnvCmdbReads, envGraph, envObjects, envOverview, readDeclared, readSweep } from "../../src/envcmdb";
import { BIG_GROUP, browseOfPath, browsePath, ego, expand, fold, missingLine, missingTitle, startOf, treeOf } from "../../web/src/envcmdbgraph";
import { Cmdb, CmdbObject, CmdbRelationRow } from "../../src/cmdb";
import { classCounts, classOfPath, classOwner, classPath, sweepLine } from "../../web/src/envcmdbview";

// What a real Stack manager answers to --help --json: its HelpSpec, rendered.
const SPEC: HelpSpec = {
  name: "hm",
  version: "0.1.0",
  tagline: "the household manager (test)",
  verbs: [
    { usage: "status", options: [] },
    { usage: "profile set <person> [--apply]", options: [["--apply", "Apply (default: preview)."]] },
  ],
};
const MANIFEST = renderManifest(SPEC);

async function main(): Promise<void> {
  const dir = mkdtempSync(join(tmpdir(), "envconsole-"));
  const stack = join(dir, "stack");
  const comp = (name: string, desc: Record<string, unknown> | null, bin = true): void => {
    mkdirSync(join(stack, name, "bin"), { recursive: true });
    if (desc) writeFileSync(join(stack, name, "descriptor.json"), JSON.stringify(desc));
    if (bin) {
      writeFileSync(join(stack, name, "bin", name), "#!/bin/sh\n");
      chmodSync(join(stack, name, "bin", name), 0o755);
    }
  };
  const base = { descriptor: 1, role: "manager", stack: "home", version: "0.1.0", repository: "TAPPaaS/household-manager" };
  comp("hm", { ...base, component: "hm", module: "household-manager", bin: "bin/hm" });
  comp("wrongname", { ...base, component: "other", bin: "bin/wrongname" });
  comp("escape", { ...base, component: "escape", bin: "../hm/bin/hm" });
  comp("nobin", { ...base, component: "nobin", bin: "bin/nobin" }, false);
  comp("waiting", null); // stackHost made it; the manager's install has not put its files there yet
  mkdirSync(join(stack, "Bad_Name"), { recursive: true });

  // ── the stack directory is the registry ─────────────────────────────
  const s = scanStack(stack, () => 0);
  check(s.components.length === 1 && s.components[0].component === "hm", "scan: only a well-formed descriptor becomes a Stack manager");
  check(s.components[0].bin === join(stack, "hm", "bin", "hm") && s.components[0].repository === "TAPPaaS/household-manager", "scan: its bin is inside its directory, its repository is named");
  const err = (c: string) => s.errors.find((e) => e.component === c)?.error ?? "";
  check(/not its directory/.test(err("wrongname")), "scan: a descriptor naming another component is refused");
  check(/not a path inside/.test(err("escape")), "scan: a bin outside its own directory is refused");
  check(/missing/.test(err("nobin")), "scan: a descriptor whose bin is missing is refused");
  check(/no descriptor/.test(err("waiting")), "scan: a directory without a descriptor yet is reported, not offered");
  check(/component name/.test(err("Bad_Name")), "scan: a directory that cannot be a user name is refused");
  let threw = "";
  try {
    readDescriptor(stack, "../stack/hm");
  } catch (e) {
    threw = (e as Error).message;
  }
  check(threw !== "", "readDescriptor: a name with a path in it is refused");

  // ── a verb runs as the manager's own user ───────────────────────────
  const a = stackArgv(s.components[0], ["status"]);
  check(a.bin === "sudo" && a.args.join(" ") === `-n -u hm -- ${join(stack, "hm", "bin", "hm")} status`, "a component's verb runs as sudo -n -u <component> -- <its bin> …, never a shell");
  const calls: string[] = [];
  const fake: Runner = async (bin, args) => {
    calls.push([bin, ...args].join(" "));
    if (args.includes("--json")) return { rc: 0, stdout: JSON.stringify(MANIFEST), stderr: "", ran: true };
    return { rc: 0, stdout: "", stderr: "", ran: true };
  };
  const run = stackRunner(() => s.components, fake);
  await run("hm", ["status"]);
  await run("systemctl", ["show", "update-tappaas.service"]);
  check(calls[0].startsWith("sudo -n -u hm -- ") && calls[1] === "systemctl show update-tappaas.service", "the runner maps a component to its user and leaves any other name as it is");
  const ms = await loadManifests(run, null, s.components.map((c) => c.component));
  check(ms.byBin.has("hm") && ms.errors.length === 0, "the manifests come from the components' own --help --json");

  // ── sign-in: the environment administrators' group ──────────────────
  check(roleOf(["ectest-admins"], "ectest-admins") === "installer" && roleOf(["installer"], "ectest-admins") === null, "roleOf: only the console's own group is let in");
  check(roleOf(["Installer"]) === "installer", "roleOf: the site console's group is unchanged");

  const stream: Streamer = async (_b, _a, onOutput) => {
    onOutput("ok\n");
    return { rc: 0, ran: true, error: null };
  };
  let srv: EnvConsoleServer | null = null;
  const jobs = new Jobs({ stateDir: dir, configDir: dir, manifests: () => srv?.manifests ?? null, stream, run, log: () => undefined, group: "ectest-admins" });
  const access: AccessConfig = { firewall: ["10.2.97.1"], allow: ["127.0.0.1"], setupAllow: [], tokenFile: join(dir, "none"), identityFile: join(dir, "none"), trustLocalHeaders: false, gate: testGate(), group: "ectest-admins" };
  const server = new EnvConsoleServer({ environment: "ectest", access, version: "test", log: () => undefined }, jobs);
  srv = server;
  server.scan = s;
  server.manifests = ms;
  const call = async (method: string, url: string, headers: Record<string, string> = {}, peer = "10.2.97.1", body?: unknown) => {
    let out = "";
    const res = { statusCode: 200, headersSent: false, setHeader: () => undefined, write: () => true, on: () => undefined, end(d?: string) { out = d ?? ""; } };
    const payload = body === undefined ? "" : JSON.stringify(body);
    const req = {
      method,
      url,
      headers: { host: "console.ectest.example", ...(body !== undefined ? { "content-type": "application/json" } : {}), ...headers },
      socket: { remoteAddress: peer, destroy: () => undefined },
      on: (ev: string, f: (c?: unknown) => void) => {
        if (ev === "data" && payload) f(Buffer.from(payload));
        if (ev === "end") f();
      },
    };
    await server.handle(req as unknown as IncomingMessage, res as unknown as ServerResponse);
    return { status: res.statusCode, body: out, json: () => JSON.parse(out) as { data?: unknown; error?: string } };
  };
  const admin = gateHeaders("erik", "ectest-admins", "console.ectest.example");
  let c = await call("GET", "/api/v1/environment", admin);
  const env = c.json().data as { name: string; managers: { component: string; verbs: number }[]; errors: unknown[] };
  check(c.status === 200 && env.name === "ectest" && env.managers.length === 1 && env.managers[0].verbs === 2, "GET /environment: the environment, its Stack manager and how many verbs it offers");
  check(env.errors.length === 5, "GET /environment: what could not be read is listed");
  c = await call("GET", "/api/v1/environment", gateHeaders("lars", "installer", "console.ectest.example"));
  check(c.status === 403 && /ectest-admins/.test(c.json().error ?? ""), "the site's installer group is not let in: only the environment's administrators");
  c = await call("GET", "/api/v1/environment", { host: "console.ectest.example", "x-authentik-username": "erik", "x-authentik-groups": "ectest-admins" }, "10.2.98.5");
  check(c.status === 403, "sign-in headers from anywhere but the proxy are not believed");
  c = await call("GET", "/api/v1/me", admin);
  check(c.status === 200 && (JSON.parse(c.body) as { console?: string }).console === "environment", "GET /me says this is an Environment Console (the web app asks it first)");
  c = await call("GET", "/api/v1/health", admin);
  check(c.status === 404, "nothing of the site is served: no /health");
  c = await call("GET", "/", admin);
  check(c.status === 200 && c.body.includes("hm") && c.body.includes("Could not be read"), "the page lists the Stack managers and what could not be read");

  // ── the web app, when it is built ───────────────────────────────────
  const web = join(dir, "web");
  mkdirSync(join(web, "assets"), { recursive: true });
  writeFileSync(join(web, "index.html"), "<!doctype html><div id=root></div>");
  writeFileSync(join(web, "assets", "app-1.js"), "x");
  const webSrv = new EnvConsoleServer({ environment: "ectest", access, version: "test", log: () => undefined, webDir: web }, jobs);
  webSrv.scan = s;
  const wcall = async (url: string) => {
    let out = "";
    let status = 200;
    const res = { statusCode: 200, headersSent: false, setHeader: () => undefined, write: () => true, on: () => undefined, end(d?: unknown) { out = String(d ?? ""); status = res.statusCode; } };
    const req = { method: "GET", url, headers: admin, socket: { remoteAddress: "10.2.97.1", destroy: () => undefined }, on: () => undefined };
    await webSrv.handle(req as unknown as IncomingMessage, res as unknown as ServerResponse);
    return { status, out };
  };
  let w = await wcall("/activity");
  check(w.status === 200 && w.out.includes("id=root"), "with a built front end, a page route serves the web app");
  w = await wcall("/assets/app-1.js");
  check(w.status === 200 && w.out === "x", "…and its assets");
  w = await wcall("/assets/../../etc/passwd");
  check(w.status !== 200 || !w.out.includes("root:"), "…and nothing outside it");

  // ── every change is a job, through the shared jobs API ──────────────
  c = await call("POST", "/api/v1/jobs", admin, "10.2.97.1", { argv: ["module-manager", "update", "x"], preview: true });
  check(c.status === 400, "a verb no Stack manager declares never becomes a job");
  c = await call("POST", "/api/v1/jobs", admin, "10.2.97.1", { argv: ["hm", "profile", "set", "anna"], preview: true });
  const job = c.json().data as { id: string; argv: string[] } | undefined;
  if (c.status >= 300) console.log(`    (${c.status}: ${c.json().error})`);
  check(c.status < 300 && !!job && job.argv.join(" ") === "hm profile set anna", "a declared verb's preview becomes a job");
  c = await call("POST", "/api/v1/jobs", {}, "127.0.0.1", { argv: ["hm", "profile", "set", "anna"], preview: true });
  check(c.status === 403 && /ectest-admins/.test(c.json().error ?? "") && !/installer/.test(c.json().error ?? ""), "a refused write names this console's group, not the site's");
  c = await call("GET", "/api/v1/activity", admin);
  check(((c.json().data as { jobs: unknown[] }).jobs ?? []).length >= 1, "Activity lists it");

  // ── the Environment CMDB viewer (ADR-054 D13) ───────────────────────
  const objs: CmdbObject[] = [
    { id: "00000000-0000-4000-8000-000000000001", class: "home.library", name: "Films", attributes: {} },
    { id: "00000000-0000-4000-8000-000000000002", class: "home.library", name: "Anna's", attributes: { placeholder: true } },
    { id: "00000000-0000-4000-8000-000000000003", class: "foundation.module", name: "jellyfin", attributes: { placeholder: true } },
  ];
  const health = { classes: 4, objects: 3, changes: 7, environment: true, models: ["hm"], owners: { "home.library": "hm" }, modelProblems: [{ component: "greedy", error: "home.library is hm's" }] };
  const classRows = [{ name: "object", parent: null }, { name: "home.library", parent: "object", label: "Library" }, { name: "foundation.module", parent: "object" }];
  const ov = envOverview(classRows, health, objs);
  check(ov.stacks.map((x) => x.stack).join(",") === "foundation,home" && !ov.stacks.some((x) => x.classes.some((c) => c.name === "object")), "cmdb overview: the classes by Stack, the engine's root left out");
  const lib = ov.stacks[1].classes[0];
  check(lib.owner === "hm" && lib.objects === 2 && lib.placeholders === 1 && lib.label === "Library", "…each with the manager that owns it, its objects and placeholders");
  check(ov.stacks[0].classes[0].owner === null, "…a class no installed manager owns (a stub) has no owner");
  check(ov.problems.length === 1 && ov.models.join() === "hm", "…the models loaded, and the one left out with why");
  const rows = envObjects(objs, "home.library");
  check(rows.map((r) => r.name).join("|") === "Films|Anna's" && rows[1].placeholder, "cmdb objects: those of the class, placeholders last");
  const sw = join(dir, "sweep");
  mkdirSync(sw);
  writeFileSync(join(sw, "sweep.json"), JSON.stringify({ started: "2026-11-26T01:30:00Z", ended: "2026-11-26T01:31:00Z", failed: ["bad"] }));
  writeFileSync(join(sw, "hm.json"), JSON.stringify({ component: "hm", time: "2026-11-26T01:30:30Z", report: { rc: 0, output: "reported 2" }, drift: { rc: 0, items: [{ instance: "jf", item: "x" }] } }));
  writeFileSync(join(sw, "broken.json"), "{");
  const swr = readSweep(sw);
  check(swr.failed.join() === "bad" && swr.managers.length === 1 && swr.managers[0].drift.items?.length === 1, "cmdb sweep: when it ran, what failed, each manager's report and drift; a broken file left out");
  check(readSweep(join(dir, "none")).started === null, "…no sweep yet is no sweep, not an error");

  const fakeCmdb = {
    classes: async () => classRows,
    health: async () => health,
    query: async (q: { class?: string }) => objs.filter((o) => !q.class || o.class === q.class),
    show: async (id: string) => ({ id, class: "home.library", name: "Films", attributes: { folders: { value: ["/m"], source: "hm", since: "2026-11-26T01:30:30Z" } }, drift: null, relations: [] }),
    history: async () => ({ attributes: [], relations: [], changes: [] }),
    relations: async () => [{ id: 1, type: "part-of", from: { id: objs[0].id, class: "home.library", name: "Films" }, to: { id: objs[2].id, class: "foundation.module", name: "jellyfin" } }],
  } as unknown as Cmdb;
  const cmdbSrv = new EnvConsoleServer({ environment: "ectest", access, version: "test", log: () => undefined, cmdb: new EnvCmdbReads(fakeCmdb, sw) }, jobs);
  const ccall = async (url: string) => {
    let out = "";
    const res = { statusCode: 200, headersSent: false, setHeader: () => undefined, write: () => true, on: () => undefined, end(d?: string) { out = d ?? ""; } };
    const req = { method: "GET", url, headers: admin, socket: { remoteAddress: "10.2.97.1", destroy: () => undefined }, on: () => undefined };
    await cmdbSrv.handle(req as unknown as IncomingMessage, res as unknown as ServerResponse);
    return { status: res.statusCode, json: () => JSON.parse(out) as { data?: unknown; error?: string | null } };
  };
  let cc = await ccall("/api/v1/cmdb");
  check(cc.status === 200 && (cc.json().data as { stacks: unknown[] }).stacks.length === 2, "GET /cmdb: the overview");
  cc = await ccall("/api/v1/cmdb/objects?class=home.library");
  check(cc.status === 200 && (cc.json().data as unknown[]).length === 2, "GET /cmdb/objects?class=: the objects of a class");
  cc = await ccall("/api/v1/cmdb/objects?class=Bad%20Class");
  check(cc.status === 400, "…a class that is not a class name is refused");
  cc = await ccall("/api/v1/cmdb/ci/00000000-0000-4000-8000-000000000001");
  check(cc.status === 200 && (cc.json().data as { attributes: { name: string }[] }).attributes.some((x) => x.name === "folders"), "GET /cmdb/ci/<id>: one object's record, as the site console's CI panel");
  cc = await ccall("/api/v1/cmdb/ci/not-an-id/history");
  check(cc.status === 400, "…an id that is not an id is refused");
  cc = await ccall("/api/v1/cmdb/sweep");
  check(cc.status === 200 && (cc.json().data as { failed: string[] }).failed[0] === "bad", "GET /cmdb/sweep: the managers' last sweep");
  cc = await ccall("/api/v1/cmdb/graph");
  const gd = cc.json().data as { objects: unknown[]; relations: { type: string }[]; declared: unknown[] };
  check(cc.status === 200 && gd.objects.length === 3 && gd.relations[0].type === "part-of" && gd.declared.length === 0, "GET /cmdb/graph: every object and relation, no models without a stack directory");
  cc = await call("GET", "/api/v1/cmdb", admin);
  check(cc.status === 200 && /no Environment CMDB/.test(cc.json().error ?? ""), "a console without a CMDB says so in the envelope");

  // ── the CMDB pages' words and routes ────────────────────────────────
  check(classPath("home.library") === "/cmdb/home/library" && classOfPath("/cmdb/home/library") === "home.library", "a class's page: /cmdb/<stack>/<class>, no dot the server would take for a file");
  check(classOfPath("/cmdb") === null && classOfPath("/cmdb/a/b/c") === null, "…and nothing else is a class's page");
  check(classCounts({ objects: 1, placeholders: 1 }) === "1 object, 1 not reported yet" && classCounts({ objects: 2, placeholders: 0 }) === "2 objects", "a class's counts in words");
  check(classOwner({ owner: "hm", stack: "home" }) === "from hm" && /productivity stack's: its manager is not installed/.test(classOwner({ owner: null, stack: "productivity" })), "who a class is from, or whose manager is missing");
  check(sweepLine({ component: "hm", time: null, report: { rc: 0, output: "reported 2\n" }, drift: { rc: 0, items: [] } }) === "reported 2 · no drift", "a manager's sweep in a line");
  check(/^report failed: refused · 1 difference/.test(sweepLine({ component: "hm", time: null, report: { rc: 1, output: "refused" }, drift: { rc: 0, items: [{}] } })), "…a failed report says why");

  // ── the CMDB browser (the graph, its ego view, the tree) ────────────
  {
    const O = (n: number, cls: string, name: string, ph = false): CmdbObject => ({ id: `00000000-0000-4000-8000-${String(n).padStart(12, "0")}`, class: cls, name, attributes: ph ? { placeholder: true } : {} });
    const mod = O(1, "foundation.module", "immich");
    const anna = O(2, "foundation.user", "anna");
    const fam = O(3, "foundation.role", "demo-family");
    const acct = O(4, "home.account", "immich/anna");
    const guests = Array.from({ length: BIG_GROUP + 2 }, (_, i) => O(10 + i, "home.account", `immich/guest${i}`));
    const objects = [mod, anna, fam, acct, ...guests];
    let rid = 0;
    const R = (type: string, a: CmdbObject, b: CmdbObject): CmdbRelationRow => ({ id: ++rid, type, from: { id: a.id, class: a.class, name: a.name }, to: { id: b.id, class: b.class, name: b.name } });
    const rels = [R("part-of", acct, mod), R("held-by", acct, anna), R("member-of", anna, fam), ...guests.map((x) => R("part-of", x, mod)), { id: 99, type: "part-of", from: { id: "gone", class: "x", name: "x" }, to: { id: mod.id, class: mod.class, name: mod.name } }];
    // The models, as the stack directory holds them.
    const sd = join(dir, "browse-stack");
    mkdirSync(join(sd, "household-manager"), { recursive: true });
    writeFileSync(join(sd, "household-manager", "descriptor.json"), JSON.stringify({ descriptor: 1, component: "household-manager", cmdbModel: "cmdb-model.json" }));
    writeFileSync(join(sd, "household-manager", "cmdb-model.json"), JSON.stringify({ relations: { "part-of": { cardinality: "n:1", ends: [["home.account", "foundation.module"]] }, "held-by": { description: "Whose account it is.", ends: [["home.account", "foundation.user"]] } } }));
    mkdirSync(join(sd, "broken"));
    writeFileSync(join(sd, "broken", "descriptor.json"), "{");
    const declared = readDeclared(sd);
    check(declared.length === 2 && declared[1].type === "held-by" && declared[1].manager === "household-manager" && declared[1].description === "Whose account it is.", "browser: the relations the installed models declare; a broken manager's left out");
    check(readDeclared(null).length === 0 && readDeclared(join(dir, "nowhere")).length === 0, "…none without a stack directory");
    const g = envGraph(objects, rels, declared);
    check(g.relations.length === rels.length - 1 && g.objects.length === objects.length, "browser graph: a relation whose end is gone is left out");
    check(startOf(g, null) === mod.id && startOf(g, anna.id) === anna.id && startOf(g, "nope") === mod.id, "…it opens on the object asked for, else the one with most relations");

    const e0 = ego(g, mod.id, [], new Set());
    const pill = e0.cards.find((c) => c.kind === "group");
    check(!!pill && pill.group!.count === BIG_GROUP + 3 && pill.group!.type === "part-of" && pill.group!.dir === "in", "ego: a group bigger than the fold size stands as one pill, with its count");
    check(e0.cards.filter((c) => c.kind === "object").length === 1, "…and none of its members on show");
    check(e0.lines.some((l) => l.source === pill!.id && l.target === mod.id && l.label === "part-of"), "…its line runs as the relation does, member to module");
    const e1 = ego(g, mod.id, [], new Set([pill!.group!.key]));
    check(e1.cards.filter((c) => c.kind === "object").length === BIG_GROUP + 4, "ego: an opened pill spreads its members");
    check(e1.lines.filter((l) => l.target === pill!.id).length === BIG_GROUP + 3 && !e1.lines.some((l) => l.source === acct.id && l.target === mod.id), "…which hang off the pill, not the module");

    const ea = ego(g, acct.id, [], new Set());
    check(ea.cards.some((c) => c.id === anna.id && c.plus) && ea.cards.some((c) => c.id === mod.id && c.plus), "ego: a neighbour with more beyond it has a +");
    check(!ea.cards.some((c) => c.kind === "missing"), "…an account held by someone misses no declared relation");
    const a1 = expand([], anna.id, acct.id);
    const eb = ego(g, acct.id, a1, new Set());
    check(eb.cards.some((c) => c.id === fam.id) && eb.cards.find((c) => c.id === anna.id)!.minus === true, "ego: + opens one more hop, and the opened card folds with −");
    const a2 = expand(a1, fam.id, anna.id);
    check(fold(a2, anna.id).length === 0 && fold(a2, fam.id).length === 1 && expand(a1, anna.id, acct.id) === a1, "…a fold takes the hops opened from it too");

    const eg = ego(g, guests[0].id, [], new Set());
    const miss = eg.cards.find((c) => c.kind === "missing");
    check(!!miss && miss.missing!.type === "held-by" && miss.missing!.classes.join() === "foundation.user" && !miss.missing!.none, "ego: a relation the model declares and the object lacks stands dashed beside it");
    check(!ego(g, mod.id, [], new Set()).cards.some((c) => c.kind === "missing"), "…asked of the relation's from-end only: a module need not have every kind of account");
    check(eg.lines.some((l) => l.dashed && l.source === guests[0].id && l.target === miss!.id), "…its line dashed, as the relation would run");
    check(missingLine(miss!.missing!, () => "User") === "held-by: none recorded" && missingLine({ ...miss!.missing!, none: true }, () => "User") === "none: no User in this environment", "…in words: none recorded, or none of that kind at all");
    check(missingTitle({ type: "granted-to", classes: ["foundation.role", "foundation.user"], none: false, description: null, manager: "pm" }, (c) => (c === "foundation.role" ? "Group" : "User")) === "Group or User", "…a type with two ends names both");
    check(ego(g, "nope", [], new Set()).cards.length === 0, "ego: an object that is not there shows nothing");

    const t = treeOf(g, new Map([["home.account", "Account"]]), "");
    check(t.map((x) => x.stack).join() === "foundation,home" && t[1].classes[0].label === "Account" && t[1].classes[0].objects.length === BIG_GROUP + 3, "tree: the Stacks, their classes by label, the objects");
    check(treeOf(g, new Map(), "anna").flatMap((x) => x.classes.flatMap((c) => c.objects.map((o) => o.name))).join() === "anna,immich/anna", "…a filter keeps the objects whose name has the text");
    check(browsePath(null) === "/cmdb/browse" && browseOfPath(browsePath(mod.id))?.id === mod.id && browseOfPath("/cmdb/browse")?.id === null && browseOfPath("/cmdb/home/library") === null, "the browser's route, with the object in it");
    void fam;
  }

  // ── the command line ────────────────────────────────────────────────
  const o = parseEnvironment(["--name", "ectest", "--group", "ectest-admins", "--firewall", "10.2.97.1"], {});
  check(o.listen[0].port === 9097 && o.stackDir === "/var/lib/tappaas/stack", "console environment: defaults for listen and the stack directory");
  check(o.cmdbTokenFile === "/var/lib/env-cmdb/reader-token" && o.cmdbUrl === "http://127.0.0.1:9098", "…and for the Environment CMDB it reads");
  done("envconsole");
}

void main();
