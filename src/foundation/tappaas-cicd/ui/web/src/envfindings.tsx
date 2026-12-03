// envfindings.tsx — the Health page's Stacks section (ADR-055 D12): per Stack
// manager, worst first, each open finding: the object (opening it), the
// sentence, since when, its cause, and what to do; then the suggestions,
// folded. Acknowledge and Accept come with the rule settings.

import { useRead } from "./api";
import { FindingView, findingsOfModule, findingsSentence, fixWords, stackGroups } from "./envfindingsmodel";
import { Dot, Link, ReadState, Section, since, when } from "./ui";

export function FindingRow({ f }: { f: FindingView }) {
  const fixes = f.fixes.map(fixWords).filter(Boolean);
  return (
    <li>
      <div className="env-health-head">
        <Dot level={f.state === "unknown" ? "skip" : f.severity === "critical" ? "fail" : f.severity === "warning" ? "warn" : "pass"} title={f.title} />
        <Link to={`/cmdb/browse/${encodeURIComponent(f.object.id)}`}>
          <b>{f.object.label}</b>
        </Link>
        <span className="muted">
          {f.title} · since {when(f.since)}
          {f.state === "unknown" ? ` · not checked since ${when(f.notCheckedSince)}` : ""}
        </span>
      </div>
      <p className="small">{f.says}</p>
      {f.cause.line ? <p className="muted small">{f.cause.line}</p> : null}
      {fixes.length ? <p className="muted small">What to do: {fixes.join(" · ")}</p> : null}
    </li>
  );
}

export function StackFindings() {
  const r = useRead<FindingView[]>("cmdb/findings", 30_000);
  const fs = r.env?.data ?? null;
  if (!fs) return <ReadState env={r.env} failure={r.failure} what="what the Stacks' rules found" />;
  const groups = stackGroups(fs);
  return (
    <Section title="What the Stacks' rules found" aside={<span className="muted small">read {since(r.env?.at ?? null)}</span>}>
      <p className="env-health-sum">{findingsSentence(fs)}</p>
      {groups.map((g) => (
        <div key={g.owner}>
          {g.open.length ? (
            <>
              <h3>{g.owner}</h3>
              <ul className="env-health">
                {g.open.map((f) => (
                  <FindingRow key={`${f.object.id}|${f.rule}|${f.key ?? ""}`} f={f} />
                ))}
              </ul>
            </>
          ) : null}
          {g.suggestions.length ? (
            <details>
              <summary className="muted">
                {g.owner}: {g.suggestions.length === 1 ? "1 suggestion" : `${g.suggestions.length} suggestions`}
              </summary>
              <ul className="env-health">
                {g.suggestions.map((f) => (
                  <FindingRow key={`${f.object.id}|${f.rule}|${f.key ?? ""}`} f={f} />
                ))}
              </ul>
            </details>
          ) : null}
        </div>
      ))}
    </Section>
  );
}

/** The findings on a module and the objects kept in it (its module page). */
export function ModuleFindings({ id, relations, name }: { id: string; relations: { type: string; from: string; to: string }[]; name: string }) {
  const r = useRead<FindingView[]>("cmdb/findings", 30_000);
  const fs = findingsOfModule(r.env?.data ?? [], relations, id);
  return (
    <Section title="What the Stacks' rules found on it" aside={r.env?.at ? <span className="muted small">read {since(r.env.at)}</span> : undefined}>
      <ReadState env={r.env} failure={r.failure} what="what the Stacks' rules found" />
      {r.env?.data ? (
        fs.length ? (
          <>
            <p className="env-health-sum">{findingsSentence(fs)}</p>
            <ul className="env-health">
              {fs.map((f) => (
                <FindingRow key={`${f.object.id}|${f.rule}|${f.key ?? ""}`} f={f} />
              ))}
            </ul>
          </>
        ) : (
          <p className="muted">The Stacks' rules find nothing on {name} or what it holds.</p>
        )
      ) : null}
    </Section>
  );
}
