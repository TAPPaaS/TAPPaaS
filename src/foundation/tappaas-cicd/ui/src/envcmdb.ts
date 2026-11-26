// envcmdb.ts — the Environment Console's CMDB viewer (ADR-054 D13): what the
// Environment CMDB on its env-control holds, read with the console's reader
// token. A generic viewer: the model is the Stack managers' data, so nothing
// here knows a class. The classes by Stack, the objects of a class, one
// object's record and history (the site console's CI panel shaping, cipanel.ts),
// the objects and relations as a graph for the browser, with the relations
// each manager's model declares, and the last sweep of the managers. Reads
// only; a change is a manager's verb.

import { existsSync, readFileSync, readdirSync } from "fs";
import { join } from "path";
import { CiHistoryRow, CiRecord, ciHistory, ciRecord } from "./cipanel";
import { Cmdb, CmdbClassRow, CmdbHealth, CmdbObject, CmdbRelationRow } from "./cmdb";

type Obj = Record<string, unknown>;

/** An Environment class name: the Stack, a dot, the class (`home.library`), or `object`. */
export const ENV_CLASS = /^[a-z][a-z0-9-]{0,31}(\.[a-z][a-z0-9-]{0,63})?$/;
export const OBJECT_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export interface EnvClass {
  name: string;
  label: string | null;
  description: string | null;
  stack: string; // the prefix before the dot
  owner: string | null; // the Stack manager whose model declares it; null: a stub or a class kept for its history
  objects: number; // live objects of it
  placeholders: number; // of which stand in for an object not reported yet
}

export interface EnvStack {
  stack: string;
  classes: EnvClass[];
}

export interface EnvCmdbOverview {
  stacks: EnvStack[];
  models: string[]; // the managers whose models are loaded
  problems: { component: string; error: string }[]; // the models left out, and why
  objects: number;
  changes: number;
}

export interface EnvObjectRow {
  id: string;
  name: string;
  displayName: string | null;
  placeholder: boolean;
  created: string | null;
}

export interface EnvSweepManager {
  component: string;
  time: string | null;
  report: { rc: number; output: string };
  drift: { rc: number; items: { instance?: string; item?: string; desired?: unknown; actual?: unknown }[] | null };
}

export interface EnvSweep {
  started: string | null;
  ended: string | null;
  failed: string[];
  managers: EnvSweepManager[];
}

export interface EnvGraphObject {
  id: string;
  class: string;
  name: string;
  displayName: string | null;
  placeholder: boolean;
}

export interface EnvGraphRelation {
  id: string;
  type: string;
  from: string; // an object's id
  to: string;
}

// A relation a Stack manager's model declares: its type between two classes.
export interface EnvDeclared {
  type: string;
  from: string; // a class
  to: string;
  description: string | null;
  cardinality: string | null;
  manager: string;
}

export interface EnvGraph {
  objects: EnvGraphObject[];
  relations: EnvGraphRelation[];
  declared: EnvDeclared[];
}

const isPlaceholder = (o: CmdbObject): boolean => o.attributes?.placeholder === true || o.attributes?.placeholder === "true";

/** The classes by Stack, with who owns each and how many objects it has. The
 *  root `object` is the engine's, not shown. */
export function envOverview(rows: (CmdbClassRow & { label?: string | null; description?: string | null })[], health: CmdbHealth, objects: CmdbObject[]): EnvCmdbOverview {
  const owners = health.owners ?? {};
  const count = new Map<string, { n: number; p: number }>();
  for (const o of objects) {
    const c = count.get(o.class) ?? { n: 0, p: 0 };
    c.n++;
    if (isPlaceholder(o)) c.p++;
    count.set(o.class, c);
  }
  const byStack = new Map<string, EnvClass[]>();
  for (const r of rows) {
    if (r.name === "object") continue;
    const stack = r.name.includes(".") ? r.name.slice(0, r.name.indexOf(".")) : r.name;
    const c = count.get(r.name) ?? { n: 0, p: 0 };
    const row: EnvClass = { name: r.name, label: r.label ?? null, description: r.description ?? null, stack, owner: owners[r.name] ?? null, objects: c.n, placeholders: c.p };
    byStack.set(stack, [...(byStack.get(stack) ?? []), row]);
  }
  const stacks = [...byStack.entries()]
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([stack, classes]) => ({ stack, classes: classes.sort((a, b) => a.name.localeCompare(b.name)) }));
  return { stacks, models: health.models ?? [], problems: health.modelProblems ?? [], objects: Number(health.objects ?? 0), changes: Number(health.changes ?? 0) };
}

/** The objects of one class, placeholders last, then by name. */
export function envObjects(objects: CmdbObject[], cls: string): EnvObjectRow[] {
  return objects
    .filter((o) => o.class === cls)
    .map((o) => ({ id: o.id, name: o.name, displayName: o.displayName ?? null, placeholder: isPlaceholder(o), created: o.created ?? null }))
    .sort((a, b) => Number(a.placeholder) - Number(b.placeholder) || a.name.localeCompare(b.name));
}

/** Every live object and relation, for the browser. A relation whose end is
 *  not among the objects (ended between the two reads) is left out. */
export function envGraph(objects: CmdbObject[], relations: CmdbRelationRow[], declared: EnvDeclared[]): EnvGraph {
  const objs = objects.map((o) => ({ id: o.id, class: o.class, name: o.name, displayName: o.displayName ?? null, placeholder: isPlaceholder(o) }));
  const ids = new Set(objs.map((o) => o.id));
  const rels = relations
    .filter((r) => ids.has(r.from?.id) && ids.has(r.to?.id))
    .map((r) => ({ id: String(r.id), type: r.type, from: r.from.id, to: r.to.id }));
  return { objects: objs, relations: rels, declared };
}

/** The relations the installed Stack managers' models declare, from each
 *  manager's descriptor.json and the cmdb-model.json it names. A manager whose
 *  files cannot be read declares nothing here. */
export function readDeclared(stackDir: string | null): EnvDeclared[] {
  if (!stackDir || !existsSync(stackDir)) return [];
  const out: EnvDeclared[] = [];
  for (const comp of readdirSync(stackDir).sort()) {
    try {
      const d = JSON.parse(readFileSync(join(stackDir, comp, "descriptor.json"), "utf8")) as Obj;
      if (typeof d.cmdbModel !== "string" || d.cmdbModel.includes("..")) continue;
      const m = JSON.parse(readFileSync(join(stackDir, comp, d.cmdbModel), "utf8")) as Obj;
      for (const [type, r] of Object.entries((m.relations ?? {}) as Record<string, Obj>)) {
        for (const e of Array.isArray(r.ends) ? (r.ends as unknown[]) : []) {
          if (!Array.isArray(e) || typeof e[0] !== "string" || typeof e[1] !== "string") continue;
          out.push({ type, from: e[0], to: e[1], description: typeof r.description === "string" ? r.description : null, cardinality: typeof r.cardinality === "string" ? r.cardinality : null, manager: String(d.component ?? comp) });
        }
      }
    } catch {
      // not a manager's directory, or its model unreadable: nothing declared
    }
  }
  return out;
}

/** The last sweep, from the files env-stack-sweep writes. A manager's file
 *  that cannot be read is left out; no sweep yet is all nulls. */
export function readSweep(dir: string): EnvSweep {
  const read = (f: string): Obj | null => {
    try {
      return JSON.parse(readFileSync(join(dir, f), "utf8")) as Obj;
    } catch {
      return null;
    }
  };
  const s = read("sweep.json");
  const files = existsSync(dir) ? readdirSync(dir).filter((f) => f.endsWith(".json") && f !== "sweep.json").sort() : [];
  const managers = files
    .map(read)
    .filter((m): m is Obj => m !== null && typeof m.component === "string")
    .map((m) => {
      const rep = (m.report ?? {}) as Obj;
      const dri = (m.drift ?? {}) as Obj;
      return {
        component: String(m.component),
        time: typeof m.time === "string" ? m.time : null,
        report: { rc: Number(rep.rc ?? -1), output: String(rep.output ?? "") },
        drift: { rc: Number(dri.rc ?? -1), items: Array.isArray(dri.items) ? (dri.items as EnvSweepManager["drift"]["items"]) : null },
      };
    });
  return {
    started: typeof s?.started === "string" ? s.started : null,
    ended: typeof s?.ended === "string" ? s.ended : null,
    failed: Array.isArray(s?.failed) ? (s!.failed as unknown[]).map(String) : [],
    managers,
  };
}

/** The reads, against the Environment CMDB. */
export class EnvCmdbReads {
  constructor(
    private readonly cmdb: Cmdb,
    private readonly sweepDir: string,
    private readonly now: () => number = Date.now,
    private readonly stackDir: string | null = null,
  ) {}

  async overview(): Promise<EnvCmdbOverview> {
    const [rows, health, objects] = await Promise.all([this.cmdb.classes(), this.cmdb.health(), this.cmdb.query({})]);
    return envOverview(rows, health, objects);
  }

  async objects(cls: string): Promise<EnvObjectRow[]> {
    return envObjects(await this.cmdb.query({ class: cls }), cls);
  }

  async graph(): Promise<EnvGraph> {
    const [objects, relations] = await Promise.all([this.cmdb.query({}), this.cmdb.relations({})]);
    return envGraph(objects, relations, readDeclared(this.stackDir));
  }

  async record(id: string): Promise<CiRecord> {
    return ciRecord(await this.cmdb.show(id), this.now());
  }

  async history(id: string): Promise<CiHistoryRow[]> {
    return ciHistory(await this.cmdb.history(id));
  }

  sweep(): EnvSweep {
    return readSweep(this.sweepDir);
  }
}
