// envcmdbmap.test.ts — the Model page's Functional CMDB as data
// (web/src/envcmdbmap.ts): what a large CMDB shows from the start, what a
// bubble's "+" and "−" do, the lines, and the passes over the layout. Over the
// fixture CMDB (test/env-fixtures/cmdb.json) and the large one
// env-fixture-server.sh --large serves (large-cmdb.js).

import { spawnSync } from "child_process";
import { readFileSync } from "fs";
import { join } from "path";
import { envGraph } from "../../src/envcmdb";
import { CmdbObject, CmdbRelationRow } from "../../src/cmdb";
import { EnvGraph } from "../../web/src/envcmdbgraph";
import { FOLD, MapState, SHOW_ALL, allOpen, cmdbMap, isSet, setId, setWords, shelve, spread, startOf, toggle } from "../../web/src/envcmdbmap";
import { check, done } from "./check";

const FX = join(process.env.CONSOLE_FIXTURES ?? "test/fixtures", "..", "env-fixtures");
type Raw = { objects: CmdbObject[]; relations: CmdbRelationRow[] };
const small = JSON.parse(readFileSync(join(FX, "cmdb.json"), "utf8")) as Raw;
const more = JSON.parse(String(spawnSync(process.execPath, [join(FX, "large-cmdb.js")], { encoding: "utf8", maxBuffer: 1 << 26 }).stdout)) as Raw;
const g = envGraph(small.objects, small.relations, []) as unknown as EnvGraph;
const big = envGraph([...small.objects, ...more.objects], [...small.relations, ...more.relations], []) as unknown as EnvGraph;

const id = (gr: EnvGraph, cls: string, name: string): string => gr.objects.find((o) => o.class === cls && o.name === name)!.id;
const objectsOf = (gr: EnvGraph, s: MapState): string[] => cmdbMap(gr, s).nodes.filter((n) => n.object).map((n) => n.id).sort();
// Every "+" pressed until none is left: what the picture can reach.
function everything(gr: EnvGraph, from: MapState): MapState {
  let s = from;
  for (let round = 0; round < 2000; round++) {
    const next = cmdbMap(gr, s).nodes.find((n) => !n.object || (!n.open && n.hidden > 0));
    if (!next) return s;
    s = toggle(gr, s, next.id);
  }
  return s;
}

// ── the starting view ─────────────────────────────────────────────────
const s0 = startOf(g);
const m0 = cmdbMap(g, s0);
const modules = g.objects.filter((o) => o.class === "foundation.module").map((o) => o.id);
check(g.objects.length === 47 && g.objects.length > SHOW_ALL, "the fixture CMDB is larger than what is shown whole");
check(modules.length === 6 && modules.every((i) => s0.start.includes(i) && s0.open.has(i)), "a large CMDB starts with the Foundation's modules, each opened");
check(m0.nodes.filter((n) => n.object).length < g.objects.length && m0.nodes.every((n) => n.object || n.count > FOLD), `…folded: ${m0.nodes.filter((n) => n.object).length} of 47 objects shown, a set only for more than ${FOLD} of a kind`);
const immich = id(g, "foundation.module", "immich");
const accounts = m0.nodes.find((n) => n.id === setId(immich, "home.account"));
check(!!accounts && accounts.count === 10 && !accounts.more && accounts.owner === immich && setWords("Account", accounts) === "10 Accounts", "a module's ten accounts are one bubble: 10 Accounts");
check(setWords("Repository", { count: 1, more: true }) === "1 more Repository" && setWords("Personal storage", { count: 53, more: false }) === "53 Personal storage", "a set's words: one more of a kind, a kind with no plural");
const toSet = m0.links.filter((l) => l.a === accounts!.id || l.b === accounts!.id);
check(toSet.length === 1 && toSet[0].label === "part-of" && (toSet[0].a === immich ? toSet[0].arrow === "a" : toSet[0].arrow === "b"), "…one line from the set to its module, named once, its arrow at the module");
check(s0.loose.length > 0 && s0.loose.every((i) => m0.nodes.some((n) => n.id === i) && !m0.links.some((l) => l.a === i || l.b === i)), "what is joined to nothing is shown from the start, without a line");
check(objectsOf(g, everything(g, s0)).length === g.objects.length, "every object is a few presses away: nothing in the CMDB is out of reach");
check(m0.links.every((l) => l.a < l.b) && new Set(m0.links.map((l) => l.id)).size === m0.links.length && m0.links.every((l) => m0.nodes.some((n) => n.id === l.a) && m0.nodes.some((n) => n.id === l.b)), "one line per pair of bubbles, between bubbles that are shown");

// ── "+" and "−" ───────────────────────────────────────────────────────
const s1 = toggle(g, s0, accounts!.id);
const m1 = cmdbMap(g, s1);
check(isSet(accounts!.id) && !m1.nodes.some((n) => n.id === accounts!.id) && m1.nodes.filter((n) => n.object).length === m0.nodes.filter((n) => n.object).length + 10, "+ on a set: its objects one by one, the set gone");
const family = id(g, "foundation.group", "demo-family");
const before = objectsOf(g, s0);
const famNode = m0.nodes.find((n) => n.id === family)!;
const s2 = toggle(g, s0, family);
const opened = objectsOf(g, s2);
check(!famNode.open && famNode.hidden === 3 && opened.length === before.length + 3 && cmdbMap(g, s2).nodes.find((n) => n.id === family)!.open, "+ on a bubble: the three objects joined to it and not shown appear, and it is opened");
check(objectsOf(g, toggle(g, s2, family)).join() === before.join(), "− on it: what only it had brought in goes again");
// Opened further out through it: closed with it.
const anna = id(g, "foundation.user", "anna");
const s3 = toggle(g, s2, anna);
const s4 = toggle(g, s3, family);
check(objectsOf(g, s3).length > opened.length && !s4.open.has(anna) && objectsOf(g, s4).join() === before.join(), "…also what was opened further out through it");
// What another opened bubble also shows stays.
const jellyfin = id(g, "foundation.module", "jellyfin");
const sJ = toggle(g, s2, jellyfin);
check(cmdbMap(g, sJ).nodes.some((n) => n.id === jellyfin) && objectsOf(g, sJ).length < opened.length && [anna].every((i) => objectsOf(g, sJ).includes(i)), "− on a module from the start: it stays, what only it showed goes, what an opened group shows stays");
const closedSet = toggle(g, s1, immich);
check(![...closedSet.unfolded].some((u) => u === accounts!.id), "− on a bubble folds its sets again");

// ── the lines ─────────────────────────────────────────────────────────
const o = (i: string, cls = "t.thing"): EnvGraph["objects"][number] => ({ id: i, class: cls, name: i, displayName: null, placeholder: false, attributes: {} });
const r = (n: number, type: string, from: string, to: string): EnvGraph["relations"][number] => ({ id: String(n), type, from, to });
const tiny: EnvGraph = { objects: [o("a"), o("b"), o("c")], relations: [r(1, "uses", "a", "b"), r(2, "owns", "a", "b"), r(3, "uses", "a", "b"), r(4, "knows", "b", "c"), r(5, "knows", "c", "b"), r(6, "self", "c", "c")], declared: [] };
const st = startOf(tiny);
const mt = cmdbMap(tiny, st);
check(st.start.length === 3 && st.open.size === 0 && mt.nodes.length === 3 && mt.nodes.every((n) => n.hidden === 0), "a small CMDB: every object shown, nothing to open");
check(mt.links.length === 2 && mt.links[0].label === "owns · uses" && mt.links[0].arrow === "b" && mt.links[1].label === "knows" && mt.links[1].arrow === null, "a line names each relation between the two once, its arrow where they point; none when they go both ways; nothing for a relation to itself");

// ── hundreds of objects ───────────────────────────────────────────────
const b0 = startOf(big);
const mb = cmdbMap(big, b0);
const jf = id(big, "foundation.module", "jellyfin");
const many = mb.nodes.find((n) => n.id === setId(jf, "home.account"))!;
check(big.objects.length === 322 && mb.nodes.length < 40, `a CMDB of 322 objects opens with ${mb.nodes.length} bubbles`);
check(many.count === 53 && cmdbMap(big, toggle(big, b0, many.id)).nodes.length === mb.nodes.length - 1 + 53, "…its 53 accounts of one module as one bubble, until its + is pressed");
check(objectsOf(big, everything(big, b0)).length === 322, "…every one of them in reach");
const ba = cmdbMap(big, allOpen(big));
check(ba.nodes.length === 322 && ba.nodes.every((n) => n.object && n.hidden === 0), "Open all: every object, no set, nothing hidden");

// ── the passes over the layout ────────────────────────────────────────
const size = (): { w: number; h: number } => ({ w: 120, h: 46 });
const over = (at: Map<string, { x: number; y: number }>): number => {
  const ids = [...at.keys()];
  let n = 0;
  for (let i = 0; i < ids.length; i++) for (let j = i + 1; j < ids.length; j++) if (Math.abs(at.get(ids[i])!.x - at.get(ids[j])!.x) < 120 && Math.abs(at.get(ids[i])!.y - at.get(ids[j])!.y) < 46) n++;
  return n;
};
const heap = new Map(Array.from({ length: 60 }, (_, i) => [`n${i}`, { x: (i % 7) * 30, y: (i % 5) * 9 }]));
const apart = spread(heap, size, "n0");
check(over(heap) > 100 && over(apart) === 0, "bubbles on top of each other are pushed apart, a heap of sixty too");
check(apart.get("n0")!.x === 0 && apart.get("n0")!.y === 0 && heap.get("n1")!.x === 30, "…the pressed bubble stays where it is, and the layout handed in is not changed");
const again = spread(heap, size, "n0");
check([...apart].every(([i, p]) => again.get(i)!.x === p.x && again.get(i)!.y === p.y), "…the same heap gives the same picture");
const clear = new Map([["a", { x: 0, y: 0 }], ["b", { x: 400, y: 0 }]]);
check(spread(clear, size, null).get("b")!.x === 400, "bubbles that are clear of each other stay");
const laid = new Map([["a", { x: 0, y: 0 }], ["b", { x: 300, y: 100 }], ["l1", { x: 5000, y: -3000 }], ["l2", { x: -900, y: 40 }], ["l3", { x: 0, y: 0 }], ["l4", { x: 1, y: 1 }], ["l5", { x: 2, y: 2 }]]);
const shelf = shelve(laid, size, ["l1", "l2", "l3", "l4", "l5"]);
const lone = ["l1", "l2", "l3", "l4", "l5"].map((i) => shelf.get(i)!);
check(shelf.get("b")!.x === 300 && lone.every((p) => p.y - 23 > 100 + 23 && p.x - 60 >= -60) && new Set(lone.map((p) => p.y)).size === 2, "what no line reaches stands in rows under the rest, from its left edge");
check(over(new Map(["l1", "l2", "l3", "l4", "l5"].map((i) => [i, shelf.get(i)!]))) === 0, "…side by side");

done("envcmdbmap");
