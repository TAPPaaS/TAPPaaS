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

  // ── the command line ────────────────────────────────────────────────
  const o = parseEnvironment(["--name", "ectest", "--group", "ectest-admins", "--firewall", "10.2.97.1"], {});
  check(o.listen[0].port === 9097 && o.stackDir === "/var/lib/tappaas/stack", "console environment: defaults for listen and the stack directory");
  done("envconsole");
}

void main();
