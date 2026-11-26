// envcmdb.tsx — the Environment Console's CMDB pages (ADR-054 D13): what the
// Stack managers report the Environment's modules really hold. A generic
// viewer: the classes come from the managers' models, so no page knows one.
// The overview lists the classes by Stack and the managers' last sweep; a
// class's page lists its objects, and one opens in the site console's CI panel.
// The browser shows one object and what it relates to, as the Health view
// does: a tree to find it, the graph around it, its record beside.

import { useMemo, useState } from "react";
import { useRead } from "./api";
import { PHONE_QUERY } from "./breakpoints";
import { GEdge, GNode, Graph } from "./graph";
import { CiPanel } from "./pages/CiPanel";
import { Link, ReadState, Section, replacePath, since, when } from "./ui";
import { Anchor, EgoCard, EnvGraph, browsePath, ego, expand, fold, missingLine, missingTitle, objectLabel, startOf, treeOf } from "./envcmdbgraph";
import { EnvCmdbOverview, EnvObjectRow, EnvSweep, classOwner, classCounts, classPath, sweepLine } from "./envcmdbview";
export { classOfPath } from "./envcmdbview";
export { browseOfPath } from "./envcmdbgraph";

function LastSweep() {
  const s = useRead<EnvSweep>("cmdb/sweep", 60_000);
  const d = s.env?.data;
  return (
    <Section title="Last sweep" aside={d?.ended ? `${when(d.ended)}${d.failed.length ? ` · failed for ${d.failed.join(", ")}` : ""}` : undefined}>
      <ReadState env={s.env} failure={s.failure} what="the last sweep" />
      {d && !d.ended ? <p className="muted">No sweep has run yet. It runs every night, and right after a Stack manager is installed.</p> : null}
      {d && d.managers.length ? (
        <ul className="stack-modules">
          {d.managers.map((m) => (
            <li key={m.component} className="stack-verb">
              <b className="stack-verb-name">{m.component}</b>
              <span className="stack-verb-text">{sweepLine(m)}</span>
              <span className="muted">{m.time ? since(m.time) : ""}</span>
            </li>
          ))}
        </ul>
      ) : null}
    </Section>
  );
}

export function EnvCmdb() {
  const r = useRead<EnvCmdbOverview>("cmdb", 60_000);
  const d = r.env?.data;
  return (
    <div className="page">
      <div className="page-head">
        <h1>CMDB</h1>
        <span className="muted">what the Stack managers report this environment's modules hold · read {since(r.env?.at)}</span>
        <span className="spacer" />
        <Link to={browsePath(null)} className="btn">Browse objects and relations</Link>
      </div>
      <ReadState env={r.env} failure={r.failure} what="the Environment CMDB" />
      {d && d.stacks.length === 0 ? <p className="muted">Nothing is recorded yet: a Stack manager brings what it records when it is installed.</p> : null}
      {(d?.stacks ?? []).map((st) => (
        <Section key={st.stack} title={`The ${st.stack} stack`} aside={`${st.classes.length} kind${st.classes.length === 1 ? "" : "s"} of object`}>
          <ul className="stack-modules">
            {st.classes.map((c) => (
              <li key={c.name} className="stack-verb">
                <b className="stack-verb-name">
                  <Link to={classPath(c.name)}>{c.label ?? c.name}</Link>
                </b>
                <span className="stack-verb-text">
                  {classCounts(c)} <span className="muted">· {classOwner(c)}</span>
                </span>
                {c.label ? <span className="muted">{c.name}</span> : null}
              </li>
            ))}
          </ul>
        </Section>
      ))}
      {d && d.problems.length ? (
        <Section title="Not recorded">
          <p className="muted">These Stack managers' records were left out: they claim kinds of object another one records.</p>
          <ul>
            {d.problems.map((p) => (
              <li key={p.component}>
                <b>{p.component}</b>: {p.error}
              </li>
            ))}
          </ul>
        </Section>
      ) : null}
      <LastSweep />
    </div>
  );
}

export function EnvCmdbClass({ cls }: { cls: string }) {
  const ov = useRead<EnvCmdbOverview>("cmdb", 60_000);
  const r = useRead<EnvObjectRow[]>(`cmdb/objects?class=${encodeURIComponent(cls)}`, 60_000);
  const [sel, setSel] = useState<string | null>(null);
  const c = ov.env?.data?.stacks.flatMap((s) => s.classes).find((x) => x.name === cls);
  const rows = r.env?.data ?? [];
  return (
    <div className="page">
      <div className="page-head">
        <h1>{c?.label ?? cls}</h1>
        <span className="muted">
          <Link to="/cmdb">CMDB</Link> · {cls}
          {c ? ` · ${classOwner(c)}` : ""}
        </span>
      </div>
      {c?.description ? <p className="muted">{c.description}</p> : null}
      <ReadState env={r.env} failure={r.failure} what={`the objects of ${cls}`} />
      <div className="cmdb-view">
        <div className="cmdb-list">
          <Section title="Objects" aside={`${rows.length}`}>
            {r.env?.data && rows.length === 0 ? <p className="muted">None recorded.</p> : null}
            <ul className="stack-modules">
              {rows.map((o) => (
                <li key={o.id} className="stack-verb">
                  <b className="stack-verb-name">
                    <button className="hlink" onClick={() => setSel(o.id)}>
                      {o.displayName ?? o.name}
                    </button>
                  </b>
                  <span className="stack-verb-text muted">{o.placeholder ? "not reported yet: another Stack refers to it" : o.created ? `since ${when(o.created)}` : ""}</span>
                  <Link to={browsePath(o.id)}>Relations</Link>
                </li>
              ))}
            </ul>
          </Section>
        </div>
        {sel ? <CiPanel start={{ id: sel }} close={() => setSel(null)} only={["events", "attributes", "drift", "relations", "history"]} /> : null}
      </div>
    </div>
  );
}

function CardBody({ c, label, grow }: { c: EgoCard; label: (cls: string) => string; grow: () => void }) {
  if (c.kind === "group") {
    const g = c.group!;
    return (
      <div className="hc-pill">
        <span className="hc-name">{label(g.cls)}</span>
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

export function EnvCmdbBrowse({ id }: { id: string | null }) {
  const r = useRead<EnvGraph>("cmdb/graph", 60_000);
  const ov = useRead<EnvCmdbOverview>("cmdb", 300_000);
  const g = r.env?.data ?? null;
  const [asked, setAsked] = useState<string | null>(id);
  const [anchors, setAnchors] = useState<Anchor[]>([]);
  const [openGroups, setOpenGroups] = useState<Set<string>>(new Set());
  const [text, setText] = useState("");
  const [panel, setPanel] = useState(() => !window.matchMedia(PHONE_QUERY).matches);
  const [sheet, setSheet] = useState(false);
  const labels = useMemo(() => new Map((ov.env?.data?.stacks ?? []).flatMap((s) => s.classes).map((c) => [c.name, c.label ?? c.name] as [string, string])), [ov.env?.data]);
  const label = (cls: string): string => labels.get(cls) ?? cls;
  const centre = g ? startOf(g, asked) : null;
  const go = (to: string): void => {
    setAsked(to);
    setAnchors([]);
    setOpenGroups(new Set());
    setSheet(false);
    replacePath(browsePath(to));
  };
  const view = useMemo(() => (g && centre ? ego(g, centre, anchors, openGroups) : null), [g, centre, anchors, openGroups]);
  const tree = useMemo(() => (g ? treeOf(g, labels, text) : []), [g, labels, text]);
  const { nodes, edges } = useMemo(() => {
    if (!view) return { nodes: [] as GNode[], edges: [] as GEdge[] };
    const nodes: GNode[] = view.cards.map((c) => ({
      id: c.id,
      w: c.w,
      h: c.h,
      className: c.kind === "missing" ? "ecb-missing" : c.centre ? "ecb-centre" : c.object?.placeholder ? "ecb-placeholder" : undefined,
      content: (
        <CardBody
          c={c}
          label={label}
          grow={() => setAnchors((a) => (c.plus ? expand(a, c.id, c.via ?? centre!) : fold(a, c.id)))}
        />
      ),
      onClick:
        c.kind === "object"
          ? c.centre
            ? undefined
            : () => go(c.id)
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
  }, [view, labels]);
  const shown = g?.objects.find((o) => o.id === centre) ?? null;
  const missing = view?.cards.filter((c) => c.kind === "missing").length ?? 0;
  return (
    <div className="page page-wide">
      <div className="page-head">
        <h1>Browse</h1>
        <span className="muted">
          <Link to="/cmdb">CMDB</Link> · {g ? `${g.objects.length} objects · ${g.relations.length} relations` : "…"} · read {since(r.env?.at)}
        </span>
        <span className="spacer" />
        <button className="btn health-sheet-btn" onClick={() => setSheet(!sheet)}>Tree</button>
        <button className="btn" disabled={!centre} onClick={() => setPanel(!panel)}>Details</button>
      </div>
      <ReadState env={r.env} failure={r.failure} what="the Environment CMDB" />
      {g && g.objects.length === 0 ? <p className="muted">Nothing is recorded yet: a Stack manager brings what it records when it is installed.</p> : null}
      <div className="health-view">
        <div className={`health-side${sheet ? " health-side-open" : ""}`}>
          <input className="ht-search" type="search" value={text} onChange={(e) => setText(e.target.value)} placeholder="Find an object" aria-label="find an object in the Environment CMDB" />
          {tree.map((st) => (
            <div key={st.stack}>
              <h3>The {st.stack} stack</h3>
              {st.classes.map((cl) => (
                <div key={cl.name}>
                  <div className="ht-row ht-facet">
                    <span className="ht-name">{cl.label}</span>
                    <span className="ht-count">{cl.objects.length}</span>
                  </div>
                  <ul className="ht-list">
                    {cl.objects.map((o) => (
                      <li key={o.id} className={`ht-row${o.id === centre ? " ht-on" : ""}${o.placeholder ? " ht-dim" : ""}`}>
                        <span className="ht-caret" />
                        <button className="ht-name" onClick={() => go(o.id)}>
                          <span className="hc-name">{objectLabel(o)}</span>
                        </button>
                      </li>
                    ))}
                  </ul>
                </div>
              ))}
            </div>
          ))}
          {g && text && tree.length === 0 ? <p className="muted">No object matches.</p> : null}
        </div>
        <div className="health-centre">
          {shown ? (
            <p className="muted small ecb-head">
              {missing
                ? `${objectLabel(shown)}: ${missing} relation${missing === 1 ? "" : "s"} its ${label(shown.class)} is declared to have and nobody records (dashed)`
                : `${objectLabel(shown)}: every relation its ${label(shown.class)} is declared to have is recorded`}
            </p>
          ) : null}
          {nodes.length ? <Graph nodes={nodes} edges={edges} rankdir="LR" height="100%" nodesep={18} ranksep={70} fitMinZoom={0.5} /> : g ? <p className="muted">Pick an object in the tree.</p> : null}
        </div>
        {centre && panel ? (
          <CiPanel key={centre} start={{ id: centre }} close={() => setPanel(false)} only={["attributes", "drift", "relations", "history"]} />
        ) : null}
      </div>
      <div className="legend">
        <span className="muted">click a card: centre on it · + one more hop · − fold · a pill: a group too big to show, click to open · dashed: declared by a Stack manager's model, recorded for nobody</span>
      </div>
    </div>
  );
}
