// envstacks.tsx — the Model page's Installed Stacks tab (design: the
// Environment Console by relations, §4): the model as a graph. One box per installed Stack manager
// holding the kinds of object it manages, each under the kind it belongs to
// (a repository under its project), a line between two kinds naming the
// relations its model declares between them. The Foundation's kinds stand
// once, in a band on top: every other Stack's box is under it, and its lines
// run up to them. The picture is drawn at the size the text is read at: the
// page scrolls, the picture is not shrunk. Selecting a kind
// or a manager opens its view on the left: a kind's objects and the
// operations that make a new one; a manager's version, its last sweep and the
// verbs no operation names, each run as today.

import { useMemo, useState } from "react";
import { useRead } from "./api";
import { GEdge, GNode, Graph } from "./graph";
import { EnvGraph, objectLabel } from "./envcmdbgraph";
import { CLASS_H, CLASS_W, EnvDoc, EnvModel, EnvModelClass, EnvSweep, ModelCard, classCounts, classOwner, declaredOf, driftItemLine, listOf, listPages, listPath, managerVerbs, modelGraph, modelSize, newOperations, objectPath, pageHolding, pageOf, plural, sweepLine, stackLabel, wizardPath } from "./envmodel";
import { Operations, ReadOnlyLine, VerbButton, useManifests } from "./envoperate";
import { Link, KV, PageTabs, ReadState, Section, since, when } from "./ui";

// The picture is not shrunk past this: in a narrow pane it opens centred and is dragged.
const MODEL_MIN_ZOOM = 0.7;

type Picked = { kind: "class"; name: string } | { kind: "manager"; id: string } | null;

// The Model page: what the Stacks declare (the kinds), and what is there (the objects).
export const MODEL_CMDB_PATH = "/model/cmdb";
const MODEL_TABS = [
  { name: "Installed Stacks", to: "/" },
  { name: "Functional CMDB", to: MODEL_CMDB_PATH },
];

export function ModelHead({ on, about }: { on: "Installed Stacks" | "Functional CMDB"; about: string }) {
  return (
    <>
      <div className="page-head">
        <h1>Model</h1>
        <span className="muted">{about}</span>
      </div>
      <PageTabs tabs={MODEL_TABS} on={on} />
    </>
  );
}

function ClassView({ c, model, graph, back }: { c: EnvModelClass; model: EnvModel; graph: EnvGraph | null; back: () => void }) {
  const objects = graph ? listOf(graph, c.name, "") : [];
  const pages = listPages(model);
  const page = pageOf(c.name, model.declared, pages);
  const holding = pageHolding(c.name, pages);
  const ops = newOperations(model.operations, [c.name]);
  const joined = declaredOf(model, c.name);
  return (
    <div className="env-view">
      <button className="hlink" onClick={back}>← All Stacks</button>
      <h2>{c.label ?? c.name}</h2>
      <p className="muted small">
        {classOwner(c)} · {classCounts(c)}
        {holding ? (
          <>
            {" · listed in "}
            <Link to={listPath(holding.page)}>{holding.title}</Link>
          </>
        ) : null}
      </p>
      {c.description ? <p>{c.description}</p> : null}
      <Operations groups={ops.length ? [{ manager: "", ops }] : []} object={null} g={graph} model={model} />
      {joined.length ? (
        <>
          <h3>Joined to</h3>
          <ul className="plain small">
            {joined.map((j) => (
              <li key={j.words} title={j.description ?? undefined}>{j.words}</li>
            ))}
          </ul>
        </>
      ) : null}
      <h3>{plural(c.label ?? c.name)}</h3>
      {graph && objects.length === 0 ? <p className="muted">None recorded.</p> : null}
      <ul className="ht-list">
        {objects.map((o) => (
          <li key={o.id} className={`ht-row${o.placeholder ? " ht-dim" : ""}`}>
            <span className="ht-caret" />
            <Link to={objectPath(page, o.id)} className="ht-name">
              <span className="hc-name">{objectLabel(o)}</span>
            </Link>
          </li>
        ))}
      </ul>
    </div>
  );
}

function ManagerView({ id, env, model, back }: { id: string; env: EnvDoc | null; model: EnvModel; back: () => void }) {
  const { byName } = useManifests();
  const s = useRead<EnvSweep>("cmdb/sweep", 60_000);
  const component = id.slice(2);
  const m = env?.managers.find((x) => x.component === component) ?? null;
  const sweep = s.env?.data?.managers.find((x) => x.component === component) ?? null;
  const manifest = byName.get(component);
  const verbs = manifest ? managerVerbs(manifest.verbs, component, model.operations) : [];
  const wizards = (model.wizards ?? []).filter((w) => w.manager === component);
  if (!m) {
    const stack = id.slice(2);
    return (
      <div className="env-view">
        <button className="hlink" onClick={back}>← All Stacks</button>
        <h2>The {stack} stack</h2>
        <p className="muted">Its manager is not installed in this environment: other Stacks refer to its objects, which nobody here reports.</p>
      </div>
    );
  }
  return (
    <div className="env-view">
      <button className="hlink" onClick={back}>← All Stacks</button>
      <h2>{m.component}</h2>
      <KV rows={[["stack", m.stack], ["version", m.version], ["repository", m.repository ?? "—"]]} />
      <h3>Last sweep</h3>
      <ReadState env={s.env} failure={s.failure} what="the last sweep" />
      {s.env?.data && !sweep ? <p className="muted">Not swept yet. The sweep runs every night, and right after a Stack manager is installed.</p> : null}
      {sweep ? (
        <>
          <p className="small">{sweepLine(sweep)} <span className="muted">· {sweep.time ? since(sweep.time) : ""}</span></p>
          {(sweep.drift.items ?? []).length ? (
            <ul className="plain small">
              {(sweep.drift.items ?? []).map((i, n) => (
                <li key={n}>{i.instance ? <b>{i.instance} </b> : null}{driftItemLine(i)}</li>
              ))}
            </ul>
          ) : null}
        </>
      ) : null}
      {wizards.length ? (
        <>
          <h3>Wizards</h3>
          <ul className="plain small">
            {wizards.map((w) => (
              <li key={w.path}>
                <Link to={wizardPath(w.path)}>{w.title}</Link>
              </li>
            ))}
          </ul>
        </>
      ) : null}
      <h3>For the whole manager</h3>
      {!manifest ? <p className="muted">{m.component} has not said what it can do yet.</p> : verbs.length === 0 ? <p className="muted">Everything it offers is on an object.</p> : <ReadOnlyLine />}
      <ul className="stack-modules">
        {verbs.map((v) => (
          <li key={v.verb} className="stack-verb env-verb">
            <span className="stack-verb-text">{v.note ?? v.details?.split("\n")[0] ?? v.verb}</span>
            <VerbButton component={m.component} verb={v} />
          </li>
        ))}
      </ul>
    </div>
  );
}

// A manager's kinds as an outline: each under the kind it belongs to.
function Outline({ cards, under, pick }: { cards: ModelCard[]; under: string | null; pick: (p: Picked) => void }) {
  // The kind with most under it first.
  const weight = (c: ModelCard): number => cards.filter((k) => k.under === c.id).reduce((n, k) => n + 1 + weight(k), 0);
  const here = cards.filter((c) => !c.ref && c.under === under).sort((a, b) => weight(b) - weight(a));
  if (here.length === 0) return null;
  return (
    <>
      {here.map((c) => (
        <li key={c.id}>
          <div className="ht-row">
            <span className="ht-caret" />
            <button className="ht-name" onClick={() => pick({ kind: "class", name: c.cls.name })}>
              <span className="hc-name">{c.cls.label ?? c.cls.name}</span>
            </button>
            <span className="ht-count">{c.cls.objects}</span>
          </div>
          <ul className="ht-list env-under">
            <Outline cards={cards} under={c.id} pick={pick} />
          </ul>
        </li>
      ))}
    </>
  );
}

function Overview({ view, pick }: { view: ReturnType<typeof modelGraph>; pick: (p: Picked) => void }) {
  return (
    <div className="env-view">
      <p className="muted small">Pick a manager or a kind of object. A kind stands under the kind it belongs to.</p>
      {view.boxes.map((b) => (
        <div key={b.id}>
          <div className="ht-row ht-facet">
            <button className="ht-name" onClick={() => pick({ kind: "manager", id: b.id })}>
              <span className="hc-name">{b.manager ? b.manager.component : `The ${b.stack} stack`}</span>
            </button>
          </div>
          <ul className="ht-list">
            <Outline cards={view.cards.filter((c) => c.box === b.id)} under={null} pick={pick} />
          </ul>
        </div>
      ))}
    </div>
  );
}

export function EnvStacks() {
  const e = useRead<EnvDoc>("environment", 30_000);
  const r = useRead<EnvModel>("cmdb/model", 60_000);
  const g = useRead<EnvGraph>("cmdb/graph", 60_000);
  const [picked, setPicked] = useState<Picked>(null);
  const env = e.env?.data ?? null;
  const model = r.env?.data ?? null;
  const view = useMemo(() => (model ? modelGraph(model, env?.managers ?? []) : null), [model, env]);
  const { nodes, edges } = useMemo(() => {
    if (!view) return { nodes: [] as GNode[], edges: [] as GEdge[] };
    const nodes: GNode[] = [
      ...view.boxes.map((b): GNode => ({
        id: b.id,
        w: b.w,
        h: b.h,
        at: b.at,
        className: `env-box${picked?.kind === "manager" && picked.id === b.id ? " gcard-on" : ""}${b.manager ? "" : " ecb-missing"}`,
        content: (
          <>
            <div className="cf-title">
              <span className="hc-name">{b.manager ? b.manager.component : `The ${b.stack} stack`}</span>
            </div>
            <div className="cf-sub">{b.manager ? `the ${b.stack} stack · ${b.manager.version}` : "its manager is not installed"}</div>
          </>
        ),
        onClick: () => setPicked({ kind: "manager", id: b.id }),
      })),
      ...view.cards.map((c): GNode => ({
        id: c.id,
        w: CLASS_W,
        h: CLASS_H,
        parent: c.box,
        at: c.at,
        className: `${picked?.kind === "class" && picked.name === c.cls.name ? "gcard-on" : ""}${c.ref ? " ecb-missing" : ""}`.trim() || undefined,
        content: (
          <>
            <div className="cf-title">
              <span className="hc-name">{c.cls.label ?? c.cls.name}</span>
            </div>
            <div className="cf-sub">{c.ref ? `${stackLabel(c.cls.stack)}'s` : `${classCounts(c.cls)}${c.self.length ? ` · ${c.self.join(", ")} itself` : ""}`}</div>
          </>
        ),
        onClick: () => setPicked({ kind: "class", name: c.cls.name }),
      })),
    ];
    const edges: GEdge[] = view.lines.map((l) => ({ id: l.id, source: l.source, target: l.target, label: l.label, arrow: l.arrow, back: l.back, side: l.side, labelAt: l.labelAt ?? undefined }));
    return { nodes, edges };
  }, [view, picked]);
  const size = useMemo(() => (view ? modelSize(view) : { w: 0, h: 0 }), [view]);
  const cls = picked?.kind === "class" ? model?.classes.find((c) => c.name === picked.name) : undefined;
  const back = () => setPicked(null);
  return (
    <div className="page page-wide">
      <ModelHead on="Installed Stacks" about={`installed Stack managers, what they manage and how the managed entities relate · read ${since(r.env?.at)}`} />
      <ReadState env={r.env} failure={r.failure} what="the Stack managers' models" />
      {env && env.managers.length === 0 ? <p className="muted">No Stack managers are installed in this environment.</p> : null}
      <div className="health-view env-split env-tall">
        <div className="health-side env-side">
          {model && cls ? (
            <ClassView c={cls} model={model} graph={g.env?.data ?? null} back={back} />
          ) : model && picked?.kind === "manager" ? (
            <ManagerView id={picked.id} env={env} model={model} back={back} />
          ) : view ? (
            <Overview view={view} pick={setPicked} />
          ) : null}
        </div>
        <div className="health-centre">
          {nodes.length ? (
            // As tall as the picture at the pane's width: never taller than at full size, nor lower than at its smallest.
            <div className="env-model" style={{ height: `clamp(${Math.round(MODEL_MIN_ZOOM * (size.h + 48))}px, calc(100cqw * ${((size.h + 48) / (size.w + 64)).toFixed(4)}), ${size.h + 48}px)` }}>
              <Graph nodes={nodes} edges={edges} rankdir="TB" height="100%" nodesep={24} ranksep={90} fitMinZoom={MODEL_MIN_ZOOM} fitMaxZoom={1} pageScroll />
            </div>
          ) : null}
        </div>
      </div>
      <div className="legend">
        <span className="muted">a box: a Stack manager and the kinds of object it manages · on top: the Foundation's kinds, which the other Stacks' lines run up to · a kind stands under the kind it belongs to · a line: how two kinds are joined · click a box or a card to see what it is</span>
      </div>
      {model && model.problems.length ? (
        <Section title="Left out of the model">
          <p className="muted">What these Stack managers declare was left out, and why:</p>
          <ul>
            {model.problems.map((p, i) => (
              <li key={i}>
                <b>{p.component}</b>: {p.error}
              </li>
            ))}
          </ul>
        </Section>
      ) : null}
      {env && env.errors.length ? (
        <Section title="Could not be read" aside={env.scannedAt ? `looked at ${when(env.scannedAt)}` : undefined}>
          <ul>
            {env.errors.map((x, i) => (
              <li key={i}>
                <b>{x.component || "the stack directory"}</b>: {x.error}
              </li>
            ))}
          </ul>
        </Section>
      ) : null}
    </div>
  );
}
