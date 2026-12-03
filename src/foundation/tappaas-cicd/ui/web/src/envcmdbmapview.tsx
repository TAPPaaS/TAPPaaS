// envcmdbmapview.tsx — the Model page's Functional CMDB tab: every object the
// Environment CMDB holds as a bubble, a line between two that a relation
// joins, drawn on the Device view's canvas (forcegraph.tsx). What is shown and
// what is folded is envcmdbmap.ts: a large CMDB opens with the Foundation's
// modules and what each holds; a bubble's "+" shows what it is joined to, its
// "−" hides that again. A click picks the bubble: its own view (the one the
// Users, Modules and list pages show, envobjects.tsx) opens on the left.

import { useCallback, useMemo, useState } from "react";
import { useRead } from "./api";
import { EnvGraph, objectLabel } from "./envcmdbgraph";
import { ASK_ABOVE, MapNode, MapState, allOpen, cmdbMap, isSet, setWords, shelve, spread, startOf, toggle } from "./envcmdbmap";
import { FindingView } from "./envfindingsmodel";
import { EnvModel, classLabel, listPages, objectPath, pageOf, plural, withRoleLinks } from "./envmodel";
import { ObjectView } from "./envobjects";
import { ModelHead } from "./envstacks";
import { FCard, FLine, ForceGraph } from "./forcegraph";
import { CiPanel } from "./pages/CiPanel";
import { Pt } from "./physical/devicegraph";
import { ReadState, since } from "./ui";

const H = 46; // a bubble's height: its name, its kind under it
const LINE = 170; // about how long a line is (the Device view's rings are wider)

const kindOf = (model: EnvModel | null, n: MapNode): string => classLabel(model, n.cls);

const nameOf = (model: EnvModel | null, n: MapNode): string => (n.object ? objectLabel(n.object) : setWords(kindOf(model, n), n));
const underOf = (model: EnvModel | null, n: MapNode): string => (n.object ? kindOf(model, n) : "shown as one");
const hasButton = (n: MapNode): boolean => !n.object || n.open || n.hidden > 0;
const widthOf = (model: EnvModel | null, n: MapNode): number =>
  Math.max(96, Math.min(250, Math.round(Math.max(nameOf(model, n).length * 7.6, underOf(model, n).length * 6.4)) + 26 + (hasButton(n) ? 40 : 0)));

function Bubble({ n, model, press }: { n: MapNode; model: EnvModel | null; press: () => void }) {
  const name = nameOf(model, n);
  const what = !n.object ? `Show each of ${name}` : n.open ? `Hide what ${name} is joined to` : `Show what ${name} is joined to`;
  return (
    <>
      <span className="cm-text">
        <span className="cm-name">{name}</span>
        <span className="cm-kind">{underOf(model, n)}</span>
      </span>
      {hasButton(n) ? (
        <button className="cm-toggle nodrag" title={what} aria-label={what} onClick={(e) => (e.stopPropagation(), press())}>
          {n.object && n.open ? "−" : `+${n.hidden}`}
        </button>
      ) : null}
    </>
  );
}

function Overview({ g, shown, model }: { g: EnvGraph; shown: number; model: EnvModel | null }) {
  const kinds = useMemo(() => {
    const by = new Map<string, number>();
    for (const o of g.objects) by.set(o.class, (by.get(o.class) ?? 0) + 1);
    return [...by.entries()].map(([cls, n]) => ({ cls, label: plural(classLabel(model, cls)), n })).sort((a, b) => b.n - a.n || a.label.localeCompare(b.label));
  }, [g, model]);
  return (
    <div className="env-view">
      <p className="muted small">Pick a bubble to see the object. A bubble's + shows what it is joined to, its − hides that again.</p>
      <h3>In the Environment CMDB</h3>
      <p className="small">
        {g.objects.length} {g.objects.length === 1 ? "object" : "objects"}, {shown} of them shown.
      </p>
      <ul className="ht-list">
        {kinds.map((k) => (
          <li key={k.cls} className="ht-row">
            <span className="ht-caret" />
            <span className="ht-name">
              <span className="hc-name">{k.label}</span>
            </span>
            <span className="ht-count">{k.n}</span>
          </li>
        ))}
      </ul>
    </div>
  );
}

export function EnvCmdbMap() {
  const r = useRead<EnvGraph>("cmdb/graph", 60_000);
  const m = useRead<EnvModel>("cmdb/model", 120_000);
  const f = useRead<FindingView[]>("cmdb/findings", 60_000);
  const raw = r.env?.data ?? null;
  const g = useMemo(() => (raw ? withRoleLinks(raw) : null), [raw]);
  const model = m.env?.data ?? null;
  const findings = f.env?.data ?? null;
  // What is shown: the starting view until a "+" or "−" is pressed. Not kept: a reload starts again.
  const [changed, setChanged] = useState<MapState | null>(null);
  const start = useMemo(() => (g ? startOf(g) : null), [g]);
  const state = changed ?? start;
  const [picked, setPicked] = useState<string | null>(null);
  // The bubble last opened or closed: it keeps its place, the rest moves around it.
  const [centre, setCentre] = useState<string | null>(null);
  const [names, setNames] = useState(true);
  const [asking, setAsking] = useState(false);
  const [panel, setPanel] = useState<string | null>(null);

  const map = useMemo(() => (g && state ? cmdbMap(g, state) : { nodes: [], links: [] }), [g, state]);
  const byId = useMemo(() => new Map(map.nodes.map((n) => [n.id, n])), [map]);
  const on = picked && byId.has(picked) ? picked : null;
  const mid = centre && byId.has(centre) ? centre : null;
  const press = useCallback(
    (id: string) => {
      if (!g || !state) return;
      setChanged(toggle(g, state, id));
      // A set's objects stand around the object they hang off.
      setCentre(isSet(id) ? (byId.get(id)?.owner ?? mid) : id);
      setAsking(false);
    },
    [g, state, byId, mid],
  );
  const worst = useMemo(() => {
    const by = new Map<string, "st-fail" | "st-warn">();
    for (const x of findings ?? []) {
      if (x.severity === "critical") by.set(x.object.id, "st-fail");
      else if (x.severity === "warning" && !by.has(x.object.id)) by.set(x.object.id, "st-warn");
    }
    return by;
  }, [findings]);

  const cards: FCard[] = useMemo(
    () =>
      map.nodes.map((n) => ({
        id: n.id,
        w: widthOf(model, n),
        h: H,
        className: n.object
          ? `card-flow gcard cm-node${n.object.placeholder ? " ecb-missing" : findings ? ` ${worst.get(n.id) ?? "st-ok"}` : ""}${n.id === on ? " gcard-on" : ""}`
          : "card-flow gcard cm-node cm-set",
        content: <Bubble n={n} model={model} press={() => press(n.id)} />,
        onClick: () => (n.object ? setPicked(n.id) : press(n.id)),
      })),
    [map, model, findings, worst, on, press],
  );
  const lines: FLine[] = useMemo(
    () =>
      map.links.map((l) => {
        const lit = on !== null && (l.a === on || l.b === on);
        return { id: l.id, a: l.a, b: l.b, label: names || lit ? l.label : undefined, stroke: lit ? "var(--accent)" : "var(--slate-400)", width: lit ? 2.5 : 1.5, arrow: l.arrow };
      }),
    [map, on, names],
  );
  const sizes = useMemo(() => new Map(cards.map((c) => [c.id, { w: c.w, h: c.h }])), [cards]);
  const shape = useMemo(() => `${map.nodes.map((n) => n.id).join()}#${map.links.map((l) => l.id).join()}`, [map]);
  // A bubble new to the picture comes out of the one that brought it in.
  const seed = useCallback((id: string, at: Map<string, Pt>) => at.get(byId.get(id)?.owner ?? "") ?? (mid ? at.get(mid) : undefined), [byId, mid]);
  const settle = useCallback(
    (at: Map<string, Pt>) => {
      const size = (id: string) => sizes.get(id) ?? { w: 120, h: H };
      const joined = new Set(map.links.flatMap((l) => [l.a, l.b]));
      return spread(shelve(at, size, map.nodes.map((n) => n.id).filter((id) => !joined.has(id))), size, mid);
    },
    [sizes, map, mid],
  );
  // After a "+" or "−" the view moves to the bubble and what it is joined to.
  const focus = useMemo(() => (mid ? [mid, ...map.links.filter((l) => l.a === mid || l.b === mid).map((l) => (l.a === mid ? l.b : l.a))] : null), [map, mid]);

  const shown = g && on ? (g.objects.find((o) => o.id === on) ?? null) : null;
  const node = on ? byId.get(on) : undefined;
  const count = map.nodes.filter((n) => n.object).length;
  const all = g?.objects.length ?? 0;
  const openAll = () => (g ? (setChanged(allOpen(g)), setCentre(null), setAsking(false)) : undefined);
  return (
    <div className="page page-wide">
      <ModelHead on="Functional CMDB" about={`every object the Stack managers report, and how they are joined · read ${since(r.env?.at)}`} />
      <ReadState env={r.env} failure={r.failure} what="the Environment CMDB" />
      {g && all === 0 ? <p className="muted">The Environment CMDB holds no objects yet.</p> : null}
      <div className="health-view env-split env-map">
        <div className="health-side env-side">
          {shown && node ? (
            <>
              {hasButton(node) ? (
                <button className="btn cm-wide" onClick={() => press(node.id)}>
                  {node.open ? "Hide what it is joined to" : `Show what it is joined to (${node.hidden})`}
                </button>
              ) : null}
              <ObjectView o={shown} g={g} model={model} record={() => setPanel(shown.id)} page={model ? objectPath(pageOf(shown.class, model.declared, listPages(model)), shown.id) : undefined} />
            </>
          ) : g ? (
            <Overview g={g} shown={count} model={model} />
          ) : null}
        </div>
        <div className="health-centre">
          <div className="toolbar cm-bar">
            <button className="btn btn-small" onClick={() => (all > ASK_ABOVE && !asking ? setAsking(true) : openAll())} disabled={!g || asking}>
              Open all
            </button>
            <button className="btn btn-small" onClick={() => (setChanged(null), setCentre(null), setPicked(null), setAsking(false))} disabled={!g}>
              Start again
            </button>
            <label className="muted small">
              <input type="checkbox" checked={names} onChange={(e) => setNames(e.target.checked)} /> relation names
            </label>
            {asking ? (
              <span className="cm-ask small">
                That is {all} bubbles at once.{" "}
                <button className="btn btn-small btn-primary" onClick={openAll}>
                  Show them all
                </button>{" "}
                <button className="btn btn-small" onClick={() => setAsking(false)}>
                  Cancel
                </button>
              </span>
            ) : null}
          </div>
          <div className="canvas cm-canvas">
            {cards.length ? (
              <ForceGraph cards={cards} lines={lines} center={null} graph={shape} ring={LINE} seed={seed} settle={settle} anchor={mid} focus={focus} refit="cmdb" onPane={() => setPicked(null)} fitTitle="fit: see every bubble" />
            ) : null}
          </div>
        </div>
        {shown && panel === shown.id ? <CiPanel key={shown.id} start={{ id: shown.id }} close={() => setPanel(null)} only={["events", "attributes", "drift", "relations", "history"]} /> : null}
      </div>
      <div className="legend">
        <span className="muted">
          a bubble: one object, its kind under its name · + and a number: that many joined objects are not shown · −: hide them again · dashed: several of one kind as one bubble, or an object another Stack refers to that nobody reports yet · the
          coloured edge: what the Stacks' rules find on the object · a line: named by how the two are joined, the arrow at the one it points to
        </span>
      </div>
    </div>
  );
}
