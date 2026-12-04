// envmodel.ts — the Environment Console's pages as data (envapp.tsx,
// envstacks.tsx, envobjects.tsx and envmodule.tsx draw them): the model the
// Stack managers declare and the server joins with the Environment CMDB
// (envcmdb.ts), drawn as boxes of classes; the operations a manager offers on
// an object, matched to it and filled in from it; the routes; the lists, a
// module's holdings, drift and jobs, and the words the rows say. Plain data,
// no React: ui/test/unit/envconsole.test.ts runs it.

import { Values } from "./argv";
import { curvePoint } from "./graphline";
import { EnvDeclared, EnvGraph, EnvGraphObject, objectLabel } from "./envcmdbgraph";
import { JobSummary, ManifestVerb } from "./types";

export interface EnvModelClass {
  name: string;
  label: string | null;
  description: string | null;
  stack: string;
  owner: string | null; // the manager whose own class it is; null: a stub, its manager not installed
  fields: { name: string; label?: string | null; hidden?: boolean; unit?: "bytes" | null; description: string | null }[]; // label: the field in plain words, where its name does not say it; hidden: recorded, not shown; unit: bytes, a size
  objects: number;
  placeholders: number;
}

export interface EnvOperation {
  manager: string;
  on: string;
  verb: string;
  label: string;
  args: string[];
  values: Record<string, string>;
  where: Record<string, string>;
  new: boolean;
  fields: Record<string, EnvField>; // by flag or "@positional" (design §7)
  now?: EnvNow | null; // what it changes, as set now (design §9); none: a plain button
}

// Where the value an operation changes is read (envcmdb.ts EnvNow).
export interface EnvNow {
  from: { relation: string; class: string; where: Record<string, string> } | null;
  show: string | null;
  fields: string[];
  none: string | null;
  title: string | null;
}

// Where a field's values come from (envcmdb.ts EnvFieldSource).
export interface EnvFieldSource {
  class: string;
  value: string;
  related: string | null;
  where: Record<string, string>;
}

// A field of an operation's form, as the manager names it (envcmdb.ts EnvField).
export interface EnvField {
  label: string | null;
  hint: string | null;
  choose: EnvFieldSource[];
  also: Record<string, string>;
  multiple: boolean;
  free: boolean;
  from?: string | null; // proposed from another field as it is typed
}

// A list a Stack manager declares as a menu entry of its own (envcmdb.ts EnvList, design §11).
export interface EnvList {
  manager: string;
  stack: string | null;
  title: string;
  path: string;
  classes: string[];
  about: string | null;
  where?: Record<string, string>; // only objects whose attributes match
}

// A wizard a manager declares (ADR-056 D1), as the server read it: what the
// menu and the wizard's page need (envwizard.tsx).
export interface EnvWizardAnswer {
  name: string;
  label: string | null;
  hint: string | null;
  choose: { class: string; value: string; related: string | null; where: Record<string, string> }[];
  also: Record<string, string>;
  multiple: boolean;
  free: boolean;
  default: string | null;
  pattern: string | null;
  required: boolean;
  kind: "text" | "choice" | "switch";
  when: Record<string, string> | null;
  rows?: { name: string; label: string | null; also: Record<string, string>; multiple: boolean } | null; // a table: a row per object, with this column
}
export interface EnvWizard {
  manager: string;
  stack: string | null;
  title: string;
  path: string;
  about: string | null;
  answers: EnvWizardAnswer[];
  pages: { title: string; answers: string[] }[];
  steps: { id: string; title: string; about: string | null; stack?: string | null; manager?: string | null; verb: string | null; waits?: string | null; each: string | null; optional: boolean }[];
}

export interface EnvModel {
  classes: EnvModelClass[];
  declared: EnvDeclared[];
  operations: EnvOperation[];
  lists?: EnvList[]; // absent from a server older than the lists
  wizards?: EnvWizard[]; // absent from a server older than the wizards
  managers: string[];
  problems: { component: string; error: string }[];
  objects: number;
  changes: number;
}

export interface EnvManager {
  component: string;
  role: "manager" | "controller";
  module: string;
  stack: string;
  version: string;
  repository: string | null;
  verbs: number;
}

export interface EnvDoc {
  name: string;
  version: string;
  scannedAt: string | null;
  managers: EnvManager[];
  errors: { component: string; error: string }[];
}

export interface EnvSweepItem {
  instance?: string;
  item?: string;
  desired?: unknown;
  actual?: unknown;
}

export interface EnvSweepManager {
  component: string;
  time: string | null;
  report: { rc: number; output: string };
  drift: { rc: number; items: EnvSweepItem[] | null };
}

export interface EnvSweep {
  started: string | null;
  ended: string | null;
  failed: string[];
  managers: EnvSweepManager[];
}

// The foundation's classes, which the Users and Modules pages list.
export const USER = "foundation.user";
export const GROUP = "foundation.group"; // a group of the Environment; one of kind team is a team
export const GROUP_WAS = "foundation.role"; // the same class as a foundation-manager before 0.3.0 reports it
/** Is this class the foundation's group, under either of its names? */
export const isGroupClass = (cls: string): boolean => cls === GROUP || cls === GROUP_WAS;
export const DUTY = "foundation.duty"; // a role of the Environment, held on a team membership (ADR-057)
export const HAS = "has"; // a user has a role: the foundation's relation between the two
export const MODULE = "foundation.module";

// ── words ─────────────────────────────────────────────────────────────

/** A team among the foundation's groups, as a kind of its own: the pages
 *  head and name teams apart from groups, though the CMDB keeps both in one
 *  class. `kindOf` gives an object's kind (its class, or its class with this
 *  mark for a team); `classOfKind` the class of a kind. */
const TEAM_MARK = "#team";
export const kindOf = (o: { class: string; attributes: Record<string, unknown> }): string => (isGroupClass(o.class) && o.attributes.kind === "team" ? `${o.class}${TEAM_MARK}` : o.class);
export const classOfKind = (kind: string): string => (kind.endsWith(TEAM_MARK) ? kind.slice(0, -TEAM_MARK.length) : kind);
/** A list's classes as kinds: a team before the groups it is kept with. */
export const kindsOf = (classes: string[]): string[] => classes.flatMap((c) => (isGroupClass(c) ? [`${c}${TEAM_MARK}`, c] : [c]));

export const classLabel = (model: EnvModel | null | undefined, cls: string): string => (cls.endsWith(TEAM_MARK) ? "Team" : (model?.classes.find((c) => c.name === cls)?.label ?? cls));

/** Has the class a name in plain words? One no installed model names shows as its id. */
export const classNamed = (model: EnvModel | null | undefined, cls: string): boolean => !!model?.classes.find((c) => c.name === cls)?.label;

/** "3 jobs", "1 job"; nothing for none: the empty list says so itself. */
export const jobsWords = (n: number): string => (n === 0 ? "" : n === 1 ? "1 job" : `${n} jobs`);

/** "Libraries", "Users", "Shared spaces": a heading over a list of a class. */
export function plural(label: string): string {
  if (/(s|storage|data|software)$/i.test(label)) return label;
  if (/[^aeiou]y$/i.test(label)) return `${label.slice(0, -1)}ies`;
  return `${label}s`;
}

/** "2 objects, 1 not reported yet". */
export function classCounts(c: Pick<EnvModelClass, "objects" | "placeholders">): string {
  const n = `${c.objects} object${c.objects === 1 ? "" : "s"}`;
  return c.placeholders ? `${n}, ${c.placeholders} not reported yet` : n;
}

/** Whose a class is: its manager, or the Stack whose manager is not here. */
export function classOwner(c: Pick<EnvModelClass, "owner" | "stack">): string {
  return c.owner ? `from ${c.owner}` : `the ${c.stack} stack's: its manager is not installed in this environment`;
}

/** A manager's last sweep, in a line. */
export function sweepLine(m: EnvSweepManager): string {
  const rep = m.report.rc === 0 ? (m.report.output.split("\n").filter(Boolean).pop() ?? "reported") : `report failed: ${m.report.output.split("\n").filter(Boolean).pop() ?? `exit ${m.report.rc}`}`;
  const d = m.drift.rc !== 0 ? "drift could not be read" : m.drift.items === null ? "no drift reported" : m.drift.items.length === 0 ? "no drift" : `${m.drift.items.length} difference${m.drift.items.length === 1 ? "" : "s"} from what is wanted`;
  return `${rep} · ${d}`;
}

/** A value as one short line. */
export function showValue(v: unknown): string {
  if (v === null || v === undefined) return "—";
  if (typeof v === "boolean") return v ? "yes" : "no";
  if (Array.isArray(v)) return v.map((x) => (typeof x === "object" ? JSON.stringify(x) : String(x))).join(", ");
  if (typeof v === "object") return JSON.stringify(v);
  return String(v);
}

/** A value as one short line, in its field's unit: a size in bytes as 20 GB. */
export function unitValue(unit: string | null | undefined, v: unknown): string {
  const n = typeof v === "number" ? v : typeof v === "string" && /^\d+$/.test(v) ? Number(v) : NaN;
  return unit === "bytes" && Number.isFinite(n) ? sizeWords(n) : showValue(v);
}

/** What a sweep item says differs: "Films/viewers: anna,mikkel, wanted anna". */
export function driftItemLine(i: EnvSweepItem): string {
  return `${i.item ?? "?"}: ${showValue(i.actual)}, wanted ${showValue(i.desired)}`;
}

/** An object's drift as the CMDB holds it, as rows: a list of items, a map
 *  of field to {desired, actual}, or plain text. */
export function driftRows(drift: unknown): string[] {
  if (drift === null || drift === undefined || drift === false) return [];
  if (typeof drift === "string") return drift.trim() ? [drift.trim()] : [];
  if (Array.isArray(drift)) return drift.map((d) => (d && typeof d === "object" ? driftItemLine(d as EnvSweepItem) : showValue(d)));
  if (typeof drift === "object") {
    return Object.entries(drift as Record<string, unknown>).map(([k, v]) =>
      v && typeof v === "object" && ("desired" in v || "actual" in v) ? driftItemLine({ item: k, ...(v as EnvSweepItem) }) : `${k}: ${showValue(v)}`,
    );
  }
  return [showValue(drift)];
}

/** The attributes of an object that matter: the fields its class's model
 *  declares (its name aside), in that order, those it has; a class with no
 *  model here shows all it has. */
/** A field's name in words: "maxParentalRating" → "max parental rating". */
export const fieldWords = (name: string): string => name.replace(/([a-z0-9])([A-Z])/g, "$1 $2").replace(/[_-]+/g, " ").toLowerCase();

export function attributeRows(cls: EnvModelClass | undefined, o: Pick<EnvGraphObject, "attributes"> & { name?: string }): { name: string; label: string; value: string; description: string | null }[] {
  // The object's name is a row only where its model gives it words ("User name").
  const of = (k: string): unknown => (k === "name" ? o.name : o.attributes[k]);
  const has = (k: string): boolean => of(k) !== undefined && of(k) !== null && of(k) !== "";
  const fields: EnvModelClass["fields"] = cls?.fields.length ? cls.fields.filter((f) => !f.hidden && (f.name !== "name" || !!f.label)) : Object.keys(o.attributes).sort().map((name) => ({ name, description: null }));
  return fields.filter((f) => has(f.name)).map((f) => ({ name: f.name, label: f.label || fieldWords(f.name), value: unitValue(f.unit, of(f.name)), description: f.description }));
}

/** A module's access, in words, knowing how many of this environment's
 *  groups it admits (may-use). Gated on groups outside the environment only
 *  (site roles, another environment's groups), nobody here is recorded: that
 *  is not "nobody may use it". */
export function accessWords(access: unknown, groupsHere = 0): string {
  if (access === "everyone") return "every user of the site may sign in";
  if (access === "groups") return groupsHere > 0 ? "only the groups it admits may sign in; of this environment's groups, these" : "only groups outside this environment may sign in: who is in them cannot be seen from here";
  if (access === "none") return "it has no sign-in of its own";
  return "not reported";
}

// ── the model as a graph (Stacks) ─────────────────────────────────────

export const CLASS_W = 200;
export const CLASS_H = 56;
export const BOX_PAD = 16;
export const BOX_HEAD = 48;

export const CARD_GAP = 28; // between two cards of a row
export const LINE_GAP = 30; // …when a line runs between them: this and the width of its name (lineGap)
export const TIER_GAP = 64; // between two rows of a box: room for the lines and their names
export const BOX_SPACE = 32; // between two boxes
export const BAND_SPACE = 88; // under the foundation's band: room for the lines that run up to it, and their names
export const NAME_SPOTS = [0.45, 0.33, 0.57, 0.22, 0.66]; // where along a line to the band its name may stand: the first that is free
export const ROW_MAX = 3; // the cards of a row, in a box where no kind belongs to another
export const FOUNDATION = "foundation";

export interface ModelBox {
  id: string; // m:<manager>, or s:<stack> for the classes of a Stack whose manager is not installed
  manager: EnvManager | null;
  stack: string;
  w: number;
  h: number;
  at: { x: number; y: number }; // where it stands: the foundation's band on top, the others under it
}

export interface ModelCard {
  id: string; // c:<class>; x:<box>:<class> for another Stack's class (not the foundation's) shown in this box
  cls: EnvModelClass;
  box: string;
  at: { x: number; y: number }; // inside its box
  self: string[]; // relations from the class to itself: "depends-on"
  ref: boolean; // another Stack's class, shown where this box's classes are joined to it
  tier: number; // its row: a class stands under the class it belongs to
  under: string | null; // the card of this box's own it belongs to (the nearest), for an outline
}

export interface ModelLine {
  id: string;
  source: string; // the upper card, or the left one of a row
  target: string;
  label: string; // the relations between the two, by name: "may-read · may-write"
  description: string | null;
  side: boolean; // both cards in one row: drawn along it
  back: boolean; // the relation runs from the target to the source: its arrow at the source
  arrow: boolean; // false when the relations between the two run both ways
  labelAt: number | null; // a line up to the band: how far along it its name stands, clear of the others; null: midway
}

export interface ModelView {
  boxes: ModelBox[];
  cards: ModelCard[];
  lines: ModelLine[];
}

/** The room between two cards of a row for a line with this name on it. */
export const lineGap = (label: string): number => LINE_GAP + Math.round(label.length * 5.5);

/** Which end of a declared relation stands under the other: its from-end
 *  where many (or one) of them have one to-end (n:1, 1:1: a repository
 *  part-of a project), its to-end the other way round (1:n); neither for n:m
 *  and for a class joined to itself. */
export function belongsTo(d: Pick<EnvDeclared, "cardinality" | "from" | "to">): "from" | "to" | null {
  if (d.from === d.to) return null;
  return d.cardinality === "n:1" || d.cardinality === "1:1" ? "from" : d.cardinality === "1:n" ? "to" : null;
}

/** The order of a row in which the classes joined stand side by side; then
 *  the one the caller finds least out of place (a whole number: the band puts
 *  the class most lines run up to first, a box puts a class under the band's
 *  it is joined to); then a relation running left to right where it can, and
 *  the order given where two are as good. A long row is left as it came. */
export function sideBySide(row: string[], rels: { from: string; to: string }[], outOfPlace: (order: string[]) => number = () => 0): string[] {
  const inRow = rels.filter((r) => row.includes(r.from) && row.includes(r.to));
  if (row.length < 2 || row.length > 7) return row;
  let best = row;
  let least = Infinity;
  const place = (done: string[], left: string[]): void => {
    if (left.length === 0) {
      const at = new Map(done.map((n, i) => [n, i]));
      const apart = inRow.filter((r) => Math.abs(at.get(r.to)! - at.get(r.from)!) > 1).length;
      const back = inRow.filter((r) => at.get(r.to)! < at.get(r.from)!).length;
      const cost = apart * 1e9 + outOfPlace(done) * 1e2 + back;
      if (cost < least) [best, least] = [done, cost];
      return;
    }
    for (const n of left) place([...done, n], left.filter((x) => x !== n));
  };
  place([], row);
  return best;
}

/** One box per installed manager holding the classes it owns (a manager that
 *  records nothing still has its box), one per Stack whose classes others
 *  refer to but whose manager is not here. The foundation's box is a band on
 *  top, its classes in one row: every other Stack joins its objects to them, so
 *  they stand once, and a line runs up to them from the box of the Stack that
 *  declares it. The other boxes stand under the band. Inside a box a class
 *  stands under the class it belongs to (a relation declared n:1 or 1:1: a
 *  repository under its project), so the box reads top down; a class of
 *  another Stack that is not the foundation stands in the box as a reference.
 *  One line between two classes names every relation between them; where a
 *  class belongs to another both directly and through a third, only the
 *  nearer line is drawn. */
export function modelGraph(model: EnvModel, managers: EnvManager[]): ModelView {
  const boxOf = new Map<string, string>();
  const byName = new Map(model.classes.map((c) => [c.name, c]));
  const order: { id: string; manager: EnvManager | null; stack: string; classes: EnvModelClass[] }[] = managers.map((m) => ({ id: `m:${m.component}`, manager: m, stack: m.stack, classes: [] }));
  const byId = new Map(order.map((b) => [b.id, b]));
  for (const c of model.classes) {
    let id = c.owner ? `m:${c.owner}` : `s:${c.stack}`;
    if (!byId.has(id)) {
      // A manager the CMDB knows that is not installed here: the Stack's box.
      id = `s:${c.stack}`;
      if (!byId.has(id)) {
        const b = { id, manager: null, stack: c.stack, classes: [] as EnvModelClass[] };
        order.push(b);
        byId.set(id, b);
      }
    }
    byId.get(id)!.classes.push(c);
    boxOf.set(c.name, id);
  }
  // Each declared relation once, in the box of the manager that declares it
  // when one of its ends is there, else in its from-end's.
  interface Rel { type: string; from: string; to: string; description: string | null; child: string | null; parent: string | null }
  const relsOf = new Map<string, Rel[]>(order.map((b) => [b.id, []]));
  const self = new Map<string, string[]>();
  const seen = new Set<string>();
  for (const d of model.declared) {
    const key = `${d.type}|${d.from}|${d.to}`;
    if (seen.has(key) || !boxOf.has(d.from) || !boxOf.has(d.to)) continue;
    seen.add(key);
    if (d.from === d.to) {
      self.set(d.from, [...(self.get(d.from) ?? []), d.type]);
      continue;
    }
    const declaring = `m:${d.manager}`;
    const home = byId.has(declaring) && (boxOf.get(d.from) === declaring || boxOf.get(d.to) === declaring) ? declaring : boxOf.get(d.from)!;
    const end = belongsTo(d);
    relsOf.get(home)!.push({ type: d.type, from: d.from, to: d.to, description: d.description, child: end ? d[end] : null, parent: end ? d[end === "from" ? "to" : "from"] : null });
  }

  const boxes: ModelBox[] = [];
  const cards: ModelCard[] = [];
  const lines: ModelLine[] = [];
  // The foundation's box first: where its classes stand in the band is what the others are placed by.
  const band = order.find((b) => b.stack === FOUNDATION) ?? null;
  const bandAt = new Map<string, number>(); // a class of the band: its place along it, 0 to 1
  for (const b of [...(band ? [band] : []), ...order.filter((x) => x !== band)]) {
    const own = new Set(b.classes.map((c) => c.name));
    const above = (cls: string): boolean => b !== band && bandAt.has(cls); // drawn once, in the band
    const idOf = (cls: string): string => (own.has(cls) || above(cls) ? `c:${cls}` : `x:${b.id}:${cls}`);
    const label = (cls: string): string => byName.get(cls)!.label ?? cls;
    let rels = relsOf.get(b.id)!;
    // The classes of the box: its own by label, then the others its relations name, as they come.
    const names = [...[...b.classes].sort((x, y) => (x.label ?? x.name).localeCompare(y.label ?? y.name)).map((c) => c.name)];
    const refs: string[] = [];
    const ups: string[] = []; // the band's classes this box's are joined to
    for (const r of rels) for (const e of [r.to, r.from]) if (!own.has(e) && !refs.includes(e) && !ups.includes(e)) (above(e) ? ups : refs).push(e);
    // What belongs to what. A ring of belonging is cut where it closes.
    const parents = new Map<string, string[]>([...names, ...refs, ...ups].map((n) => [n, []]));
    const reaches = (from: string, to: string, via = new Set<string>()): boolean => from === to || (!via.has(from) && (via.add(from), parents.get(from)!.some((p) => reaches(p, to, via))));
    for (const r of rels) if (r.child && !parents.get(r.child)!.includes(r.parent!) && !reaches(r.parent!, r.child)) parents.get(r.child)!.push(r.parent!);
    // Belonging said twice: directly, and through another it belongs to. The direct line is left out.
    const implied = (r: Rel): boolean => !!r.child && parents.get(r.child)!.some((q) => q !== r.parent && reaches(q, r.parent!));
    rels = rels.filter((r) => !implied(r));
    for (const [n, ps] of parents) parents.set(n, ps.filter((p) => rels.some((r) => r.child === n && r.parent === p)));
    // The rows count what stands in this box: a class that belongs to one of the band's is in the first.
    const tierOf = new Map<string, number>();
    const tier = (n: string): number => {
      const within = parents.get(n)!.filter((p) => !above(p));
      if (!tierOf.has(n)) tierOf.set(n, within.length ? 1 + Math.max(...within.map(tier)) : 0);
      return tierOf.get(n)!;
    };
    const all = [...refs, ...names];
    all.forEach(tier);
    const joined = (x: string, y: string): boolean => rels.some((r) => (r.from === x && r.to === y) || (r.from === y && r.to === x));
    const flat = all.every((n) => tier(n) === 0);
    // The rows. Where nothing belongs to anything: the classes in rows of a few,
    // one that another is joined from right of it, those joined to nothing last.
    const rows: string[][] = [];
    if (flat) {
      const left = new Set(all);
      const chain: string[] = [];
      const lone = (n: string): boolean => !rels.some((r) => r.from === n || r.to === n);
      while (left.size) {
        const free = all.filter((n) => left.has(n) && !rels.some((r) => r.to === n && left.has(r.from)));
        const next = free.find((n) => !lone(n)) ?? free[0] ?? all.find((n) => left.has(n))!; // a ring of relations: as they come
        chain.push(next);
        left.delete(next);
      }
      if (b === band) {
        // The band is one row, the classes joined side by side: the one most of the other Stacks' lines run up to first.
        const pull = (n: string): number => [...relsOf].filter(([id]) => id !== b.id).reduce((sum, [, rs]) => sum + rs.filter((r) => r.from === n || r.to === n).length, 0);
        rows.push(sideBySide(chain, rels, (o) => o.reduce((sum, n, i) => sum + i * pull(n), 0)));
      } else if (chain.length <= ROW_MAX && ups.length) {
        // One row under the band: each class under the band's it is joined to.
        const under = (n: string): number | null => (ups.some((p) => joined(n, p)) ? ups.filter((p) => joined(n, p)).reduce((sum, p) => sum + bandAt.get(p)!, 0) / ups.filter((p) => joined(n, p)).length : null);
        rows.push(sideBySide(chain, rels.filter((r) => !above(r.from) && !above(r.to)), (o) => Math.round(o.reduce((sum, n, i) => sum + (under(n) === null ? 0 : Math.abs((i + 0.5) / o.length - under(n)!)), 0) * 1000)));
      } else for (let i = 0; i < chain.length; i += ROW_MAX) rows.push(chain.slice(i, i + ROW_MAX));
    } else {
      // Row by row, each class under what it belongs to: its place is its
      // share of its row's width. Of two under the same:
      // The band's classes are placed already: what is joined to one stands under it.
      const x = new Map<string, number>(ups.map((n) => [n, bandAt.get(n)!]));
      for (let t = 0; t <= Math.max(...all.map(tier)); t++) {
        const mean = (ns: string[]): number => (ns.length ? ns.reduce((sum, p) => sum + x.get(p)!, 0) / ns.length : 0);
        // …the one with more under it first;
        const weigh = (n: string): number => all.filter((c) => c !== n && reaches(c, n)).length;
        // …then the one nearer what else it is joined to, among those placed; then as they came.
        const near = (n: string): number => mean([...x.keys()].filter((p) => joined(n, p)));
        // A class with nothing over it in the box: under the band's it is joined to.
        const over = (n: string): number => (parents.get(n)!.length ? mean(parents.get(n)!) : mean(ups.filter((p) => joined(n, p))));
        const row = all.filter((n) => tier(n) === t).map((n, i) => ({ n, i, k: over(n), j: near(n), w: weigh(n) })).sort((p, q) => p.k - q.k || q.w - p.w || p.j - q.j || p.i - q.i).map((p) => p.n);
        row.forEach((n, i) => x.set(n, (i + 0.5) / row.length));
        rows.push(row);
      }
    }
    const names_ = (l: string, r: string): string => [...new Set(rels.filter((x) => (x.from === l && x.to === r) || (x.from === r && x.to === l)).map((x) => x.type))].sort().join(" · ");
    const gap = (l: string, r: string): number => (joined(l, r) ? lineGap(names_(l, r)) : CARD_GAP);
    const widthOf = (row: string[]): number => row.reduce((w, n, i) => w + CLASS_W + (i ? gap(row[i - 1], n) : 0), 0);
    const inner = Math.max(CLASS_W, ...rows.map(widthOf));
    const at = new Map<string, { x: number; y: number }>();
    rows.forEach((row, t) => {
      let px = BOX_PAD + (inner - widthOf(row)) / 2;
      row.forEach((n, i) => {
        if (i) px += gap(row[i - 1], n);
        at.set(n, { x: px, y: BOX_HEAD + t * (CLASS_H + TIER_GAP) });
        px += CLASS_W;
      });
    });
    for (const n of all) {
      const mine = parents.get(n)!.filter((p) => own.has(p)).sort((p, q) => tier(q) - tier(p));
      cards.push({ id: idOf(n), cls: byName.get(n)!, box: b.id, at: at.get(n)!, self: own.has(n) ? (self.get(n) ?? []) : [], ref: !own.has(n), tier: rows.findIndex((row) => row.includes(n)), under: own.has(n) && mine.length ? idOf(mine[0]) : null });
    }
    // One line between two classes, naming every relation between them.
    const pairs = new Map<string, Rel[]>();
    for (const r of rels) {
      const key = [r.from, r.to].sort().join("|");
      pairs.set(key, [...(pairs.get(key) ?? []), r]);
    }
    for (const [key, rs] of pairs) {
      const [p, q] = key.split("|");
      // A line to the band runs from its card, which is the upper one.
      const up = above(p) ? p : above(q) ? q : null;
      const [ap, aq] = [at.get(p), at.get(q)];
      const side = !up && ap!.y === aq!.y;
      const [source, target] = up ? [up, up === p ? q : p] : (side ? ap!.x <= aq!.x : ap!.y <= aq!.y) ? [p, q] : [q, p];
      const toSource = rs.filter((r) => r.to === source).length;
      lines.push({
        id: `r:${b.id}|${key}`,
        source: idOf(source),
        target: idOf(target),
        label: names_(p, q),
        description: rs.map((r) => `${label(r.from)} ${r.type} ${label(r.to)}${r.description ? `: ${r.description}` : ""}`).join(" "),
        side,
        back: toSource === rs.length,
        arrow: toSource === 0 || toSource === rs.length,
        labelAt: null,
      });
    }
    const w = inner + 2 * BOX_PAD;
    const h = rows.length ? BOX_HEAD + rows.length * (CLASS_H + TIER_GAP) - TIER_GAP + BOX_PAD : BOX_HEAD + 24;
    boxes.push({ id: b.id, manager: b.manager, stack: b.stack, w, h, at: { x: 0, y: 0 } });
    if (b === band) for (const n of all) bandAt.set(n, (at.get(n)!.x + CLASS_W / 2) / w);
  }
  // The band on top, the other boxes side by side under it: no line then
  // crosses a box that is not its own. Without a band nothing joins the boxes:
  // one under the other.
  const top = band ? boxes[0] : null;
  const rest = boxes.filter((x) => x !== top);
  const span = top ? rest.reduce((sum, x) => sum + x.w, 0) + Math.max(0, rest.length - 1) * BOX_SPACE : 0;
  const wide = Math.max(0, span, ...boxes.map((b) => b.w));
  let px = (wide - span) / 2;
  let y = 0;
  if (top) {
    top.at = { x: (wide - top.w) / 2, y };
    y += top.h + BAND_SPACE;
  }
  for (const b of rest) {
    if (top) {
      b.at = { x: px, y };
      px += b.w + BOX_SPACE;
    } else {
      b.at = { x: (wide - b.w) / 2, y };
      y += b.h + BOX_SPACE;
    }
  }
  // The lines up to the band fan out of a few cards: each name where no other stands yet.
  const boxAt = new Map(boxes.map((b) => [b.id, b.at]));
  const spot = new Map(cards.map((c) => [c.id, { box: c.box, x: boxAt.get(c.box)!.x + c.at.x + CLASS_W / 2, y: boxAt.get(c.box)!.y + c.at.y }]));
  const taken: { x: number; y: number; w: number }[] = [];
  const up = lines.filter((l) => spot.get(l.source)!.box !== spot.get(l.target)!.box).sort((p, q) => spot.get(p.target)!.x - spot.get(q.target)!.x || spot.get(p.source)!.x - spot.get(q.source)!.x);
  for (const l of up) {
    const from = { x: spot.get(l.source)!.x, y: spot.get(l.source)!.y + CLASS_H };
    const to = { x: spot.get(l.target)!.x, y: spot.get(l.target)!.y };
    const w = 12 + l.label.length * 5.5;
    const clear = (at: number): boolean => {
      const p = curvePoint(from, to, at);
      return taken.every((o) => Math.abs(o.x - p.x) >= (o.w + w) / 2 + 4 || Math.abs(o.y - p.y) >= 16);
    };
    l.labelAt = NAME_SPOTS.find(clear) ?? NAME_SPOTS[0];
    taken.push({ ...curvePoint(from, to, l.labelAt), w });
  }
  return { boxes, cards, lines };
}

/** The size of the whole picture. */
export function modelSize(v: Pick<ModelView, "boxes">): { w: number; h: number } {
  return { w: Math.max(0, ...v.boxes.map((b) => b.at.x + b.w)), h: Math.max(0, ...v.boxes.map((b) => b.at.y + b.h)) };
}

/** Every relation a class is declared to have, in words: "Repository part-of
 *  Project (n:1)", each once. */
export function declaredOf(model: Pick<EnvModel, "classes" | "declared">, cls: string): { words: string; description: string | null }[] {
  const label = (c: string): string => model.classes.find((x) => x.name === c)?.label ?? c;
  const seen = new Set<string>();
  const out: { words: string; description: string | null }[] = [];
  for (const d of model.declared) {
    const key = `${d.type}|${d.from}|${d.to}`;
    if ((d.from !== cls && d.to !== cls) || seen.has(key)) continue;
    seen.add(key);
    out.push({ words: `${label(d.from)} ${d.type} ${label(d.to)}${d.cardinality ? ` (${d.cardinality})` : ""}`, description: d.description });
  }
  return out;
}

/** The verbs of a manager no operation names: offered on the manager. */
export function managerVerbs(verbs: ManifestVerb[], manager: string, ops: EnvOperation[]): ManifestVerb[] {
  const named = new Set(ops.filter((o) => o.manager === manager).map((o) => o.verb));
  return verbs.filter((v) => !named.has(v.verb));
}

// ── operations on an object ───────────────────────────────────────────

export type Fillable = Pick<EnvGraphObject, "name" | "attributes">;

/** Whether an operation is offered on an object: its class, and every
 *  attribute `where` names. A `new` operation is offered on the list. */
export function offeredOn(op: EnvOperation, o: Pick<EnvGraphObject, "class" | "attributes">): boolean {
  return !op.new && op.on === o.class && Object.entries(op.where).every(([k, v]) => o.attributes[k] !== undefined && o.attributes[k] !== null && String(o.attributes[k]) === v);
}

/** The operations offered on an object, by manager, in the models' order. */
export function operationsOn(ops: EnvOperation[], o: Pick<EnvGraphObject, "class" | "attributes">): { manager: string; ops: EnvOperation[] }[] {
  const out: { manager: string; ops: EnvOperation[] }[] = [];
  for (const op of ops) {
    if (!offeredOn(op, o)) continue;
    const g = out.find((x) => x.manager === op.manager);
    if (g) g.ops.push(op);
    else out.push({ manager: op.manager, ops: [op] });
  }
  return out;
}

/** The operations that make a new object of one of these classes. */
export const newOperations = (ops: EnvOperation[], classes: string[], where: Record<string, string> = {}): EnvOperation[] =>
  ops.filter((o) => o.new && classes.includes(o.on) && Object.entries(where).every(([k, v]) => o.where[k] === v));

/** A template filled from the object: {name}, {attributes.<field>}; null
 *  when it names an attribute the object does not have. */
export function fillTemplate(t: string, o: Fillable): string | null {
  let missing = false;
  const out = t.replace(/\{(name|attributes\.([A-Za-z0-9_-]+))\}/g, (_, all: string, field: string | undefined) => {
    if (all === "name") return o.name;
    const v = o.attributes[field!];
    if (v === undefined || v === null || v === "" || typeof v === "object") {
      missing = true;
      return "";
    }
    return String(v);
  });
  return missing ? null : out;
}

/** An operation's form, from the object: `args` the fixed positionals, the
 *  `values` its initial values (an option the verb repeats as a list).
 *  Or what the object lacks for it. */
export function fillOperation(op: EnvOperation, o: Fillable | null, verb: ManifestVerb | null): { fixed: string[]; initial: Values } | { missing: string } {
  const lacks = (t: string): string => {
    const m = /\{attributes\.([A-Za-z0-9_-]+)\}/.exec(t);
    return m ? `its ${m[1]} is not recorded` : `${t} cannot be filled in`;
  };
  const fill = (t: string): string | null => (o ? fillTemplate(t, o) : t.includes("{") ? null : t);
  const fixed: string[] = [];
  for (const a of op.args) {
    const v = fill(a);
    if (v === null) return { missing: lacks(a) };
    fixed.push(v);
  }
  const initial: Values = {};
  for (const [k, t] of Object.entries(op.values)) {
    const v = fill(t);
    if (v === null) return { missing: lacks(t) };
    const opt = verb?.options.find((x) => x.flag === k);
    initial[k] = opt?.repeatable ? [v] : v;
  }
  return { fixed, initial };
}

// ── a form that picks (design §7) ─────────────────────────────────────

/** What an operation's `fields` put in its form (stepform.tsx Step): each
 *  field's words, the values to pick and their words, and why a field has
 *  nothing to pick from. */
export interface FieldForm {
  labels: Record<string, string>;
  choices: Record<string, string[]>; // only these
  suggest: Record<string, string[]>; // these, or typed
  suggestNotes: Record<string, Record<string, string>>; // a value's words, by field then value
  placeholders: Record<string, string>; // "": the verb's own <arg> is not shown
  descriptions: Record<string, string>; // the hint, or why nothing is offered
  multiple: string[]; // several may be picked, joined with commas
  derive: Record<string, string>; // a field proposed from another as it is typed: target → source
}

/** "groups or users": classes in words. */
function classesWords(model: EnvModel | null | undefined, classes: string[]): string {
  return [...new Set(classes)].map((c) => plural(classLabel(model, c)).toLowerCase()).join(" or ");
}

/** The values a field offers, in order: each source's objects by their
 *  label, then the fixed ones; and, when there are none, why. A choice says
 *  its kind ("Family · Group") where the sources are of several classes. */
export function fieldChoices(
  f: EnvField,
  opened: { id: string; name: string; displayName?: string | null } | null,
  g: Pick<EnvGraph, "objects" | "relations"> | null,
  model: EnvModel | null | undefined,
): { values: { value: string; label: string }[]; none: string | null } {
  const mixed = new Set(f.choose.map((s) => s.class)).size > 1;
  const seen = new Set<string>();
  const out: { value: string; label: string }[] = [];
  const add = (value: string, label: string): void => {
    if (seen.has(value)) return;
    seen.add(value);
    out.push({ value, label });
  };
  let any = 0; // objects of the sources' classes at all
  let unjoined = false; // objects there were, but none joined to the opened one
  for (const s of f.choose) {
    const all = (g?.objects ?? []).filter((o) => o.class === s.class && !o.placeholder);
    any += all.length;
    let objs = all.filter((o) => Object.entries(s.where).every(([k, v]) => o.attributes[k] !== undefined && o.attributes[k] !== null && String(o.attributes[k]) === v));
    if (s.related) {
      const ids = new Set(
        (g?.relations ?? [])
          .filter((r) => r.type === s.related && opened && (r.from === opened.id || r.to === opened.id))
          .map((r) => (r.from === opened!.id ? r.to : r.from)),
      );
      const before = objs.length;
      objs = objs.filter((o) => ids.has(o.id));
      if (before > 0 && objs.length === 0) unjoined = true;
    }
    for (const o of [...objs].sort((a, b) => objectLabel(a).localeCompare(objectLabel(b)))) {
      const v = fillTemplate(s.value, o);
      if (v !== null && v !== "") add(v, mixed ? `${objectLabel(o)} · ${classLabel(model, o.class)}` : objectLabel(o));
    }
  }
  for (const [v, words] of Object.entries(f.also)) add(v, words);
  if (out.length || !f.choose.length) return { values: out, none: null };
  const what = classesWords(model, f.choose.map((s) => s.class));
  const why = any === 0 ? `No ${what} yet.` : unjoined && opened ? `No ${what} joined to ${objectLabel({ name: opened.name, displayName: opened.displayName ?? null })}.` : `No ${what} that fit.`;
  return { values: out, none: f.free ? `${why} Type one in.` : why };
}

/** An operation's `fields` as its form's words and choices, from the
 *  Environment's objects, for the object it is opened on (null: a `new`
 *  operation, on the list). A value the form opens with is always among
 *  those offered, so a list never hides it. */
export function fieldForm(
  op: Pick<EnvOperation, "fields">,
  opened: { id: string; name: string; displayName?: string | null } | null,
  g: Pick<EnvGraph, "objects" | "relations"> | null,
  model: EnvModel | null | undefined,
  initial: Values = {},
): FieldForm {
  const form: FieldForm = { labels: {}, choices: {}, suggest: {}, suggestNotes: {}, placeholders: {}, descriptions: {}, multiple: [], derive: {} };
  for (const [key, f] of Object.entries(op.fields ?? {})) {
    if (f.label) form.labels[key] = f.label;
    form.placeholders[key] = "";
    if (f.multiple) form.multiple.push(key);
    if (f.from) form.derive[key] = f.from;
    const offers = f.choose.length > 0 || Object.keys(f.also).length > 0;
    const { values, none } = offers ? fieldChoices(f, opened, g, model) : { values: [], none: null };
    // A field in the manager's words shows only those: its hint (or why it
    // offers nothing), never the verb's own help beside the new label.
    const text = [none, f.hint].filter(Boolean).join(" ");
    if (text || f.label) form.descriptions[key] = text;
    if (!offers) continue;
    const start = initial[key];
    const given = (Array.isArray(start) ? start : typeof start === "string" ? start.split(",") : []).map((x) => x.trim()).filter(Boolean);
    for (const v of given) if (!values.some((x) => x.value === v)) values.push({ value: v, label: v });
    (f.free ? form.suggest : form.choices)[key] = values.map((x) => x.value);
    form.suggestNotes[key] = Object.fromEntries(values.map((x) => [x.value, x.label]));
  }
  return form;
}

/** A manager in the operator's words: its Stack ("the Foundation Stack"), or
 *  its own name where no installed model says whose it is. */
export function managerWords(model: EnvModel | null | undefined, manager: string): string {
  const stack = model?.classes.find((c) => c.owner === manager)?.stack ?? model?.lists?.find((l) => l.manager === manager)?.stack ?? null;
  return stack ? `the ${stackLabel(stack)} Stack` : manager;
}

// The verb reads a password from stdin, which the console cannot pass on.
const asksPassword = (verb: ManifestVerb): boolean => verb.preview.kind === "none" && /stdin/i.test(verb.preview.touches);

/** Why an operation cannot be offered as a button, or null, in the
 *  operator's words: the Stack installed here cannot do it (its manager does
 *  not declare the verb), or the verb asks for a password. Nothing of the
 *  command in it: that is operationDetail's. */
export function operationBlocked(op: EnvOperation, verb: ManifestVerb | null | undefined, manifestsRead: boolean, model?: EnvModel | null): string | null {
  if (!verb) return manifestsRead ? `${managerWords(model, op.manager)} installed here can't do this yet` : null;
  if (asksPassword(verb)) return `it asks for a password, which this page can't take yet: run it from ${managerWords(model, op.manager)}'s command line`;
  return null;
}

/** What is behind that reason, for whoever looks closer (a tooltip): the
 *  verb the manager lacks, or the command to run. Null where the reason says
 *  it all. */
export function operationDetail(op: EnvOperation, verb: ManifestVerb | null | undefined, manifestsRead: boolean): string | null {
  if (!verb) return manifestsRead ? `${op.manager} has no verb "${op.verb}"` : null;
  if (asksPassword(verb)) return `on env-control: ${op.manager} ${op.verb}`;
  return null;
}

/** Why an operation's button cannot run on this object, or null: the
 *  sign-in may only read; the verb is not offered or reads a password; the
 *  object lacks what the operation fills in. */
export function operationReason(op: EnvOperation, object: Fillable | null, verb: ManifestVerb | null | undefined, manifestsRead: boolean, mayOperate: boolean, model?: EnvModel | null): string | null {
  if (!mayOperate) return "your sign-in may only read";
  const blocked = operationBlocked(op, verb, manifestsRead, model);
  if (blocked) return blocked;
  const filled = fillOperation(op, object, verb ?? null);
  return "missing" in filled ? filled.missing : null;
}

/** A reason that holds for every one of a list of operations, said once
 *  above them, not under each button: null when one of them can run or
 *  their reasons differ. */
export function sharedReason(reasons: (string | null)[]): string | null {
  if (reasons.length === 0 || reasons[0] === null) return null;
  return reasons.every((r) => r === reasons[0]) ? reasons[0] : null;
}

// ── what is set now, beside the button that changes it (design §9) ────

/** A size as the applications say it: 20 GB, 6.1 GB, 36 KB. Counted in
 *  powers of 1024, as Nextcloud and Immich count a limit of 20G. */
export function sizeWords(n: number): string {
  const units = ["B", "KB", "MB", "GB", "TB", "PB"];
  let i = 0;
  let v = n;
  while (Math.abs(v) >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return `${v >= 10 || i === 0 ? Math.round(v) : Number(v.toFixed(1))} ${units[i]}`;
}

const absent = (v: unknown): boolean => v === undefined || v === null || v === "" || (Array.isArray(v) && v.length === 0);

/** An attribute's value as the object's view shows it; a field whose class
 *  says `unit: "bytes"` as a size. */
export function fieldValue(model: EnvModel | null | undefined, cls: string, field: string, v: unknown): string {
  const unit = model?.classes.find((c) => c.name === cls)?.fields.find((f) => f.name === field)?.unit;
  return unitValue(unit, v);
}

/** A row of a manager's part of an object's view: what is set, its value now
 *  as lines of words, and the operations that change it. */
export interface NowRow {
  title: string;
  value: string[];
  unread: boolean; // what the value comes from is not reported yet
  own: string[]; // the opened object's own attributes it shows: not repeated among its rows
  ops: EnvOperation[];
}

export type NowObject = Pick<EnvGraphObject, "id" | "class" | "name" | "displayName" | "placeholder" | "attributes">;

/** The objects a `now` reads: the opened one, or those joined to it by the
 *  relation (either way), of the class, matching `where`; never itself. */
function nowSources(now: EnvNow, o: NowObject, g: Pick<EnvGraph, "objects" | "relations"> | null): NowObject[] {
  if (!now.from) return [o];
  const f = now.from;
  const ids = new Set((g?.relations ?? []).filter((r) => r.type === f.relation && (r.from === o.id || r.to === o.id)).map((r) => (r.from === o.id ? r.to : r.from)));
  ids.delete(o.id);
  return (g?.objects ?? [])
    .filter((x) => ids.has(x.id) && x.class === f.class && Object.entries(f.where).every(([k, v]) => !absent(x.attributes[k]) && String(x.attributes[k]) === v))
    .sort((a, b) => objectLabel(a).localeCompare(objectLabel(b)));
}

/** What one object says: `show` filled ({name}, {label}, {attributes.<field>}),
 *  or each of `fields` with its label. An attribute it lacks reads "none" (no
 *  limit, nobody); lacking every one of `fields`, it says nothing. */
function nowWords(now: EnvNow, x: NowObject, model: EnvModel | null | undefined): string[] {
  if (now.show !== null) {
    return [
      now.show.replace(/\{(name|label|attributes\.([A-Za-z0-9_-]+))\}/g, (_, all: string, field: string | undefined) =>
        all === "name" ? x.name : all === "label" ? objectLabel(x) : absent(x.attributes[field!]) ? "none" : fieldValue(model, x.class, field!, x.attributes[field!]),
      ),
    ];
  }
  if (now.fields.every((k) => absent(x.attributes[k]))) return [];
  const cls = model?.classes.find((c) => c.name === x.class);
  return now.fields.map((k) => `${cls?.fields.find((f) => f.name === k)?.label || fieldWords(k)}: ${absent(x.attributes[k]) ? "none" : fieldValue(model, x.class, k, x.attributes[k])}`);
}

/** The value a `now` reads on an object, as lines: one for `show` (several
 *  objects joined with commas), one per field for `fields`; `none` when there
 *  is nothing; "not reported yet" when what it comes from is not. */
export function nowValue(now: EnvNow, o: NowObject, g: Pick<EnvGraph, "objects" | "relations"> | null, model: EnvModel | null | undefined): { value: string[]; unread: boolean } {
  const all = nowSources(now, o, g);
  const read = all.filter((x) => !x.placeholder);
  const waiting = all.length - read.length;
  if (waiting && !read.length) return { value: ["not reported yet"], unread: true };
  const words = read.flatMap((x) => nowWords(now, x, model));
  const value = now.show !== null && words.length ? [words.join(", ")] : words;
  if (waiting) value.push(`${waiting} more not reported yet`);
  return { value: value.length ? value : [now.none ?? "none"], unread: false };
}

/** Each manager's part of an object's view (design §9): its rows, each what
 *  is set with its value now and the operations that change it (operations
 *  with one title share a row; the first that says how to read it gives the
 *  value), then the operations with no value of their own, plain buttons. */
export function nowGroups(
  groups: { manager: string; ops: EnvOperation[] }[],
  o: NowObject,
  g: Pick<EnvGraph, "objects" | "relations"> | null,
  model: EnvModel | null | undefined,
): { manager: string; rows: NowRow[]; plain: EnvOperation[] }[] {
  return groups.map((grp) => {
    const titled: { title: string; ops: EnvOperation[]; source: EnvNow | null }[] = [];
    for (const op of grp.ops) {
      if (!op.now) continue;
      const title = op.now.title ?? op.label;
      let t = titled.find((x) => x.title === title);
      if (!t) titled.push((t = { title, ops: [], source: null }));
      t.ops.push(op);
      if (!t.source && (op.now.show !== null || op.now.fields.length)) t.source = op.now;
    }
    const rows: NowRow[] = titled
      .filter((t) => t.source)
      .map((t) => {
        const now = t.source!;
        const own = now.from ? [] : now.show !== null ? [...now.show.matchAll(/\{attributes\.([A-Za-z0-9_-]+)\}/g)].map((m) => m[1]) : now.fields;
        return { title: t.title, ...nowValue(now, o, g, model), own, ops: t.ops };
      });
    const inRow = new Set(rows.flatMap((r) => r.ops));
    return { manager: grp.manager, rows, plain: grp.ops.filter((op) => !inRow.has(op)) };
  });
}

/** The opened object's own attributes its managers' rows show. */
export const shownInRows = (groups: { rows: NowRow[] }[]): Set<string> => new Set(groups.flatMap((grp) => grp.rows.flatMap((r) => r.own)));

// ── the pages and their routes ────────────────────────────────────────

/** A page of objects, by its address: Users, Modules, or a list a Stack
 *  manager declares (lists/<path>). */
export type EnvPage = "users" | "modules" | `lists/${string}`;

/** A page of objects: a list on the left, the graph of the one picked. Users
 *  and Modules are two; each list a manager declares is another. */
export interface ListPage {
  page: EnvPage;
  title: string; // the menu entry and the heading
  about: string | null; // under the heading
  classes: string[]; // listed in this order, each under its plural label
  find: string; // the search box's words
  pick: string; // "a user or a group": what the graph waits for
  back: string; // the link back to the list
  manager: string | null; // the manager that declares it; null: the console's own
  stack: string | null;
  where?: Record<string, string>; // only objects whose attributes match (Teams: the groups of kind team)
  heading?: string; // over its objects, where the list shows one class narrowed (Teams, not Groups)
}

export const USERS_PAGE: ListPage = { page: "users", title: "Users", about: "the people of this environment, their teams and the roles they hold in them, their groups, and what they have", classes: [USER, GROUP, GROUP_WAS, DUTY], find: "Find a user, a team, a group or a role", pick: "a user, a team, a group or a role", back: "Users, teams, groups and roles", manager: null, stack: null };
export const MODULES_PAGE: ListPage = { page: "modules", title: "Modules", about: "the modules of this environment and what they hold", classes: [MODULE], find: "Find a module", pick: "a module", back: "Modules", manager: null, stack: null };
export const BUILT_IN_LISTS: ListPage[] = [USERS_PAGE, MODULES_PAGE];

/** "a repository", "an organisation": a kind of object with its article. */
const withArticle = (label: string): string => `${/^[aeio]/i.test(label) ? "an" : "a"} ${label}`;

/** "a repository, an organisation or a token". */
export function alternatives(labels: string[]): string {
  const w = labels.map(withArticle);
  return w.length > 1 ? `${w.slice(0, -1).join(", ")} or ${w[w.length - 1]}` : (w[0] ?? "");
}

/** Every page of objects: Users, Modules, then the lists the managers declare, in the model's order. */
export function listPages(model: EnvModel | null | undefined): ListPage[] {
  const declared = (model?.lists ?? []).map((l): ListPage => {
    const kinds = alternatives(l.classes.map((c) => classLabel(model, c).toLowerCase()));
    // One class narrowed (the groups of kind team): the list's own name says what they are, the class's does not.
    const narrowed = l.classes.length === 1 && !!l.where && Object.keys(l.where).length > 0;
    return { page: `lists/${l.path}`, title: l.title, about: l.about, classes: l.classes, find: narrowed ? `Find in ${l.title.toLowerCase()}` : `Find ${kinds}`, pick: kinds, back: l.title, manager: l.manager, stack: l.stack, ...(narrowed ? { where: l.where, heading: l.title } : l.where && Object.keys(l.where).length ? { where: l.where } : {}) };
  });
  return [...BUILT_IN_LISTS, ...declared];
}

/** The page of objects that holds a class: the first that lists it (Users and
 *  Modules first), or none. */
export const pageHolding = (cls: string, pages: ListPage[] = BUILT_IN_LISTS): ListPage | null => pages.find((p) => p.classes.includes(cls)) ?? null;

/** The page an object belongs on: the page that lists its class (a user or a
 *  group on Users, a module on Modules, a repository on the manager's list
 *  that holds it). Anything no page lists (an account, a space) stays on the
 *  page it was reached from. */
export function pageFrom(cls: string, from: EnvPage, pages: ListPage[] = BUILT_IN_LISTS): EnvPage {
  return pageHolding(cls, pages)?.page ?? from;
}

/** The menu: Model, Wizards, Health, Activity; then each Stack's own entries
 *  under its name, set off by a divider: Foundation (Users, Modules), then
 *  each Stack whose manager declares lists, in the models' order. A manager's
 *  wizards are on the Wizards page (wizardGroups), not in the menu. */
export type MenuEntry = { kind: "item"; to: string; label: string } | { kind: "heading"; label: string };

// A Stack's name as the menu shows it.
const STACK_WORDS: Record<string, string> = { devops: "DevOps", ai: "AI" };
export const stackLabel = (stack: string): string => STACK_WORDS[stack] ?? stack.charAt(0).toUpperCase() + stack.slice(1);

export function envMenu(model: EnvModel | null | undefined): MenuEntry[] {
  const item = (to: string, label: string): MenuEntry => ({ kind: "item", to, label });
  const out: MenuEntry[] = [item("/", "Model"), item(WIZARDS_PATH, "Wizards"), item("/health", "Health"), item("/activity", "Activity"), { kind: "heading", label: stackLabel("foundation") }, item("/users", "Users"), item("/modules", "Modules")];
  const entries = listPages(model).filter((x) => x.manager).map((p) => ({ group: p.stack ?? p.manager!, heading: p.stack ? stackLabel(p.stack) : p.manager!, to: listPath(p.page), label: p.title }));
  // Each Stack's entries together; Foundation's under its heading above.
  const order = ["foundation", ...new Set(entries.map((e) => e.group))];
  entries.sort((a, b) => order.indexOf(a.group) - order.indexOf(b.group));
  let last: string | null = "foundation";
  for (const e of entries) {
    if (e.group !== last) out.push({ kind: "heading", label: e.heading });
    last = e.group;
    out.push(item(e.to, e.label));
  }
  return out;
}

/** The Wizards page: every installed manager's wizards, under the name its
 *  Stack has in the menu (Foundation, DevOps; a manager without a Stack under
 *  its own), Foundation's first, then in the models' order. */
export interface WizardGroup {
  key: string;
  heading: string;
  wizards: EnvWizard[];
}
export function wizardGroups(model: Pick<EnvModel, "wizards"> | null | undefined): WizardGroup[] {
  const groups: WizardGroup[] = [];
  for (const w of model?.wizards ?? []) {
    const key = w.stack ?? w.manager;
    const g = groups.find((x) => x.key === key) ?? groups[groups.push({ key, heading: w.stack ? stackLabel(w.stack) : w.manager, wizards: [] }) - 1];
    g.wizards.push(w);
  }
  return [...groups.filter((g) => g.key === "foundation"), ...groups.filter((g) => g.key !== "foundation")];
}

export type EnvRoute =
  | { page: "stacks" } // the Model page's Installed Stacks tab
  | { page: "cmdbmap" } // its Functional CMDB tab
  | { page: "users"; id: string | null }
  | { page: "modules"; id: string | null }
  | { page: "list"; at: EnvPage; id: string | null } // a list a Stack manager declares
  | { page: "module"; name: string }
  | { page: "health" }
  | { page: "wizards" } // the wizards the Stack managers declare
  | { page: "wizard"; path: string } // …with one of them open
  | { page: "activity" }
  | { page: "browse"; id: string } // the old browser's link: to the object's graph
  | { page: "cmdb" } // the old CMDB pages: to Model
  | { page: "none" };

const seg = (s: string): string => decodeURIComponent(s);

const OBJECT_ID_PATH = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function envRoute(path: string): EnvRoute {
  const p = path.replace(/\/+$/, "") || "/";
  if (p === "/" || p === "/model" || p === "/model/stacks") return { page: "stacks" };
  if (p === "/model/cmdb") return { page: "cmdbmap" };
  if (p === "/activity") return { page: "activity" };
  if (p === "/health") return { page: "health" };
  if (p === WIZARDS_PATH) return { page: "wizards" };
  const wz = /^\/wizards\/([a-z0-9][a-z0-9-]*)$/.exec(p);
  if (wz) return { page: "wizard", path: wz[1] };
  let m = /^\/(users|modules)(?:\/([^/]+))?$/.exec(p);
  // A module named where the site console's page links one (/modules/<name>): its page.
  if (m && m[1] === "modules" && m[2] && !OBJECT_ID_PATH.test(seg(m[2]))) return { page: "module", name: seg(m[2]) };
  if (m) return { page: m[1] as "users" | "modules", id: m[2] ? seg(m[2]) : null };
  m = /^\/lists\/([a-z0-9][a-z0-9-]*)(?:\/([^/]+))?$/.exec(p);
  if (m) return { page: "list", at: `lists/${m[1]}`, id: m[2] ? seg(m[2]) : null };
  m = /^\/modules\/([^/]+)\/details$/.exec(p);
  if (m) return { page: "module", name: seg(m[1]) };
  m = /^\/cmdb\/browse\/([^/]+)$/.exec(p);
  if (m) return { page: "browse", id: seg(m[1]) };
  if (p === "/cmdb" || p.startsWith("/cmdb/")) return { page: "cmdb" };
  return { page: "none" };
}

export const listPath = (page: EnvPage): string => `/${page}`;
export const WIZARDS_PATH = "/wizards";
export const wizardPath = (path: string): string => `${WIZARDS_PATH}/${path}`;
export const objectPath = (page: EnvPage, id: string): string => `/${page}/${encodeURIComponent(id)}`;
export const detailsPath = (name: string): string => `/modules/${encodeURIComponent(name)}/details`;

/** The page an object of a class is shown on: the page that lists its class
 *  (Users, Modules, a manager's list); otherwise anything the models join to
 *  a person or a group (an account, storage, a space, a profile) on Users,
 *  and what only joins to a module (a library) on Modules. */
export function pageOf(cls: string, declared: EnvDeclared[], pages: ListPage[] = BUILT_IN_LISTS): EnvPage {
  const holding = pageHolding(cls, pages);
  if (holding) return holding.page;
  const people = new Set([USER, GROUP, GROUP_WAS]);
  return declared.some((d) => (d.from === cls && people.has(d.to)) || (d.to === cls && people.has(d.from))) ? "users" : "modules";
}

// ── lists ─────────────────────────────────────────────────────────────

/** The objects of a class, placeholders last, then by name; a filter keeps
 *  those whose name has the text. */
/** Does a list hold this object: its class, and the attributes its `where` names. */
export const listHolds = (list: Pick<ListPage, "classes" | "where">, o: Pick<EnvGraphObject, "class" | "attributes">): boolean =>
  list.classes.includes(o.class) && Object.entries(list.where ?? {}).every(([k, v]) => String(o.attributes[k] ?? "") === v);

export function listOf(g: EnvGraph, cls: string, text: string, where: Record<string, string> = {}): EnvGraphObject[] {
  const t = text.trim().toLowerCase();
  return g.objects
    .filter((o) => o.class === cls && listHolds({ classes: [cls], where }, o) && (!t || objectLabel(o).toLowerCase().includes(t) || o.name.toLowerCase().includes(t)))
    .sort((a, b) => Number(a.placeholder) - Number(b.placeholder) || objectLabel(a).localeCompare(objectLabel(b)));
}

/** A list's objects under their headings, in the list's order. The
 *  foundation's groups stand as two: Teams (people who work together, each
 *  with roles there) and Groups (who may use what), because a team is not a
 *  group to the people who read the page. A class no installed model names
 *  and with nothing recorded has no heading. */
export function listSections(g: EnvGraph, model: EnvModel | null | undefined, list: Pick<ListPage, "classes" | "where" | "heading">, text: string): { key: string; heading: string; rows: EnvGraphObject[] }[] {
  const out: { key: string; heading: string; rows: EnvGraphObject[] }[] = [];
  for (const cls of list.classes) {
    const rows = listOf(g, cls, text, list.where);
    if (rows.length === 0 && !classNamed(model, cls)) continue;
    if (isGroupClass(cls) && !list.heading) {
      const teams = rows.filter(isTeam);
      if (teams.length) out.push({ key: `${cls}:teams`, heading: "Teams", rows: teams });
      const rest = rows.filter((o) => !isTeam(o));
      if (rest.length || !teams.length) out.push({ key: cls, heading: plural(classLabel(model, cls)), rows: rest });
      continue;
    }
    out.push({ key: cls, heading: list.heading ?? plural(classLabel(model, cls)), rows });
  }
  return out;
}

/** The objects joined to `id` by a relation of `type`, going `dir`. */
export function related(g: EnvGraph, id: string, type: string, dir: "out" | "in"): EnvGraphObject[] {
  const ids = new Set(g.relations.filter((r) => r.type === type && (dir === "out" ? r.from === id : r.to === id)).map((r) => (dir === "out" ? r.to : r.from)));
  return g.objects.filter((o) => ids.has(o.id)).sort((a, b) => objectLabel(a).localeCompare(objectLabel(b)));
}

/** What a module holds, by class: the objects of other Stacks whose
 *  relation ends at it (its accounts, libraries, spaces, storage). */
export function holdingsOf(g: EnvGraph, moduleId: string): { cls: string; objects: EnvGraphObject[] }[] {
  const mod = g.objects.find((o) => o.id === moduleId);
  if (!mod) return [];
  const stack = mod.class.split(".")[0];
  const byId = new Map(g.objects.map((o) => [o.id, o]));
  const out = new Map<string, Map<string, EnvGraphObject>>();
  for (const r of g.relations) {
    if (r.to !== moduleId) continue;
    const o = byId.get(r.from);
    if (!o || o.class.split(".")[0] === stack) continue;
    const m = out.get(o.class) ?? new Map<string, EnvGraphObject>();
    m.set(o.id, o);
    out.set(o.class, m);
  }
  return [...out.entries()]
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([cls, m]) => ({ cls, objects: [...m.values()].sort((a, b) => Number(a.placeholder) - Number(b.placeholder) || objectLabel(a).localeCompare(objectLabel(b))) }));
}

/** What the last sweep found different for one module: each manager's
 *  items whose instance is the module. */
export function driftOfModule(sweep: EnvSweep | null | undefined, module: string): { component: string; time: string | null; items: EnvSweepItem[] }[] {
  return (sweep?.managers ?? [])
    .map((m) => ({ component: m.component, time: m.time, items: (m.drift.items ?? []).filter((i) => i.instance === module) }))
    .filter((m) => m.items.length > 0);
}

/** The Environment's jobs that name a module: its name anywhere in the
 *  call; the name of something it holds in a call of the manager whose it
 *  is (also the part after "<module>/": the person an account is for); or a
 *  verb offered on the module itself. */
export function jobsOfModule(jobs: JobSummary[], g: EnvGraph, model: EnvModel, moduleId: string): JobSummary[] {
  const mod = g.objects.find((o) => o.id === moduleId);
  if (!mod) return [];
  const owner = new Map(model.classes.map((c) => [c.name, c.owner]));
  const names = new Map<string, Set<string>>(); // manager → names its calls may name the module by
  for (const h of holdingsOf(g, moduleId)) {
    const m = owner.get(h.cls);
    if (!m) continue;
    const set = names.get(m) ?? new Set<string>();
    for (const o of h.objects) {
      set.add(o.name);
      if (o.name.startsWith(`${mod.name}/`)) set.add(o.name.slice(mod.name.length + 1));
    }
    names.set(m, set);
  }
  const verbs = new Set(model.operations.filter((op) => offeredOn(op, mod)).map((op) => `${op.manager} ${op.verb}`));
  return jobs.filter((j) => {
    const args = j.argv.slice(1);
    if (args.includes(mod.name)) return true;
    if (verbs.has(`${j.bin} ${j.verb}`)) return true;
    const own = names.get(j.bin);
    return !!own && args.some((a) => own.has(a));
  });
}

// ── a team's people (ADR-057 T2) ──────────────────────────────────────

/** A role held in a team, as the CMDB keeps it on the membership. */
export type HeldRole = string | { role: string; for: string };

/** A team's people, each with the roles they hold there, by name. */
export function teamPeople(g: Pick<EnvGraph, "objects" | "relations">, teamId: string): { person: EnvGraphObject; roles: HeldRole[] }[] {
  const byId = new Map(g.objects.map((o) => [o.id, o]));
  return g.relations
    .filter((r) => r.type === "member-of" && r.to === teamId && byId.get(r.from)?.class === USER)
    .map((r) => ({ person: byId.get(r.from)!, roles: (Array.isArray(r.attributes?.roles) ? r.attributes!.roles : []) as HeldRole[] }))
    .sort((a, b) => objectLabel(a.person).localeCompare(objectLabel(b.person)));
}

/** The roles in words: "developer, release-manager for billing"; "no role". */
export const heldWords = (roles: HeldRole[]): string => (roles.length ? roles.map((r) => (typeof r === "string" ? r : `${r.role} for ${r.for}`)).join(", ") : "no role");

/** Is this group a team (kind team; not the Environment's own two)? */
export const isTeam = (o: Pick<EnvGraphObject, "class" | "attributes">): boolean => isGroupClass(o.class) && o.attributes.kind === "team";

/** Who holds a role, and in which team: from the team memberships' roles. */
export function heldBy(g: Pick<EnvGraph, "objects" | "relations">, role: string): { person: EnvGraphObject; team: EnvGraphObject; part: string | null }[] {
  const byId = new Map(g.objects.map((o) => [o.id, o]));
  const out: { person: EnvGraphObject; team: EnvGraphObject; part: string | null }[] = [];
  for (const r of g.relations) {
    if (r.type !== "member-of" || !Array.isArray(r.attributes?.roles)) continue;
    const person = byId.get(r.from);
    const team = byId.get(r.to);
    if (!person || !team) continue;
    for (const h of r.attributes!.roles as HeldRole[]) if ((typeof h === "string" ? h : h.role) === role) out.push({ person, team, part: typeof h === "string" ? null : h.for });
  }
  return out.sort((a, b) => objectLabel(a.person).localeCompare(objectLabel(b.person)) || objectLabel(a.team).localeCompare(objectLabel(b.team)));
}

/** The graph with each person joined to the roles they hold ("has"), each
 *  line saying in which team: the CMDB keeps where a role is held on the team
 *  membership. A foundation that reports "has" says only who holds which role,
 *  so its relation gives way to the ones that say where; an older one reports
 *  none, and they are drawn from the memberships alone. */
export function withRoleLinks(g: EnvGraph): EnvGraph {
  const extra = g.objects
    .filter((o) => o.class === DUTY)
    .flatMap((d) => heldBy(g, d.name).map((h) => ({ id: `has:${h.person.id}:${d.id}:${h.team.id}:${h.part ?? ""}`, type: HAS, from: h.person.id, to: d.id, attributes: { in: h.part ? `${objectLabel(h.team)} for ${h.part}` : objectLabel(h.team) } })));
  if (extra.length === 0) return g;
  const said = new Set(extra.map((r) => `${r.from}|${r.to}`));
  return { ...g, relations: [...g.relations.filter((r) => !(r.type === HAS && said.has(`${r.from}|${r.to}`))), ...extra] };
}
