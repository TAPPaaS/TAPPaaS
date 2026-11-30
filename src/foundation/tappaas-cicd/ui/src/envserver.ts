// envserver.ts — an Environment Console (ADR-054 D7): the console of one
// Environment, on its env-control, for its administrators.
//
// It is the site console's code with less in it: the same sign-in through the
// gate (access.ts, with the Environment administrators' group), the same jobs
// (jobs.ts: every change is a job that runs a manager verb with its own preview,
// recorded in Activity) and the same jobs API (jobroutes.ts). What it reads is
// only what is on its own VM: the Stack managers found in the stack directory
// (stack.ts) and the verbs their `--help --json` declare. Nothing of the site.
//
//   GET  /api/v1/me            who is signed in
//   GET  /api/v1/environment   the Environment, its Stack managers, what could not be read
//   GET  /api/v1/manifests     the verbs those managers declare
//   GET  /api/v1/activity      the jobs, newest first
//   …    /api/v1/jobs          as the site console (jobroutes.ts)
//   GET  /api/v1/cmdb/model              the model: each class, whose it is and how many objects it has, the
//                                        relations the managers declare, the operations they offer on objects
//   GET  /api/v1/cmdb/graph              every object (with its attributes) and relation, and the declared relations
//   GET  /api/v1/cmdb/ci/<id>[/history]  one object's record (attributes, relations, events), its history
//   GET  /api/v1/cmdb/sweep              the managers' last sweep: report --discover and drift (ADR-054 D13)
//   GET  /api/v1/cmdb/wizards/<path>?answers=<json>  a wizard's steps with these answers: filled in, done or not (ADR-056 D3)
//   GET  /api/v1/cmdb/findings           the Stack rules' findings, worst first: the sentence, the cause, the fixes (ADR-055 D12)
//   GET  /api/v1/modules/<name>[/sections]          a module's page as the site console's (envsite.ts):
//   GET  /api/v1/performance/levels | ci/<id>?range=   what the site knows of it, through the foundation-manager
//   GET  /api/v1/health                  every module's state, health, backup and what is open on it (envsite.ts);
//                                        as the Environment CMDB last recorded it when the site cannot be asked

import { createServer, IncomingMessage, Server, ServerResponse } from "http";
import { AccessConfig, Me, SetupState, decide, normalizeAddr, peerAllowed, routeHost, addrMatches } from "./access";
import { Jobs } from "./jobs";
import { jobsApi } from "./jobroutes";
import { Manifests } from "./manifest";
import { StackScan } from "./stack";
import { securityHeaders, sendJson, serveStatic } from "./httputil";
import { existsSync } from "fs";
import { EnvCmdbReads, OBJECT_ID } from "./envcmdb";
import { EnvSiteReads, NO_FOUNDATION, healthDoc } from "./envsite";
import { join } from "path";

export interface EnvServerConfig {
  environment: string; // the Environment's name
  access: AccessConfig; // group: the Environment administrators' group
  version: string;
  log: (line: string) => void;
  webDir?: string | null; // the built front end (the site console's, which knows it is in an Environment Console); absent: the plain page
  cmdb?: EnvCmdbReads | null; // the Environment CMDB on this VM; absent: its pages say there is none
  site?: EnvSiteReads | null; // what the site knows of its modules, through the foundation-manager; absent: none
}

// An Environment Console has no setup of its own: the gate is proven before it
// exists (its route is the env-control module's, ADR-054 D7).
const NO_SETUP: SetupState = { active: false, tokenPresent: false, identityInstalled: true };

function esc(s: string): string {
  return s.replace(/[<>&"]/g, (c) => ({ "<": "&lt;", ">": "&gt;", "&": "&amp;", '"': "&quot;" })[c] ?? c);
}

export class EnvConsoleServer {
  private server: Server | null = null;
  manifests: Manifests | null = null;
  scan: StackScan | null = null;

  constructor(private readonly cfg: EnvServerConfig, readonly jobs: Jobs | null = null) {}

  listen(host: string, port: number): Promise<Server> {
    return new Promise((resolve, reject) => {
      const s = createServer((req, res) => void this.handle(req, res));
      s.on("connection", (sock) => {
        const peer = normalizeAddr(sock.remoteAddress);
        if (!peerAllowed(peer, this.cfg.access)) {
          this.cfg.log(`refused connection from ${peer}`);
          sock.destroy();
        }
      });
      s.on("error", reject);
      s.listen(port, host, () => resolve(s));
      this.server = s;
    });
  }

  close(): void {
    this.server?.close();
  }

  async handle(req: IncomingMessage, res: ServerResponse): Promise<void> {
    securityHeaders(res);
    let path = req.url ?? "/";
    try {
      const url = new URL(req.url ?? "/", "http://console.invalid");
      path = url.pathname;
      const peer = normalizeAddr(req.socket.remoteAddress);
      const gate = this.cfg.access.gate;
      if (gate && this.cfg.access.firewall.some((f) => addrMatches(peer, f))) await gate.ensure(routeHost(req.headers, true) ?? "");
      const d = decide(peer, req.headers, null, this.cfg.access, NO_SETUP);
      if (!d.ok) {
        if (d.forget) gate?.forget(d.forget);
        if (path.startsWith("/api/")) return sendJson(res, d.status, { error: d.reason });
        res.statusCode = d.status;
        res.setHeader("Content-Type", "text/plain; charset=utf-8");
        res.end(d.reason);
        return;
      }
      if (path.startsWith("/api/")) return await this.api(req.method ?? "GET", path, url, d.me, res, req);
      const web = this.cfg.webDir;
      if (web && existsSync(join(web, "index.html"))) return serveStatic(web, path, res);
      return this.page(res);
    } catch (e) {
      this.cfg.log(`${req.method} ${path}: ${(e as Error).message}`);
      if (!res.headersSent) sendJson(res, 500, { error: (e as Error).message });
    }
  }

  private async api(method: string, path: string, url: URL, me: Me, res: ServerResponse, req: IncomingMessage): Promise<void> {
    if (!path.startsWith("/api/v1/")) return sendJson(res, 404, { error: "unknown API version" });
    const parts = path.replace(/\/+$/, "").split("/").slice(3).map((p) => decodeURIComponent(p));
    const [head, a, b] = parts;
    if (head === "jobs") return jobsApi(this.jobs, NO_SETUP, this.cfg.log, method, a, b, me, res, req, url);
    if (method !== "GET") return sendJson(res, 405, { error: `${method} /api/v1/${head ?? ""}: reads are GET; a change is a job (POST /api/v1/jobs)` });
    switch (head) {
      case "me":
        return sendJson(res, 200, { data: me, console: "environment" });
      case "environment":
        return sendJson(res, 200, { data: this.environmentDoc(), at: this.scan?.scannedAt ?? null });
      case "manifests": {
        const ms = this.manifests;
        if (!ms) return sendJson(res, 503, { error: "the verb manifests are still loading" });
        return sendJson(res, 200, { data: { loadedAt: ms.loadedAt, errors: ms.errors, manifests: [...ms.byBin.values()] }, at: ms.loadedAt });
      }
      case "activity":
        return sendJson(res, 200, { data: { jobs: this.jobs?.list() ?? [] }, at: new Date().toISOString() });
      case "cmdb":
        return this.cmdbApi(a, b, parts[3], parts.length, res, url);
      case "health": {
        if (parts.length !== 1) return sendJson(res, 404, { error: "health" });
        if (this.cfg.site) return sendJson(res, 200, await this.cfg.site.health());
        const cmdb = this.cfg.cmdb;
        return sendJson(res, 200, await healthDoc({ data: null, error: NO_FOUNDATION }, cmdb ? () => cmdb.modules() : null, Date.now()));
      }
      case "modules":
      case "performance": {
        const site = this.cfg.site;
        if (!site) return sendJson(res, 200, { data: null, at: null, error: NO_FOUNDATION });
        const r = await site.route(head, a, b, parts.length, url);
        if (r) return sendJson(res, r.status, r.body);
        return sendJson(res, 404, { error: "modules/<name> | modules/<name>/sections | performance/levels | performance/ci/<id>?range=" });
      }
      default:
        return sendJson(res, 404, { error: `no /api/v1/${head ?? ""} in an Environment Console` });
    }
  }

  // The Environment CMDB, read for its pages. A CMDB that does not answer is
  // said in the envelope's error, as on the site console: the page shows why.
  private async cmdbApi(sub: string | undefined, id: string | undefined, tail: string | undefined, depth: number, res: ServerResponse, url: URL): Promise<void> {
    const c = this.cfg.cmdb;
    const answer = (p: () => Promise<unknown> | unknown): Promise<void> => {
      const at = new Date().toISOString();
      if (!c) return Promise.resolve(sendJson(res, 200, { data: null, at, error: "this Environment Console has no Environment CMDB" }));
      return Promise.resolve()
        .then(p)
        .then(
          (data) => sendJson(res, 200, { data, at, error: null }),
          (e: Error) => sendJson(res, 200, { data: null, at, error: e.message }),
        );
    };
    if (sub === "model" && depth === 2) return answer(() => c!.model());
    if (sub === "sweep" && depth === 2) return answer(() => c!.sweep());
    if (sub === "findings" && depth === 2) return answer(() => c!.findings());
    if (sub === "wizards" && id && depth === 3) {
      let answers: Record<string, string | string[] | boolean> = {};
      try {
        const raw = url.searchParams.get("answers");
        answers = raw ? (JSON.parse(raw) as typeof answers) : {};
      } catch {
        return sendJson(res, 400, { error: "answers is JSON: an object of the wizard's answers" });
      }
      const verbs = (m: string): string[] | null => this.manifests?.byBin.get(m)?.verbs.map((v) => v.verb) ?? null;
      return answer(() => c!.wizard(id, answers, this.cfg.environment, verbs));
    }
    if (sub === "graph" && depth === 2) return answer(() => c!.graph());
    if (sub === "ci" && id && (depth === 3 || (depth === 4 && tail === "history"))) {
      if (!OBJECT_ID.test(id)) return sendJson(res, 400, { error: "not an object id" });
      return answer(() => (depth === 3 ? c!.record(id) : c!.history(id)));
    }
    return sendJson(res, 404, { error: "cmdb/model | cmdb/graph | cmdb/ci/<id> | cmdb/ci/<id>/history | cmdb/sweep | cmdb/findings | cmdb/wizards/<path>?answers=" });
  }

  environmentDoc(): Record<string, unknown> {
    const s = this.scan;
    const loaded = this.manifests?.byBin ?? new Map();
    return {
      name: this.cfg.environment,
      version: this.cfg.version,
      scannedAt: s?.scannedAt ?? null,
      managers: (s?.components ?? []).map((c) => ({
        component: c.component,
        role: c.role,
        module: c.module,
        stack: c.stack,
        version: c.version,
        repository: c.repository,
        verbs: loaded.get(c.component)?.verbs.length ?? 0,
      })),
      errors: [...(s?.errors ?? []), ...(this.manifests?.errors ?? []).map((e) => ({ component: e.bin, error: e.error }))],
    };
  }

  // Until the Environment Console's own pages are built: what it has found,
  // plainly. Every change is still a job through the API.
  private page(res: ServerResponse): void {
    const d = this.environmentDoc();
    const managers = d.managers as { component: string; stack: string; version: string; verbs: number }[];
    const errors = d.errors as { component: string; error: string }[];
    const rows = managers.length
      ? managers.map((m) => `<li><b>${esc(m.component)}</b> (${esc(m.stack)} ${esc(m.version)}): ${m.verbs} verbs</li>`).join("")
      : "<li>No Stack managers are installed in this environment.</li>";
    const errs = errors.length ? `<h2>Could not be read</h2><ul>${errors.map((e) => `<li>${esc(e.component || "the stack directory")}: ${esc(e.error)}</li>`).join("")}</ul>` : "";
    res.statusCode = 200;
    res.setHeader("Content-Type", "text/html; charset=utf-8");
    res.setHeader("Cache-Control", "no-store");
    res.end(`<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${esc(this.cfg.environment)} — Environment Console</title>
<body style="font:15px system-ui,sans-serif;max-width:40rem;margin:2rem auto;padding:0 16px">
<h1 style="font-size:1.3rem">${esc(this.cfg.environment)}</h1>
<h2 style="font-size:1.1rem">Stack managers</h2><ul>${rows}</ul>${errs}</body>`);
  }
}
