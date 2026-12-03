// envobjects.tsx — the pages of objects (design: the Environment Console by
// relations, §4, §11 and §12): Users, Modules and each list a Stack manager
// declares, ways into the same objects, one page drawn from its ListPage
// (envmodel.ts). On the left the list (users then groups, the modules with
// their health, or the classes a manager's list names), a search box
// and the operations that make a new one; picking one turns the left into its
// view: its data, its drift, the operations the managers offer on it (each
// manager's part: what is set now beside the button that changes it), its
// record in the CI panel and, on a module, Details. Beside it the boards
// (envboard.tsx): with nothing picked the whole list as a map, with one
// picked its board, what it belongs to above it and a column per kind joined
// to it. Each object is its own address, so the browser's back returns to the
// one before.

import { useEffect, useMemo, useState } from "react";
import { useRead } from "./api";
import { CiPanel } from "./pages/CiPanel";
import { EnvGraph, EnvGraphObject, objectLabel } from "./envcmdbgraph";
import { BUILT_IN_LISTS, EnvModel, EnvPage, ListPage, MODULE, attributeRows, classLabel, classNamed, detailsPath, driftRows, DUTY, heldBy, isTeam, listHolds, listOf, listPages, withRoleLinks, listPath, newOperations, nowGroups, objectPath, operationsOn, pageFrom, plural, shownInRows } from "./envmodel";
import { ListBoard, ObjectBoard } from "./envboard";
import { Operations, TeamPeople } from "./envoperate";
import { CiRecord } from "./types";
import { DetailsLinks, Dot, Link, ReadState, levelOf, replacePath, since } from "./ui";

function ObjectList({ list, g, model, text, setText }: { list: ListPage; g: EnvGraph | null; model: EnvModel | null; text: string; setText: (t: string) => void }) {
  const classes = list.classes;
  const ops = model ? newOperations(model.operations, classes) : [];
  return (
    <div className="env-view">
      <input className="ht-search" type="search" value={text} onChange={(e) => setText(e.target.value)} placeholder={list.find} aria-label={list.find.toLowerCase()} />
      <Operations groups={ops.length ? [{ manager: "", ops }] : []} object={null} g={g} model={model} />
      <div className="env-names">
      {g
        ? classes.map((cls) => {
            const rows = listOf(g, cls, text, list.where);
            // A class no installed model names, and none of it recorded: nothing to head.
            if (rows.length === 0 && !classNamed(model, cls)) return null;
            return (
              <div key={cls}>
                <h3>{list.heading ?? plural(classLabel(model, cls))}</h3>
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
    </div>
  );
}

/** An object's own view. `page`: shown beside another picture (the Functional
 *  CMDB), it starts with a Details link to the object's page. */
export function ObjectView({ o, g, model, record, page }: { o: EnvGraphObject; g: EnvGraph | null; model: EnvModel | null; record: () => void; page?: string }) {
  const rec = useRead<CiRecord>(`cmdb/ci/${encodeURIComponent(o.id)}`, 60_000);
  const cls = model?.classes.find((c) => c.name === o.class);
  const groups = model ? operationsOn(model.operations, o) : [];
  // A value a manager's row shows below is not one of its own rows too.
  const inRows = shownInRows(nowGroups(groups, o, g, model));
  const rows = attributeRows(cls, o).filter((r) => !inRows.has(r.name));
  const drift = driftRows(rec.env?.data?.drift);
  return (
    <div className="env-view">
      {page ? <DetailsLinks targets={[{ label: "Details", to: page }]} /> : o.class === MODULE ? <DetailsLinks targets={[{ label: "Details", to: detailsPath(o.name) }]} /> : null}
      {/* Narrow: the board stands under this view; a way straight to it. */}
      {page ? null : <a className="env-jump small" href="#joined">What it is joined to ↓</a>}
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
  // With the roles each person has, and in which team: the CMDB keeps that on the membership.
  const g = useMemo(() => (raw ? withRoleLinks(raw) : null), [raw]);
  const model = m.env?.data ?? null;
  const [panel, setPanel] = useState<string | null>(null);
  // What the search box holds: the list on the left and the map beside it both follow.
  const [text, setText] = useState("");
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
      <div className="health-view env-split env-tall">
        <div className="health-side env-side">{shown ? <ObjectView o={shown} g={g} model={model} record={() => setPanel(shown.id)} /> : <ObjectList list={list} g={g} model={model} text={text} setText={setText} />}</div>
        <div className="health-centre env-board" id="joined">
          {g ? shown ? <ObjectBoard key={shown.id} g={g} centre={shown.id} page={page} pages={pages} model={model} /> : <ListBoard g={g} list={list} pages={pages} model={model} text={text} /> : null}
        </div>
        {shown && panel === shown.id ? <CiPanel key={shown.id} start={{ id: shown.id }} close={() => setPanel(null)} only={["events", "attributes", "drift", "relations", "history"]} /> : null}
      </div>
      {shown ? (
        <div className="legend">
          <span className="muted">click a name: open it · point at a card: the cards it is joined to stay lit</span>
        </div>
      ) : null}
    </div>
  );
}
