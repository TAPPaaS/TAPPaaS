// envobjects.tsx — the pages of objects (design: the Environment Console by
// relations, §4 and §11): Users, Modules and each list a Stack manager
// declares, ways into the same graph, one page drawn from its ListPage
// (envmodel.ts). On the left the list (users then groups, the modules with
// their health, or the classes a manager's list names), a search box
// and the operations that make a new one; picking one turns the left into its
// view: its data, its drift, the operations the managers offer on it (each
// manager's part: what is set now beside the button that changes it), its
// record in the CI panel and, on a module, Details. Beside it, on Users and
// Modules, the one picked stands in the middle of the graph (envcmdbgraph.ts:
// its neighbours by relation, big groups folded into pills, + and − for one
// more hop, dashed for a relation the model declares and nobody records); a
// manager's list is drawn as boards instead (envboard.tsx): the whole list as
// a map, then the board of the one picked. Each object is its own address, so
// the browser's back returns to the one before.

import { useEffect, useMemo, useState } from "react";
import { useRead } from "./api";
import { GEdge, GNode, Graph } from "./graph";
import { CiPanel } from "./pages/CiPanel";
import { Anchor, EgoCard, EnvGraph, EnvGraphObject, ego, expand, fold, missingLine, missingTitle, objectLabel } from "./envcmdbgraph";
import { BUILT_IN_LISTS, EnvModel, EnvPage, ListPage, MODULE, attributeRows, classLabel, detailsPath, driftRows, DUTY, heldBy, isTeam, listHolds, listOf, listPages, withRoleLinks, listPath, newOperations, nowGroups, objectPath, operationsOn, pageFrom, plural, shownInRows } from "./envmodel";
import { ListBoard, ObjectBoard } from "./envboard";
import { Operations, TeamPeople } from "./envoperate";
import { CiRecord } from "./types";
import { DetailsLinks, Dot, Link, ReadState, levelOf, navigate, replacePath, since } from "./ui";

function CardBody({ c, label, grow }: { c: EgoCard; label: (cls: string) => string; grow: () => void }) {
  if (c.kind === "group") {
    const g = c.group!;
    return (
      <div className="hc-pill">
        <span className="hc-name">{plural(label(g.cls))}</span>
        <span className="hc-count">{g.count}</span>
        <span className="muted small">{g.open ? "fold" : "open"}</span>
      </div>
    );
  }
  if (c.kind === "missing") {
    const m = c.missing!;
    return (
      <>
        <div className="cf-title">
          <span className="hc-name">{missingTitle(m, label)}</span>
        </div>
        <div className="cf-sub" title={m.description ?? undefined}>{missingLine(m, label)}</div>
      </>
    );
  }
  const o = c.object!;
  const mark = c.plus ? "+" : c.minus ? "−" : null;
  return (
    <>
      <div className="cf-title">
        <span className="hc-name">{objectLabel(o)}</span>
      </div>
      <div className="cf-sub">{o.placeholder ? `${label(o.class)} · not reported yet` : label(o.class)}</div>
      {mark ? (
        <button className="hc-more nodrag" onClick={(e) => { e.stopPropagation(); grow(); }} aria-label={`${c.plus ? "Expand" : "Fold"} ${objectLabel(o)}`} title={c.plus ? "One more hop from here" : "Fold this"}>
          {mark}
        </button>
      ) : null}
    </>
  );
}

// The graph around one object. Its hops and spread pills are its own: they
// start again when another object is in the middle.
function ObjectGraph({ g, centre, page, pages, model }: { g: EnvGraph; centre: string; page: EnvPage; pages: ListPage[]; model: EnvModel | null }) {
  const label = (cls: string): string => classLabel(model, cls);
  const [anchors, setAnchors] = useState<Anchor[]>([]);
  const [openGroups, setOpenGroups] = useState<Set<string>>(new Set());
  const view = useMemo(() => ego(g, centre, anchors, openGroups), [g, centre, anchors, openGroups]);
  const { nodes, edges } = useMemo(() => {
    const nodes: GNode[] = view.cards.map((c) => ({
      id: c.id,
      w: c.w,
      h: c.h,
      className: c.kind === "missing" ? "ecb-missing" : c.centre ? "ecb-centre" : c.object?.placeholder ? "ecb-placeholder" : undefined,
      content: <CardBody c={c} label={label} grow={() => setAnchors((a) => (c.plus ? expand(a, c.id, c.via ?? centre) : fold(a, c.id)))} />,
      onClick:
        c.kind === "object"
          ? c.centre
            ? undefined
            : () => navigate(objectPath(pageFrom(c.object!.class, page, pages), c.id))
          : c.kind === "group"
            ? () =>
                setOpenGroups((o) => {
                  const n = new Set(o);
                  if (!n.delete(c.group!.key)) n.add(c.group!.key);
                  return n;
                })
            : undefined,
    }));
    const edges: GEdge[] = view.lines.map((l) => ({ id: l.id, source: l.source, target: l.target, label: l.label || undefined, dashed: l.dashed, arrow: true }));
    return { nodes, edges };
    // eslint-disable-next-line
  }, [view, page, pages, model]);
  const shown = g.objects.find((o) => o.id === centre)!;
  const missing = view.cards.filter((c) => c.kind === "missing").length;
  return (
    <>
      <p className="muted small ecb-head">
        {missing
          ? `${objectLabel(shown)}: ${missing} relation${missing === 1 ? "" : "s"} its ${label(shown.class)} is declared to have and nobody records (dashed)`
          : `${objectLabel(shown)} and what it is joined to`}
      </p>
      <Graph nodes={nodes} edges={edges} rankdir="LR" height="100%" nodesep={18} ranksep={70} fitMinZoom={0.5} />
    </>
  );
}

function ObjectList({ list, g, model }: { list: ListPage; g: EnvGraph | null; model: EnvModel | null }) {
  const [text, setText] = useState("");
  const classes = list.classes;
  const ops = model ? newOperations(model.operations, classes) : [];
  return (
    <div className="env-view">
      <input className="ht-search" type="search" value={text} onChange={(e) => setText(e.target.value)} placeholder={list.find} aria-label={list.find.toLowerCase()} />
      <Operations groups={ops.length ? [{ manager: "", ops }] : []} object={null} g={g} model={model} />
      {g
        ? classes.map((cls) => {
            const rows = listOf(g, cls, text, list.where);
            return (
              <div key={cls}>
                <h3>{plural(classLabel(model, cls))}</h3>
                {rows.length === 0 ? <p className="muted small">{text ? "None matches." : "None recorded."}</p> : null}
                <ul className="ht-list">
                  {rows.map((o) => (
                    <li key={o.id} className={`ht-row${o.placeholder ? " ht-dim" : ""}`}>
                      <span className="ht-caret">{cls === MODULE ? <Dot level={levelOf(String(o.attributes.health ?? ""))} title={`health: ${String(o.attributes.health ?? "not reported")}`} /> : null}</span>
                      <Link to={objectPath(list.page, o.id)} className="ht-name">
                        <span className="hc-name">{objectLabel(o)}</span>
                        {o.displayName && o.displayName !== o.name ? <span className="muted small">{o.name}</span> : null}
                      </Link>
                    </li>
                  ))}
                </ul>
              </div>
            );
          })
        : null}
    </div>
  );
}

function ObjectView({ o, g, model, record }: { o: EnvGraphObject; g: EnvGraph | null; model: EnvModel | null; record: () => void }) {
  const rec = useRead<CiRecord>(`cmdb/ci/${encodeURIComponent(o.id)}`, 60_000);
  const cls = model?.classes.find((c) => c.name === o.class);
  const groups = model ? operationsOn(model.operations, o) : [];
  // A value a manager's row shows below is not one of its own rows too.
  const inRows = shownInRows(nowGroups(groups, o, g, model));
  const rows = attributeRows(cls, o).filter((r) => !inRows.has(r.name));
  const drift = driftRows(rec.env?.data?.drift);
  return (
    <div className="env-view">
      {o.class === MODULE ? <DetailsLinks targets={[{ label: "Details", to: detailsPath(o.name) }]} /> : null}
      <p className="muted small env-kind">{classLabel(model, o.class)}</p>
      <h2>{objectLabel(o)}</h2>
      {(o.displayName && o.displayName !== o.name) || o.placeholder ? (
        <p className="muted small">
          {o.displayName && o.displayName !== o.name ? o.name : ""}
          {o.displayName && o.displayName !== o.name && o.placeholder ? " · " : ""}
          {o.placeholder ? "not reported yet: another Stack refers to it" : ""}
        </p>
      ) : null}
      {rows.length ? (
        <dl className="kv">
          {rows.map((r) => (
            <div key={r.name} className="kv-row" title={r.description ?? undefined}>
              <dt>{r.label}</dt>
              <dd>{r.value}</dd>
            </div>
          ))}
        </dl>
      ) : null}
      {drift.length ? (
        <div className="readstate readstate-warn">
          Differs from what is wanted:
          <ul className="plain">
            {drift.map((d, i) => (
              <li key={i}>{d}</li>
            ))}
          </ul>
        </div>
      ) : null}
      <h3>Operations</h3>
      {model && groups.length === 0 ? <p className="muted small">No Stack manager offers anything on this {classLabel(model, o.class).toLowerCase()}.</p> : null}
      <Operations groups={groups} object={o} g={g} model={model} />
      {g && isTeam(o) ? <TeamPeople team={o} g={g} model={model} /> : null}
      {g && o.class === DUTY ? (
        <>
          <h3>Held by</h3>
          {heldBy(g, o.name).length ? (
            <ul className="plain small">
              {heldBy(g, o.name).map((h) => (
                <li key={`${h.person.id}|${h.team.id}|${h.part ?? ""}`}>
                  {objectLabel(h.person)} in {objectLabel(h.team)}
                  {h.part ? ` for ${h.part}` : ""}
                </li>
              ))}
            </ul>
          ) : (
            <p className="muted small">Nobody holds this role yet.</p>
          )}
        </>
      ) : null}
      <h3>Record</h3>
      <p className="small">
        <button className="hlink" onClick={record}>Its full record and history</button>
        <span className="muted"> · read {since(rec.env?.at)}</span>
      </p>
    </div>
  );
}

export function EnvObjects({ page, id }: { page: EnvPage; id: string | null }) {
  const r = useRead<EnvGraph>("cmdb/graph", 60_000);
  const m = useRead<EnvModel>("cmdb/model", 120_000);
  const raw = r.env?.data ?? null;
  const g = useMemo(() => (raw ? withRoleLinks(raw) : null), [raw]);
  const model = m.env?.data ?? null;
  const [panel, setPanel] = useState<string | null>(null);
  const pages = useMemo(() => (model ? listPages(model) : BUILT_IN_LISTS), [model]);
  const list = pages.find((p) => p.page === page) ?? null;
  const shown = g && id ? (g.objects.find((o) => o.id === id) ?? null) : null;
  // The heading follows what is in the middle: a user reached from a module's graph is on Users.
  // A list that holds it keeps it (a team opened from Teams stays there).
  const at = shown ? (list && listHolds(list, shown) ? page : pageFrom(shown.class, page, pages)) : page;
  const head = pages.find((p) => p.page === at) ?? list;
  // …and so does the address, so the menu marks the same page.
  useEffect(() => {
    if (shown && at !== page) replacePath(objectPath(at, shown.id));
  }, [shown, at, page]);
  if (!list) {
    // A manager's list, before the model is read, or one no installed manager declares (any more).
    return (
      <div className="page">
        <ReadState env={m.env} failure={m.failure} what="the Stack managers' models" />
        {model ? (
          <>
            <h1>Not found</h1>
            <p className="muted">No Stack manager installed in this environment declares this list.</p>
          </>
        ) : null}
      </div>
    );
  }
  // A manager's list is drawn as boards: its map, and the board of the one picked.
  const boards = page.startsWith("lists/");
  return (
    <div className="page page-wide">
      <div className="page-head">
        <h1>{head!.title}</h1>
        <span className="muted">
          {head!.about ? `${head!.about} · ` : ""}read {since(r.env?.at)}
        </span>
      </div>
      <ReadState env={r.env} failure={r.failure} what="the Environment CMDB" />
      {g && id && !shown ? (
        <p className="readstate readstate-warn">
          That object is not in the Environment CMDB any more. <Link to={listPath(page)}>{list.back}</Link>
        </p>
      ) : null}
      <div className={boards ? "health-view env-split env-tall" : "health-view env-split"}>
        <div className="health-side env-side">{shown ? <ObjectView o={shown} g={g} model={model} record={() => setPanel(shown.id)} /> : <ObjectList list={list} g={g} model={model} />}</div>
        <div className={boards ? "health-centre env-board" : "health-centre"}>
          {boards && g ? (
            shown ? <ObjectBoard key={shown.id} g={raw ?? g} centre={shown.id} page={page} pages={pages} model={model} /> : <ListBoard g={raw ?? g} list={list} pages={pages} model={model} />
          ) : shown && g ? (
            <ObjectGraph key={shown.id} g={g} centre={shown.id} page={page} pages={pages} model={model} />
          ) : g ? (
            <p className="muted env-hint">Pick {list.pick} to see what it is joined to.</p>
          ) : null}
        </div>
        {shown && panel === shown.id ? <CiPanel key={shown.id} start={{ id: shown.id }} close={() => setPanel(null)} only={["events", "attributes", "drift", "relations", "history"]} /> : null}
      </div>
      {shown ? (
        <div className="legend">
          <span className="muted">{boards ? "click a name: open it · point at a card: the cards it is joined to stay lit" : "click a card: put it in the middle · + one more hop · − fold · a pill: a group too big to show, click to open · dashed: declared by a Stack manager's model, recorded for nobody"}</span>
        </div>
      ) : null}
    </div>
  );
}
