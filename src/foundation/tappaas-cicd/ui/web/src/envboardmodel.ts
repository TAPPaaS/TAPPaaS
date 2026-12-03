// envboardmodel.ts — objects under what they belong to, as data (envboard.tsx
// draws it on the lists the Stack managers declare): a board for one object
// (what it belongs to above it, what belongs to it and what it is joined to in
// columns under it, each with what hangs off it), and a map of a whole list
// (each object that belongs to nothing in the list, holding those that belong
// to it: a project, its repositories and teams). What belongs to what is read
// from the models: a relation declared n:1 or 1:1 puts its from-end under its
// to-end, one declared 1:n the other way round. Plain data, no React: ui/test/unit/envconsole.test.ts runs it.

import { EnvDeclared, EnvGraph, EnvGraphObject, EnvGraphRelation, edgeLabel, objectLabel } from "./envcmdbgraph";
import { belongsTo, classOfKind, kindOf, kindsOf } from "./envmodel";

type G = Pick<EnvGraph, "objects" | "relations" | "declared">;

/** Which end of a relation between two classes stands under the other, as
 *  the models declare it (envmodel.ts belongsTo): "from", "to" or neither. */
export function belongsTest(declared: EnvDeclared[]): (type: string, from: string, to: string) => "from" | "to" | null {
  const under = new Map<string, "from" | "to">();
  for (const d of declared) {
    const end = belongsTo(d);
    if (end && !under.has(`${d.type}|${d.from}|${d.to}`)) under.set(`${d.type}|${d.from}|${d.to}`, end);
  }
  return (type, from, to) => under.get(`${type}|${from}|${to}`) ?? null;
}

/** What a relation says of its own, after its type: "as developer, reviewer",
 *  "in TAPPaaS"; nothing for a plain one. */
export function ownWords(r: Pick<EnvGraphRelation, "type" | "attributes">): string {
  return edgeLabel(r).slice(r.type.length).replace(/^,\s*/, "");
}

// How an object is joined to the one a card or a board is about.
export interface Via {
  type: string;
  dir: "in" | "out"; // in: it points at the board's object; out: the board's object points at it
  words: string; // the relation's own words
}

// What hangs off a card: the objects of one class joined to it one way.
export interface Hang {
  cls: string;
  type: string;
  dir: "in" | "out";
  objects: { object: EnvGraphObject; words: string }[];
  here: number; // how many of them stand on the board themselves
  ofHere: number; // how many of that class stand on the board
  others?: boolean; // the board's object is joined to the card the same way: these are the others (a group's other members)
}

export interface BoardItem {
  object: EnvGraphObject;
  via: Via[];
  hangs: Hang[];
}

export interface BoardSection {
  cls: string;
  types: string[]; // the relation types its items are joined by; one: said once, over the column
  dir: "in" | "out" | "both";
  items: BoardItem[];
}

export interface BoardMissing {
  type: string;
  classes: string[];
}

export interface Board {
  centre: EnvGraphObject;
  above: { type: string; object: EnvGraphObject; words: string }[];
  sections: BoardSection[];
  missing: BoardMissing[]; // what its class is declared to have and it has not
  near: Record<string, string[]>; // a card's id → the other cards on the board it is joined to
}

const byLabel = (a: EnvGraphObject, b: EnvGraphObject): number => Number(a.placeholder) - Number(b.placeholder) || objectLabel(a).localeCompare(objectLabel(b));

interface Index {
  byId: Map<string, EnvGraphObject>;
  touching: Map<string, EnvGraphRelation[]>;
  belongs: (type: string, from: string, to: string) => "from" | "to" | null;
  /** Does `r` put `id` under its other end? */
  under: (r: EnvGraphRelation, id: string) => boolean;
}

function index(g: G): Index {
  const byId = new Map(g.objects.map((o) => [o.id, o]));
  const touching = new Map<string, EnvGraphRelation[]>();
  for (const r of g.relations) {
    if (r.from === r.to || !byId.has(r.from) || !byId.has(r.to)) continue;
    for (const e of [r.from, r.to]) touching.set(e, [...(touching.get(e) ?? []), r]);
  }
  const belongs = belongsTest(g.declared);
  const under = (r: EnvGraphRelation, id: string): boolean => {
    const end = belongs(r.type, byId.get(r.from)!.class, byId.get(r.to)!.class);
    return end !== null && r[end] === id;
  };
  return { byId, touching, belongs, under };
}

/** What hangs off an object: what points at it (a team's accounts, a
 *  repository's pipeline) and, between two cards of a board, what it points
 *  at (the repositories a team may write). Where it belongs itself (its
 *  project, its module) is not said again; `outgoing` also names what it is
 *  joined to many of away from the board (an account's teams, on a map). */
function hangsOf(ix: Index, id: string, skip: Set<string>, onBoard: Map<string, string>, outgoing: boolean): Hang[] {
  const groups = new Map<string, Hang>();
  for (const r of ix.touching.get(id) ?? []) {
    const dir: "in" | "out" = r.to === id ? "in" : "out";
    const other = ix.byId.get(dir === "in" ? r.from : r.to)!;
    if (skip.has(other.id)) continue;
    if (ix.under(r, id)) continue;
    // Between two cards of the board: said once, on the card the relation starts from.
    if (dir === "in" && onBoard.has(other.id)) continue;
    // What it points at away from the board: only what belongs to it (1:n), unless asked.
    if (dir === "out" && !outgoing && !onBoard.has(other.id) && !ix.under(r, other.id)) continue;
    const key = `${kindOf(other)}|${r.type}|${dir}`;
    const h = groups.get(key) ?? { cls: kindOf(other), type: r.type, dir, objects: [], here: 0, ofHere: 0 };
    if (!h.objects.some((x) => x.object.id === other.id)) {
      h.objects.push({ object: other, words: ownWords(r) });
      if (onBoard.has(other.id)) h.here++;
    }
    groups.set(key, h);
  }
  const perClass = new Map<string, number>();
  for (const cls of onBoard.values()) perClass.set(cls, (perClass.get(cls) ?? 0) + 1);
  return [...groups.values()]
    .map((h) => ({ ...h, ofHere: perClass.get(h.cls) ?? 0, objects: h.objects.sort((a, b) => byLabel(a.object, b.object)) }))
    .sort((a, b) => a.cls.localeCompare(b.cls) || a.type.localeCompare(b.type));
}

/** The board of one object. `order`: the classes whose columns stand first
 *  (the list's own, in its order). */
export function board(g: G, centre: string, order: string[] = []): Board | null {
  const ix = index(g);
  const c0 = ix.byId.get(centre);
  if (!c0) return null;
  const above: Board["above"] = [];
  const sections = new Map<string, Map<string, BoardItem>>();
  for (const r of ix.touching.get(centre) ?? []) {
    const dir: "in" | "out" = r.to === centre ? "in" : "out";
    const other = ix.byId.get(dir === "in" ? r.from : r.to)!;
    if (ix.under(r, centre)) {
      if (!above.some((a) => a.object.id === other.id && a.type === r.type)) above.push({ type: r.type, object: other, words: ownWords(r) });
      continue;
    }
    const items = sections.get(kindOf(other)) ?? new Map<string, BoardItem>();
    const item = items.get(other.id) ?? { object: other, via: [], hangs: [] };
    // Joined twice the same way with other words (a role held in two teams): both are said.
    if (!item.via.some((v) => v.type === r.type && v.dir === dir && v.words === ownWords(r))) item.via.push({ type: r.type, dir, words: ownWords(r) });
    items.set(other.id, item);
    sections.set(kindOf(other), items);
  }
  const onBoard = new Map<string, string>();
  for (const [cls, items] of sections) for (const id of items.keys()) onBoard.set(id, cls);
  const skip = new Set([centre]);
  const rank = (cls: string): number => (order.includes(classOfKind(cls)) ? order.indexOf(classOfKind(cls)) + (cls === classOfKind(cls) ? 0.5 : 0) : order.length);
  const out: BoardSection[] = [...sections.entries()]
    .sort(([a], [b]) => rank(a) - rank(b) || a.localeCompare(b))
    .map(([cls, items]) => {
      const list = [...items.values()].sort((a, b) => byLabel(a.object, b.object));
      for (const i of list)
        i.hangs = hangsOf(ix, i.object.id, skip, onBoard, false).map((h) => (h.cls === kindOf(c0) && i.via.some((v) => v.type === h.type && v.dir !== h.dir) ? { ...h, others: true } : h));
      const dirs = new Set(list.flatMap((i) => i.via.map((v) => v.dir)));
      return { cls, types: [...new Set(list.flatMap((i) => i.via.map((v) => v.type)))].sort(), dir: dirs.size > 1 ? "both" : ([...dirs][0] ?? "in"), items: list };
    });
  // A card is near another when a relation joins them: one lit, the other is.
  const near: Record<string, string[]> = {};
  for (const id of onBoard.keys()) near[id] = [...new Set((ix.touching.get(id) ?? []).map((r) => (r.from === id ? r.to : r.from)).filter((o) => onBoard.has(o)))];
  // What its class is declared to have, going out, and it has not.
  const holds = new Set((ix.touching.get(centre) ?? []).filter((r) => r.from === centre).map((r) => r.type));
  const lacking = new Map<string, Set<string>>();
  for (const d of g.declared) if (d.from === c0.class && !holds.has(d.type)) lacking.set(d.type, (lacking.get(d.type) ?? new Set()).add(d.to));
  const missing = [...lacking.entries()].sort(([a], [b]) => a.localeCompare(b)).map(([type, classes]) => ({ type, classes: [...classes].sort() }));
  return { centre: c0, above: above.sort((a, b) => a.type.localeCompare(b.type) || byLabel(a.object, b.object)), sections: out, missing, near };
}

// ── a whole list as a map ───────────────────────────────────────────────

export interface MapNode {
  object: EnvGraphObject;
  kids: { cls: string; nodes: MapNode[] }[]; // the list's objects that belong to it, by class
  hangs: Hang[]; // what else it is joined to, in the list or not
}

export interface MapGroup {
  cls: string;
  other: boolean; // objects of a class that elsewhere stands under another: these belong to none here
  nodes: MapNode[];
}

export interface ListMap {
  groups: MapGroup[];
  count: number; // the objects on the map
}

/** A list as a map: each of its objects under the one of the list it belongs
 *  to (the first of the list's classes when it belongs to several); those that
 *  belong to none on top, by class. `text` keeps an object whose name has it,
 *  with what it stands under and what stands under it. */
export function listMap(g: G, list: { classes: string[]; where?: Record<string, string> }, text = ""): ListMap {
  const ix = index(g);
  const holds = (o: EnvGraphObject): boolean => list.classes.includes(o.class) && Object.entries(list.where ?? {}).every(([k, v]) => String(o.attributes[k] ?? "") === v);
  const held = g.objects.filter(holds);
  const inList = new Set(held.map((o) => o.id));
  const parent = new Map<string, string>();
  for (const o of held) {
    const ups = (ix.touching.get(o.id) ?? [])
      .filter((r) => ix.under(r, o.id) && inList.has(r.from === o.id ? r.to : r.from))
      .map((r) => ix.byId.get(r.from === o.id ? r.to : r.from)!)
      .sort((a, b) => list.classes.indexOf(a.class) - list.classes.indexOf(b.class) || byLabel(a, b));
    if (ups.length) parent.set(o.id, ups[0].id);
  }
  // A ring of belonging (never declared so, but data is data): its members stand on top.
  for (const o of held) {
    const seen = new Set<string>();
    for (let at: string | undefined = o.id; at; at = parent.get(at)) {
      if (seen.has(at)) {
        parent.delete(at);
        break;
      }
      seen.add(at);
    }
  }
  const kidsOf = new Map<string, EnvGraphObject[]>();
  for (const o of held) if (parent.has(o.id)) kidsOf.set(parent.get(o.id)!, [...(kidsOf.get(parent.get(o.id)!) ?? []), o]);
  const t = text.trim().toLowerCase();
  const matches = (o: EnvGraphObject): boolean => !t || objectLabel(o).toLowerCase().includes(t) || o.name.toLowerCase().includes(t);
  const none = new Map<string, string>();
  const node = (o: EnvGraphObject, shown: boolean): MapNode | null => {
    const show = shown || matches(o);
    const kids = kindsOf(list.classes)
      .map((cls) => ({ cls, nodes: (kidsOf.get(o.id) ?? []).filter((k) => kindOf(k) === cls).sort(byLabel).map((k) => node(k, show)).filter((n): n is MapNode => n !== null) }))
      .filter((k) => k.nodes.length > 0);
    if (!show && kids.length === 0) return null;
    // Each card of a map reads on its own: what belongs to it stands in it, the rest it is joined to is named.
    return { object: o, kids, hangs: hangsOf(ix, o.id, new Set((kidsOf.get(o.id) ?? []).map((k) => k.id)), none, true) };
  };
  const under = new Set(held.filter((o) => parent.has(o.id)).map(kindOf));
  let count = 0;
  const tally = (n: MapNode): void => {
    count++;
    for (const k of n.kids) k.nodes.forEach(tally);
  };
  const groups = kindsOf(list.classes)
    .map((cls): MapGroup => ({ cls, other: under.has(cls), nodes: held.filter((o) => kindOf(o) === cls && !parent.has(o.id)).sort(byLabel).map((o) => node(o, false)).filter((n): n is MapNode => n !== null) }))
    .filter((grp) => grp.nodes.length > 0);
  for (const grp of groups) grp.nodes.forEach(tally);
  return { groups, count };
}

// ── words ───────────────────────────────────────────────────────────────

/** A hang whose objects all stand on the board, in words: "may-write every
 *  repository here", "may-read 2 of the 5 repositories here". */
export function hereWords(h: Pick<Hang, "type" | "here" | "ofHere">, kinds: string, kind: string): string {
  if (h.ofHere > 1 && h.here === h.ofHere) return `${h.type} every ${kind} here`;
  if (h.ofHere === 1 && h.here === 1) return `${h.type} the ${kind} here`;
  return `${h.type} ${h.here} of the ${h.ofHere} ${kinds} here`;
}

/** How a column's cards are joined to the board's object, said once over it:
 *  "part-of this project"; "this team may-write". */
export function sectionWords(s: Pick<BoardSection, "types" | "dir">, centreKind: string): string {
  if (s.types.length !== 1 || s.dir === "both") return "";
  return s.dir === "in" ? `${s.types[0]} this ${centreKind}` : `this ${centreKind} ${s.types[0]}`;
}
