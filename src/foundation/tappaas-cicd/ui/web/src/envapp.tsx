// envapp.tsx — the Environment Console's pages (ADR-054 D7): the same web app,
// shown when the server answers GET /environment (envserver.ts), which only an
// Environment Console does. Built around relations (design: the Environment
// Console by relations): Model, the Stacks' kinds as a graph (envstacks.tsx)
// and the objects themselves as one (envcmdbmapview.tsx); Users,
// Modules and the lists the Stack managers declare, ways into the graph of
// objects, each operation on the object it changes (envobjects.tsx), a
// module's own page (envmodule.tsx);
// Wizards, the guided sequences the Stack managers declare (envwizards.tsx);
// Health, every module at a glance (envhealth.tsx); and Activity, the jobs.
// Every change runs through the shared operate components: a preview first,
// then apply. Nothing of the site.

import { EnvWizards } from "./envwizards";
import { useEffect } from "react";
import { useRead } from "./api";
import { EnvGraph } from "./envcmdbgraph";
import { EnvDoc, EnvModel, envMenu, envRoute, jobsWords, listPages, objectPath, pageOf } from "./envmodel";
import { EnvCmdbMap } from "./envcmdbmapview";
import { EnvHealth } from "./envhealth";
import { EnvModule } from "./envmodule";
import { EnvObjects } from "./envobjects";
import { EnvStacks } from "./envstacks";
import { JobList } from "./jobs";
import { JobSummary, Me } from "./types";
import { Link, MeContext, ReadState, Section, replacePath, since, usePath } from "./ui";

export type { EnvDoc, EnvManager } from "./envmodel";

export function EnvActivity() {
  const a = useRead<{ jobs: JobSummary[] }>("activity", 15_000);
  const jobs = a.env?.data?.jobs ?? [];
  return (
    <div className="page">
      <div className="page-head">
        <h1>Activity</h1>
        <span className="muted">what was run in this environment · read {since(a.env?.at)}</span>
      </div>
      <ReadState env={a.env} failure={a.failure} what="activity" />
      <Section title="Jobs" aside={jobsWords(jobs.length)}>
        <JobList jobs={jobs.slice(0, 100)} empty="Nothing has been run in this environment yet." />
      </Section>
    </div>
  );
}

// The old browser's link to an object: to its graph, on the page its kind is shown on.
function ToObject({ id }: { id: string }) {
  const g = useRead<EnvGraph>("cmdb/graph", 60_000);
  const m = useRead<EnvModel>("cmdb/model", 120_000);
  const o = g.env?.data?.objects.find((x) => x.id === id);
  const ready = g.env?.data && m.env?.data;
  useEffect(() => {
    if (ready) replacePath(o ? objectPath(pageOf(o.class, m.env!.data!.declared, listPages(m.env!.data!)), id) : "/users");
  }, [ready, o, id, m.env]);
  return (
    <div className="page">
      <ReadState env={g.env} failure={g.failure} what="the Environment CMDB" />
    </div>
  );
}

function Redirect({ to }: { to: string }) {
  useEffect(() => replacePath(to), [to]);
  return null;
}

function active(path: string, to: string): boolean {
  // Model is "/", and its tabs' pages under /model.
  return to === "/" ? path === "/" || path === "/model" || path.startsWith("/model/") : path === to || path.startsWith(`${to}/`);
}

export function EnvApp({ env }: { env: EnvDoc }) {
  const path = usePath();
  const me = useRead<Me>("me", 300_000).env?.data ?? null;
  // The menu holds the lists the Stack managers declare.
  const model = useRead<EnvModel>("cmdb/model", 120_000).env?.data ?? null;
  const r = envRoute(path);
  const page =
    r.page === "stacks" ? (
      <EnvStacks />
    ) : r.page === "cmdbmap" ? (
      <EnvCmdbMap />
    ) : r.page === "users" || r.page === "modules" ? (
      <EnvObjects page={r.page} id={r.id} />
    ) : r.page === "list" ? (
      <EnvObjects key={r.at} page={r.at} id={r.id} />
    ) : r.page === "module" ? (
      <EnvModule name={r.name} />
    ) : r.page === "health" ? (
      <EnvHealth />
    ) : r.page === "wizards" || r.page === "wizard" ? (
      <EnvWizards open={r.page === "wizard" ? r.path : null} />
    ) : r.page === "activity" ? (
      <EnvActivity />
    ) : r.page === "browse" ? (
      <ToObject id={r.id} />
    ) : r.page === "cmdb" ? (
      <Redirect to="/" />
    ) : (
      <div className="page">
        <h1>Not found</h1>
        <p className="muted">No such page.</p>
      </div>
    );
  return (
    <MeContext.Provider value={me}>
      <div className="shell">
        <nav className="nav nav-wrap">
          <div className="brand">
            <span className="brand-name">TAPPaaS Environment:</span>
            <div className="brand-site">{env.name}</div>
          </div>
          <ul>
            {envMenu(model).map((n, i) =>
              n.kind === "heading" ? (
                <li key={`h:${i}`} className="nav-group">
                  {n.label}
                </li>
              ) : (
                <li key={n.to}>
                  <Link to={n.to} className={active(path, n.to) ? "nav-item nav-active" : "nav-item"}>
                    {n.label}
                  </Link>
                </li>
              ),
            )}
          </ul>
          <div className="nav-foot">
            <div className="nav-user" title={me ? `via ${me.via}${me.groups.length ? ` · ${me.groups.join(", ")}` : ""}` : ""}>
              {me ? `${me.user ?? "local"} · ${me.role === "installer" ? "administrator" : "read only"}` : "…"}
            </div>
            <div>Environment Console {env.version}</div>
          </div>
        </nav>
        <div className="main">{page}</div>
      </div>
    </MeContext.Provider>
  );
}
