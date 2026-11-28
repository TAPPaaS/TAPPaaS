// envsite.test.ts — a module's page in an Environment Console (design:
// env-console-relations §8): the site console's paths served by running the
// foundation-manager's read verbs through the console's runner, cached so a
// page of charts does not start a process per chart per poll; said plainly
// when there is no foundation-manager or it cannot reach the site.

import { mkdtempSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { IncomingMessage, ServerResponse } from "http";
import { AccessConfig } from "../../src/access";
import { EnvConsoleServer } from "../../src/envserver";
import { EnvSiteReads, NO_FOUNDATION, SITE_TTL, failureOf, liveModules, recordedModules } from "../../src/envsite";
import { EnvCmdbReads, RecordedModule } from "../../src/envcmdb";
import { EnvHealthDoc } from "../../web/src/envhealthmodel";
import { Runner } from "../../src/run";
import { check, done } from "./check";
import { gateHeaders, testGate } from "./gate-fixture";

const VM = "8efd3a92-3e11-4aa4-a2ff-ba32e72ebf4b";
const WEB = "2a32fa87-4fbd-486d-9bee-4d8a681aa1c0";
const OTHER = "11111111-2222-4333-8444-555555555555";

async function main(): Promise<void> {
  const calls: string[] = [];
  let reachable = true;
  let clock = 1_800_000_000_000;
  const run: Runner = async (bin, args) => {
    calls.push([bin, ...args].join(" "));
    if (!reachable) return { rc: 1, ran: true, stdout: "", stderr: "\x1b[31m[Error]\x1b[0m the site could not be reached: the foundation peer did not answer: curl: (7) Failed to connect" };
    const [, verb, name] = args;
    if (name === "lab-only") return { rc: 1, ran: true, stdout: "", stderr: "[Error] the site has no module lab-only in this environment" };
    if (verb === "show") return { rc: 0, ran: true, stdout: JSON.stringify({ summary: { name, kind: "vm" }, findings: [], show: { data: { version: "1" }, at: null, error: null }, backup: null }), stderr: "" };
    if (verb === "sections") return { rc: 0, ran: true, stdout: JSON.stringify([{ id: "resources", title: "Resources", blocks: [], operations: [], operationErrors: [] }]), stderr: "" };
    if (verb === "performance" && !args.includes("--id")) return { rc: 0, ran: true, stdout: JSON.stringify(name === "jellyfin" ? { scope: "module", name, ciId: VM, routes: [{ id: WEB, label: "jellyfin.x" }] } : null), stderr: "" };
    const id = args[args.indexOf("--id") + 1];
    const range = args[args.indexOf("--range") + 1];
    return { rc: 0, ran: true, stdout: JSON.stringify({ ci: { id, class: "vm", name, label: name }, range, series: [] }), stderr: "" };
  };
  let installed = true;
  const site = new EnvSiteReads({ run, installed: () => installed, modules: async () => ["jellyfin", "postgres"], now: () => clock });

  // ── the routes, through the console's server ───────────────────────
  const dir = mkdtempSync(join(tmpdir(), "envsite-"));
  const access: AccessConfig = { firewall: ["10.2.97.1"], allow: ["127.0.0.1"], setupAllow: [], tokenFile: join(dir, "none"), identityFile: join(dir, "none"), trustLocalHeaders: false, gate: testGate(), group: "ectest-admins" };
  const mk = (withSite: boolean) => new EnvConsoleServer({ environment: "ectest", access, version: "test", log: () => undefined, site: withSite ? site : null }, null);
  let server = mk(true);
  const admin = gateHeaders("erik", "ectest-admins", "console.ectest.example");
  const call = async (url: string) => {
    let out = "";
    const res = { statusCode: 200, headersSent: false, setHeader: () => undefined, write: () => true, on: () => undefined, end(d?: string) { out = d ?? ""; } };
    const req = { method: "GET", url, headers: { host: "console.ectest.example", ...admin }, socket: { remoteAddress: "10.2.97.1", destroy: () => undefined }, on: () => undefined };
    await server.handle(req as unknown as IncomingMessage, res as unknown as ServerResponse);
    return { status: res.statusCode, json: () => JSON.parse(out) as { data?: Record<string, unknown> | Record<string, unknown>[] | null; error?: string | null; refreshing?: boolean } };
  };

  let r = await call("/api/v1/modules/jellyfin");
  const d = r.json().data as Record<string, unknown>;
  check(r.status === 200 && (d.summary as { name: string }).name === "jellyfin" && calls.at(-1) === "foundation-manager module show jellyfin --json", "GET /modules/<name>: foundation-manager module show <name> --json, run as that manager");
  check(Array.isArray(d.jobs) && (d.jobs as unknown[]).length === 0 && d.activity === null && (d.resolve as { data: unknown }).data === null, "…the site's jobs, activity and config are never in it: empty, as the page's document has them");
  const before = calls.length;
  await call("/api/v1/modules/jellyfin");
  check(calls.length === before, "…a second read within the minute starts no process");
  r = await call("/api/v1/modules/jellyfin/sections");
  check(r.status === 200 && (r.json().data as { id: string }[])[0].id === "resources" && calls.at(-1) === "foundation-manager module sections jellyfin --json", "GET /modules/<name>/sections: module sections <name> --json");
  r = await call("/api/v1/performance/levels?module=jellyfin");
  const lv = r.json().data as { rows: { name: string; ciId: string }[] };
  check(r.status === 200 && lv.rows.length === 1 && lv.rows[0].ciId === VM && calls.at(-1) === "foundation-manager module performance jellyfin --json", "GET /performance/levels?module=<name>: that module's row, from module performance <name> --json");
  r = await call("/api/v1/performance/levels");
  check(r.status === 200 && (r.json().data as { rows: unknown[] }).rows.length === 1 && calls.includes("foundation-manager module performance postgres --json"), "GET /performance/levels: a row for each of the environment's modules that is measured");
  r = await call(`/api/v1/performance/ci/${WEB}?range=7d`);
  check(r.status === 200 && (r.json().data as { range: string }).range === "7d" && calls.at(-1) === `foundation-manager module performance jellyfin --id ${WEB} --range 7d --json`, "GET /performance/ci/<id>?range=: the numbers of one of its module's objects, asked of the module that measures it");
  const n = calls.length;
  for (let i = 0; i < 5; i++) await call(`/api/v1/performance/ci/${WEB}?range=7d`);
  check(calls.length === n, "…a page of charts polling starts no process per chart per poll");
  clock += SITE_TTL.ci + 1;
  r = await call(`/api/v1/performance/ci/${WEB}?range=7d`);
  check(r.status === 200 && calls.length === n + 1 && r.json().data !== null, "…once it is due, one read runs behind the last answer, which is served meanwhile");
  r = await call(`/api/v1/performance/ci/${OTHER}?range=24h`);
  check(r.status === 200 && r.json().data === null && /None of this environment's modules/.test(r.json().error ?? "") && !calls.some((c) => c.includes(OTHER)), "an object no module of the environment is measured by: said, and never asked of the site");
  r = await call(`/api/v1/performance/ci/${VM}?range=1y`);
  check(r.status === 400, "…a range it does not know: 400");
  r = await call("/api/v1/modules/Bad%20Name");
  check(r.status === 400, "a name that is no module name never reaches a verb");
  r = await call("/api/v1/modules/lab-only");
  check(r.status === 200 && r.json().data === null && r.json().error === "The site has no module lab-only in this environment.", "the site's refusal, in its words, as the read's error");

  // ── when it cannot be asked ────────────────────────────────────────
  reachable = false;
  const c0 = calls.length;
  r = await call("/api/v1/modules/immich");
  check(r.json().data === null && r.json().error === "The site could not be reached just now." && r.json().refreshing === false, "the site cannot be reached: said plainly, not the manager's own terms, and not still reading");
  for (let i = 0; i < 4; i++) await call("/api/v1/modules/immich");
  check(calls.length === c0 + 1, "…and asked again only after a while, not at every poll");
  clock += SITE_TTL.retry + 1;
  reachable = true;
  await call("/api/v1/modules/immich");
  r = await call("/api/v1/modules/immich");
  check(r.json().data !== null && r.json().error === null, "…then the site's answer once it can be reached");
  installed = false;
  r = await call("/api/v1/modules/vaultwarden");
  check(r.json().data === null && r.json().error === NO_FOUNDATION, "no foundation Stack installed: the page says so");
  server = mk(false);
  r = await call("/api/v1/performance/levels");
  check(r.status === 200 && r.json().error === NO_FOUNDATION, "…the same when the console was started without one");

  // ── the Health page: every module, live, else as last recorded ─────
  {
    const hcalls: string[] = [];
    let up = true;
    let hclock = 1_800_000_000_000;
    const list = [
      { name: "hass", kind: "vm", running: "running", health: "fail", backup: "not-in-job", findings: [], condition: { status: "critical", objects: 2, acknowledged: false, maintenance: false, flapping: false, issues: [{ label: "hass", type: "reachability", status: "critical", message: "no answer on 8123", reason: null, since: "2026-11-28T06:40:00Z", acknowledged: false, maintenance: false }] } },
      { name: "postgres", kind: "lxc", running: "running", health: "warn", backup: "covered", findings: [{ gate: "guest-memory", status: "warn", text: "postgres 1.8G of 2.0G" }], condition: null },
      { name: "", kind: "vm" },
    ];
    const hrun: Runner = async (bin, args) => {
      hcalls.push([bin, ...args].join(" "));
      if (!up) return { rc: 1, ran: true, stdout: "", stderr: "[Error] the site could not be reached: the foundation peer did not answer: curl: (28) timeout" };
      return { rc: 0, ran: true, stdout: JSON.stringify(list), stderr: "" };
    };
    const rec: RecordedModule[] = [
      { name: "hass", attributes: { kind: "vm", running: "running", health: "fail", backup: "missing" }, lastSeen: "2026-11-28T01:30:12Z" },
      { name: "immich", attributes: { kind: "vm", running: "running", health: "warn" }, lastSeen: null },
    ];
    let recFails = false;
    const recorded = async () => {
      if (recFails) throw new Error("the CMDB did not answer");
      return rec;
    };
    let hInstalled = true;
    const hsite = new EnvSiteReads({ run: hrun, installed: () => hInstalled, modules: async () => [], recorded, now: () => hclock });
    server = new EnvConsoleServer({ environment: "ectest", access, version: "test", log: () => undefined, site: hsite }, null);
    let h = await call("/api/v1/health");
    let doc = h.json().data as unknown as EnvHealthDoc;
    check(h.status === 200 && doc.source === "site" && doc.modules.length === 2 && hcalls.at(-1) === "foundation-manager module list --json", "GET /health: every module, from foundation-manager module list --json (a row without a name left out)");
    check(doc.modules[0].condition?.issues[0].message === "no answer on 8123" && doc.modules[1].condition === null && doc.modules[1].findings[0].gate === "guest-memory" && typeof doc.at === "string" && doc.siteError === null, "…each with its state, health, backup, open conditions and findings, and when the site was read");
    const hc = hcalls.length;
    for (let i = 0; i < 5; i++) await call("/api/v1/health");
    hclock += SITE_TTL.health - 1;
    await call("/api/v1/health");
    check(hcalls.length === hc && SITE_TTL.health === 30_000, "…read at most every half minute, however often the page asks");
    hclock += 2;
    up = false;
    await call("/api/v1/health");
    h = await call("/api/v1/health");
    doc = h.json().data as unknown as EnvHealthDoc;
    check(hcalls.length === hc + 1 && doc.source === "site" && doc.modules.length === 2 && doc.siteError === "The site could not be reached just now.", "…a refresh that fails keeps the last answer, and says why");
    // A console that starts while the site cannot be reached: the Environment's own record.
    const down = new EnvSiteReads({ run: hrun, installed: () => true, modules: async () => [], recorded, now: () => hclock });
    server = new EnvConsoleServer({ environment: "ectest", access, version: "test", log: () => undefined, site: down }, null);
    h = await call("/api/v1/health");
    doc = h.json().data as unknown as EnvHealthDoc;
    check(doc.source === "recorded" && doc.siteError === "The site could not be reached just now." && doc.modules.map((m) => `${m.name}:${m.health}:${m.recordedAt ?? "-"}`).join() === "hass:fail:2026-11-28T01:30:12Z,immich:warn:-", "the site cannot be reached: said in words, with each module's health as this environment last recorded it, and when");
    check(doc.modules.every((m) => m.condition === null && m.findings.length === 0), "…no conditions or findings: the record has none");
    recFails = true;
    hclock += SITE_TTL.retry + 1;
    h = await call("/api/v1/health");
    check(h.json().data === null && /could not be reached just now\. This environment's own record of its modules could not be read either: the CMDB did not answer/.test(h.json().error ?? ""), "…and when its own record cannot be read either, both are said");
    recFails = false;
    hInstalled = false;
    const none = new EnvSiteReads({ run: hrun, installed: () => hInstalled, modules: async () => [], recorded, now: () => hclock });
    server = new EnvConsoleServer({ environment: "ectest", access, version: "test", log: () => undefined, site: none }, null);
    h = await call("/api/v1/health");
    doc = h.json().data as unknown as EnvHealthDoc;
    check(doc.source === "recorded" && doc.siteError === NO_FOUNDATION && doc.modules.length === 2, "no foundation Stack installed: said, with the recorded health");
    server = new EnvConsoleServer({ environment: "ectest", access, version: "test", log: () => undefined, site: null, cmdb: { modules: recorded } as unknown as EnvCmdbReads }, null);
    h = await call("/api/v1/health");
    doc = h.json().data as unknown as EnvHealthDoc;
    check(doc.source === "recorded" && doc.siteError === NO_FOUNDATION, "…the same when the console was started without one");
    let threw = false;
    try {
      liveModules({ not: "a list" });
    } catch {
      threw = true;
    }
    check(threw && recordedModules([{ name: "x", attributes: {}, lastSeen: null }])[0].health === "unknown", "an answer that is no list is a failure; a record without health: not known");
  }

  // ── words ──────────────────────────────────────────────────────────
  check(failureOf({ ran: false, rc: 0, stdout: "", stderr: "" }).startsWith("The foundation Stack could not be run"), "failure: the manager did not run");
  check(failureOf({ ran: true, rc: 1, stdout: "", stderr: "[Error] this environment has no certificate for the site yet: no client certificate in /x" }) === "This environment cannot reach the site yet: its foundation Stack has no certificate for it.", "failure: no certificate yet, without the path");
  check(failureOf({ ran: true, rc: 1, stdout: "", stderr: "[Error] the site refused: x is not one of the objects measured for jellyfin" }) === "The site refused: x is not one of the objects measured for jellyfin.", "failure: a refusal in the manager's words, as a sentence");
  done("envsite");
}

void main();
