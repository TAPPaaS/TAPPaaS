// envhealth.tsx — the Environment Console's Health page (design: the
// Environment Console by relations, §10): is anything wrong, anywhere in this
// environment? At the top, how many modules need a look and, apart, how many
// have known vulnerabilities, in words, and when it was read. A filter by kind
// of condition (the address carries it: /health?kind=upkeep). Then What is open:
// the modules with an open condition that is not a vulnerability score, worst
// first, each with those conditions (or its checks' findings) drawn with the
// module page's own lines; Known vulnerabilities: each module's open scores,
// critical first; Nothing open: the rest, in one short list. A module's name
// opens its page. When the site cannot be asked, the page says so and shows
// each module's health as this environment last recorded it. Before Nothing
// open, what the Stacks' rules found (envfindings.tsx).

import { ChangeEvent, useEffect, useState } from "react";
import { useRead } from "./api";
import { EnvHealthDoc, HealthRow, Standing, backupWords, healthSections, healthSentence, healthWords, kindLabel, kindOf, kindPath, kindsOpen, runWords, standingOf } from "./envhealthmodel";
import { detailsPath } from "./envmodel";
import { StackFindings } from "./envfindings";
import { CONDITION_TYPES } from "./healthwords";
import { ConditionLine, FindingLine } from "./pages/ModulePage";
import { Dot, Level, Link, ReadState, Section, navigate, since, when } from "./ui";

const DOT: Record<Standing, Level> = { failing: "fail", stopped: "fail", warning: "warn", acknowledged: "ack", fine: "pass", unknown: "skip" };

// The kind the address picks, followed as it changes (a pick, the back button).
function useKind(): string {
  const [kind, setKind] = useState(() => kindOf(window.location.search));
  useEffect(() => {
    const on = () => setKind(kindOf(window.location.search));
    window.addEventListener("popstate", on);
    return () => window.removeEventListener("popstate", on);
  }, []);
  return kind;
}

function Lines({ row }: { row: HealthRow }) {
  return (
    <ul className="attention">
      {row.items.map((o, n) => (o.kind === "condition" ? <ConditionLine key={n} i={o.issue} /> : <FindingLine key={n} f={o.finding} />))}
    </ul>
  );
}

// A module under What is open: its state, health (by what this section shows)
// and backup beside its name, then what is open on it.
function OpenRow({ row, recorded, kind }: { row: HealthRow; recorded: boolean; kind: string }) {
  const m = row.m;
  const health = healthWords(row.items, kind ? null : m);
  return (
    <li>
      <div className="env-health-head">
        <Dot level={DOT[row.standing]} title={health} />
        <Link to={detailsPath(m.name)}>
          <b>{m.name}</b>
        </Link>
        <span className="muted">
          {kind ? health : `${runWords(m.running)} · ${health} · ${backupWords(m.backup)}`}
          {recorded ? ` · recorded ${m.recordedAt ? when(m.recordedAt) : "at a time not known"}` : ""}
        </span>
      </div>
      {row.items.length ? <Lines row={row} /> : <p className="muted small">{recorded ? "What is open on it cannot be read while the site cannot be asked." : "The site says nothing more of it."}</p>}
      {row.vulnerabilities ? (
        <p className="muted small">
          Also has {row.vulnerabilities === 1 ? "a known vulnerability" : `${row.vulnerabilities} known vulnerabilities`}, listed below.
        </p>
      ) : null}
    </li>
  );
}

// A module under Known vulnerabilities: its name, then its scores.
function VulnerableRow({ row }: { row: HealthRow }) {
  return (
    <li>
      <div className="env-health-head">
        <Dot level={DOT[row.standing]} title={healthWords(row.items, null)} />
        <Link to={detailsPath(row.m.name)}>
          <b>{row.m.name}</b>
        </Link>
      </div>
      <Lines row={row} />
    </li>
  );
}

export function EnvHealth() {
  const r = useRead<EnvHealthDoc>("health", 30_000);
  const kind = useKind();
  const doc = r.env?.data ?? null;
  const recorded = doc?.source === "recorded";
  const modules = doc?.modules ?? [];
  const kinds = kindsOpen(modules, CONDITION_TYPES);
  // A kind the address names that is open nowhere (any more) still shows, with nothing under it.
  const offered = kind && !kinds.some((k) => k.kind === kind) ? [...kinds, { kind, modules: 0 }] : kinds;
  const { open, vulnerable, quiet } = healthSections(modules, kind);
  const pick = (e: ChangeEvent<HTMLSelectElement>) => navigate(kindPath(e.target.value));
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
          <p className="env-health-sum">{recorded ? `As last recorded: ${healthSentence(modules).replace(/^./, (c) => c.toLowerCase())}` : healthSentence(modules)}</p>
          {offered.length ? (
            <div className="toolbar">
              <select value={kind} onChange={pick} aria-label="kind of condition">
                <option value="">every kind</option>
                {offered.map((k) => (
                  <option key={k.kind} value={k.kind}>
                    {kindLabel(k)}
                  </option>
                ))}
              </select>
            </div>
          ) : null}
          {kind && open.length + vulnerable.length === 0 ? <p className="muted">No module has a condition of the kind {kind} open.</p> : null}
          {open.length ? (
            <Section title={recorded ? "Needs a look, as last recorded" : "What is open"}>
              <ul className="env-health">
                {open.map((row) => (
                  <OpenRow key={row.m.name} row={row} recorded={recorded} kind={kind} />
                ))}
              </ul>
            </Section>
          ) : null}
          {vulnerable.length ? (
            <Section title="Known vulnerabilities">
              <ul className="env-health">
                {vulnerable.map((row) => (
                  <VulnerableRow key={row.m.name} row={row} />
                ))}
              </ul>
            </Section>
          ) : null}
          <StackFindings />
          {quiet.length ? (
            <Section title={recorded ? "Nothing wrong, as last recorded" : "Nothing open"}>
              <ul className="env-chips">
                {quiet.map((m) => (
                  <li key={m.name}>
                    <Dot level={DOT[standingOf(m)]} title={healthWords([], m)} /> <Link to={detailsPath(m.name)}>{m.name}</Link>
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
