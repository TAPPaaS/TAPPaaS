// server.ts — cmdb-controller's one API (ADR-040 D2): HTTP/JSON on a Unix
// socket for the managers and the bash layer on the same host (the socket's
// file permissions decide who may call), and on loopback with a bearer token
// for the console and the agents behind it. Both serve the same routes.
//
//   GET  /v1/rules                         what a reader of the health records needs of the metamodel
//   GET  /v1/health                        the store answers; counts
//   POST /v1/report                        observations and changes, in a batch
//   POST /v1/query                         by class (and subclasses), physical, attributes, at
//   POST /v1/relations                     by type, either end, classes, recorded, at
//   GET  /v1/objects/<id|name>[?class=&at=]          show
//   GET  /v1/objects/<id|name>/history[?class=&at=]  every period; or as of a time
//   GET  /v1/objects/<id|name>/impact[?hops=&direction=]
//   GET  /v1/periods?attribute=<name>[&since=]  every period of one attribute, any object
//   POST /v1/resolve                      OpenTelemetry resource attributes → object
//   POST /v1/sweep                         the discovery sweep; GET: the last record
//   POST /v1/rescan                        ask every cmdbSource component to report again
//   GET  /v1/classes, /v1/classes/<name>   the metamodel
//   GET  /v1/stream                        server-sent events, one per change
//
// Every answer is { ok: true, data } or { ok: false, error, ... }.

import { createServer, IncomingMessage, Server, ServerResponse } from "http";
import { timingSafeEqual } from "crypto";
import { ChangeEvent, HttpError, ReportError, Store } from "./store";
import { rescan } from "./rescan";
import { Sweep } from "./sweep";
import { PgError } from "./pg";

const JSON_TYPE = "application/json; charset=utf-8";
const MAX_BODY = 16 * 1024 * 1024;

type Obj = Record<string, unknown>;

export interface ServeOptions {
  store: Store;
  token: string | null; // required on the loopback listener; never on the socket
  configDir: string; // what a sweep compares with
  log: (line: string) => void;
  // An Environment CMDB (ADR-054 D13): each Stack manager writes with a token of
  // its own, and only the classes its model declares; the reader token (the
  // Environment Console) reads. Absent: the site CMDB, as before.
  writers?: { byToken: Map<string, string>; owners: Map<string, string> };
  modelProblems?: { component: string; error: string }[]; // the Stack models left out, shown by GET /v1/health
}

/** The health writer's token name in an Environment CMDB (ADR-055 D8), and the
 *  attributes only it writes, on any class. */
export const HEALTH_WRITER = "env-health";
export const HEALTH_ATTRIBUTES = ["findings", "conditions", "acknowledgements", "flapping"];

/** What a Stack manager may report: its own classes only, and none of the
 *  health attributes. A relation needs one end that is its own; the other may
 *  be any object, or a placeholder. env-health reports assessments only: the
 *  health attributes of objects named by id, nothing else. */
export function writeProblems(body: unknown, caller: string, owners: Map<string, string>): string[] {
  const problems: string[] = [];
  const b = (body ?? {}) as Obj;
  if (caller === HEALTH_WRITER) {
    if (b.assessment !== true) problems.push("env-health reports assessments only");
    if (Array.isArray(b.relations) && b.relations.length) problems.push("env-health reports no relations");
    for (const o of Array.isArray(b.objects) ? (b.objects as Obj[]) : []) {
      if (typeof o.id !== "string") problems.push("env-health names its objects by id");
      if (o.end) problems.push("env-health ends no object");
      for (const k of Object.keys((o.attributes ?? {}) as Obj)) if (!HEALTH_ATTRIBUTES.includes(k)) problems.push(`${k}: env-health writes only ${HEALTH_ATTRIBUTES.join(", ")}`);
    }
    return problems;
  }
  const own = (cls: unknown): boolean => typeof cls === "string" && owners.get(cls) === caller;
  const refs = new Set<string>();
  for (const o of Array.isArray(b.objects) ? (b.objects as Obj[]) : []) {
    if (!own(o.class)) problems.push(`${String(o.class)} is not ${caller}'s: a Stack manager reports only the classes its model declares`);
    for (const k of Object.keys((o.attributes ?? {}) as Obj)) if (HEALTH_ATTRIBUTES.includes(k)) problems.push(`${k}: written by env-health only, not by a Stack manager`);
    if (typeof o.ref === "string") refs.add(o.ref);
  }
  const endOwn = (e: unknown): boolean => {
    if (typeof e === "string") return refs.has(e);
    const x = (e ?? {}) as Obj;
    return (typeof x.ref === "string" && refs.has(x.ref)) || own(x.class);
  };
  for (const r of Array.isArray(b.relations) ? (b.relations as Obj[]) : []) {
    if (!endOwn(r.from) && !endOwn(r.to)) problems.push(`a ${String(r.type)} relation has neither end among ${caller}'s objects`);
  }
  return problems;
}

function send(res: ServerResponse, status: number, body: unknown): void {
  res.statusCode = status;
  res.setHeader("Content-Type", JSON_TYPE);
  res.setHeader("Cache-Control", "no-store");
  res.end(JSON.stringify(body));
}

function readBody(req: IncomingMessage): Promise<unknown> {
  return new Promise((resolve, reject) => {
    const chunks: NodeBuffer[] = [];
    let size = 0;
    req.on("data", (c) => {
      size += c.length;
      if (size > MAX_BODY) {
        reject(new HttpError(413, "the body is larger than 16 MiB"));
        req.socket.destroy();
      } else chunks.push(c);
    });
    req.on("end", () => {
      const text = Buffer.concat(chunks).toString("utf8");
      if (!text.trim()) return resolve({});
      try {
        resolve(JSON.parse(text));
      } catch {
        reject(new HttpError(400, "the body is not JSON"));
      }
    });
    req.on("error", reject);
  });
}

function bearer(req: IncomingMessage): string {
  const h = req.headers.authorization;
  return typeof h === "string" && h.startsWith("Bearer ") ? h.slice(7).trim() : "";
}

function same(given: string, token: string): boolean {
  const a = Buffer.from(given, "utf8");
  const b = Buffer.from(token, "utf8");
  return a.length === b.length && timingSafeEqual(a, b);
}


export class Api {
  private streams = new Set<ServerResponse>();
  private heartbeat: unknown = null;
  private readonly sweeper: Sweep;

  // When this process loaded its models: an Environment's sweep waits for a
  // CMDB started after the newest model it is about to report against.
  private readonly started = new Date().toISOString();

  constructor(private readonly o: ServeOptions) {
    o.store.onChange((e) => this.publish(e));
    this.sweeper = new Sweep(o.store, { configDir: o.configDir, log: o.log });
  }

  private publish(e: ChangeEvent): void {
    const frame = `id: ${e.id}\nevent: change\ndata: ${JSON.stringify(e)}\n\n`;
    for (const res of this.streams) res.write(frame);
  }

  /** A listener: on the socket (no token) or on loopback (the token). */
  server(requireToken: boolean): Server {
    if (!this.heartbeat) {
      this.heartbeat = setInterval(() => {
        for (const res of this.streams) res.write(": keepalive\n\n");
      }, 30000);
    }
    return createServer((req, res) => {
      // caller: the Stack manager a component token names (an Environment CMDB);
      // null for the reader token, or anything on the socket.
      let caller: string | null = null;
      if (requireToken) {
        const given = bearer(req);
        const reader = !!this.o.token && same(given, this.o.token);
        if (!reader) {
          for (const [t, c] of this.o.writers?.byToken ?? []) if (same(given, t)) caller = c;
          if (caller === null) return send(res, 401, { ok: false, error: "a bearer token is required on this listener" });
        }
      }
      this.route(req, res, caller).catch((e) => this.fail(res, e));
    });
  }

  close(): void {
    if (this.heartbeat) clearInterval(this.heartbeat);
    for (const res of this.streams) res.end();
    this.streams.clear();
  }

  private fail(res: ServerResponse, e: unknown): void {
    if (res.headersSent) return res.end();
    if (e instanceof ReportError) return send(res, e.status, { ok: false, error: "report refused", problems: e.problems });
    if (e instanceof HttpError) return send(res, e.status, { ok: false, error: e.message, ...(e.extra ?? {}) });
    if (e instanceof PgError) {
      this.o.log(`store error ${e.code}: ${e.message}${e.detail ? ` (${e.detail})` : ""}`);
      // An exclusion constraint (23P01) or a unique one (23505): two writers
      // raced to one period; the reporter may retry.
      const status = e.code === "23P01" || e.code === "23505" ? 409 : 503;
      return send(res, status, { ok: false, error: `store: ${e.message}`, code: e.code });
    }
    this.o.log(`error: ${e instanceof Error ? e.stack ?? e.message : String(e)}`);
    send(res, 500, { ok: false, error: e instanceof Error ? e.message : String(e) });
  }

  private async route(req: IncomingMessage, res: ServerResponse, caller: string | null = null): Promise<void> {
    const url = new URL(req.url ?? "/", "http://cmdb");
    const parts = url.pathname.split("/").filter(Boolean).map(decodeURIComponent);
    const method = req.method ?? "GET";
    const s = this.o.store;
    const q = (k: string): string | null => url.searchParams.get(k);
    if (parts[0] !== "v1") throw new HttpError(404, `no route ${url.pathname}`);
    const [, what, ref, sub] = parts;

    if (method === "GET" && what === "health" && !ref) {
      return send(res, 200, { ok: true, data: { schema: 5, ...(await s.counts()), ...(this.o.writers ? { environment: true, started: this.started, models: [...new Set(this.o.writers.owners.values())].sort(), owners: Object.fromEntries(this.o.writers.owners), modelProblems: this.o.modelProblems ?? [] } : {}) } });
    }
    if (method === "POST" && what === "report" && !ref) {
      const body = await readBody(req);
      const w = this.o.writers;
      if (w) {
        if (caller === null) throw new HttpError(403, "in an Environment CMDB only a Stack manager reports, with its own token");
        const why = writeProblems(body, caller, w.owners);
        if (why.length) throw new HttpError(403, "report refused", { problems: why });
        (body as Obj).source = caller; // the token says who reports, never the body
      }
      const r = await s.report(body as never);
      if (r.change !== null) this.o.log(`report ${r.change} from ${String((body as Obj).source)}: ${r.objects.length} object(s), ${r.relations.length} relation(s)`);
      return send(res, 200, { ok: true, data: r });
    }
    if (method === "POST" && what === "retire" && !ref && this.o.writers && caller !== null) {
      throw new HttpError(403, "a Stack manager ends its objects in its reports (end: true), not with retire");
    }
    if (method === "POST" && what === "retire" && !ref) {
      const body = (await readBody(req)) as Obj;
      const r = await s.retire(body ?? {});
      if (r.change !== null) this.o.log(`retire ${r.change}: ${r.retired.length} object(s) retired`);
      return send(res, 200, { ok: true, data: r });
    }
    if (method === "POST" && what === "query" && !ref) {
      const body = await readBody(req);
      return send(res, 200, { ok: true, data: await s.query((body ?? {}) as Obj) });
    }
    if (method === "POST" && what === "relations" && !ref) {
      const body = await readBody(req);
      return send(res, 200, { ok: true, data: await s.relations((body ?? {}) as Obj) });
    }
    if (method === "GET" && what === "objects" && ref) {
      const at = q("at");
      if (at !== null && Number.isNaN(Date.parse(at))) throw new HttpError(400, `at ${at} is not a date`);
      const atIso = at === null ? null : new Date(at).toISOString();
      if (!sub) return send(res, 200, { ok: true, data: await s.show(ref, q("class"), atIso) });
      if (sub === "history") return send(res, 200, { ok: true, data: await s.history(ref, q("class"), atIso) });
      if (sub === "impact") {
        return send(res, 200, { ok: true, data: await s.impact(ref, q("class"), Number(q("hops") ?? "2"), q("direction") ?? "both") });
      }
    }
    if (method === "GET" && what === "periods" && !ref) {
      return send(res, 200, { ok: true, data: await s.periods(q("attribute") ?? "", q("since")) });
    }
    if (method === "POST" && what === "resolve" && !ref) {
      const body = (await readBody(req)) as Obj;
      return send(res, 200, { ok: true, data: await s.resolve((body.attributes ?? body) as Obj) });
    }
    // The site's config sweep and rescan ask the foundation's config and
    // components: an Environment CMDB has neither (its sweep is the managers').
    if (this.o.writers && (what === "sweep" || what === "rescan")) {
      throw new HttpError(404, `${what} is the site CMDB's: an Environment CMDB is reported to by its Stack managers`);
    }
    if (what === "sweep" && !ref && method === "POST") {
      if (this.sweeper.busy) throw new HttpError(409, "a sweep is already running");
      return send(res, 200, { ok: true, data: await this.sweeper.run() });
    }
    if (what === "sweep" && !ref && method === "GET") {
      const last = await this.sweeper.last();
      if (!last) throw new HttpError(404, "no sweep has run yet");
      return send(res, 200, { ok: true, data: last });
    }
    if (method === "POST" && what === "rescan" && !ref) {
      return send(res, 200, { ok: true, data: await rescan(this.o.log) });
    }
    if (method === "GET" && what === "classes") {
      return send(res, 200, { ok: true, data: ref ? s.classInfo(ref) : s.classes() });
    }
    if (method === "GET" && what === "rules" && !ref) {
      return send(res, 200, { ok: true, data: s.rules() });
    }
    if (method === "GET" && what === "stream" && !ref) {
      res.statusCode = 200;
      res.setHeader("Content-Type", "text/event-stream");
      res.setHeader("Cache-Control", "no-store");
      res.setHeader("Connection", "keep-alive");
      res.flushHeaders();
      res.write(": cmdb change stream\n\n");
      this.streams.add(res);
      res.on("close", () => this.streams.delete(res));
      return;
    }
    throw new HttpError(404, `no route ${method} ${url.pathname}`);
  }
}
