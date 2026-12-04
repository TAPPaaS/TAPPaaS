// envconsole.test.ts — an Environment Console (ADR-054 D7): the Stack managers
// found in the stack directory, their verbs run as their own user, sign-in by
// the environment administrators' group, the jobs API shared with the site console.

import { chmodSync, mkdirSync, mkdtempSync, readFileSync, statSync, utimesSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { IncomingMessage, ServerResponse } from "http";
import { AccessConfig, roleOf } from "../../src/access";
import { EnvConsoleServer } from "../../src/envserver";
import { parseEnvironment } from "../../src/envmain";
import { Jobs } from "../../src/jobs";
import { loadManifests } from "../../src/manifest";
import { Runner, Streamer } from "../../src/run";
import { readDescriptor, scanStack, stackArgv, stackRunner, stackStamp } from "../../src/stack";
import { check, done } from "./check";
import { HelpSpec, renderManifest } from "../../../lib/ts/src/help";
import { gateHeaders, testGate } from "./gate-fixture";
import { relationWords } from "../../web/src/relationwords";
import { EnvCmdbReads, envGraph, envModel, parseField, parseList, parseNow, parseOperation, parseUnit, readDeclared, readModelFiles, readSweep } from "../../src/envcmdb";
import { applyDerived, buildArgv, displayNameOf } from "../../web/src/argv";
import { edgeLabel } from "../../web/src/envcmdbgraph";
import { board, hereWords, listMap, ownWords, sectionWords } from "../../web/src/envboardmodel";
import { Cmdb, CmdbObject, CmdbRelationRow } from "../../src/cmdb";
import * as M from "../../web/src/envmodel";
import { curvePath, curvePoint } from "../../web/src/graphline";
import { FindingView, findingsOfModule } from "../../web/src/envfindingsmodel";
import { JobSummary, ManifestVerb } from "../../web/src/types";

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

  // ── a scan is stale when a manager's descriptor arrives or changes ──
  // An install makes the directory, then writes the descriptor into it: the
  // stack directory's own time does not move for the second step.
  const stampDir = join(dir, "stamp");
  mkdirSync(join(stampDir, "late"), { recursive: true });
  const before = stackStamp(stampDir);
  check(scanStack(stampDir, () => 0).components.length === 0 && before === stackStamp(stampDir), "stamp: the same directory gives the same stamp");
  const stackTime = statSync(stampDir).mtimeMs;
  writeFileSync(join(stampDir, "late", "descriptor.json"), "{}");
  utimesSync(stampDir, new Date(stackTime), new Date(stackTime));
  const arrived = stackStamp(stampDir);
  check(arrived !== before, "stamp: a descriptor put into a directory that was already there changes it");
  utimesSync(join(stampDir, "late", "descriptor.json"), new Date(0), new Date(0));
  check(stackStamp(stampDir) !== arrived, "stamp: a descriptor rewritten in place changes it");
  check(stackStamp(join(dir, "none")) === stackStamp(join(dir, "none")) && stackStamp(join(dir, "none")).endsWith(":-"), "stamp: a stack directory that is not there has a stamp, and does not throw");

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
  c = await call("GET", "/api/v1/environment", gateHeaders("erik", "ectest-admins", "console-ectest.site.example"));
  check(c.status === 200, "…and under console-<environment>.<domain>, its name in the default Environment");
  c = await call("GET", "/api/v1/environment", gateHeaders("lars", "installer", "console.ectest.example"));
  check(c.status === 403 && /ectest-admins/.test(c.json().error ?? ""), "the site's installer group is not let in: only the environment's administrators");
  c = await call("GET", "/api/v1/environment", { host: "console.ectest.example", "x-authentik-username": "erik", "x-authentik-groups": "ectest-admins" }, "10.2.98.5");
  check(c.status === 403, "sign-in headers from anywhere but the proxy are not believed");
  c = await call("GET", "/api/v1/me", admin);
  check(c.status === 200 && (JSON.parse(c.body) as { console?: string }).console === "environment", "GET /me says this is an Environment Console (the web app asks it first)");
  c = await call("GET", "/api/v1/assets", admin);
  check(c.status === 404, "nothing of the site is served: no /assets");
  c = await call("GET", "/api/v1/health", admin);
  check(c.status === 200 && !c.body.includes("gates") && /no foundation Stack installed/.test(c.body), "…and /health is the environment's own: its modules, here said to be unknown, never the site's gates");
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
  const mfiles = [{ manager: "hm", own: [{ name: "home.library", label: "Lib", description: "A library.", fields: [{ name: "name", description: null }, { name: "type", description: "movies …" }] }], stubs: ["foundation.module", "foundation.user"], declared: [], operations: [], lists: [], skipped: ["operation 2 left out: verb: null is not a verb"] }, { manager: "greedy", own: [{ name: "home.library", label: "Mine", description: null, fields: [] }], stubs: [], declared: [], operations: [], lists: [], skipped: [] }];
  const mdl = envModel(classRows, health, objs, mfiles);
  check(!mdl.classes.some((c) => c.name === "object") && mdl.classes.map((c) => c.name).join() === "foundation.module,foundation.user,home.library", "cmdb model: the CMDB's classes and the stubs the models name, the engine's root left out");
  const lib = mdl.classes.find((c) => c.name === "home.library")!;
  check(lib.owner === "hm" && lib.objects === 2 && lib.placeholders === 1 && lib.label === "Library" && lib.fields.length === 2, "…each with the manager that owns it, its objects and placeholders, the CMDB's label and its owner's fields");
  check(mdl.classes.find((c) => c.name === "foundation.user")!.owner === null && mdl.classes.find((c) => c.name === "foundation.user")!.objects === 0, "…a class only a stub names has no owner");
  const kept = [...classRows, { name: "home.shelf", parent: "object" }, { name: "home.box", parent: "object" }];
  const mdlKept = envModel(kept, health, [...objs, { id: "00000000-0000-4000-8000-000000000009", class: "home.box", name: "b", attributes: {} }], mfiles);
  check(!mdlKept.classes.some((c) => c.name === "home.shelf") && mdlKept.classes.find((c) => c.name === "home.box")?.objects === 1, "…a class the CMDB keeps and no installed model has is left out once no object of it is live; with one it stays");
  check(mdl.managers.join() === "hm" && mdl.problems.length === 2 && mdl.problems.some((p) => p.component === "greedy") && mdl.problems.some((p) => /operation 2 left out/.test(p.error)), "…a model the CMDB left out adds nothing; it and a left-out operation are among the problems");
  const sw = join(dir, "sweep");
  mkdirSync(sw);
  writeFileSync(join(sw, "sweep.json"), JSON.stringify({ started: "2026-11-26T01:30:00Z", ended: "2026-11-26T01:31:00Z", failed: ["bad"] }));
  writeFileSync(join(sw, "hm.json"), JSON.stringify({ component: "hm", time: "2026-11-26T01:30:30Z", report: { rc: 0, output: "reported 2" }, drift: { rc: 0, items: [{ instance: "jf", item: "x" }] } }));
  writeFileSync(join(sw, "broken.json"), "{");
  const swr = readSweep(sw);
  check(swr.failed.join() === "bad" && swr.managers.length === 1 && swr.managers[0].drift.items?.length === 1, "cmdb sweep: when it ran, what failed, each manager's report and drift; a broken file left out");
  check(readSweep(join(dir, "none")).started === null, "…no sweep yet is no sweep, not an error");
  writeFileSync(join(sw, "pm.json"), JSON.stringify({ component: "pm", time: "2026-11-26T01:30:40Z", report: { rc: 0, output: "" }, drift: { rc: 0, items: ["a"], version: 2, findings: [{ rule: "collaboration.drift", object: { class: "c.space", name: "s" }, severity: "warning" }], notDecided: [{ rule: "collaboration.x", why: "no answer" }], unreached: ["nextcloud"] } }));
  const v2 = readSweep(sw).managers.find((m) => m.component === "pm")!;
  check(v2.findings?.[0].rule === "collaboration.drift" && v2.notDecided?.[0].why === "no answer" && v2.unreached?.join() === "nextcloud" && v2.drift.items?.length === 1 && readSweep(sw).managers.find((m) => m.component === "hm")!.findings === undefined,
    "…a version 2 drift brings its findings, what was not decided and not reached; version 1 has none");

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
  let cc = await ccall("/api/v1/cmdb/model");
  check(cc.status === 200 && (cc.json().data as { classes: unknown[]; operations: unknown[] }).classes.length === 2, "GET /cmdb/model: the model");
  cc = await ccall("/api/v1/cmdb/objects?class=home.library");
  check(cc.status === 404, "…the old list of a class's objects is gone");
  cc = await ccall("/api/v1/cmdb");
  check(cc.status === 404, "…and so is the old overview");
  cc = await ccall("/api/v1/cmdb/ci/00000000-0000-4000-8000-000000000001");
  check(cc.status === 200 && (cc.json().data as { attributes: { name: string }[] }).attributes.some((x) => x.name === "folders"), "GET /cmdb/ci/<id>: one object's record, as the site console's CI panel");
  cc = await ccall("/api/v1/cmdb/ci/not-an-id/history");
  check(cc.status === 400, "…an id that is not an id is refused");
  cc = await ccall("/api/v1/cmdb/sweep");
  check(cc.status === 200 && (cc.json().data as { failed: string[] }).failed[0] === "bad", "GET /cmdb/sweep: the managers' last sweep");
  cc = await ccall("/api/v1/cmdb/graph");
  const gd = cc.json().data as { objects: unknown[]; relations: { type: string }[]; declared: unknown[] };
  check(cc.status === 200 && gd.objects.length === 3 && gd.relations[0].type === "part-of" && gd.declared.length === 0, "GET /cmdb/graph: every object and relation, no models without a stack directory");
  check((gd.objects as { placeholder: boolean; attributes: Record<string, unknown> }[]).every((o) => !("placeholder" in o.attributes)) && (gd.objects as { placeholder: boolean }[])[1].placeholder, "…each object with its attributes, the placeholder mark its own field");
  cc = await call("GET", "/api/v1/cmdb/model", admin);
  check(cc.status === 200 && /no Environment CMDB/.test(cc.json().error ?? ""), "a console without a CMDB says so in the envelope");

  // ── the words the pages say ─────────────────────────────────────────
  check(M.classCounts({ objects: 1, placeholders: 1 }) === "1 object, 1 not reported yet" && M.classCounts({ objects: 2, placeholders: 0 }) === "2 objects", "a class's counts in words");
  check(M.classOwner({ owner: "hm", stack: "home" }) === "from hm" && /productivity stack's: its manager is not installed/.test(M.classOwner({ owner: null, stack: "productivity" })), "who a class is from, or whose manager is missing");
  check(M.sweepLine({ component: "hm", time: null, report: { rc: 0, output: "reported 2\n" }, drift: { rc: 0, items: [] } }) === "reported 2 · no drift", "a manager's sweep in a line");
  check(/^report failed: refused · 1 difference/.test(M.sweepLine({ component: "hm", time: null, report: { rc: 1, output: "refused" }, drift: { rc: 0, items: [{}] } })), "…a failed report says why");
  check(M.plural("Library") === "Libraries" && M.plural("User") === "Users" && M.plural("Shared space") === "Shared spaces" && M.plural("Access") === "Access" && M.plural("Personal storage") === "Personal storage", "a heading over a list of a kind");

  // ── the CMDB's graph as the console reads it, and an object's board ─
  {
    const O = (n: number, cls: string, name: string, ph = false): CmdbObject => ({ id: `00000000-0000-4000-8000-${String(n).padStart(12, "0")}`, class: cls, name, attributes: ph ? { placeholder: true } : {} });
    const mod = O(1, "foundation.module", "immich");
    const anna = O(2, "foundation.user", "anna");
    const fam = O(3, "foundation.group", "demo-family");
    const acct = O(4, "home.account", "immich/anna");
    const guests = Array.from({ length: 8 }, (_, i) => O(10 + i, "home.account", `immich/guest${i}`));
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

    // Any object's board is drawn from that graph (Users and Modules too).
    const bm = board(g, mod.id)!;
    check(bm.sections.length === 1 && bm.sections[0].cls === "home.account" && bm.sections[0].items.length === 9 && sectionWords(bm.sections[0], "module") === "part-of this module", "board of a module: every account that is part of it in one column, however many");
    check(bm.sections[0].items.find((i) => i.object.id === acct.id)!.hangs.length === 0, "…a card does not go on about what lies off the board (who holds the account)");
    const ma = listMap(g, { classes: ["home.account"] });
    check(ma.groups[0].nodes.find((n) => n.object.id === acct.id)!.hangs.some((h) => h.cls === "foundation.user" && h.objects[0].object.id === anna.id), "a map's card does: each reads on its own");
    const mu = listMap(g, { classes: ["foundation.user", "foundation.group"] });
    const card = (id: string) => mu.groups.flatMap((x) => x.nodes).find((n) => n.object.id === id)!;
    check(card(anna.id).hangs.some((h) => h.cls === "foundation.group" && h.dir === "out") && card(fam.id).hangs.some((h) => h.cls === "foundation.user" && h.dir === "in"), "…two of the list joined without belonging name each other (a user its groups, a group its people)");
    const bu = board(g, anna.id)!;
    check(bu.sections.find((s) => s.cls === "foundation.group")!.items[0].hangs.every((h) => !h.others), "board of a user: a group with no other member has no others to count");
    const ba = board(g, acct.id)!;
    check(ba.above.length === 1 && ba.above[0].object.id === mod.id && ba.sections.length === 1 && ba.sections[0].cls === "foundation.user" && ba.missing.length === 0, "board of an account: its module above, its user beside; it misses no declared relation");
    const bg = board(g, guests[0].id)!;
    check(bg.missing.length === 1 && bg.missing[0].type === "held-by" && bg.missing[0].classes.join() === "foundation.user", "board: a relation the model declares and the object lacks is named");
    check(board(g, mod.id)!.missing.length === 0, "…asked of the relation's from-end only: a module need not have every kind of account");
    check(board(g, "nope") === null, "board: an object that is not there shows nothing");
    const bf = board(g, fam.id)!;
    check(bf.sections.length === 1 && bf.sections[0].items[0].object.id === anna.id, "board of a group: its members");
    void fam;
  }

  // ── the model the console reads, from the fixture managers' files ───
  {
    const sd = join(process.env.CONSOLE_FIXTURES ?? "test/fixtures", "..", "env-fixtures", "stack");
    const files = readModelFiles(sd);
    check(files.map((f) => f.manager).join() === "forge-manager,foundation-manager,household-manager,productivity-manager", "model files: each installed manager's, a manager without a model (media-indexer) has none");
    // The three real managers' models (verbatim copies), and the console's own fixture manager with its lists.
    const real = files.filter((f) => f.manager !== "forge-manager");
    const forge = files[0];
    const fmf = real[0];
    check(fmf.own.map((c) => c.name).join() === "foundation.module,foundation.user,foundation.group" && fmf.stubs.length === 0 && fmf.skipped.length === 0, "…its own classes and its stubs");
    check(files.every((f) => f.skipped.length === 0) && real.reduce((n, f) => n + f.operations.length, 0) === 8 + 12 + 12, "…every operation of design §3, none left out");
    const roleJoin = fmf.operations.find((o) => o.on === "foundation.group" && o.label === "Add a member")!;
    check(roleJoin.verb === "user groups" && roleJoin.values["--join"] === "{name}" && roleJoin.args.length === 0 && !roleJoin.new, "…values by flag, args none");
    check(real[2].operations.filter((o) => o.where.module === "nextcloud").length === 4, "…where: only on a Nextcloud");
    check(real[1].declared.some((d) => d.type === "open-to" && d.from === "home.library" && d.to === "home.account"), "…the relations the model declares");

    const bad = (raw: unknown): string => {
      const r = parseOperation("pm", raw);
      return typeof r === "string" ? r : "";
    };
    check(/not an object/.test(bad("space add")) && /is not a class/.test(bad({ on: "Space", verb: "x", label: "X" })) && /is not a verb/.test(bad({ on: "a.b", verb: "rm -rf /", label: "X" })), "operation: one that is not an object, a class or a verb is left out");
    check(/no label/.test(bad({ on: "a.b", verb: "x" })) && /args is not a list/.test(bad({ on: "a.b", verb: "x", label: "X", args: "{name}" })), "…no label, args not a list");
    check(/neither \{name\}/.test(bad({ on: "a.b", verb: "x", label: "X", args: ["{id}"] })) && /values\.for/.test(bad({ on: "a.b", verb: "x", label: "X", values: { for: "x" } })), "…a placeholder that is not the name or an attribute; a value that is not a flag");
    check(/nothing to fill/.test(bad({ on: "a.b", verb: "x", label: "X", new: true, args: ["{name}"] })) && /where\.k/.test(bad({ on: "a.b", verb: "x", label: "X", where: { k: [1] } })), "…a new object filled from itself; a where that is no value");
    const okOp = parseOperation("pm", { on: "a.b", verb: "space add", label: " New ", where: { n: 3 }, new: true });
    check(typeof okOp !== "string" && okOp.label === "New" && okOp.where.n === "3" && okOp.new, "…a good one, its where as words");
    const mdir = join(dir, "badmodel");
    mkdirSync(join(mdir, "pm"), { recursive: true });
    writeFileSync(join(mdir, "pm", "descriptor.json"), JSON.stringify({ component: "pm", cmdbModel: "m.json" }));
    writeFileSync(join(mdir, "pm", "m.json"), JSON.stringify({ classes: { "a.b": { label: "B" } }, operations: [{ on: "a.b", verb: "x", label: "X" }, 7, { on: "a.b" }] }));
    const bf = readModelFiles(mdir)[0];
    check(bf.operations.length === 1 && bf.skipped.length === 2 && /operation 2 left out/.test(bf.skipped[0]), "a model with malformed operations: the good ones kept, the rest said, no crash");

    // The model of the fixture CMDB, as the Stacks page draws it.
    const fx = JSON.parse(readFileSync(join(sd, "..", "cmdb.json"), "utf8")) as { classes: { name: string; parent: string | null; label?: string }[]; health: Parameters<typeof envModel>[1]; objects: CmdbObject[]; relations: CmdbRelationRow[] };
    const model = envModel(fx.classes, fx.health, fx.objects, files) as unknown as M.EnvModel;
    const mgr = (component: string, stack: string): M.EnvManager => ({ component, stack, role: "manager", module: component, version: "0.1.0", repository: null, verbs: 0 });
    const managers = [mgr("foundation-manager", "foundation"), mgr("household-manager", "home"), mgr("productivity-manager", "collaboration"), mgr("forge-manager", "forge")];
    const mv = M.modelGraph(model, managers);
    check(mv.boxes.map((b) => b.id).join() === "m:foundation-manager,m:household-manager,m:productivity-manager,m:forge-manager", "model graph: one box per installed manager, the foundation's first");
    const inBox = (box: string): M.ModelCard[] => mv.cards.filter((c) => c.box === box);
    const cardOf = (box: string, cls: string): M.ModelCard => inBox(box).find((c) => c.cls.name === cls)!;
    const boxOfCard = (id: string): string => mv.cards.find((c) => c.id === id)!.box;
    const fbox = mv.boxes[0];
    const frow = inBox(fbox.id).sort((a, b) => a.at.x - b.at.x);
    check(frow.map((c) => c.cls.label).join() === "User,Group,Module" && frow.every((c) => c.at.y === M.BOX_HEAD && !c.ref && c.tier === 0), "…the foundation's classes in one row, its band: those joined side by side");
    check(frow[1].at.x === frow[0].at.x + M.CLASS_W + M.lineGap("member-of") && fbox.w === 3 * M.CLASS_W + M.lineGap("member-of") + M.lineGap("may-use") + 2 * M.BOX_PAD && fbox.h === M.BOX_HEAD + M.CLASS_H + M.BOX_PAD, "…the room between two cards that of the line's name, the box sized to hold the row");
    const hm = "m:household-manager";
    check(mv.cards.every((c) => !c.ref) && inBox(hm).every((c) => c.cls.stack === "home") && mv.cards.filter((c) => c.cls.name === "foundation.module").length === 1, "…the foundation's classes stand once, in the band: no other box repeats them");
    check(inBox(hm).sort((a, b) => a.at.x - b.at.x).map((c) => c.cls.name).join() === "home.profile,home.account,home.library" && inBox(hm).every((c) => c.tier === 0), "…a box's classes each under the band's it is joined to: the profile under the user, the library under the module");
    check(inBox(hm).every((c) => c.at.x >= M.BOX_PAD && c.at.x + M.CLASS_W <= mv.boxes[1].w - M.BOX_PAD + 1 && c.at.y + M.CLASS_H <= mv.boxes[1].h - M.BOX_PAD + 1), "…each card inside its box");
    const line = (label: string, box: string): M.ModelLine => mv.lines.find((l) => l.label === label && l.id.startsWith(`r:${box}|`))!;
    check(line("member-of", fbox.id).side && line("member-of", fbox.id).source === "c:foundation.user" && line("member-of", fbox.id).arrow && !line("member-of", fbox.id).back, "…a line between two cards of a row runs along it, from the left one");
    const held = line("held-by", hm);
    check(!held.side && held.source === "c:foundation.user" && held.target === "c:home.account" && held.back && held.arrow, "…a line to the band runs from the band's card, its arrow at the end the relation points to");
    const leaving = mv.lines.filter((l) => boxOfCard(l.source) !== boxOfCard(l.target));
    check(leaving.length === 11 && leaving.every((l) => boxOfCard(l.source) === fbox.id && !l.side), "…a line leaves its box only to run up to the band");
    // Where each name on a line up to the band stands: the same point the graph draws it at.
    const cardAt = (id: string): { x: number; y: number } => { const c = mv.cards.find((k) => k.id === id)!; const b = mv.boxes.find((k) => k.id === c.box)!; return { x: b.at.x + c.at.x + M.CLASS_W / 2, y: b.at.y + c.at.y }; };
    const names = leaving.map((l) => ({ ...curvePoint({ x: cardAt(l.source).x, y: cardAt(l.source).y + M.CLASS_H }, cardAt(l.target), l.labelAt!), w: 12 + l.label.length * 5.5 }));
    check(leaving.every((l) => l.labelAt !== null && M.NAME_SPOTS.includes(l.labelAt)) && mv.lines.filter((l) => !leaving.includes(l)).every((l) => l.labelAt === null), "…the name of a line up to the band has its own place along the line; a line inside a box keeps its name midway");
    check(names.every((p, i) => names.every((q, j) => i === j || Math.abs(p.x - q.x) >= (p.w + q.w) / 2 || Math.abs(p.y - q.y) >= 16)) && new Set(leaving.map((l) => l.labelAt)).size > 1, "…no two of those names stand on each other");
    const [cs, ct] = [{ x: 10, y: 20 }, { x: 110, y: 100 }];
    check(curvePath(cs, ct) === "M 10,20 C 10,60 110,60 110,100" && JSON.stringify(curvePoint(cs, ct, 0)) === JSON.stringify(cs) && JSON.stringify(curvePoint(cs, ct, 1)) === JSON.stringify(ct) && JSON.stringify(curvePoint(cs, ct, 0.5)) === JSON.stringify({ x: 60, y: 60 }), "…a line down to a card leaves and arrives straight; a point on it is where the graph draws it");
    check(mv.lines.filter((l) => l.label === "part-of").length === 4 && cardOf(fbox.id, "foundation.module").self.join() === "depends-on", "…each pair once; a relation of a class to itself on its own card");
    const under = mv.boxes.slice(1);
    check(fbox.at.y === 0 && under.every((b) => b.at.y === fbox.h + M.BAND_SPACE) && under.every((b, i) => i === 0 || b.at.x === under[i - 1].at.x + under[i - 1].w + M.BOX_SPACE), "…the band on top, the other boxes side by side under it");
    check(Math.abs(fbox.at.x + fbox.w / 2 - M.modelSize(mv).w / 2) < 1 && M.modelSize(mv).w === under.reduce((w, b) => w + b.w, 0) + 2 * M.BOX_SPACE && M.modelSize(mv).h === fbox.h + M.BAND_SPACE + Math.max(...under.map((b) => b.h)), "…the band centred over them; the picture's size is theirs");
    const solo = M.modelGraph(model, [managers[1]]);
    check(solo.boxes.some((b) => b.id === "s:foundation" && b.manager === null) && solo.boxes.some((b) => b.id === "s:collaboration"), "…a Stack whose manager is not installed: a box of its own");
    check(M.modelGraph({ ...model, classes: [] }, [mgr("lonely", "x")]).boxes[0].h === M.BOX_HEAD + 24, "…a manager that records nothing still has its box");
    // A manager whose classes belong to each other: a tree, top down.
    const kc = (name: string, label: string, owner = "dm"): M.EnvModelClass => ({ name, label, description: null, stack: name.split(".")[0], owner, fields: [], objects: 1, placeholders: 0 });
    const kd = (type: string, from: string, to: string, cardinality: string) => ({ type, from, to, cardinality, description: null, manager: "dm" });
    const tree = M.modelGraph({ ...model, classes: [kc("d.org", "Project"), kc("d.repo", "Repository"), kc("d.team", "Team"), kc("d.pipe", "Pipeline"), kc("d.secret", "Secret"), kc("d.acct", "Account"), kc("f.module", "Module", "fm")],
      declared: [kd("part-of", "d.org", "f.module", "n:1"), kd("part-of", "d.repo", "d.org", "n:1"), kd("part-of", "d.repo", "f.module", "n:1"), kd("part-of", "d.team", "d.org", "n:1"), kd("builds", "d.pipe", "d.repo", "1:1"), kd("part-of", "d.secret", "d.pipe", "n:1"), kd("part-of", "d.secret", "d.org", "n:1"), kd("reads", "d.pipe", "d.secret", "n:m"),
        kd("may-write", "d.team", "d.repo", "n:m"), kd("may-read", "d.team", "d.repo", "n:m"), kd("member-of", "d.acct", "d.team", "n:m"), kd("part-of", "d.acct", "f.module", "n:1")] }, [mgr("dm", "d"), mgr("fm", "f")]);
    const tc = (cls: string): M.ModelCard => tree.cards.find((c) => c.box === "m:dm" && c.cls.name === cls)!;
    check(["f.module", "d.org", "d.repo", "d.pipe", "d.secret"].map((c) => tc(c).tier).join() === "0,1,2,3,4" && tc("d.team").tier === 2 && tc("d.acct").tier === 1, "a tree of classes: the project under its module, repositories and teams under the project, a pipeline under its repository, a secret under its pipeline");
    check(tc("d.org").at.x < tc("d.acct").at.x && tc("d.repo").at.x < tc("d.team").at.x, "…of two in a row under the same, the one with more under it first; then the one nearer what it is joined to");
    check(tc("d.repo").under === "c:d.org" && tc("d.secret").under === "c:d.pipe" && tc("d.org").under === null && tc("d.acct").under === null, "…each knows the card of the box's own it stands under, for an outline");
    const tl = (a: string, b: string): M.ModelLine | undefined => tree.lines.find((l) => l.id === `r:m:dm|${[a, b].sort().join("|")}`);
    check(!tl("d.repo", "f.module") && !tl("d.secret", "d.org") && !!tl("d.repo", "d.org") && !!tl("d.acct", "f.module"), "…a belonging said twice, directly and through another, draws only the nearer line");
    check(tl("d.team", "d.repo")!.label === "may-read · may-write" && tl("d.team", "d.repo")!.side && tc("d.team").at.x - tc("d.repo").at.x === M.CLASS_W + M.lineGap("may-read · may-write"), "…one line between two classes names every relation between them, with room for the names");
    check(tl("d.pipe", "d.secret")!.label === "part-of · reads" && !tl("d.pipe", "d.secret")!.arrow && tl("d.repo", "d.org")!.back && tl("d.repo", "d.org")!.source === "c:d.org", "…relations both ways between two classes: a line without an arrow; a belonging's arrow points up");
    // A manager whose classes belong to the foundation's: the band on top, its tree under it.
    const fc = (name: string, label: string): M.EnvModelClass => kc(name, label, "fm");
    const banded = M.modelGraph({ ...model, classes: [kc("d.org", "Project"), kc("d.repo", "Repository"), kc("d.acct", "Account"), kc("d.token", "Token"), fc("foundation.module", "Module"), fc("foundation.user", "User"), fc("foundation.group", "Group"), fc("foundation.duty", "Role")],
      declared: [kd("part-of", "d.org", "foundation.module", "n:1"), kd("part-of", "d.repo", "d.org", "n:1"), kd("part-of", "d.repo", "foundation.module", "n:1"), kd("held-by", "d.acct", "foundation.user", "n:1"), kd("part-of", "d.acct", "foundation.module", "n:1"), kd("issued-to", "d.token", "d.acct", "n:1"),
        kd("member-of", "foundation.user", "foundation.group", "n:m"), kd("may-use", "foundation.group", "foundation.module", "n:m"), kd("has", "foundation.user", "foundation.duty", "n:m")] }, [mgr("dm", "d"), mgr("fm", "foundation")]);
    const bandRow = banded.cards.filter((c) => c.box === "m:fm").sort((a, b) => a.at.x - b.at.x);
    check(banded.boxes.map((b) => b.id).join() === "m:fm,m:dm" && bandRow.map((c) => c.cls.label).join() === "Module,Group,User,Role" && bandRow.every((c) => c.tier === 0), "the band: one row, the class most lines run up to first, a user between its groups and the roles it has");
    const has = banded.lines.find((l) => l.label === "has")!;
    check(has.side && has.source === "c:foundation.user" && has.target === "c:foundation.duty" && has.arrow && !has.back, "…a user has a role: a line along the band, from the user to the role");
    const bc = (cls: string): M.ModelCard => banded.cards.find((c) => c.cls.name === cls)!;
    check(banded.cards.every((c) => !c.ref) && ["d.org", "d.acct", "d.repo", "d.token"].map((c) => bc(c).tier).join() === "0,0,1,1" && bc("d.org").at.x < bc("d.acct").at.x, "…what belongs to a class of the band is in its box's first row, under it: the project left under the module, the account right, nearer the user");
    const bl = (a: string, b: string): M.ModelLine | undefined => banded.lines.find((l) => l.id === `r:m:dm|${[a, b].sort().join("|")}`);
    check(!bl("d.repo", "foundation.module") && bl("d.org", "foundation.module")!.source === "c:foundation.module" && bl("d.org", "foundation.module")!.back && bl("d.acct", "foundation.user")!.source === "c:foundation.user", "…a belonging said twice still draws only the nearer line; a line up to the band starts at the band");
    check(M.sideBySide(["a", "b", "c"], [{ from: "a", to: "c" }]).join() === "a,c,b" && M.sideBySide(["a", "b", "c"], [{ from: "c", to: "a" }, { from: "a", to: "b" }]).join() === "c,a,b" && M.sideBySide(["a", "b"], [], (o) => o.indexOf("b")).join() === "b,a" && M.sideBySide(["a", "b", "c"], []).join() === "a,b,c", "sideBySide: the classes joined next to each other, a relation left to right, the caller's placing, else as they came");
    const noBand = M.modelGraph({ ...model, classes: [kc("d.org", "Project"), kc("e.thing", "Thing", "em")], declared: [] }, [mgr("dm", "d"), mgr("em", "e")]);
    check(noBand.boxes[1].at.y === noBand.boxes[0].h + M.BOX_SPACE && noBand.boxes.every((b) => Math.abs(b.at.x + b.w / 2 - M.modelSize(noBand).w / 2) < 1), "…without the foundation nothing joins the boxes: one under the other, centred");
    check(M.belongsTo({ cardinality: "n:1", from: "a", to: "b" }) === "from" && M.belongsTo({ cardinality: "1:n", from: "a", to: "b" }) === "to" && M.belongsTo({ cardinality: "n:m", from: "a", to: "b" }) === null && M.belongsTo({ cardinality: "n:1", from: "a", to: "a" }) === null, "belongsTo: the end that stands under the other, by cardinality");
    check(M.declaredOf({ classes: [kc("d.org", "Project"), kc("d.repo", "Repository")], declared: [kd("part-of", "d.repo", "d.org", "n:1"), kd("part-of", "d.repo", "d.org", "n:1"), kd("x", "d.org", "d.org", "n:m")] }, "d.repo").map((j) => j.words).join("|") === "Repository part-of Project (n:1)", "declaredOf: every relation a class is declared to have, each once, in words");
    check(M.pageFrom("foundation.user", "modules") === "users" && M.pageFrom("foundation.group", "modules") === "users" && M.pageFrom("foundation.module", "users") === "modules" && M.pageFrom("home.account", "modules") === "modules", "an object's page: a user or group on Users, a module on Modules, anything else where it was reached from");
    check(M.attributeRows({ fields: [{ name: "name", label: "User name", description: null }, { name: "shared", hidden: true, description: null }, { name: "email", label: "Email", description: null }, { name: "displayName", description: null }] } as unknown as M.EnvModelClass, { name: "anna", attributes: { shared: true, email: "a@x.example", displayName: "Anna" } }).map((r) => `${r.label}=${r.value}`).join("|") === "User name=anna|Email=a@x.example|display name=Anna", "an object's rows: a field's own label, the name where the model gives it one, a hidden field left out");
    const userVerbs = [{ verb: "user add" }, { verb: "status" }, { verb: "user groups" }] as ManifestVerb[];
    check(M.managerVerbs(userVerbs, "foundation-manager", model.operations).map((v) => v.verb).join() === "status", "the verbs no operation names belong to the manager");

    // An operation on an object.
    const fobj = (name: string) => envGraph(fx.objects, fx.relations, []).objects.find((o) => o.name === name)!;
    const anna = fobj("anna");
    const nc = fobj("nextcloud");
    const jf = fobj("jellyfin");
    const onAnna = M.operationsOn(model.operations, anna);
    check(onAnna.map((x) => x.manager).join() === "forge-manager,foundation-manager,household-manager,productivity-manager" && onAnna[0].ops.map((o) => o.label).join() === "New access key" && onAnna[1].ops.map((o) => o.label).join() === "Groups,Change,Remove", "operations on a person: by manager, each manager's in its model's order, the new ones not on her");
    check(M.operationsOn(model.operations, nc).flatMap((x) => x.ops.map((o) => o.label)).join() === "New shared space,Sharing policy,Default storage limit,What is used" && M.operationsOn(model.operations, jf).flatMap((x) => x.ops.map((o) => o.label)).join() === "New library", "…on a module: those whose where matches its attributes");
    check(M.newOperations(model.operations, [M.USER, M.GROUP]).map((o) => o.label).join() === "Add a user,Add a group", "…the new ones, on the list");
    const adds = [{ on: M.GROUP, new: true, where: {}, label: "Add a group" }, { on: M.GROUP, new: true, where: { kind: "team" }, label: "Add a team" }] as unknown as M.EnvOperation[];
    check(M.newOperations(adds, [M.GROUP]).length === 2 && M.newOperations(adds, [M.GROUP], { kind: "team" }).map((o) => o.label).join() === "Add a team", "…on a list narrowed to a kind: only the ones that make that kind");
    const acct = fobj("hass/mikkel");
    check(M.operationsOn(model.operations, acct)[0].ops.map((o) => o.label).join() === "Access,Password", "…on an account: by its application");

    const verb = (flag: string, repeatable: boolean): ManifestVerb => ({ verb: "user groups", keys: [["user", "groups"]], usage: "", note: null, details: null, positionals: [{ name: "name", optional: false, repeatable: false }], options: [{ flag, takesValue: true, arg: "<g>", choices: null, repeatable, description: "" }], open: false, effect: "write", preview: { kind: "apply-flag", flag: "--apply" }, destructive: false, destructiveWhen: [], readWhen: [], writeWhen: [], disruptions: [] });
    const fam = fobj("demo-family");
    const join_ = M.fillOperation(roleJoin as M.EnvOperation, fam, verb("--join", false));
    check(!("missing" in join_) && join_.fixed.length === 0 && join_.initial["--join"] === "demo-family", "fill: a value by flag from the object's name");
    const rep = M.fillOperation(roleJoin as M.EnvOperation, fam, verb("--join", true));
    check(!("missing" in rep) && Array.isArray(rep.initial["--join"]) && (rep.initial["--join"] as string[])[0] === "demo-family", "…a list where the verb repeats the option");
    const quota = model.operations.find((o) => o.on === "collaboration.storage")!;
    const fq = M.fillOperation(quota, fobj("nextcloud/anna"), null);
    check(!("missing" in fq) && fq.fixed.join() === "anna", "fill: args from an attribute ({attributes.user})");
    const fm = M.fillOperation(quota, { name: "x/y", attributes: {} }, null);
    check("missing" in fm && fm.missing === "its user is not recorded", "…an attribute the object lacks: it says which");
    const giveTo = model.operations.find((o) => o.on === "home.profile" && o.label === "Give to someone")!;
    const child = fobj("profile/child");
    const fg = M.fillOperation(giveTo, child, null);
    check(!("missing" in fg) && fg.initial["@profile"] === "child" && fg.fixed.length === 0, "fill: a value by @positional, from an attribute (a profile is named profile/<name>)");
    const mkDefault = model.operations.find((o) => o.on === "home.profile" && o.verb === "profile default")!;
    const fd = M.fillOperation(mkDefault, child, null);
    check(!("missing" in fd) && fd.fixed.join() === "child", "…its default from {attributes.profile}, not its object name");
    check(M.fillTemplate("group:{name}", fam) === "group:demo-family" && M.fillTemplate("{attributes.roles}", fam) === null, "fillTemplate: words around the name; a list attribute does not fill a word");
    const addUser = model.operations.find((o) => o.label === "Add a user")!;
    const fn = M.fillOperation(addUser, null, null);
    check(!("missing" in fn) && fn.fixed.length === 0 && Object.keys(fn.initial).length === 0, "fill: a new object starts with an empty form");
    const pw = { ...verb("--x", false), preview: { kind: "none" as const, touches: "sets a password, read from stdin" } };
    check(M.operationBlocked(addUser, null, true) !== null && M.operationBlocked(addUser, null, false) === null && /password/.test(M.operationBlocked(addUser, pw, true) ?? "") && M.operationBlocked(addUser, verb("--x", false), true) === null, "blocked: a verb the manager does not declare (once read), one that reads a password from stdin");
    // The reason is in the operator's words; the verb and the command are the tooltip's.
    const why = M.operationBlocked(addUser, null, true, model)!;
    check(why === "the Foundation Stack installed here can't do this yet" && !why.includes(addUser.manager) && !why.includes(addUser.verb), "blocked: the Stack by its name, nothing of the manager or the verb in the reason");
    check(M.operationDetail(addUser, null, true) === `${addUser.manager} has no verb "${addUser.verb}"` && M.operationDetail(addUser, null, false) === null && M.operationDetail(addUser, verb("--x", false), true) === null, "…those are the detail, and only where there is a reason");
    const whyPw = M.operationBlocked(addUser, pw, true, model)!;
    check(/asks for a password/.test(whyPw) && /the Foundation Stack's command line/.test(whyPw) && !/env-control/.test(whyPw) && M.operationDetail(addUser, pw, true) === `on env-control: ${addUser.manager} ${addUser.verb}`, "blocked by a password: where to run it in plain words, the command in the detail");
    check(M.managerWords(model, "foundation-manager") === "the Foundation Stack" && M.managerWords(model, "nobody-manager") === "nobody-manager" && M.managerWords(null, "x") === "x", "managerWords: a manager by its Stack, or its own name where no model says");
    check(M.operationReason(addUser, null, null, true, true, model) === why && M.operationReason(addUser, null, null, true, false, model) === "your sign-in may only read", "operationReason: the same words; a sign-in that may only read comes first");

    // ── forms that pick (design §7) ──────────────────────────────────
    // The fields, as the server reads them.
    const pf = (raw: unknown, isNew = false): string => {
      const r = parseField(raw, isNew);
      return typeof r === "string" ? r : "";
    };
    const good = parseField({ label: " Who ", hint: "for example 50G", choose: [{ class: "foundation.group", value: "group:{name}", related: "granted-to", where: { kind: "team" } }, { class: "foundation.user" }], also: { everyone: "Everyone" }, multiple: true, free: false });
    check(typeof good !== "string" && good.label === "Who" && good.hint === "for example 50G" && good.choose[0].related === "granted-to" && good.choose[0].where.kind === "team" && good.choose[1].value === "{name}" && good.choose[1].related === null && good.also.everyone === "Everyone" && good.multiple && !good.free, "field: label, hint, choose (class, value defaulting to {name}, related, where), also, multiple, free");
    check(/label/.test(pf({ label: 3 })) && /hint/.test(pf({ hint: "" })) && /choose is not a list/.test(pf({ choose: { class: "a.b" } })) && /is not a class/.test(pf({ choose: [{ class: "User" }] })), "…a label or hint that is no text, a choose that is no list, a class that is none: left out");
    check(/neither \{name\}/.test(pf({ choose: [{ class: "a.b", value: "{id}" }] })) && /is not a relation/.test(pf({ choose: [{ class: "a.b", related: "Member Of" }] })) && /joined to nothing/.test(pf({ choose: [{ class: "a.b", related: "member-of" }] }, true)), "…a value that names neither the name nor an attribute; a relation that is none; related on a new object");
    check(/where\.k/.test(pf({ choose: [{ class: "a.b", where: { k: {} } }] })) && /also\.x/.test(pf({ also: { x: 1 } })) && /multiple/.test(pf({ multiple: "yes" })) && /not an object/.test(pf([])), "…a where, an also or a flag of the wrong kind");
    const notes: string[] = [];
    const withBad = parseOperation("pm", { on: "a.b", verb: "space grant", label: "Give", fields: { "@who": { label: "Who" }, "--x": { choose: "a.b" }, "who": { label: "W" } } }, notes);
    check(typeof withBad !== "string" && Object.keys(withBad.fields).join() === "@who" && notes.length === 2 && notes.some((n) => /field --x left out: choose/.test(n)) && notes.some((n) => /field who left out: not a flag/.test(n)), "a malformed field: the operation kept, the field left out, said why");
    writeFileSync(join(mdir, "pm", "m.json"), JSON.stringify({ classes: { "a.b": { label: "B" } }, operations: [{ on: "a.b", verb: "x", label: "X", fields: { "--y": { also: [] } } }] }));
    const bf2 = readModelFiles(mdir)[0];
    check(bf2.operations.length === 1 && Object.keys(bf2.operations[0].fields).length === 0 && /operation 1, X \(x on a\.b\): field --y left out: also/.test(bf2.skipped[0] ?? ""), "…listed with the model's problems, no crash");
    check(Object.keys(addUser.fields).join() === "@name,--display-name,--email,--groups" && model.operations.every((op) => Object.values(op.fields).every((f) => f.label)), "the managers' models: every field of every operation has its words");

    // What a form offers, from the fixture graph.
    const gx = envGraph(fx.objects, fx.relations, []);
    const op = (on: string, label: string): M.EnvOperation => model.operations.find((o) => o.on === on && o.label === label)!;
    const opened = (name: string) => fobj(name);
    const ffor = (on: string, label: string, name: string | null, g = gx) => {
      const o = op(on, label);
      const at = name ? opened(name) : null;
      const filled = M.fillOperation(o, at, null);
      return { f: M.fieldForm(o, at, g, model, "missing" in filled ? {} : filled.initial), initial: "missing" in filled ? {} : filled.initial };
    };
    const prof = ffor(M.USER, "Profile", "anna").f;
    check(prof.labels["@profile"] === "Profile" && prof.choices["@profile"].join() === "adult,child,guest" && prof.suggestNotes["@profile"].child === "child" && prof.placeholders["@profile"] === "", "class: Profile on a person picks from the profiles, by their value template ({attributes.profile}); the verb's <profile> is not shown");
    const au = ffor(M.USER, "Add a user", null).f;
    check(au.choices["--groups"].join() === "demo-admins,demo-family,demo-users" && au.suggestNotes["--groups"]["demo-family"] === "Family" && au.multiple.join() === "--groups" && au.labels["--groups"] === "Groups", "multiple: Add a user picks several groups, each by its name people read");
    check(au.descriptions["@name"] === "The name they sign in with, in small letters, for example anna." && au.labels["--display-name"] === "Full name" && !("@name" in au.choices) && !("@name" in au.suggest), "hint: under the field; a field with nothing to pick stays a text box");
    check(au.descriptions["--groups"] === "" && !("--x" in M.fieldForm({ fields: { "--x": { label: null, hint: null, choose: [], also: {}, multiple: false, free: false } } }, null, gx, model).descriptions), "…a labelled field without a hint hides the verb's own help; an unlabelled one keeps it");
    const ug = ffor(M.USER, "Groups", "mikkel").f;
    check(ug.choices["--join"].length === 3 && ug.choices["--leave"].join() === "demo-family,demo-users" && ug.multiple.join() === "--join,--leave", "related: take out of offers only the groups the person is in (member-of, from the person)");
    const rmm = ffor(M.GROUP, "Remove a member", "demo-family");
    check(rmm.f.choices["@name"].join() === "anna,mikkel,sofie" && rmm.f.suggestNotes["@name"].anna === "Anna Holm" && rmm.f.choices["--leave"].includes("demo-family"), "…either way: remove a member offers the people in the group (member-of, to the group)");
    const addm = ffor(M.GROUP, "Add a member", "demo-family").f;
    check(addm.suggest["@name"].join() === "anna,mikkel,oma,sofie" && !("@name" in addm.choices), "free: add a member offers the users, and a name may be typed");
    const ga = ffor("collaboration.space", "Give access", "Family photos").f;
    const who = "@group:G|user:U|everyone";
    check(ga.labels[who] === "Who" && ga.choices[who][0] === "group:demo-admins" && ga.choices[who].includes("user:sofie") && ga.choices[who][ga.choices[who].length - 1] === "everyone", "value template and also: groups as group:<name>, users as user:<name>, then Everyone");
    check(ga.suggestNotes[who]["group:demo-family"] === "Family · Group" && ga.suggestNotes[who]["user:anna"] === "Anna Holm · User" && ga.suggestNotes[who].everyone === "Everyone", "…sources mixed: each choice says its kind; a fixed value its words");
    const ta = ffor("collaboration.space", "Take access away", "Board papers").f;
    check(ta.choices[who].join() === "user:anna,user:mikkel,everyone", "related, two sources: take access away offers those the space is granted to, or everyone");
    const sq = ffor("collaboration.space", "Size limit", "Family photos").f;
    check(sq.suggest["@size|none"].join() === "none" && sq.suggestNotes["@size|none"].none === "No limit" && /50G/.test(sq.descriptions["@size|none"]), "fixed values with a free one: a size, or No limit, with a hint");
    const ha = ffor(M.USER, "Home Assistant access", "anna").f;
    check(ha.choices["@none|user|admin"].join() === "none,user,admin" && ha.suggestNotes["@none|user|admin"].admin === "Administrator" && ha.labels["--outside"] === "Also from outside the home", "fixed values only: a list, each in words");
    const ns = ffor(M.GROUP, "New shared space", "demo-family");
    check(ns.initial["--for"] === "group:demo-family" && ns.f.choices["--for"].includes("group:demo-family"), "the value the form opens with is among those offered");
    const kept = M.fieldForm(op(M.USER, "New shared space"), opened("anna"), gx, model, { "--for": "user:ghost" });
    check(kept.choices["--for"].includes("user:ghost") && kept.suggestNotes["--for"]["user:ghost"] === "user:ghost", "…even one the graph does not have");
    const wf: M.EnvField = { label: "Module", hint: null, choose: [{ class: M.MODULE, value: "{name}", related: null, where: { access: "groups" } }], also: {}, multiple: false, free: false };
    check(M.fieldChoices(wf, null, gx, model).values.map((v) => v.value).join() === "hass,immich,jellyfin,vaultwarden", "where: only objects whose attributes match");
    check(M.fieldChoices({ ...wf, choose: [{ ...wf.choose[0], where: { access: "nobody" } }] }, null, gx, model).none === "No modules that fit.", "…none fits: it says so");

    // A field with nothing to choose from says so, and why.
    const noRel = { ...gx, relations: [] };
    const empty = ffor(M.GROUP, "Remove a member", "demo-admins", noRel as typeof gx).f;
    check(empty.choices["@name"].length === 0 && empty.descriptions["@name"] === "No users joined to Administrators.", "nothing to choose: no one joined to the group");
    const noObj = { objects: [], relations: [] };
    const none2 = ffor(M.USER, "Add a user", null, noObj as unknown as typeof gx).f;
    check(none2.choices["--groups"].length === 0 && none2.descriptions["--groups"] === "No groups yet.", "…no groups in the environment yet");
    const none3 = ffor(M.GROUP, "Add a member", "demo-family", { ...gx, objects: gx.objects.filter((o) => o.class !== M.USER), relations: [] }).f;
    check(none3.suggest["@name"].length === 0 && none3.descriptions["@name"] === "No users yet. Type one in.", "…a free field: one may still be typed");
    check(M.fieldChoices({ ...wf, choose: [{ class: M.USER, value: "{attributes.nope}", related: null, where: {} }] }, null, gx, model).values.length === 0, "an object that cannot fill the value template is not offered");

    // Picked values make the command.
    const man = (m: string) => JSON.parse(readFileSync(join(sd, m, "manifest.json"), "utf8")) as { verbs: ManifestVerb[] };
    const hv = (m: string, v: string) => man(m).verbs.find((x) => x.verb === v)!;
    const fa = M.fillOperation(op(M.USER, "Profile"), anna, hv("household-manager", "profile set")) as { fixed: string[]; initial: Record<string, string> };
    check(buildArgv({ bin: "household-manager", fixed: fa.fixed }, hv("household-manager", "profile set"), { ...fa.initial, "@profile": "child" }).join(" ") === "household-manager profile set anna child", "argv: a profile picked for a person");
    check(buildArgv({ bin: "foundation-manager", fixed: ["mikkel"] }, hv("foundation-manager", "user groups"), { "--join": "demo-admins,demo-users", "--leave": "demo-family" }).join(" ") === "foundation-manager user groups mikkel --join demo-admins,demo-users --leave demo-family", "…several groups picked, joined with commas");
    const fsp = M.fillOperation(op(M.GROUP, "New shared space"), fam, hv("productivity-manager", "space add")) as { fixed: string[]; initial: Record<string, string> };
    check(buildArgv({ bin: "productivity-manager", fixed: fsp.fixed }, hv("productivity-manager", "space add"), { ...fsp.initial, "@name": "Holidays", "--for": "user:anna" }).join(" ") === "productivity-manager space add Holidays --for user:anna", "…a space for a person picked in place of the group it opened with");

    // One reason for all of an object's operations is said once.
    const onAnnaOps = M.operationsOn(model.operations, anna).flatMap((x) => x.ops);
    const ro = onAnnaOps.map((o) => M.operationReason(o, anna, null, false, false));
    check(M.sharedReason(ro) === "your sign-in may only read", "a sign-in that may only read: one reason for every operation, said once");
    const rw = onAnnaOps.map((o) => M.operationReason(o, anna, null, false, true));
    check(M.sharedReason(rw) === null && M.sharedReason([]) === null && M.sharedReason(["a", "b"]) === null && M.sharedReason(["a", null]) === null, "…none when one can run, when they differ, or for no operations");
    check(M.operationReason(quota, { name: "x/y", attributes: {} }, null, false, true) === "its user is not recorded", "…the object's own lack, beside its button");

    // The routes.
    check(M.envRoute("/").page === "stacks" && M.envRoute("/activity").page === "activity" && M.envRoute("/nope").page === "none", "routes: Model, Activity, not found");
    check(M.envRoute("/model/cmdb").page === "cmdbmap" && M.envRoute("/model").page === "stacks" && M.envRoute("/model/stacks/").page === "stacks" && M.envRoute("/model/other").page === "none", "…Model's tabs: Installed Stacks at / (and /model), Functional CMDB at /model/cmdb");
    const ru = M.envRoute(M.objectPath("users", anna.id));
    check(ru.page === "users" && ru.id === anna.id && M.envRoute("/users").page === "users" && (M.envRoute("/users/") as { id: string | null }).id === null, "…Users, with the object in it");
    const rm = M.envRoute(M.detailsPath("nextcloud"));
    check(rm.page === "module" && rm.name === "nextcloud" && M.envRoute(M.objectPath("modules", nc.id)).page === "modules", "…a module's page by name, the Modules graph by id");
    const rn = M.envRoute("/modules/postgres");
    check(rn.page === "module" && rn.name === "postgres", "…a module named as the site console's page links it (/modules/<name>): its page");
    const rb = M.envRoute(`/cmdb/browse/${anna.id}`);
    check(rb.page === "browse" && rb.id === anna.id && M.envRoute("/cmdb").page === "cmdb" && M.envRoute("/cmdb/browse").page === "cmdb" && M.envRoute("/cmdb/home/library").page === "cmdb", "…the old CMDB pages are replaced; the browser's object link goes to its graph");
    check(M.pageOf("home.account", model.declared) === "users" && M.pageOf("home.library", model.declared) === "modules" && M.pageOf("collaboration.space", model.declared) === "users" && M.pageOf(M.MODULE, model.declared) === "modules", "pageOf: what joins a person is on Users, what only joins a module on Modules");

    // The lists a Stack manager declares (design §11).
    check(forge.lists.map((l) => `${l.title}|${l.path}|${l.classes.join("+")}|${l.stack}`).join() === "Repositories|repositories|forge.repository|forge,Access keys|keys|forge.key|forge" && real.every((f) => f.lists.length === 0), "lists: read from a manager's model, with its Stack; the real managers declare none yet");
    check(forge.lists[0].about === "the code and configuration this environment keeps, and whose it is" && forge.lists[1].about === null, "…about, where it says one");
    const badList = (raw: unknown): string => {
      const r = parseList("pm", "x", raw);
      return typeof r === "string" ? r : "";
    };
    check(/not an object/.test(badList("Repos")) && /title is not/.test(badList({ path: "a", classes: ["a.b"] })) && /title is not/.test(badList({ title: "x".repeat(41), path: "a", classes: ["a.b"] })), "list: one that is not an object, or without a short title, is left out");
    check(/path "Repos" is not/.test(badList({ title: "R", path: "Repos", classes: ["a.b"] })) && /is not lower case/.test(badList({ title: "R", path: "a_b", classes: ["a.b"] })) && /is not lower case/.test(badList({ title: "R", path: "-a", classes: ["a.b"] })) && /is not lower case/.test(badList({ title: "R", classes: ["a.b"] })), "…a path that is not lower case letters, digits and hyphens");
    check(["users", "modules", "health", "activity", "stacks", "lists"].every((p) => /console's own pages/.test(badList({ title: "R", path: p, classes: ["a.b"] }))), "…a path that is one of the console's own pages");
    check(/classes is not/.test(badList({ title: "R", path: "r", classes: [] })) && /classes is not/.test(badList({ title: "R", path: "r", classes: "a.b" })) && /"Repo" is not a class/.test(badList({ title: "R", path: "r", classes: ["Repo"] })) && /"foundation" is not a class/.test(badList({ title: "R", path: "r", classes: ["foundation"] })) && /listed twice/.test(badList({ title: "R", path: "r", classes: ["a.b", "a.b"] })), "…classes that are none, not classes, or one twice");
    check(/about is not/.test(badList({ title: "R", path: "r", classes: ["a.b"], about: "" })) && /about is not/.test(badList({ title: "R", path: "r", classes: ["a.b"], about: "x".repeat(161) })) && /order is not one of/.test(badList({ title: "R", path: "r", classes: ["a.b"], order: 1 })), "…an empty or long about, a key it does not know");
    const goodList = parseList("pm", "dev", { title: " Repositories ", path: "repo-2", classes: ["a.b", "a.c"], about: " Ours. " });
    check(typeof goodList !== "string" && goodList.title === "Repositories" && goodList.about === "Ours." && goodList.classes.join() === "a.b,a.c" && goodList.manager === "pm" && goodList.stack === "dev", "…a good one, trimmed, its classes in order");
    const ldir = join(dir, "lists");
    const listModel = (comp: string, stack: string, model: Record<string, unknown>): void => {
      mkdirSync(join(ldir, comp), { recursive: true });
      writeFileSync(join(ldir, comp, "descriptor.json"), JSON.stringify({ component: comp, stack, cmdbModel: "m.json" }));
      writeFileSync(join(ldir, comp, "m.json"), JSON.stringify(model));
    };
    listModel("am", "alpha", { classes: { "alpha.a": { label: "A" }, "alpha.b": { label: "B" }, "beta.x": { stub: { owner: "beta" } } }, lists: [{ title: "As", path: "as", classes: ["alpha.a", "gone.z"] }, { title: "Gone", path: "gone", classes: ["gone.z"] }, { title: "As again", path: "as", classes: ["alpha.b"] }, { title: "Bad", path: "Bad", classes: ["alpha.a"] }, { title: "Stubs", path: "x", classes: ["beta.x"] }] });
    listModel("bm", "beta", { classes: { "beta.x": { label: "X" } }, lists: [{ title: "Also as", path: "as", classes: ["beta.x"] }, { title: "Xs", path: "xs", classes: ["beta.x", "alpha.a"] }] });
    listModel("cm", "gamma", { classes: { "gamma.g": { label: "G" } }, lists: { title: "G", path: "g", classes: ["gamma.g"] } });
    listModel("refused", "delta", { classes: { "delta.d": { label: "D" } }, lists: [{ title: "Ds", path: "ds", classes: ["delta.d"] }] });
    const lfiles = readModelFiles(ldir);
    check(lfiles[0].lists.length === 4 && /list 4 left out: "Bad": path "Bad"/.test(lfiles[0].skipped.join()) && /lists is not a list/.test(lfiles[2].skipped.join()), "lists in a model: a malformed one left out and said; lists that are not a list said");
    const lm = envModel([], { modelProblems: [{ component: "refused", error: "x" }] } as Parameters<typeof envModel>[1], [], lfiles);
    check(lm.lists.map((l) => `${l.manager}:${l.path}:${l.classes.join("+")}`).join() === "am:as:alpha.a,am:x:beta.x,bm:xs:beta.x+alpha.a", "…the model's lists: in the managers' order, a class of another installed manager's model allowed");
    const lp = lm.problems.map((p) => `${p.component}: ${p.error}`).join("\n");
    check(/am: list "As": gone\.z left out, no installed Stack manager's model has it/.test(lp) && /am: list "Gone" left out: none of its classes is installed/.test(lp), "…a class no installed model has is left out of its list; a list left with none is left out; both said");
    check(/am: list "As again" left out: its path as is taken by another of its lists/.test(lp) && /bm: list "Also as" left out: its path as is taken by a list of am/.test(lp), "…a path an earlier list took, its own manager's or another's, is left out and said");
    check(!lm.lists.some((l) => l.manager === "refused"), "…a model the CMDB left out declares no lists");
    // The roles a Stack uses (ADR-057 D3): named in its model, the same name the same role.
    listModel("rm1", "devops", { classes: { "devops.x": { label: "X" } }, roles: [{ name: "release-manager", label: "Release manager", about: "Moves the release lines." }, { name: "Bad Name" }] });
    listModel("rm2", "tracker", { classes: { "tracker.x": { label: "X" } }, roles: [{ name: "release-manager" }, { name: "reviewer", label: "Reviewer" }] });
    const srm = envModel([], {} as Parameters<typeof envModel>[1], [], readModelFiles(ldir));
    check(srm.roles.map((r) => `${r.name}:${r.managers.join("+")}:${r.label}`).join() === "release-manager:rm1+rm2:Release manager,reviewer:rm2:Reviewer" && srm.problems.some((p) => p.component === "rm1" && /role 2 left out/.test(p.error)),
      "roles: read from the managers' models, one role for one name whichever Stacks name it; a malformed one left out and said");

    // The pages of objects and the menu.
    const pages = M.listPages(model);
    check(pages.map((p) => p.page).join() === "users,modules,lists/repositories,lists/keys" && pages[0] === M.USERS_PAGE && pages[1] === M.MODULES_PAGE, "pages of objects: Users and Modules, then each list a manager declares, in its model's order");
    check(pages[2].title === "Repositories" && pages[2].find === "Find a repository" && pages[2].pick === "a repository" && pages[2].back === "Repositories" && pages[3].find === "Find an access key" && pages[3].about === null && pages[2].manager === "forge-manager", "…a list's words: the search box and the hint from its classes' labels");
    check(M.listPages(null).length === 2 && M.listPages({ ...model, lists: undefined }).length === 2, "…Users and Modules only, before the model is read or from an older server");
    const teams = M.listPages({ ...model, lists: [{ manager: "foundation-manager", stack: "foundation", title: "Teams", path: "teams", classes: [M.GROUP], about: null, where: { kind: "team" } }] }).find((p) => p.page === "lists/teams")!;
    check(teams.heading === "Teams" && teams.find === "Find in teams" && teams.where!.kind === "team", "a list of one class narrowed is headed by its own name: Teams, not Groups");
    check(pages.filter((p) => p.manager).every((p) => p.heading === undefined), "…a list of whole classes keeps their names");
    check(M.classNamed(model, M.USER) && !M.classNamed(model, "nobody.knows") && !M.classNamed(null, M.USER), "classNamed: a class no installed model names has no words of its own");
    check(M.jobsWords(0) === "" && M.jobsWords(1) === "1 job" && M.jobsWords(3) === "3 jobs", "jobsWords: a count with its word, nothing for none");
    check(M.alternatives(["repository", "organisation", "token"]) === "a repository, an organisation or a token" && M.alternatives(["user"]) === "a user" && M.alternatives([]) === "", "…several kinds in words");
    const items = (menu: M.MenuEntry[]): string => menu.map((e) => (e.kind === "heading" ? `[${e.label}]` : `${e.label}=${e.to}`)).join(",");
    check(items(M.envMenu(model)) === "Model=/,Wizards=/wizards,Health=/health,Activity=/activity,[Foundation],Users=/users,Modules=/modules,[Forge],Repositories=/lists/repositories,Access keys=/lists/keys", "menu: Model, Wizards, Health, Activity, then Foundation's entries, then a manager's lists under its Stack's name");
    check(items(M.envMenu(null)) === "Model=/,Wizards=/wizards,Health=/health,Activity=/activity,[Foundation],Users=/users,Modules=/modules", "…before the model is read: the four and Foundation's two");
    const two = { ...model, lists: [...(model.lists ?? []), { manager: "household-manager", stack: "home", title: "Accounts", path: "accounts", classes: ["home.account"], about: null }] };
    check(items(M.envMenu(two)) === "Model=/,Wizards=/wizards,Health=/health,Activity=/activity,[Foundation],Users=/users,Modules=/modules,[Forge],Repositories=/lists/repositories,Access keys=/lists/keys,[Home],Accounts=/lists/accounts", "…several managers' lists: each under its Stack's name");
    check(M.stackLabel("devops") === "DevOps" && M.stackLabel("foundation") === "Foundation", "…a Stack's name as the menu shows it");
    // The wizards (ADR-056 D5): on the Wizards page under their Stack's name, not in the menu.
    const wz = (manager: string, stack: string | null, title: string, path: string) => ({ manager, stack, title, path, about: null, answers: [], pages: [], steps: [] });
    const withWizards = { ...two, wizards: [wz("household-manager", "home", "Set up a child", "home-child"), wz("forge-manager", "forge", "Set up a project", "project"), wz("foundation-manager", "foundation", "Add a person", "person"), wz("household-manager", "home", "Set up a guest", "home-guest"), wz("plain-manager", null, "Set up items", "plain-items")] };
    check(items(M.envMenu(withWizards)) === items(M.envMenu({ ...two, wizards: [] })), "a manager's wizards are not menu entries: the menu is the same with them");
    const groups = M.wizardGroups(withWizards);
    check(groups.map((g) => `${g.heading}:${g.wizards.map((w) => w.path).join("+")}`).join() === "Foundation:person,Home:home-child+home-guest,Forge:project,plain-manager:plain-items",
      "the Wizards page: a group per Stack under its name, Foundation's first, then in the models' order; a manager without a Stack under its own name");
    check(M.wizardGroups(null).length === 0 && M.wizardGroups({ wizards: undefined }).length === 0 && M.wizardGroups({ wizards: [] }).length === 0, "…no groups before the model is read, or when no manager offers a wizard");
    check(M.WIZARDS_PATH === "/wizards" && M.wizardPath("home-child") === "/wizards/home-child", "…a wizard's address is under the page's");
    check(relationWords({ roles: ["developer", { role: "release-manager", for: "billing" }] }) === "roles: developer, release-manager for billing" && relationWords({ roles: [] }) === "roles: none", "a membership's roles in words, one held for a part said so");
    check(M.USERS_PAGE.classes.join() === "foundation.user,foundation.group,foundation.role,foundation.duty", "the Users page lists users, groups and teams, and the environment's roles");
    check(M.envRoute("/wizards").page === "wizards" && JSON.stringify(M.envRoute("/wizards/template-items")) === '{"page":"wizard","path":"template-items"}' && M.envRoute("/wizards/Bad").page === "none", "the Wizards page is /wizards; /wizards/<path> is the page with that wizard opened");

    // A list's routes.
    const repo = fobj("home-automations");
    const key = fobj("anna/laptop");
    const rl = M.envRoute("/lists/repositories");
    check(rl.page === "list" && rl.at === "lists/repositories" && rl.id === null && M.listPath(rl.at) === "/lists/repositories", "routes: a manager's list");
    const rlo = M.envRoute(M.objectPath("lists/repositories", repo.id));
    check(rlo.page === "list" && rlo.at === "lists/repositories" && rlo.id === repo.id && M.objectPath("lists/keys", key.id) === `/lists/keys/${key.id}`, "…with the object in it");
    check(M.envRoute("/lists").page === "none" && M.envRoute("/lists/Repos").page === "none" && M.envRoute(`/lists/a/${repo.id}/more`).page === "none" && (M.envRoute("/lists/keys/") as { id: string | null }).id === null, "…not a list's address: not found");

    // Where an object belongs.
    check(M.pageFrom("forge.repository", "users", pages) === "lists/repositories" && M.pageFrom("forge.key", "lists/repositories", pages) === "lists/keys" && M.pageFrom(M.USER, "lists/keys", pages) === "users" && M.pageFrom(M.MODULE, "lists/keys", pages) === "modules", "an object's page: the list that holds its class, from anywhere");
    check(M.pageFrom("home.account", "lists/keys", pages) === "lists/keys" && M.pageFrom("forge.key", "users") === "users", "…a class no list holds stays where it was reached from");
    const greedy = M.listPages({ ...model, lists: [{ manager: "x", stack: null, title: "People", path: "people", classes: [M.USER, "forge.key"], about: null }, ...(model.lists ?? [])] });
    check(M.pageFrom(M.USER, "lists/people", greedy) === "users" && M.pageFrom("forge.key", "users", greedy) === "lists/people" && M.pageHolding("home.account", greedy) === null, "…Users and Modules first, then the first list that holds it");
    check(M.pageOf("forge.key", model.declared, pages) === "lists/keys" && M.pageOf("forge.repository", model.declared, pages) === "lists/repositories" && M.pageOf("home.account", model.declared, pages) === "users" && M.pageOf("forge.key", model.declared) === "users", "pageOf: a class a list holds on that list; the rest as before");

    // The lists, a module's holdings, its drift and its jobs.
    const fg2 = envGraph(fx.objects, fx.relations, []) as unknown as M.EnvSweep & Parameters<typeof M.listOf>[0];
    check(M.listOf(fg2, M.USER, "").map((o) => o.name).join() === "anna,mikkel,oma,sofie" && M.listOf(fg2, M.USER, "holm").length === 3, "lists: by name; a search matches the name people read");
    check(M.listOf(fg2, "collaboration.space", "").pop()!.placeholder, "…placeholders last");
    const holds = M.holdingsOf(fg2, nc.id);
    check(holds.map((h) => `${h.cls}:${h.objects.length}`).join() === "collaboration.space:3,collaboration.storage:3", "holdings: what other Stacks record in a module, by class; not its groups or the modules it needs");
    check(M.related(fg2, nc.id, "depends-on", "out").map((o) => o.name).join() === "postgres", "related: one relation, one way");
    const sweep: M.EnvSweep = { started: null, ended: "x", failed: [], managers: [{ component: "pm", time: null, report: { rc: 0, output: "" }, drift: { rc: 0, items: [{ instance: "nextcloud", item: "a" }, { instance: "other", item: "b" }] } }, { component: "hm", time: null, report: { rc: 0, output: "" }, drift: { rc: 0, items: null } }] };
    check(M.driftOfModule(sweep, "nextcloud").length === 1 && M.driftOfModule(sweep, "nextcloud")[0].items.length === 1 && M.driftOfModule(sweep, "jellyfin").length === 0, "drift: the last sweep's items for one module");
    const job = (bin: string, verb_: string, argv: string[]): JobSummary => ({ bin, verb: verb_, argv: [bin, ...argv] }) as JobSummary;
    const jobs = [job("productivity-manager", "storage quota", ["storage", "quota", "anna", "50G"]), job("household-manager", "films limit", ["films", "limit", "anna"]), job("productivity-manager", "usage", ["usage"]), job("foundation-manager", "status", ["status", "--json"]), job("productivity-manager", "space quota", ["space", "quota", "Board papers", "50G"])];
    check(M.jobsOfModule(jobs, fg2, model, nc.id).map((j) => j.verb).join() === "storage quota,usage,space quota", "jobs of a module: naming what it holds in its manager's calls, or a verb offered on it");
    check(M.jobsOfModule(jobs, fg2, model, jf.id).map((j) => j.verb).join() === "films limit", "…a person's film limits is Jellyfin's, not Nextcloud's");

    // The object's view.
    const cls = model.classes.find((c) => c.name === M.USER);
    check(M.attributeRows(cls, anna).map((r) => r.label).join() === "User name,Full name,Email,state" && M.fieldWords("maxParentalRating") === "max parental rating" && M.attributeRows(undefined, { attributes: { b: true, a: [1, 2] } }).map((r) => r.value).join() === "1, 2,yes", "attributes: the fields the model declares, in its order; without a model all, in words");
    check(M.driftRows([{ item: "quota", desired: "50G", actual: null }]).join() === "quota: —, wanted 50G" && M.driftRows({ viewers: { desired: ["anna"], actual: ["anna", "mikkel"] } }).join() === "viewers: anna, mikkel, wanted anna" && M.driftRows(null).length === 0 && M.driftRows("odd").join() === "odd", "drift: items, a map of fields, text, or none");
    check(/every user/.test(M.accessWords("everyone")) && /no sign-in/.test(M.accessWords("none")) && M.accessWords(undefined) === "not reported", "a module's access in words");
    check(/outside this environment/.test(M.accessWords("groups", 0)) && !/outside/.test(M.accessWords("groups", 2)), "…gated only on groups outside the environment is not read as nobody");
    const vw = fobj("vaultwarden");
    check(vw.attributes.access === "groups" && M.related(fg2, vw.id, "may-use", "in").length === 0, "…as the fixture's vaultwarden: access groups, no may-use");

    // ── what is set now, beside the button that changes it (design §9) ──
    const nowOk = parseNow({ from: { relation: "held-by", class: "home.account", where: { application: "jellyfin" } }, fields: ["sessions", "remote"], none: " no Jellyfin account ", title: "Films" });
    check(typeof nowOk !== "string" && nowOk.from!.relation === "held-by" && nowOk.from!.class === "home.account" && nowOk.from!.where.application === "jellyfin" && nowOk.fields.join() === "sessions,remote" && nowOk.show === null && nowOk.none === "no Jellyfin account" && nowOk.title === "Films", "now: from (relation, class, where), fields, none, title");
    const nowShow = parseNow({ show: "{name} {label} {attributes.quota}" });
    const nowTitle = parseNow({ title: "Members" });
    check(typeof nowShow !== "string" && nowShow.from === null && nowShow.show === "{name} {label} {attributes.quota}" && typeof nowTitle !== "string" && nowTitle.show === null && nowTitle.fields.length === 0, "…show with {name}, {label} and an attribute, from the object itself; a title alone joins another's row");
    const nowBad = (raw: unknown, isNew = false): string => {
      const r = parseNow(raw, isNew);
      return typeof r === "string" ? r : "";
    };
    check(/not an object/.test(nowBad("x")) && /nothing set yet/.test(nowBad({ show: "{label}" }, true)) && /colour is not one of/.test(nowBad({ show: "{label}", colour: "red" })), "now: not an object, on a new object, a key it does not know: left out");
    check(/relation/.test(nowBad({ from: { relation: "Held By", class: "a.b" }, show: "{label}" })) && /class/.test(nowBad({ from: { relation: "held-by" }, show: "{label}" })) && /from: where\.k/.test(nowBad({ from: { relation: "r", class: "a.b", where: { k: {} } }, show: "x" })), "…a from without a relation or a class, or with a where that is no value");
    check(/\{id\} is not/.test(nowBad({ show: "{id}" })) && /fields is not a list/.test(nowBad({ fields: "quota" })) && /fields is not a list/.test(nowBad({ fields: [] })) && /both/.test(nowBad({ show: "x", fields: ["a"] })), "…a show naming what it may not, fields that are no list, show and fields both");
    check(/nothing to read/.test(nowBad({ none: "none" })) && /nothing to read/.test(nowBad({ title: "T", from: { relation: "r", class: "a.b" } })) && /none is not/.test(nowBad({ show: "x", none: 3 })) && /title is not/.test(nowBad({ show: "x", title: "" })), "…nothing to read, a none or a title that is no text");
    const nowNotes: string[] = [];
    const withBadNow = parseOperation("pm", { on: "a.b", verb: "x", label: "X", now: { show: "{id}" } }, nowNotes);
    check(typeof withBadNow !== "string" && withBadNow.now === null && nowNotes.length === 1 && /X \(x on a\.b\): now left out: show/.test(nowNotes[0]), "a malformed now: the operation kept as a plain button, said why");
    check(parseUnit("bytes") === "bytes" && parseUnit(undefined) === null && /not one the console knows/.test(String(parseUnit("GB"))), "unit: bytes, none, or one the console does not know");
    writeFileSync(join(mdir, "pm", "m.json"), JSON.stringify({ classes: { "a.b": { label: "B", fields: { quota: { unit: "bytes" }, size: { unit: "GiB" } } } }, operations: [{ on: "a.b", verb: "x", label: "X", now: { fields: "quota" } }] }));
    const bf3 = readModelFiles(mdir)[0];
    check(bf3.own[0].fields.map((f) => `${f.name}:${f.unit}`).join() === "quota:bytes,size:null" && bf3.operations[0].now === null && bf3.skipped.some((x) => /class a\.b, field size: unit "GiB"/.test(x)) && bf3.skipped.some((x) => /operation 1, X \(x on a\.b\): now left out/.test(x)), "…listed with the model's problems: a unit left out, a now left out, no crash");
    check(model.classes.find((c) => c.name === "home.account")!.fields.find((f) => f.name === "quota")!.unit === "bytes" && model.operations.filter((o) => o.now && o.manager !== "forge-manager").length === 18, "the managers' models: sizes in bytes; every operation with a value now says where it is read");

    check(M.sizeWords(21474836480) === "20 GB" && M.sizeWords(36864) === "36 KB" && M.sizeWords(Math.round(6.1 * 1024 ** 3)) === "6.1 GB" && M.sizeWords(500) === "500 B", "sizes as the applications say them: 20 GB, 36 KB, 6.1 GB, 500 B");
    check(M.fieldValue(model, "collaboration.storage", "quota", 53687091200) === "50 GB" && M.fieldValue(model, "collaboration.storage", "quota", "1024") === "1 KB" && M.fieldValue(model, "home.account", "sessions", 3) === "3" && M.fieldValue(model, "home.account", "remote", false) === "no", "unit bytes: a size; any other field as the view shows it");

    const nowOf = (name: string) => M.nowGroups(M.operationsOn(model.operations, fobj(name)), fobj(name), gx, model);
    const rowsOf = (name: string): Record<string, string> => Object.fromEntries(nowOf(name).flatMap((grp) => grp.rows.map((r) => [r.title, r.value.join(" | ")])));
    const annaNow = nowOf("anna");
    check(annaNow.map((x) => `${x.manager}:${x.rows.map((r) => r.title).join("/")}:${x.plain.map((o) => o.label).join("/")}`).join() === "forge-manager::New access key,foundation-manager:Groups/Name and email:Remove,household-manager:Profile/Film limits/Picture storage/Home Assistant access:Home Assistant password,productivity-manager:Storage limit:New shared space", "now: each manager's rows, then its plain buttons");
    const ar = rowsOf("anna");
    check(ar.Groups === "Administrators, Family, Users" && ar["Name and email"] === "Full name: Anna Holm | Email: anna@holm.example", "…from a relation: the groups she is in, by the names people read; from herself: fields, each with its label");
    check(ar.Profile === "adult" && ar["Picture storage"] === "200 GB, 90 GB used" && ar["Storage limit"] === "100 GB, 38 GB used" && ar["Home Assistant access"] === "Access: admin | Also from outside the home: yes", "…{label}, sizes in bytes, where: the account in that application only");
    check(ar["Film limits"] === "Age rating limit: none | Streaming from outside the home: yes | Speed limit from outside, Mbit/s: none | Limit on streams at once: 3 | Downloading to a device: yes", "…a field it lacks reads none (no limit)");
    const sr = rowsOf("sofie");
    check(sr["Picture storage"] === "20 GB, 6.1 GB used" && sr["Storage limit"] === "none, 36 KB used" && sr["Home Assistant access"] === "no Home Assistant account" && sr.Profile === "child" && /Age rating limit: 11/.test(sr["Film limits"]), "…an attribute it lacks in show reads none; no object: the none words");
    const or = rowsOf("oma");
    check(or.Groups === "Users" && or["Name and email"] === "neither recorded" && or.Profile === "none" && or["Film limits"] === "no Jellyfin account" && or["Storage limit"] === "no Nextcloud storage yet", "…a user with almost nothing: every row says what is missing, none by default");
    check([...M.shownInRows(annaNow)].sort().join() === "displayName,email" && M.attributeRows(cls, anna).filter((r) => !M.shownInRows(annaNow).has(r.name)).map((r) => r.label).join() === "User name,state", "…a value its own row shows is not repeated among the object's rows");
    const famNow = nowOf("demo-family")[0];
    check(famNow.rows.length === 1 && famNow.rows[0].title === "Members" && famNow.rows[0].ops.map((o) => o.label).join() === "Add a member,Remove a member" && famNow.rows[0].value.join() === "Anna Holm, Mikkel Holm, Sofie Holm" && famNow.plain.map((o) => o.label).join() === "Remove", "title: two operations share one row, each its own button; the first that reads gives the value");
    const spNow = nowOf("Family photos")[0];
    check(spNow.rows.map((r) => `${r.title}=${r.value.join()}=${r.ops.length}`).join(";") === "Access=group demo-family (write)=2;Size limit=200 GB, 61 GB used=1" && spNow.plain.map((o) => o.label).join() === "Stop managing" && [...M.shownInRows([spNow])].sort().join() === "grants,quota,size", "…a space: who has it and how, its size limit");
    check(rowsOf("Recipes").Access === "everyone (read)" && rowsOf("Board papers")["Size limit"] === "none, 2 GB used", "…open to everyone; no limit");
    const old = nowOf("Old projects")[0];
    check(old.rows.every((r) => r.unread && r.value.join() === "not reported yet") && old.rows.length === 2, "a value that cannot be read: what it comes from is not reported yet; the row keeps its buttons");
    const ghost = { id: "g1", class: "collaboration.storage", name: "nextcloud/oma", displayName: null, placeholder: true, attributes: {} };
    const ghost2 = { ...ghost, id: "g2", name: "nextcloud2/oma" };
    const omaObj = fobj("oma");
    const storageNow = model.operations.find((o) => o.on === M.USER && o.label === "Storage limit")!.now!;
    const gg = { objects: [...gx.objects, ghost], relations: [...gx.relations, { id: "x1", type: "owned-by", from: "g1", to: omaObj.id }] };
    check(JSON.stringify(M.nowValue(storageNow, omaObj, gg, model)) === JSON.stringify({ value: ["not reported yet"], unread: true }), "…joined, but not reported: not reported yet");
    const gm = { objects: [...gx.objects, ghost2], relations: [...gx.relations, { id: "x2", type: "owned-by", from: "g2", to: fobj("anna").id }] };
    check(M.nowValue(storageNow, fobj("anna"), gm, model).value.join(" | ") === "100 GB, 38 GB used | 1 more not reported yet", "…one reported, one not: the one, and that another is not reported yet");
    const selfJoin = { objects: gx.objects, relations: [...gx.relations, { id: "x3", type: "member-of", from: omaObj.id, to: omaObj.id }] };
    check(M.nowValue({ from: { relation: "member-of", class: M.USER, where: {} }, show: "{name} as {label}", fields: [], none: null, title: null }, omaObj, selfJoin, model).value.join() === "none", "…never the object itself; {name}; none by default");
    check(M.nowValue({ from: null, show: "{name} as {label}", fields: [], none: null, title: null }, fobj("anna"), gx, model).value.join() === "anna as Anna Holm", "show: {name} and {label}");
    const justTitle = M.nowGroups([{ manager: "x", ops: [{ ...model.operations[0], on: M.USER, new: false, now: { from: null, show: null, fields: [], none: null, title: "Alone" } }] }], fobj("anna"), gx, model)[0];
    check(justTitle.rows.length === 0 && justTitle.plain.length === 1, "…a row no operation reads: its operations stay plain buttons");
    const ncNow = nowOf("nextcloud")[0];
    check(ncNow.rows.length === 0 && ncNow.plain.map((o) => o.label).join() === "New shared space,Sharing policy,Default storage limit,What is used", "a Nextcloud: its sharing policy and default limit are not reported, plain buttons");
    const acNow = nowOf("jellyfin/sofie")[0];
    check(acNow.rows.length === 1 && acNow.rows[0].title === "Film limits" && acNow.rows[0].value.length === 5 && [...M.shownInRows([acNow])].length === 5 && rowsOf("hass/mikkel").Access === "Access: user | Also from outside the home: no" && rowsOf("immich/anna")["Picture storage"] === "200 GB, 90 GB used", "an account: its own limits, not repeated among its rows");
    const prNow = rowsOf("profile/child");
    const prCls = model.classes.find((c) => c.name === "home.profile");
    check(M.attributeRows(prCls, fobj("profile/child")).find((r) => r.name === "pictureQuota")!.value === "10 GB" && M.unitValue(null, 1024) === "1024", "an object's own rows: a size in bytes as one, any other number as it is");
    check(prNow["Who has it"] === "Sofie Holm" && prNow["The household's default"] === "no" && rowsOf("profile/adult")["Who has it"] === "Anna Holm, Mikkel Holm", "a profile: who has it, whether it is the default");
  }

  // ── the command line ────────────────────────────────────────────────
  const o = parseEnvironment(["--name", "ectest", "--group", "ectest-admins", "--firewall", "10.2.97.1"], {});
  check(o.listen[0].port === 9097 && o.stackDir === "/var/lib/tappaas/stack", "console environment: defaults for listen and the stack directory");
  check(o.cmdbTokenFile === "/var/lib/env-cmdb/reader-token" && o.cmdbUrl === "http://127.0.0.1:9098", "…and for the Environment CMDB it reads");
  // ── teams in the console (ADR-057 T2), and display names proposed from names ───
  {
    check(displayNameOf("tappaas-community") === "Tappaas community" && displayNameOf("release_manager") === "Release manager" && displayNameOf("") === "", "a display name from a name: separators as spaces, the first letter upper case");
    const d = { "--display-name": "@name" };
    let v = applyDerived({}, { "@name": "tappaas-c" }, d);
    v = applyDerived(v, { ...v, "@name": "tappaas-community" }, d);
    check(v["--display-name"] === "Tappaas community", "…proposed as the name is typed");
    v = applyDerived(v, { ...v, "--display-name": "Community" }, d);
    v = applyDerived(v, { ...v, "@name": "tappaas-comm" }, d);
    check(v["--display-name"] === "Community", "…and once someone types their own, it stays theirs");
    const f = parseField({ label: "Display name", from: "@name" }, true);
    check(typeof f !== "string" && f.from === "@name" && typeof parseField({ from: "name" }) === "string", "a field may be proposed from another (from), named as a flag or @positional");
    const l = parseList("foundation-manager", "foundation", { title: "Teams", path: "teams", classes: ["foundation.group"], where: { kind: "team" } });
    check(typeof l !== "string" && l.where.kind === "team", "a list may hold only objects whose attributes match (where)");
    const teamG = { objects: [
      { id: "t1", class: M.GROUP, name: "tappaas-community", displayName: "TAPPaaSCommunity", placeholder: false, attributes: { kind: "team" } },
      { id: "t2", class: M.GROUP, name: "tappaas-admins", displayName: null, placeholder: false, attributes: { kind: "admins" } },
      { id: "u1", class: M.USER, name: "andreas", displayName: "Andreas", placeholder: false, attributes: {} },
      { id: "u2", class: M.USER, name: "carla", displayName: null, placeholder: false, attributes: {} },
    ], relations: [
      { id: "r1", type: "member-of", from: "u1", to: "t1", attributes: { roles: ["developer"] } },
      { id: "r2", type: "member-of", from: "u2", to: "t1", attributes: { roles: ["reviewer", { role: "release-manager", for: "billing" }] } },
      { id: "r3", type: "member-of", from: "u2", to: "t2" },
    ], declared: [] };
    check(M.listOf(teamG, M.GROUP, "", { kind: "team" }).map((o) => o.name).join() === "tappaas-community" && M.listHolds({ classes: [M.GROUP], where: { kind: "team" } }, teamG.objects[0]) && !M.listHolds({ classes: [M.GROUP], where: { kind: "team" } }, teamG.objects[1]), "Teams: the groups of kind team, not the environment's own two");
    // The group class under both of its names, and the Users page with teams apart from groups.
    const wasG = { ...teamG, objects: teamG.objects.map((o) => (o.class === M.GROUP ? { ...o, class: M.GROUP_WAS } : o)) };
    check(M.GROUP === "foundation.group" && M.isGroupClass(M.GROUP) && M.isGroupClass("foundation.role") && !M.isGroupClass(M.DUTY) && M.isTeam(wasG.objects[0]) && !M.isTeam(wasG.objects[1]), "a foundation-manager before 0.3.0 reports its groups as foundation.role: read as the same class");
    const gm = { classes: [{ name: M.USER, label: "User" }, { name: M.GROUP, label: "Group" }] } as unknown as M.EnvModel;
    const gmWas = { classes: [{ name: M.USER, label: "User" }, { name: M.GROUP_WAS, label: "Group" }] } as unknown as M.EnvModel;
    const heads = (gr: typeof teamG, model: M.EnvModel): string => M.listSections(gr, model, M.USERS_PAGE, "").map((x) => `${x.heading}: ${x.rows.map((o) => o.name).join("+")}`).join(" | ");
    check(heads(teamG, gm) === "Users: andreas+carla | Teams: tappaas-community | Groups: tappaas-admins", "the Users page heads teams apart from groups; the older class and the roles, unnamed and empty, have no heading");
    check(heads(wasG, gmWas) === "Users: andreas+carla | Teams: tappaas-community | Groups: tappaas-admins", "…the same under the older class name");
    check(M.listSections({ ...teamG, objects: teamG.objects.filter((o) => o.id !== "t2") }, gm, M.USERS_PAGE, "").map((x) => x.heading).join() === "Users,Teams" && M.listSections({ ...teamG, objects: teamG.objects.filter((o) => o.class === M.USER) }, gm, M.USERS_PAGE, "").map((x) => x.heading).join() === "Users,Groups", "…only teams: no empty Groups heading; neither: Groups says none recorded");
    check(M.listSections(teamG, gm, { classes: [M.GROUP], where: { kind: "team" }, heading: "Teams" }, "").map((x) => `${x.heading}:${x.rows.length}`).join() === "Teams:1", "…a list with its own heading keeps it");
    check(M.kindOf(teamG.objects[0]) === "foundation.group#team" && M.kindOf(wasG.objects[0]) === "foundation.role#team" && M.kindOf(teamG.objects[1]) === M.GROUP && M.kindOf(teamG.objects[2]) === M.USER && M.classOfKind("foundation.group#team") === M.GROUP && M.classOfKind(M.USER) === M.USER && M.classLabel(gm, M.kindOf(teamG.objects[0])) === "Team" && M.kindsOf([M.USER, M.GROUP]).join() === "foundation.user,foundation.group#team,foundation.group", "a team is a kind of its own, named Team, before the groups it is kept with");
    const tb = board(teamG, "u2", M.USERS_PAGE.classes)!;
    check(tb.sections.map((x) => `${M.classLabel(gm, x.cls)}:${x.items.map((i) => i.object.name).join("+")}`).join(" | ") === "Team:tappaas-community | Group:tappaas-admins", "a person's board: their teams in a column of their own, before their groups");
    const tm = listMap(teamG, M.USERS_PAGE);
    check(tm.groups.map((x) => M.classLabel(gm, x.cls)).join() === "User,Team,Group" && tm.groups[0].nodes[1].hangs.map((h) => M.classLabel(gm, h.cls)).sort().join() === "Group,Team", "the Users map: Teams apart from Groups, and on a person's card too");
    check(M.isTeam(teamG.objects[0]) && !M.isTeam(teamG.objects[1]), "…a team is a group of kind team");
    check(M.teamPeople(teamG, "t1").map((p) => `${p.person.name}: ${M.heldWords(p.roles)}`).join(" | ") === "andreas: developer | carla: reviewer, release-manager for billing" && M.heldWords([]) === "no role", "a team's page: its people with the roles they hold there");
    // The foundation-manager's own model: a copy of TAPPaaSBiz/TAPPaaSBiz
    // managers/foundation-manager/cmdb-model.json (ADR-002 P3), kept in step by hand.
    const fm = mkdtempSync(join(tmpdir(), "fm-model-"));
    mkdirSync(join(fm, "foundation-manager"));
    writeFileSync(join(fm, "foundation-manager", "descriptor.json"), JSON.stringify({ component: "foundation-manager", stack: "foundation", cmdbModel: "cmdb-model.json" }));
    writeFileSync(join(fm, "foundation-manager", "cmdb-model.json"), readFileSync(join(process.env.CONSOLE_FIXTURES ?? "test/fixtures", "2026-10-17", "foundation-manager-cmdb-model.json"), "utf8"));
    const fmModel = readModelFiles(fm)[0];
    check(fmModel.skipped.length === 0, `the foundation-manager's model reads whole (${fmModel.skipped.join("; ")})`);
    check(fmModel.lists.map((x) => `${x.title}:${x.path}:${JSON.stringify(x.where)}`).join() === 'Teams:teams:{"kind":"team"}', "…it declares the Teams list");
    check(fmModel.declared.some((r) => r.type === M.HAS && r.from === M.USER && r.to === M.DUTY && r.cardinality === "n:m"), "…and that a user has a role");
    const adds = fmModel.operations.filter((o) => o.new && o.fields["--display-name"]);
    check(adds.map((o) => o.verb).sort().join() === "group add,role add,team add,user add" && adds.every((o) => o.fields["--display-name"].label === "Display name" && o.fields["--display-name"].from === "@name"), "…every add form's Display name is proposed from the name");
    const put = fmModel.operations.find((o) => o.on === M.USER && o.verb === "team member");
    check(!!put && put.values["@person"] === "{name}" && put.fields["@team"].choose[0].where.kind === "team", "…a person's page puts them in a team with roles");
    check(fmModel.operations.find((o) => o.on === M.GROUP_WAS && o.verb === "team member")?.label === "Add a member with roles", "…a team's page adds a member with roles (this copy is the model before 0.3.0, with the older class name)");
  }

  // ── roles in the graph ───────────────────────────────────────────────
  {
    check(edgeLabel({ type: "member-of", attributes: { roles: ["developer", { role: "release-manager", for: "billing" }] } }) === "member-of, as developer, release-manager for billing" && edgeLabel({ type: "member-of" }) === "member-of" && edgeLabel({ type: "has", attributes: { in: "Community" } }) === "has, in Community", "a membership's line says the roles held; a role's line the team");
    const rg = { objects: [
      { id: "d1", class: M.DUTY, name: "developer", displayName: "Developer", placeholder: false, attributes: {} },
      { id: "t1", class: M.GROUP, name: "tappaas-community", displayName: "Community", placeholder: false, attributes: { kind: "team" } },
      { id: "u1", class: M.USER, name: "andreas", displayName: "Andreas", placeholder: false, attributes: {} },
    ], relations: [{ id: "r1", type: "member-of", from: "u1", to: "t1", attributes: { roles: ["developer"] } }], declared: [] };
    check(M.heldBy(rg, "developer").map((h) => `${h.person.name} in ${h.team.name}`).join() === "andreas in tappaas-community", "a role is held by andreas in tappaas-community");
    const linked = M.withRoleLinks(rg);
    check(linked.relations.some((r) => r.type === "has" && r.from === "u1" && r.to === "d1" && r.attributes?.in === "Community"), "…and in the graph he has the role, in his team");
    const told = M.withRoleLinks({ ...rg, relations: [...rg.relations, { id: "r2", type: "has", from: "u1", to: "d1" }] });
    check(told.relations.filter((r) => r.type === "has").length === 1 && told.relations.find((r) => r.type === "has")!.attributes?.in === "Community", "…a foundation that reports who has which role: its relation gives way to the one that says where");
    check(M.withRoleLinks({ ...rg, relations: [] }).relations.length === 0, "…nobody in a team: nothing added");
  }
  // ── a module's Drift tab: the findings on it and on what it keeps ─────
  {
    const fv = (id: string): FindingView => ({ object: { id, class: "x", name: id, label: id }, rule: "r", title: "t", kind: "sanity", type: "x", severity: "warning", state: "open", owner: "devops-manager", key: null, says: "", since: "2026-12-01T00:00:00Z", notCheckedSince: null, cause: { kind: "drift", line: null }, fixes: [] });
    const all = ["forge", "repo", "old", "proj", "team", "elsewhere"].map(fv);
    const kept = [
      { type: "hosted-by", from: "repo", to: "forge" },
      { type: "part-of", from: "old", to: "forge" },
      { type: "part-of", from: "repo", to: "proj" },
      { type: "may-write", from: "team", to: "forge" },
      { type: "hosted-by", from: "elsewhere", to: "ci" },
    ];
    check(findingsOfModule(all, kept, "forge").map((f) => f.object.id).join() === "forge,repo,old", "a module's Drift tab: the findings on it, on an object hosted-by it, and on one a model still says part-of it");
    check(findingsOfModule(all, kept, "ci").map((f) => f.object.id).join() === "elsewhere" && !findingsOfModule(all, kept, "forge").some((f) => f.object.id === "team"), "…not those of another module's objects, nor of what is joined to it another way");
  }
  // ── a manager's list as boards (envboardmodel.ts) ────────────────────
  {
    const o = (id: string, cls: string, name: string, attributes: Record<string, unknown> = {}) => ({ id, class: cls, name, displayName: null, placeholder: false, attributes });
    const d = (type: string, from: string, to: string, cardinality: string) => ({ type, from, to, cardinality, description: null, manager: "dm" });
    let n = 0;
    const r = (type: string, from: string, to: string, attributes?: Record<string, unknown>) => ({ id: String(++n), type, from, to, ...(attributes ? { attributes } : {}) });
    const bg = {
      objects: [o("m", "f.module", "forgejo"), o("p", "d.org", "tappaas"), o("p2", "d.org", "websites"), o("r1", "d.repo", "Community"), o("r2", "d.repo", "TAPPaaS"), o("r3", "d.repo", "site"), o("lone", "d.repo", "scratch"),
        o("t1", "d.team", "developers"), o("t2", "d.team", "readers"), o("a1", "d.acct", "anna"), o("a2", "d.acct", "lars"), o("mi", "d.mirror", "TAPPaaS to codeberg"), o("k", "d.token", "laptop"), o("u", "f.user", "anna")],
      relations: [r("part-of", "p", "m"), r("part-of", "p2", "m"), r("part-of", "r1", "p"), r("part-of", "r2", "p"), r("part-of", "r3", "p2"), r("part-of", "lone", "m"), r("part-of", "t1", "p"), r("part-of", "t2", "p"),
        r("may-write", "t1", "r1"), r("may-write", "t1", "r2"), r("may-read", "t2", "r2"), r("member-of", "a1", "t1", { roles: ["developer"] }), r("member-of", "a2", "t1"), r("member-of", "a2", "t2"),
        r("copies", "mi", "r2"), r("issued-to", "k", "a1"), r("held-by", "a1", "u")],
      declared: [d("part-of", "d.org", "f.module", "n:1"), d("part-of", "d.repo", "d.org", "n:1"), d("part-of", "d.repo", "f.module", "n:1"), d("part-of", "d.team", "d.org", "n:1"), d("may-write", "d.team", "d.repo", "n:m"), d("may-read", "d.team", "d.repo", "n:m"),
        d("member-of", "d.acct", "d.team", "n:m"), d("copies", "d.mirror", "d.repo", "n:1"), d("issued-to", "d.token", "d.acct", "n:1"), d("held-by", "d.acct", "f.user", "n:1"), d("builds", "d.pipe", "d.repo", "1:1")],
    };
    const classes = ["d.org", "d.repo", "d.team", "d.mirror"];
    const pb = board(bg, "p", classes)!;
    check(pb.above.map((a) => `${a.type} ${a.object.name}`).join() === "part-of forgejo" && pb.sections.map((s) => `${s.cls}:${s.items.map((i) => i.object.name).join("+")}`).join() === "d.repo:Community+TAPPaaS,d.team:developers+readers", "a project's board: what it belongs to above it, a column per class under it, in the list's order, by name");
    check(sectionWords(pb.sections[0], "project") === "part-of this project" && pb.sections[0].dir === "in", "…how a column is joined to it, said once over the column");
    const hang = (cls: string, name: string) => pb.sections.find((s) => s.cls === cls)!.items.find((i) => i.object.name === name)!.hangs;
    check(hang("d.repo", "TAPPaaS").map((h) => `${h.cls}:${h.objects.map((x) => x.object.name).join("+")}`).join() === "d.mirror:TAPPaaS to codeberg" && hang("d.repo", "Community").length === 0, "…a repository's card: its mirror; the teams that reach it are cards of their own and are not said twice");
    const dev = hang("d.team", "developers");
    check(dev.map((h) => `${h.type}:${h.here}/${h.ofHere}`).join() === "member-of:0/0,may-write:2/2" && dev[0].objects.map((x) => `${x.object.name} ${x.words}`.trim()).join() === "anna as developer,lars", "…a team's card: its accounts with the roles held, and the repositories of the board it may write");
    check(hereWords(dev[1], "repositories", "repository") === "may-write every repository here" && hereWords(hang("d.team", "readers").find((h) => h.type === "may-read")!, "repositories", "repository") === "may-read 1 of the 2 repositories here" && hereWords({ type: "x", here: 1, ofHere: 1 }, "ys", "y") === "x the y here", "…in words: every repository here, 1 of the 2, the one");
    check(pb.near.t2.join() === "r2" && pb.near.r2.sort().join() === "t1,t2" && pb.near.r1.join() === "t1", "…the cards a card is joined to on the board, to light them with it");
    check(pb.missing.length === 0 && board(bg, "mi", classes)!.above[0].object.name === "TAPPaaS" && board(bg, "nobody") === null, "…nothing its class declares is missing; a mirror stands under its repository; no such object: no board");
    const rb = board(bg, "r2", classes)!;
    check(rb.sections.map((s) => `${s.cls}:${s.types.join("+")}:${s.dir}`).join() === "d.team:may-read+may-write:in,d.mirror:copies:in" && sectionWords(rb.sections[0], "repository") === "" && rb.sections[0].items.map((i) => `${i.object.name} ${i.via.map((v) => v.type).join("+")}`).join() === "developers may-write,readers may-read", "a repository's board: its teams in one column, each card saying how it reaches it");
    const ab = board(bg, "a1", classes)!;
    check(ab.above.map((a) => a.object.name).join() === "anna" && ab.sections.map((s) => `${s.cls}:${s.dir}`).join() === "d.team:out,d.token:in" && sectionWords(ab.sections[0], "account") === "this account member-of" && ab.sections[0].items[0].via[0].words === "as developer", "an account's board: its user above, its teams (with the roles held) and its tokens under it");
    check(board(bg, "a2", classes)!.missing.map((m) => `${m.type}:${m.classes.join()}`).join() === "held-by:f.user", "…what its class is declared to have and it has not");
    check(ownWords({ type: "member-of", attributes: { roles: ["developer", "reviewer"] } }) === "as developer, reviewer" && ownWords({ type: "part-of" }) === "", "a relation's own words, after its type");
    const turned = board({ ...bg, objects: [...bg.objects, o("pr", "h.profile", "child")], relations: [...bg.relations, r("applies-to", "pr", "u")], declared: [...bg.declared, d("applies-to", "h.profile", "f.user", "1:n")] }, "u", [])!;
    check(turned.above.map((a) => `${a.type} ${a.object.name}`).join() === "applies-to child" && turned.sections.map((s) => s.cls).join() === "d.acct", "a relation declared 1:n: its to-end stands under its from-end");

    const lm = listMap(bg, { classes });
    check(lm.groups.map((g) => `${g.cls}${g.other ? "*" : ""}:${g.nodes.map((x) => x.object.name).join("+")}`).join() === "d.org:tappaas+websites,d.repo*:scratch" && lm.count === 9, "a list's map: the objects that belong to none of the list on top, by class; a repository of no project among the others");
    const tp = lm.groups[0].nodes[0];
    check(tp.kids.map((k) => `${k.cls}:${k.nodes.map((x) => x.object.name).join("+")}`).join() === "d.repo:Community+TAPPaaS,d.team:developers+readers" && tp.kids[0].nodes[1].kids.map((k) => k.nodes[0].object.name).join() === "TAPPaaS to codeberg", "…each holding what belongs to it, by class: a project its repositories and teams, a repository its mirror");
    const am = listMap(bg, { classes: ["d.acct", "d.token"] });
    check(am.groups.length === 1 && am.groups[0].nodes[0].kids[0].nodes[0].object.name === "laptop" && am.groups[0].nodes[0].hangs.map((h) => `${h.cls}:${h.type}`).join() === "d.team:member-of", "…an account holds its tokens, and says the teams it is in");
    check(listMap(bg, { classes }, "codeberg").groups.map((g) => g.nodes.map((x) => `${x.object.name}>${x.kids.map((k) => k.nodes.map((y) => y.object.name).join("+")).join("|")}`).join()).join() === "tappaas>TAPPaaS" && listMap(bg, { classes }, "websites").groups[0].nodes[0].kids[0].nodes[0].object.name === "site" && listMap(bg, { classes }, "zzz").count === 0, "…a search keeps what matches, what it stands under and what stands under it");
    check(listMap(bg, { classes: ["d.repo"], where: { private: "true" } }).count === 0 && listMap({ ...bg, objects: bg.objects.map((x) => (x.id === "r1" ? { ...x, attributes: { private: true } } : x)) }, { classes: ["d.repo"], where: { private: "true" } }).groups[0].nodes.map((x) => x.object.name).join() === "Community", "…a list's where keeps only the objects whose attributes match");
    const ring = listMap({ objects: [o("x", "c.a", "x"), o("y", "c.b", "y")], relations: [r("in", "x", "y"), r("in", "y", "x")], declared: [d("in", "c.a", "c.b", "n:1"), d("in", "c.b", "c.a", "n:1")] }, { classes: ["c.a", "c.b"] });
    check(ring.count === 2, "…a ring of belonging does not hang: its objects are all on the map");
    // The board of one of a team's members: the team's card counts the others, it does not list them again.
    const ba1 = board(bg, "a1")!;
    const onTeam = ba1.sections.find((s) => s.cls === "d.team")!.items.find((i) => i.object.id === "t1")!.hangs.find((h) => h.cls === "d.acct")!;
    check(onTeam.others === true && onTeam.objects.length === 1 && onTeam.objects[0].object.id === "a2", "board: a card's hang of the board's own kind, joined the same way, is its others");
    check(board(bg, "p")!.sections.flatMap((s) => s.items).every((i) => i.hangs.every((h) => !h.others)), "…a project's board has none");
    // Joined twice the same way with other words: both are said.
    const twice = { ...bg, objects: [...bg.objects, o("ro", "f.duty", "developer")], relations: [...bg.relations, r("held-by", "ro", "u", { in: "tappaas" }), r("held-by", "ro", "u", { in: "websites" })] };
    check(board(twice, "ro")!.sections[0].items[0].via.map((v) => v.words).join("; ") === "in tappaas; in websites", "board: a role held in two teams says both");

  }

  done("envconsole");
}

void main();
