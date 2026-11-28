// envhealth.tsx — the Environment Console's Health page (design: the
// Environment Console by relations, §10): is anything wrong, anywhere in this
// environment? At the top, how many modules need a look, in words, and when it
// was read; then the modules with something open, worst first, each with what
// is open on it (the site's conditions, or its checks' findings) drawn with the
// module page's own lines; then the modules with nothing open, in one short
// list. A module's name opens its page. When the site cannot be asked, the page
// says so and shows each module's health as this environment last recorded it.

import { useRead } from "./api";
import { EnvHealthDoc, EnvHealthModule, backupWords, healthLists, healthSentence, healthWords, openItems, runWords, standingOf } from "./envhealthmodel";
import { detailsPath } from "./envmodel";
import { ConditionLine, FindingLine } from "./pages/ModulePage";
import { Dot, Level, Link, ReadState, Section, since, when } from "./ui";

const DOT: Record<ReturnType<typeof standingOf>, Level> = { failing: "fail", stopped: "fail", warning: "warn", acknowledged: "ack", fine: "pass", unknown: "skip" };

function ModuleRow({ m, recorded }: { m: EnvHealthModule; recorded: boolean }) {
  const items = openItems(m);
  return (
    <li>
      <div className="env-health-head">
        <Dot level={DOT[standingOf(m)]} title={healthWords(m)} />
        <Link to={detailsPath(m.name)}>
          <b>{m.name}</b>
        </Link>
        <span className="muted">
          {runWords(m.running)} · {healthWords(m)} · {backupWords(m.backup)}
          {recorded ? ` · recorded ${m.recordedAt ? when(m.recordedAt) : "at a time not known"}` : ""}
        </span>
      </div>
      {items.length ? (
        <ul className="attention">
          {items.map((o, n) => (o.kind === "condition" ? <ConditionLine key={n} i={o.issue} /> : <FindingLine key={n} f={o.finding} />))}
        </ul>
      ) : (
        <p className="muted small">{recorded ? "What is open on it cannot be read while the site cannot be asked." : "The site says nothing more of it."}</p>
      )}
    </li>
  );
}

export function EnvHealth() {
  const r = useRead<EnvHealthDoc>("health", 30_000);
  const doc = r.env?.data ?? null;
  const recorded = doc?.source === "recorded";
  const { open, quiet } = healthLists(doc?.modules ?? []);
  return (
    <div className="page">
      <div className="page-head">
        <h1>Health</h1>
        <span className="muted">every module of this environment{doc ? (recorded ? " · as last recorded here" : ` · read ${since(doc.at)}`) : ""}</span>
      </div>
      <ReadState env={r.env} failure={r.failure} what="the health of this environment's modules" />
      {doc && recorded ? (
        <div className="readstate readstate-warn" role="status">
          {doc.siteError} Shown instead: each module's health as this environment last recorded it.
        </div>
      ) : doc?.siteError ? (
        <div className="readstate readstate-warn" role="status">
          As the site said at {since(doc.at)}; the last read failed: {doc.siteError}
        </div>
      ) : null}
      {doc ? (
        <>
          <p className="env-health-sum">{recorded ? `As last recorded: ${healthSentence(doc.modules).replace(/^./, (c) => c.toLowerCase())}` : healthSentence(doc.modules)}</p>
          {open.length ? (
            <Section title={recorded ? "Needs a look, as last recorded" : "What is open"}>
              <ul className="env-health">
                {open.map((m) => (
                  <ModuleRow key={m.name} m={m} recorded={recorded} />
                ))}
              </ul>
            </Section>
          ) : null}
          {quiet.length ? (
            <Section title={recorded ? "Nothing wrong, as last recorded" : "Nothing open"}>
              <ul className="env-chips">
                {quiet.map((m) => (
                  <li key={m.name}>
                    <Dot level={DOT[standingOf(m)]} title={healthWords(m)} /> <Link to={detailsPath(m.name)}>{m.name}</Link>
                    {standingOf(m) === "unknown" ? <span className="muted small"> health not known</span> : null}
                  </li>
                ))}
              </ul>
            </Section>
          ) : null}
        </>
      ) : null}
    </div>
  );
}
