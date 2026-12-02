// envcmdbgraph.ts — the object graph as data (envobjects.tsx draws it, on the
// Users and Modules pages): one object in the middle and what it relates to,
// as the Health view does for the site. Its neighbours stand grouped by relation type and class;
// a group this big stands folded in a pill; a card's + opens one more hop and
// its − folds it again. Beside the middle object stand the relations its
// class's models declare that no object holds yet, so a gap shows as a gap.
// Plain data, no React: ui/test/unit/envconsole.test.ts runs it.

export interface EnvGraphObject {
  id: string;
  class: string;
  name: string;
  displayName: string | null;
  placeholder: boolean;
  attributes: Record<string, unknown>;
}

export interface EnvGraphRelation {
  id: string;
  type: string;
  from: string;
  to: string;
  attributes?: Record<string, unknown>; // its own (the roles held on a team membership)
}

export interface EnvDeclared {
  type: string;
  from: string;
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

export const CARD_W = 210;
export const CARD_H = 62;
export const PILL_W = 200;
export const PILL_H = 36;
// A group this big stands folded: its pill, opened on a click.
export const BIG_GROUP = 6;

// An object opened one more hop, and the one it was opened from.
export interface Anchor {
  id: string;
  parent: string;
}

export interface EgoCard {
  id: string; // an object's id, `g:<group key>` for a pill, `m:<…>` for a declared relation nobody holds
  kind: "object" | "group" | "missing";
  w: number;
  h: number;
  object?: EnvGraphObject;
  centre?: boolean;
  plus?: boolean; // has neighbours not shown: one more hop
  minus?: boolean; // opened from another card: fold
  via?: string; // the card it was reached from
  group?: { key: string; type: string; cls: string; dir: "out" | "in"; count: number; open: boolean };
  missing?: { type: string; classes: string[]; none: boolean; description: string | null; manager: string };
}

export interface EgoLine {
  id: string;
  source: string;
  target: string;
  label: string;
  dashed: boolean;
}

export interface Ego {
  cards: EgoCard[];
  lines: EgoLine[];
}

/** A relation's words on its line: its type, and the roles held on a team
 *  membership ("member-of, as developer") or the team a role is held in. */
export function edgeLabel(r: Pick<EnvGraphRelation, "type" | "attributes">): string {
  const roles = Array.isArray(r.attributes?.roles) ? (r.attributes!.roles as unknown[]) : null;
  if (roles && roles.length) return `${r.type}, as ${roles.map((x) => (typeof x === "string" ? x : `${String((x as { role?: unknown }).role)} for ${String((x as { for?: unknown }).for)}`)).join(", ")}`;
  if (typeof r.attributes?.in === "string") return `${r.type}, in ${r.attributes.in}`;
  return r.type;
}

export const objectLabel = (o: Pick<EnvGraphObject, "name" | "displayName">): string => o.displayName || o.name;

/** Open one more hop from `id`, reached from `parent`. */
export function expand(anchors: Anchor[], id: string, parent: string): Anchor[] {
  return anchors.some((a) => a.id === id) ? anchors : [...anchors, { id, parent }];
}

/** Fold `id` and every hop opened from it. */
export function fold(anchors: Anchor[], id: string): Anchor[] {
  const gone = new Set([id]);
  let grew = true;
  while (grew) {
    grew = false;
    for (const a of anchors) if (!gone.has(a.id) && gone.has(a.parent)) (gone.add(a.id), (grew = true));
  }
  return anchors.filter((a) => !gone.has(a.id));
}

/** The cards and lines around `centre`, with the hops in `anchors` opened and
 *  the pills in `openGroups` spread. */
export function ego(g: EnvGraph, centre: string, anchors: Anchor[], openGroups: Set<string>): Ego {
  const byId = new Map(g.objects.map((o) => [o.id, o]));
  const c0 = byId.get(centre);
  if (!c0) return { cards: [], lines: [] };
  const touching = new Map<string, EnvGraphRelation[]>();
  for (const r of g.relations) for (const e of new Set([r.from, r.to])) touching.set(e, [...(touching.get(e) ?? []), r]);
  const cards = new Map<string, EgoCard>();
  const lines: EgoLine[] = [];
  const card = (o: EnvGraphObject, via?: string): EgoCard => ({ id: o.id, kind: "object", w: CARD_W, h: CARD_H, object: o, via });
  cards.set(c0.id, { ...card(c0), centre: true });

  const opened = [centre, ...anchors.map((a) => a.id)];
  const isAnchor = new Set(opened);
  const parentOf = new Map(anchors.map((a) => [a.id, a.parent]));
  const viaPill = new Map<string, { id: string; member: string }>(); // "<at>|<member>|<type>" → the spread pill between them
  for (const at of opened) {
    if (!cards.has(at) || cards.get(at)!.kind !== "object") continue;
    const groups = new Map<string, { type: string; cls: string; dir: "out" | "in"; others: EnvGraphObject[] }>();
    for (const r of touching.get(at) ?? []) {
      const dir: "out" | "in" = r.from === at ? "out" : "in";
      const other = byId.get(dir === "out" ? r.to : r.from);
      if (!other || other.id === at) continue;
      const key = `${at}|${dir}|${r.type}|${other.class}`;
      const grp = groups.get(key) ?? { type: r.type, cls: other.class, dir, others: [] };
      if (!grp.others.some((x) => x.id === other.id)) grp.others.push(other);
      groups.set(key, grp);
    }
    for (const [key, grp] of [...groups.entries()].sort(([a], [b]) => a.localeCompare(b))) {
      const fresh = grp.others.filter((o) => !cards.has(o.id)).sort((a, b) => objectLabel(a).localeCompare(objectLabel(b)));
      const open = openGroups.has(key);
      if (fresh.length > BIG_GROUP || (open && fresh.length > 0)) {
        const id = `g:${key}`;
        cards.set(id, { id, kind: "group", w: PILL_W, h: PILL_H, via: at, group: { key, type: grp.type, cls: grp.cls, dir: grp.dir, count: grp.others.length, open } });
        lines.push({ id: `l:${id}`, source: grp.dir === "out" ? at : id, target: grp.dir === "out" ? id : at, label: grp.type, dashed: false });
        if (!open) continue;
        for (const o of fresh) {
          cards.set(o.id, card(o, at));
          viaPill.set(grp.dir === "out" ? `${at}|${o.id}|${grp.type}` : `${o.id}|${at}|${grp.type}`, { id, member: o.id });
        }
        continue;
      }
      for (const o of fresh) cards.set(o.id, card(o, at));
    }
  }

  // Every relation between two cards on show, once. A member of a spread
  // pill hangs off the pill, not the object the pill came from.
  for (const r of g.relations) {
    if (cards.get(r.from)?.kind !== "object" || cards.get(r.to)?.kind !== "object" || r.from === r.to) continue;
    const pill = viaPill.get(`${r.from}|${r.to}|${r.type}`) ?? viaPill.get(`${r.to}|${r.from}|${r.type}`);
    if (pill) {
      const member = pill.member;
      lines.push({ id: `r:${r.id}`, source: member === r.to ? pill.id : member, target: member === r.to ? member : pill.id, label: "", dashed: false });
      continue;
    }
    lines.push({ id: `r:${r.id}`, source: r.from, target: r.to, label: edgeLabel(r), dashed: false });
  }

  // What the centre's class is declared to have and does not: a relation type
  // whose from-end is its class, and none of that type going out from it. The
  // to-end is not asked (a module need not have a library).
  const holds = new Set((touching.get(centre) ?? []).filter((r) => r.from === centre).map((r) => r.type));
  const lacking = new Map<string, EnvDeclared[]>();
  for (const d of g.declared) if (d.from === c0.class && !holds.has(d.type)) lacking.set(d.type, [...(lacking.get(d.type) ?? []), d]);
  for (const [type, ds] of [...lacking.entries()].sort(([a], [b]) => a.localeCompare(b))) {
    const classes = [...new Set(ds.map((d) => d.to))];
    const id = `m:${type}`;
    const none = !g.objects.some((o) => classes.includes(o.class));
    cards.set(id, { id, kind: "missing", w: CARD_W, h: CARD_H, via: centre, missing: { type, classes, none, description: ds[0].description, manager: ds[0].manager } });
    lines.push({ id: `l:${id}`, source: centre, target: id, label: type, dashed: true });
  }

  // + where a card has neighbours not on show; − on a hop that can fold.
  for (const c of cards.values()) {
    if (c.kind !== "object") continue;
    if (!c.centre && parentOf.has(c.id)) c.minus = true;
    else if (!isAnchor.has(c.id)) c.plus = (touching.get(c.id) ?? []).some((r) => !cards.has(r.from === c.id ? r.to : r.from));
  }
  return { cards: [...cards.values()], lines };
}

/** The class or classes a missing relation would reach: "Group or User". */
export function missingTitle(m: NonNullable<EgoCard["missing"]>, label: (cls: string) => string): string {
  return m.classes.map(label).join(" or ");
}

/** A missing relation, in words: none recorded, or none of that kind at all. */
export function missingLine(m: NonNullable<EgoCard["missing"]>, label: (cls: string) => string): string {
  return m.none ? `none: no ${missingTitle(m, label)} in this environment` : `${m.type}: none recorded`;
}

// ── a hierarchy instead of a column (the manager lists' graphs) ─────────

/** Relations whose source stands under their target (a repository under its
 *  project, a member under its team, a token under its account), those whose
 *  target stands under their source (the secrets a pipeline reads), and those
 *  whose two ends stand side by side (a team beside the repositories it reaches). */
const BELOW_SOURCE = new Set(["reads", "used-by"]);
const BESIDE = new Set(["may-write", "may-read", "may-use"]);

/** Where each card stands when the graph is a hierarchy: rows by depth (a
 *  parent above its children, side-by-side relations on one row), each row
 *  ordered under its parents and centred. */
export function hierarchyLayout(view: Ego, gapX = 24, gapY = 70): Record<string, { x: number; y: number }> {
  const ids = view.cards.map((c) => c.id);
  const card = new Map(view.cards.map((c) => [c.id, c]));
  const parents = new Map<string, Set<string>>(ids.map((i) => [i, new Set()]));
  const beside: [string, string][] = [];
  for (const l of view.lines) {
    if (!card.has(l.source) || !card.has(l.target) || l.source === l.target) continue;
    const type = l.label.split(",")[0].trim();
    if (BESIDE.has(type)) beside.push([l.source, l.target]);
    else if (BELOW_SOURCE.has(type)) parents.get(l.target)!.add(l.source);
    else parents.get(l.source)!.add(l.target); // BELOW_TARGET and any other: the source under its target
  }
  const rank = new Map<string, number>(ids.map((i) => [i, 0]));
  for (let round = 0; round < ids.length + 1; round++) {
    let moved = false;
    for (const [c, ps] of parents) for (const p of ps) if (rank.get(c)! < rank.get(p)! + 1 && rank.get(p)! < ids.length) { rank.set(c, rank.get(p)! + 1); moved = true; }
    for (const [a, b] of beside) {
      const r = Math.max(rank.get(a)!, rank.get(b)!);
      if (rank.get(a) !== r || rank.get(b) !== r) { rank.set(a, r); rank.set(b, r); moved = true; }
    }
    if (!moved) break;
  }
  const rows = [...new Set(rank.values())].sort((a, b) => a - b);
  const at: Record<string, { x: number; y: number }> = {};
  const name = (i: string): string => (card.get(i)!.object ? objectLabel(card.get(i)!.object!) : i);
  let y = 0;
  for (const r of rows) {
    const inRow = ids.filter((i) => rank.get(i) === r);
    const key = (i: string): number => {
      const xs = [...parents.get(i)!].filter((p) => at[p]).map((p) => at[p].x);
      const side = beside.filter(([a, b]) => a === i || b === i).map(([a, b]) => (a === i ? b : a)).filter((o) => at[o]).map((o) => at[o].x);
      const all = [...xs, ...side];
      return all.length ? all.reduce((s, v) => s + v, 0) / all.length : Number.POSITIVE_INFINITY;
    };
    inRow.sort((a, b) => key(a) - key(b) || (card.get(b)!.centre ? 1 : 0) - (card.get(a)!.centre ? 1 : 0) || name(a).localeCompare(name(b)));
    const width = inRow.reduce((s, i) => s + card.get(i)!.w, 0) + gapX * Math.max(0, inRow.length - 1);
    let x = -width / 2;
    for (const i of inRow) {
      at[i] = { x, y };
      x += card.get(i)!.w + gapX;
    }
    y += Math.max(...inRow.map((i) => card.get(i)!.h)) + gapY;
  }
  return at;
}
