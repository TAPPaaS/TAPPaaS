// envcmdbmap.ts — the Functional CMDB as data: every object the Environment
// CMDB holds as one bubble, every pair of objects a relation joins as one
// line, and what of it is shown. A large CMDB opens folded: the Foundation's
// modules, each opened one step; an opened object's larger sets of one kind as
// one bubble; the rest behind a "+". Plain data, no React: the unit tests run
// it (ui/test/unit/envconsole.test.ts), and envcmdbmapview.tsx draws it with
// the Devices view's canvas (forcegraph.tsx).

import { EnvGraph, EnvGraphObject, objectLabel } from "./envcmdbgraph";
import { plural } from "./envmodel";

export const SHOW_ALL = 30; // up to this many objects: all of them shown
export const FOLD = 6; // more than this many of one kind joined to an opened object: one bubble
export const ASK_ABOVE = 150; // Open all asks first above this many objects
const MODULE_CLASS = "foundation.module";

/** What is shown: the objects there from the start, the loose ones (joined to
 *  nothing) that fold by kind, the objects opened, the sets shown one by one. */
export interface MapState {
  start: string[];
  loose: string[];
  open: ReadonlySet<string>;
  unfolded: ReadonlySet<string>;
}

export interface MapNode {
  id: string; // an object's id, or a set's ("set:<owner>|<class>")
  object: EnvGraphObject | null; // null: a set
  cls: string;
  owner: string | null; // a set's: the opened object it hangs off; null for the loose
  count: number; // a set's: how many it stands for
  more: boolean; // a set's: others of its kind are shown already
  hidden: number; // an object's: joined objects not shown
  open: boolean; // an object's: opened
}

export interface MapLink {
  id: string;
  a: string;
  b: string;
  label: string; // the relation types between the two, each once
  arrow: "a" | "b" | null; // the end every relation between them points to; null when they go both ways
}

export interface CmdbMap {
  nodes: MapNode[];
  links: MapLink[];
}

/** A set's words, from its kind's: "13 Repositories", "1 more Account". */
export function setWords(kind: string, n: Pick<MapNode, "count" | "more">): string {
  return `${n.count} ${n.more ? "more " : ""}${n.count === 1 ? kind : plural(kind)}`;
}

export const setId = (owner: string | null, cls: string): string => `set:${owner ?? ""}|${cls}`;
export const isSet = (id: string): boolean => id.startsWith("set:");

type G = Pick<EnvGraph, "objects" | "relations">;

function joined(g: G): Map<string, Set<string>> {
  const adj = new Map<string, Set<string>>(g.objects.map((o) => [o.id, new Set<string>()]));
  for (const r of g.relations) {
    if (r.from === r.to || !adj.has(r.from) || !adj.has(r.to)) continue;
    adj.get(r.from)!.add(r.to);
    adj.get(r.to)!.add(r.from);
  }
  return adj;
}

const byLabel = (a: EnvGraphObject, b: EnvGraphObject): number => objectLabel(a).localeCompare(objectLabel(b)) || a.id.localeCompare(b.id);

/** The starting view. Few objects: all of them. Otherwise the modules, each
 *  opened one step, and of every part of the CMDB no module leads to, its
 *  best-connected object; what is joined to nothing folds by kind. */
export function startOf(g: G): MapState {
  const none = new Set<string>();
  if (g.objects.length <= SHOW_ALL) return { start: g.objects.map((o) => o.id), loose: [], open: none, unfolded: none };
  const adj = joined(g);
  const by = new Map(g.objects.map((o) => [o.id, o]));
  const modules = g.objects.filter((o) => o.class === MODULE_CLASS).sort(byLabel);
  const seen = new Set<string>();
  const reach = (from: string): string[] => {
    const part: string[] = [];
    const q = [from];
    seen.add(from);
    while (q.length) {
      const x = q.shift()!;
      part.push(x);
      for (const y of adj.get(x)!) if (!seen.has(y)) (seen.add(y), q.push(y));
    }
    return part;
  };
  for (const m of modules) if (!seen.has(m.id)) reach(m.id);
  const anchors: string[] = [];
  const loose: string[] = [];
  for (const o of [...g.objects].sort(byLabel)) {
    if (seen.has(o.id)) continue;
    const part = reach(o.id);
    if (part.length === 1) loose.push(o.id);
    else anchors.push(part.map((i) => by.get(i)!).sort((p, q) => adj.get(q.id)!.size - adj.get(p.id)!.size || byLabel(p, q))[0].id);
  }
  return { start: [...modules.map((m) => m.id), ...anchors], loose, open: new Set(modules.map((m) => m.id)), unfolded: none };
}

/** Everything shown, nothing folded. */
export function allOpen(g: G): MapState {
  return { start: g.objects.map((o) => o.id), loose: [], open: new Set(), unfolded: new Set() };
}

function shown(g: G, s: MapState): { visible: Set<string>; sets: { owner: string | null; cls: string; members: string[] }[] } {
  const adj = joined(g);
  const by = new Map(g.objects.map((o) => [o.id, o]));
  const visible = new Set<string>(s.start.filter((i) => by.has(i)));
  const sets: { owner: string | null; cls: string; members: string[] }[] = [];
  const groups = (ids: Iterable<string>): [string, string[]][] => {
    const m = new Map<string, string[]>();
    for (const i of ids) {
      const c = by.get(i)!.class;
      m.set(c, [...(m.get(c) ?? []), i]);
    }
    return [...m.entries()].sort(([a], [b]) => a.localeCompare(b));
  };
  for (const [cls, members] of groups(s.loose.filter((i) => by.has(i)))) {
    if (members.length <= FOLD || s.unfolded.has(setId(null, cls))) for (const i of members) visible.add(i);
    else sets.push({ owner: null, cls, members });
  }
  const done = new Set<string>();
  const q = [...visible].filter((i) => s.open.has(i));
  while (q.length) {
    const v = q.shift()!;
    if (done.has(v)) continue;
    done.add(v);
    for (const [cls, members] of groups(adj.get(v)!)) {
      if (members.length > FOLD && !s.unfolded.has(setId(v, cls))) {
        sets.push({ owner: v, cls, members });
        continue;
      }
      for (const i of members) {
        if (visible.has(i)) continue;
        visible.add(i);
        if (s.open.has(i)) q.push(i);
      }
    }
  }
  return { visible, sets };
}

/** The picture: the objects shown and the sets standing for those that are
 *  not, in the order of the CMDB; one line per pair a relation joins. */
export function cmdbMap(g: G, s: MapState): CmdbMap {
  const adj = joined(g);
  const { visible, sets } = shown(g, s);
  const nodes: MapNode[] = g.objects
    .filter((o) => visible.has(o.id))
    .map((o) => ({ id: o.id, object: o, cls: o.class, owner: null, count: 1, more: false, hidden: [...adj.get(o.id)!].filter((i) => !visible.has(i)).length, open: s.open.has(o.id) }));
  const between = new Map<string, { a: string; b: string; types: Set<string>; ab: boolean; ba: boolean }>();
  const line = (from: string, to: string, type: string): void => {
    const [a, b] = from < to ? [from, to] : [to, from];
    const l = between.get(`${a}|${b}`) ?? between.set(`${a}|${b}`, { a, b, types: new Set(), ab: false, ba: false }).get(`${a}|${b}`)!;
    l.types.add(type);
    if (from === a) l.ab = true;
    else l.ba = true;
  };
  // A set stands for its members not shown: one line to its owner, named once.
  const inSet = new Map<string, string>(); // "<owner>|<member>" → the set's id
  for (const t of sets) {
    const rest = t.members.filter((i) => !visible.has(i));
    if (rest.length === 0) continue;
    const id = setId(t.owner, t.cls);
    nodes.push({ id, object: null, cls: t.cls, owner: t.owner, count: rest.length, more: rest.length < t.members.length, hidden: rest.length, open: false });
    if (t.owner) for (const i of rest) inSet.set(`${t.owner}|${i}`, id);
  }
  for (const r of g.relations) {
    if (r.from === r.to) continue;
    if (visible.has(r.from) && visible.has(r.to)) line(r.from, r.to, r.type);
    else if (visible.has(r.to) && inSet.has(`${r.to}|${r.from}`)) line(inSet.get(`${r.to}|${r.from}`)!, r.to, r.type);
    else if (visible.has(r.from) && inSet.has(`${r.from}|${r.to}`)) line(r.from, inSet.get(`${r.from}|${r.to}`)!, r.type);
  }
  const links: MapLink[] = [...between.values()].map((l) => ({ id: `${l.a}|${l.b}`, a: l.a, b: l.b, label: [...l.types].sort().join(" · "), arrow: l.ab && l.ba ? null : l.ab ? "b" : "a" }));
  return { nodes, links };
}

/** A press on a bubble's "+" or "-". A set: shown one by one. An object not
 *  opened: opened. An opened one: closed, and with it what only it had
 *  brought in, however far out that was opened. */
export function toggle(g: G, s: MapState, id: string): MapState {
  if (isSet(id)) return { ...s, unfolded: new Set([...s.unfolded, id]) };
  if (!s.open.has(id)) return { ...s, open: new Set([...s.open, id]) };
  const open = new Set([...s.open].filter((i) => i !== id));
  const unfolded = new Set([...s.unfolded].filter((u) => !u.startsWith(`set:${id}|`)));
  const { visible } = shown(g, { ...s, open, unfolded });
  return {
    ...s,
    open: new Set([...open].filter((i) => visible.has(i))),
    unfolded: new Set([...unfolded].filter((u) => u.startsWith("set:|") || visible.has(u.slice(4, u.indexOf("|"))))),
  };
}

/** The bubbles no line reaches, in rows under the rest of the picture: left
 *  to themselves the layout pushes them far out. */
export function shelve(at: Map<string, { x: number; y: number }>, size: (id: string) => { w: number; h: number }, lone: string[], gap = 16): Map<string, { x: number; y: number }> {
  const out = new Map([...at].map(([i, p]) => [i, { ...p }]));
  const alone = new Set(lone);
  const rest = [...at.keys()].filter((i) => !alone.has(i));
  const here = lone.filter((i) => at.has(i));
  if (here.length === 0) return out;
  const left = rest.length ? Math.min(...rest.map((i) => at.get(i)!.x - size(i).w / 2)) : 0;
  const right = rest.length ? Math.max(...rest.map((i) => at.get(i)!.x + size(i).w / 2)) : 0;
  const bottom = rest.length ? Math.max(...rest.map((i) => at.get(i)!.y + size(i).h / 2)) : 0;
  const width = Math.max(right - left, 480);
  let x = left;
  let y = bottom + 3 * gap;
  for (const i of here) {
    const { w, h } = size(i);
    if (x > left && x + w > left + width) (x = left), (y += h + gap);
    out.set(i, { x: x + w / 2, y: y + h / 2 });
    x += w + gap;
  }
  return out;
}

/** Bubbles that lie on each other pushed apart, the least way each; `fixed`
 *  stays where it is. Deterministic. A crowd takes many rounds (each push
 *  can land a bubble on the next), so only bubbles near each other along x
 *  are compared. */
export function spread(at: Map<string, { x: number; y: number }>, size: (id: string) => { w: number; h: number }, fixed: string | null, gap = 12): Map<string, { x: number; y: number }> {
  const order = new Map([...at.keys()].map((id, n) => [id, n]));
  const pos = new Map([...at].map(([i, p]) => [i, { ...p }]));
  const widest = Math.max(0, ...[...at.keys()].map((i) => size(i).w));
  for (let round = 0; round < 1200; round++) {
    let moved = false;
    const ids = [...pos.keys()].sort((a, b) => pos.get(a)!.x - pos.get(b)!.x || order.get(a)! - order.get(b)!);
    for (let i = 0; i < ids.length; i++) {
      const p = pos.get(ids[i])!;
      const a = size(ids[i]);
      for (let j = i + 1; j < ids.length; j++) {
        const q = pos.get(ids[j])!;
        if (q.x - p.x >= (a.w + widest) / 2 + gap) break;
        const b = size(ids[j]);
        const ox = (a.w + b.w) / 2 + gap - Math.abs(p.x - q.x);
        const oy = (a.h + b.h) / 2 + gap - Math.abs(p.y - q.y);
        if (ox <= 0 || oy <= 0) continue;
        moved = true;
        // Along the way that takes less; of two on the same spot, the first in the CMDB goes left or up.
        const alongX = ox < oy;
        const first = order.get(ids[i])! < order.get(ids[j])! ? -1 : 1;
        const sign = alongX ? Math.sign(p.x - q.x) || first : Math.sign(p.y - q.y) || first;
        const push = (alongX ? ox : oy) / 2 + 0.5;
        const pf = ids[i] === fixed ? 0 : ids[j] === fixed ? 2 : 1;
        const qf = ids[j] === fixed ? 0 : ids[i] === fixed ? 2 : 1;
        if (alongX) (p.x += sign * push * pf), (q.x -= sign * push * qf);
        else (p.y += sign * push * pf), (q.y -= sign * push * qf);
      }
    }
    if (!moved) break;
  }
  return pos;
}
