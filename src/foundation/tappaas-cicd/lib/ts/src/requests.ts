// requests.ts — the site's request queue: what an Environment asked the site
// for, kept by itsm-manager in config/requests/<id>.json and read by the
// foundation peer. One kind of request so far: a module an Environment may ask
// for (its definition says `environmentMayRequest`), installed in that
// Environment once a site administrator approves it.
//
// Shared by itsm-manager (which alone writes the records) and the peer (which
// reads them back for the Environment that asked). The checks here are the
// whole of what can never be granted: the peer refuses with them at once, and
// itsm-manager checks again when it records and when it approves.

import { closeSync, existsSync, mkdirSync, openSync, readFileSync, readdirSync, statSync, unlinkSync } from "fs";
import { join } from "path";
import { simulating } from "./config-io";

export type RequestState = "waiting" | "approved" | "refused" | "installed" | "failed";

export interface SiteRequest {
  id: string;
  kind: "module";
  environment: string;
  module: string; // its catalogue name
  instance: string; // <environment>-<name>
  set: Record<string, string>; // the fields the Environment set
  why: string;
  by: string | null; // who asked: the name the Environment gave
  at: string; // ISO time it was asked
  state: RequestState;
  decidedBy: string | null;
  decidedAt: string | null;
  reason: string | null; // why it was refused, or how the install failed
  installer?: number | null; // the process installing an approved request
}

/** An approved request whose install is still running; one whose process is gone stopped half-way and may be decided again. */
export function installing(r: SiteRequest): boolean {
  if (r.state !== "approved" || typeof r.installer !== "number") return false;
  try {
    process.kill(r.installer, 0);
    return true;
  } catch (e) {
    return (e as { code?: string }).code === "EPERM";
  }
}

/** What a module's definition says an Environment may ask for. */
export interface MayRequest {
  fields: string[]; // the fields an Environment may set
  most: number | null; // how many instances one Environment may hold
}

type Obj = Record<string, unknown>;
const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);

export const INSTANCE = /^[a-z][a-z0-9-]{1,38}[a-z0-9]$/;
export const FIELD = /^[a-zA-Z][a-zA-Z0-9]{0,40}$/;
const ID = /^[0-9]{8}-[0-9]{6}-[a-z0-9-]+$/;

/** A module definition's `environmentMayRequest`, or null when it offers none. */
export function mayRequestOf(def: Obj): MayRequest | null {
  const v = def.environmentMayRequest;
  if (v === true) return { fields: [], most: null };
  if (!isObj(v)) return null;
  const fields = Array.isArray(v.fields) ? v.fields.filter((f): f is string => typeof f === "string" && FIELD.test(f)) : [];
  const most = typeof v.most === "number" && Number.isInteger(v.most) && v.most > 0 ? v.most : null;
  return { fields, most };
}

export const requestsDir = (configDir: string): string => join(configDir, "requests");

/** Every request the site holds, oldest first; a file that is not one is skipped. */
export function readRequests(configDir: string): SiteRequest[] {
  const dir = requestsDir(configDir);
  if (!existsSync(dir)) return [];
  const out: SiteRequest[] = [];
  for (const f of readdirSync(dir).sort()) {
    if (!f.endsWith(".json") || !ID.test(f.slice(0, -5))) continue;
    try {
      const r = JSON.parse(readFileSync(join(dir, f), "utf8")) as SiteRequest;
      if (isObj(r) && r.id === f.slice(0, -5) && typeof r.environment === "string" && typeof r.instance === "string") out.push(withState(configDir, r));
    } catch {
      /* not a request */
    }
  }
  return out;
}

/** Its state as the site shows it now: an approved request whose instance has a
 *  config is installed. */
export function withState(configDir: string, r: SiteRequest): SiteRequest {
  if (r.state === "approved" && existsSync(join(configDir, `${r.instance}.json`))) return { ...r, state: "installed" };
  return r;
}

/** The site's module definitions by catalogue name: each registered
 *  repository's module-catalog.json (site.json), first repository first. */
export function findModule(configDir: string, module: string): { json: string; def: Obj } | null {
  let site: Obj;
  try {
    site = JSON.parse(readFileSync(join(configDir, "site.json"), "utf8")) as Obj;
  } catch {
    return null;
  }
  const repos = Array.isArray(site.repositories) ? site.repositories.filter(isObj) : [];
  for (const repo of repos) {
    const root = typeof repo.path === "string" ? repo.path.replace(/\/+$/, "") : null;
    if (!root) continue;
    const cat = join(root, typeof repo.catalog === "string" ? repo.catalog : "src/module-catalog.json");
    let doc: unknown;
    try {
      doc = JSON.parse(readFileSync(cat, "utf8"));
    } catch {
      continue;
    }
    const entries: Obj[] = [];
    const walk = (v: unknown): void => {
      if (Array.isArray(v)) v.forEach(walk);
      else if (isObj(v)) {
        if (typeof v.moduleName === "string" && typeof v.moduleJson === "string") entries.push(v);
        else Object.values(v).forEach(walk);
      }
    };
    walk(doc);
    const e = entries.find((x) => x.moduleName === module);
    if (!e) continue;
    const json = join(root, String(e.moduleJson));
    try {
      return { json, def: JSON.parse(readFileSync(json, "utf8")) as Obj };
    } catch {
      return null;
    }
  }
  return null;
}

export interface Ask {
  environment: string;
  module: string;
  instance: string;
  set: Record<string, string>;
  why: string;
}

/** Why a request can never be granted, or null when it may be queued. */
export function refusal(configDir: string, a: Ask, held: SiteRequest[] = readRequests(configDir)): string | null {
  if (!/^[a-z][a-z0-9-]{0,30}$/.test(a.environment)) return `${a.environment}: not an Environment's name`;
  if (!INSTANCE.test(a.instance)) return `${a.instance}: an instance name is lower case letters, digits and hyphens, at most 40`;
  if (!a.instance.startsWith(`${a.environment}-`)) return `${a.instance}: an instance an Environment asks for is named ${a.environment}-<name>`;
  // dev may not take dev-a-web from the Environment dev-a: the longest Environment the name starts with asks.
  const owner = environments(configDir).filter((e) => a.instance.startsWith(`${e}-`)).sort((x, y) => y.length - x.length)[0];
  if (owner && owner !== a.environment) return `${a.instance}: a name of the Environment ${owner}, not of ${a.environment}`;
  if (!a.why.trim() || a.why.length > 200 || /[\n\r]/.test(a.why)) return "why: one sentence, at most 200 characters";
  const m = findModule(configDir, a.module);
  if (!m) return `${a.module}: no such module in the site's catalogues`;
  const may = mayRequestOf(m.def);
  if (!may) return `${a.module}: not a module an Environment may ask for`;
  for (const [k, v] of Object.entries(a.set)) {
    if (!may.fields.includes(k)) return `${k}: not a field an Environment may set on ${a.module}${may.fields.length ? ` (${may.fields.join(", ")})` : ""}`;
    if (/[\n\r]/.test(v) || v.length > 200) return `${k}: one line, at most 200 characters`;
    if (v.startsWith("-")) return `${k}: a value does not start with '-'`;
  }
  if (existsSync(join(configDir, `${a.instance}.json`))) return `${a.instance}: the site already has a module of that name`;
  const open = held.filter((r) => r.instance === a.instance && (r.state === "waiting" || r.state === "approved"));
  if (open.length) return `${a.instance}: asked for already (${open[0].id}, ${open[0].state})`;
  if (may.most !== null) {
    // An installed request counts while its instance is there; one removed since frees its place.
    const holds = held.filter((r) => r.environment === a.environment && r.module === a.module && (r.state === "waiting" || r.state === "approved" || (r.state === "installed" && existsSync(join(configDir, `${r.instance}.json`))))).length;
    if (holds >= may.most) return `${a.environment} holds or has asked for ${holds} of ${a.module}, the most the site allows`;
  }
  return null;
}

/** The site's Environments, by name (config/environments/<name>.json). */
export function environments(configDir: string): string[] {
  const dir = join(configDir, "environments");
  return existsSync(dir) ? readdirSync(dir).filter((f) => f.endsWith(".json")).map((f) => f.slice(0, -5)) : [];
}

/** Runs fn holding the queue's lock, so two changes (a peer's job and a CLI
 *  run) never read and write the same records at once. A lock older than ten
 *  minutes is a crashed run's, and is taken over. */
export function withRequestLock<T>(configDir: string, fn: () => T, waitMs = 10_000): T {
  // A simulated run writes no records, so it has nothing to lock.
  if (simulating()) return fn();
  const dir = requestsDir(configDir);
  mkdirSync(dir, { recursive: true });
  const lock = join(dir, ".lock");
  const until = Date.now() + waitMs;
  let fd: number | null = null;
  while (fd === null) {
    try {
      fd = openSync(lock, "wx");
    } catch (e) {
      if ((e as { code?: string }).code !== "EEXIST") throw e;
      try {
        if (Date.now() - statSync(lock).mtimeMs > 600_000) unlinkSync(lock);
      } catch {
        /* gone meanwhile */
      }
      if (Date.now() > until) throw new Error("the request queue is busy with another change; try again");
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 100);
    }
  }
  try {
    return fn();
  } finally {
    closeSync(fd);
    try {
      unlinkSync(lock);
    } catch {
      /* already gone */
    }
  }
}

/** A new request's id: when it was asked, and for what. */
export function requestId(at: Date, instance: string): string {
  const p = (n: number) => String(n).padStart(2, "0");
  return `${at.getUTCFullYear()}${p(at.getUTCMonth() + 1)}${p(at.getUTCDate())}-${p(at.getUTCHours())}${p(at.getUTCMinutes())}${p(at.getUTCSeconds())}-${instance}`;
}

/** A request as the Environment that asked sees it (the peer's answer). */
export function forEnvironment(r: SiteRequest): Obj {
  return { id: r.id, module: r.module, instance: r.instance, set: r.set, why: r.why, by: r.by, at: r.at, state: r.state, decidedAt: r.decidedAt, reason: r.reason };
}
