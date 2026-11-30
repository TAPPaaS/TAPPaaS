// envmodule.tsx — a module's page in the Environment Console (design: the
// Environment Console by relations, §4 and §8): the site console's module page
// where the site tells (through the foundation-manager: its head and badges;
// Overview's Health, its own sections, About; Performance), drawn by the site
// page's own components, then what the Environment knows itself: the module's
// record in the Environment CMDB, the graph, the managers' last sweep and the
// Environment's jobs. Overview (the site's panes, no Operate; what it holds and
// who may use it), Performance, Operate (every operation the Stack managers
// offer on it), Drift (what the Stacks' rules found on it and its parts, and
// what the last sweep found different) and Activity.
// When the site cannot be asked, the Overview says so and shows the module's
// record in the Environment CMDB instead.

import { ModuleFindings } from "./envfindings";
import { useState } from "react";
import { Read, useRead } from "./api";
import { EnvGraph, objectLabel } from "./envcmdbgraph";
import { EnvModel, EnvSweep, GROUP, MODULE, accessWords, attributeRows, classLabel, driftItemLine, driftOfModule, holdingsOf, jobsOfModule, objectPath, operationsOn, pageOf, plural, related } from "./envmodel";
import { Operations } from "./envoperate";
import { JobList } from "./jobs";
import { CiRecord, JobSummary, ModuleDetail, ModuleSection as ModuleSectionDoc } from "./types";
import { ModuleHead, ModuleOverview, ModulePerformance, SectionsPending } from "./pages/ModulePage";
import { Badge, Dot, KV, Link, ReadState, Section, levelOf, since, when } from "./ui";

const TABS = ["Overview", "Performance", "Operate", "Drift", "Activity"] as const;
type TabName = (typeof TABS)[number];

// The module's record in the Environment CMDB: what the page shows when the
// site cannot tell.
function RecordState({ id, g, model }: { id: string; g: EnvGraph; model: EnvModel | null }) {
  const rec = useRead<CiRecord>(`cmdb/ci/${encodeURIComponent(id)}`, 60_000);
  const mod = g.objects.find((o) => o.id === id)!;
  const cls = model?.classes.find((c) => c.name === MODULE);
  const events = rec.env?.data?.events ?? [];
  return (
    <Section title="State" aside={`read ${since(rec.env?.at)}`}>
      <KV rows={attributeRows(cls, mod).map((r) => [r.label, r.value] as [string, string])} />
      <h3>What the checks found</h3>
      <ReadState env={rec.env} failure={rec.failure} what={`the record of ${mod.name}`} />
      {rec.env?.data && events.length === 0 ? <p className="muted small">Nothing open.</p> : null}
      <ul className="plain">
        {events.map((e, i) => (
          <li key={i}>
            <Badge level={levelOf(e.status)}>{e.status}</Badge> {e.type}
            {e.message ? `: ${e.message}` : ""} <span className="muted small">{e.since ? `since ${when(e.since)}` : ""}</span>
          </li>
        ))}
      </ul>
    </Section>
  );
}

type SiteReads = { detail: Read<ModuleDetail>; sections: Read<ModuleSectionDoc[]> };

function Overview({ id, g, model, site }: { id: string; g: EnvGraph; model: EnvModel | null; site: SiteReads }) {
  const mod = g.objects.find((o) => o.id === id)!;
  const d = site.detail.env?.data ?? null;
  const holds = holdingsOf(g, id);
  const groups = related(g, id, "may-use", "in").filter((o) => o.class === GROUP);
  const needs = related(g, id, "depends-on", "out");
  const neededBy = related(g, id, "depends-on", "in");
  const members = (gid: string): number => related(g, gid, "member-of", "in").length;
  return (
    <>
      {d ? (
        <>
          <SectionsPending sections={site.sections} kind={d.summary.kind} />
          <ModuleOverview d={d} sections={site.sections} inEnvironment />
        </>
      ) : (
        <>
          <ReadState env={site.detail.env} failure={site.detail.failure} what={`what the site knows of ${mod.name}`} />
          {site.detail.failure || site.detail.env?.error ? <p className="muted">Shown instead: {mod.name} as this environment's own records have it.</p> : null}
          <RecordState id={id} g={g} model={model} />
        </>
      )}
      <Section title="What it holds">
        {holds.length === 0 ? <p className="muted">No Stack manager records anything in {mod.name}.</p> : null}
        {holds.map((h) => (
          <div key={h.cls}>
            <h3>
              {plural(classLabel(model, h.cls))} <span className="muted small">{h.objects.length}</span>
            </h3>
            <ul className="env-chips">
              {h.objects.map((o) => (
                <li key={o.id} className={o.placeholder ? "ht-dim" : undefined}>
                  <Link to={objectPath(model ? pageOf(o.class, model.declared) : "modules", o.id)}>{objectLabel(o)}</Link>
                </li>
              ))}
            </ul>
          </div>
        ))}
      </Section>
      <Section title="Who may use it">
        <p>{accessWords(mod.attributes.access, groups.length)}{groups.length && mod.attributes.access === "groups" ? ":" : "."}</p>
        {groups.length ? (
          <ul className="env-chips">
            {groups.map((o) => (
              <li key={o.id}>
                <Link to={objectPath("users", o.id)}>{objectLabel(o)}</Link> <span className="muted small">{members(o.id)} member{members(o.id) === 1 ? "" : "s"}</span>
              </li>
            ))}
          </ul>
        ) : null}
      </Section>
      {needs.length || neededBy.length ? (
        <Section title="What it needs">
          <KV
            rows={[
              ["needs", needs.length ? needs.map((o) => objectLabel(o)).join(", ") : "nothing of this environment"],
              ["needed by", neededBy.length ? neededBy.map((o) => objectLabel(o)).join(", ") : "nothing of this environment"],
            ]}
          />
        </Section>
      ) : null}
    </>
  );
}

function Operate({ id, g, model }: { id: string; g: EnvGraph; model: EnvModel | null }) {
  const mod = g.objects.find((o) => o.id === id)!;
  const groups = model ? operationsOn(model.operations, mod) : [];
  return (
    <>
      {model && groups.length === 0 ? (
        <Section title="Operate">
          <p className="muted">No Stack manager offers anything on {mod.name}.</p>
        </Section>
      ) : null}
      <Operations groups={groups} object={mod} g={g} model={model} wrap={(manager, body) => <Section title={manager}>{body}</Section>} />
    </>
  );
}

function Drift({ name }: { name: string }) {
  const s = useRead<EnvSweep>("cmdb/sweep", 60_000);
  const found = driftOfModule(s.env?.data, name);
  return (
    <Section title="Drift — what the Stack managers' last sweep found different from what is wanted" aside={s.env?.data?.ended ? `swept ${when(s.env.data.ended)}` : undefined}>
      <ReadState env={s.env} failure={s.failure} what="the last sweep" />
      {s.env?.data && !s.env.data.ended ? <p className="muted">No sweep has run yet. It runs every night, and right after a Stack manager is installed.</p> : null}
      {s.env?.data?.ended && found.length === 0 ? (
        <p>
          <Badge level="pass">none</Badge> <span className="muted">no Stack manager found {name} different from what is wanted.</span>
        </p>
      ) : null}
      {found.map((m) => (
        <div key={m.component}>
          <h3>
            {m.component} <span className="muted small">{m.time ? since(m.time) : ""}</span>
          </h3>
          <ul className="plain">
            {m.items.map((i, n) => (
              <li key={n}>{driftItemLine(i)}</li>
            ))}
          </ul>
        </div>
      ))}
    </Section>
  );
}

function Activity({ id, g, model }: { id: string; g: EnvGraph; model: EnvModel | null }) {
  const a = useRead<{ jobs: JobSummary[] }>("activity", 15_000);
  const mod = g.objects.find((o) => o.id === id)!;
  const jobs = model ? jobsOfModule(a.env?.data?.jobs ?? [], g, model, id) : [];
  return (
    <Section title="Activity — the jobs of this environment on this module" aside={`read ${since(a.env?.at)}`}>
      <ReadState env={a.env} failure={a.failure} what="activity" />
      <JobList jobs={jobs.slice(0, 100)} empty={`No job has named ${mod.name} yet.`} />
    </Section>
  );
}

export function EnvModule({ name }: { name: string }) {
  const r = useRead<EnvGraph>("cmdb/graph", 60_000);
  const m = useRead<EnvModel>("cmdb/model", 120_000);
  const [tab, setTab] = useState<TabName>("Overview");
  const g = r.env?.data ?? null;
  const model = m.env?.data ?? null;
  const mod = g?.objects.find((o) => o.class === MODULE && o.name === name) ?? null;
  const a = mod?.attributes ?? {};
  // What the site knows of it, through the foundation-manager (envsite.ts).
  const site: SiteReads = {
    detail: useRead<ModuleDetail>(`modules/${encodeURIComponent(name)}`),
    sections: useRead<ModuleSectionDoc[]>(`modules/${encodeURIComponent(name)}/sections`),
  };
  const summary = site.detail.env?.data?.summary ?? null;
  return (
    <div className="page">
      <div className="page-head">
        <h1>{name}</h1>
        <span className="muted">
          <Link to="/modules">Modules</Link> › {mod ? <Link to={objectPath("modules", mod.id)}>{name} in the graph</Link> : name}
        </span>
      </div>
      <ReadState env={r.env} failure={r.failure} what="the Environment CMDB" />
      {g && !mod ? <p className="readstate readstate-warn">There is no module {name} in this environment.</p> : null}
      {mod && summary ? <ModuleHead m={summary} /> : null}
      {mod && !summary ? (
        <div className="module-head">
          <Dot level={levelOf(String(a.health ?? ""))} title={`health: ${String(a.health ?? "not reported")}`} />
          <span>{[a.running, a.kind, a.module && a.module !== name ? `a ${String(a.module)}` : null].filter((x) => x !== undefined && x !== null && x !== "").map(String).join(" · ") || "state not reported"}</span>
          {a.backup ? <Badge level={levelOf(String(a.backup))}>backup {String(a.backup)}</Badge> : null}
          <span className="muted">{a.stack ? `the ${String(a.stack)} stack` : ""}</span>
        </div>
      ) : null}
      <div className="tabs" role="tablist">
        {TABS.map((t) => (
          <button key={t} role="tab" aria-selected={tab === t} className={tab === t ? "tab tab-on" : "tab"} onClick={() => setTab(t)}>
            {t}
          </button>
        ))}
      </div>
      {g && mod && tab === "Overview" ? <Overview id={mod.id} g={g} model={model} site={site} /> : null}
      {mod && tab === "Performance" ? <ModulePerformance name={name} inEnvironment /> : null}
      {g && mod && tab === "Operate" ? <Operate id={mod.id} g={g} model={model} /> : null}
      {tab === "Drift" && g && mod ? <ModuleFindings name={name} ids={new Set([mod.id, ...g.relations.filter((x) => x.type === "part-of" && x.to === mod.id).map((x) => x.from)])} /> : null}
      {tab === "Drift" ? <Drift name={name} /> : null}
      {g && mod && tab === "Activity" ? <Activity id={mod.id} g={g} model={model} /> : null}
    </div>
  );
}
