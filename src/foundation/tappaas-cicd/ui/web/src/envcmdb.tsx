// envcmdb.tsx — the Environment Console's CMDB pages (ADR-054 D13): what the
// Stack managers report the Environment's modules really hold. A generic
// viewer: the classes come from the managers' models, so no page knows one.
// The overview lists the classes by Stack and the managers' last sweep; a
// class's page lists its objects, and one opens in the site console's CI panel.

import { useState } from "react";
import { useRead } from "./api";
import { CiPanel } from "./pages/CiPanel";
import { Link, ReadState, Section, since, when } from "./ui";
import { EnvCmdbOverview, EnvObjectRow, EnvSweep, classOwner, classCounts, classPath, sweepLine } from "./envcmdbview";
export { classOfPath } from "./envcmdbview";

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
