// envapp.tsx — the Environment Console's pages (ADR-054 D7): the same web app,
// shown when the server answers GET /environment (envserver.ts), which only an
// Environment Console does. Two pages: the Stack managers installed in this
// environment with the verbs each declares, every one a flow of the shared
// operate components (a read runs at once, a change previews first), the
// Environment CMDB (envcmdb.tsx), and the jobs they ran. Nothing of the site.

import { useRead } from "./api";
import { EnvCmdb, EnvCmdbBrowse, EnvCmdbClass, browseOfPath, classOfPath } from "./envcmdb";
import { JobList } from "./jobs";
import { OperateButton } from "./operate";
import { JobSummary, Me, Manifest, ManifestVerb } from "./types";
import { Link, MeContext, ReadState, Section, since, usePath } from "./ui";

export interface EnvManager {
  component: string;
  role: "manager" | "controller";
  module: string;
  stack: string;
  version: string;
  repository: string | null;
  verbs: number;
}

export interface EnvDoc {
  name: string;
  version: string;
  scannedAt: string | null;
  managers: EnvManager[];
  errors: { component: string; error: string }[];
}

const NAV: { to: string; label: string }[] = [
  { to: "/", label: "Stack managers" },
  { to: "/cmdb", label: "CMDB" },
  { to: "/activity", label: "Activity" },
];

// What a manager's verb is called on its button, and what the row says it does.
export function verbLabel(v: ManifestVerb): string {
  return v.verb.charAt(0).toUpperCase() + v.verb.slice(1);
}

export function verbText(v: ManifestVerb): string {
  return v.note ?? v.details?.split("\n")[0] ?? v.usage;
}

function Verbs({ component, manifest }: { component: string; manifest: Manifest | undefined }) {
  if (!manifest) return <p className="muted">{component} has not said what it can do yet (its --help --json is still being read, or failed: see below).</p>;
  if (manifest.verbs.length === 0) return <p className="muted">{component} offers nothing to run.</p>;
  return (
    <ul className="stack-modules">
      {manifest.verbs.map((v) => (
        <li key={v.verb} className="stack-verb">
          <b className="stack-verb-name">{v.verb}</b>
          <span className="stack-verb-text">{verbText(v)}</span>
          <span className="muted">{v.effect === "write" ? (v.destructive ? "removes" : "changes") : "reads"}</span>
          <OperateButton label={verbLabel(v)} title={`${component}: ${v.verb}`} kind={v.destructive ? "danger" : undefined} steps={[{ title: `${component} ${v.verb}`, bin: component, verb: v.verb }]} />
        </li>
      ))}
    </ul>
  );
}

export function StackManagers() {
  const e = useRead<EnvDoc>("environment", 30_000);
  const m = useRead<{ manifests: Manifest[] }>("manifests", 60_000);
  const d = e.env?.data;
  const byName = new Map((m.env?.data?.manifests ?? []).map((x) => [x.name, x]));
  return (
    <div className="page">
      <div className="page-head">
        <h1>Stack managers</h1>
        <span className="muted">what can be managed in this environment · read {since(e.env?.at ?? d?.scannedAt)}</span>
      </div>
      <ReadState env={e.env} failure={e.failure} what="the Stack managers" />
      {d && d.managers.length === 0 ? <p className="muted">No Stack managers are installed in this environment.</p> : null}
      {(d?.managers ?? []).map((x) => (
        <Section key={x.component} title={x.component} aside={`${x.stack} · ${x.version}${x.repository ? ` · ${x.repository}` : ""}`}>
          <Verbs component={x.component} manifest={byName.get(x.component)} />
        </Section>
      ))}
      {d && d.errors.length ? (
        <Section title="Could not be read">
          <ul>
            {d.errors.map((x, i) => (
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
      <Section title="Jobs" aside={`${jobs.length} job(s)`}>
        <JobList jobs={jobs.slice(0, 100)} empty="Nothing has been run in this environment yet." />
      </Section>
    </div>
  );
}

function active(path: string, to: string): boolean {
  return to === "/" ? path === "/" : path === to || path.startsWith(`${to}/`);
}

export function EnvApp({ env }: { env: EnvDoc }) {
  const path = usePath();
  const me = useRead<Me>("me", 300_000).env?.data ?? null;
  const browse = browseOfPath(path);
  const cls = browse ? null : classOfPath(path);
  const page = path === "/activity" ? <EnvActivity /> : path === "/" ? <StackManagers /> : path === "/cmdb" ? <EnvCmdb /> : browse ? <EnvCmdbBrowse id={browse.id} /> : cls ? <EnvCmdbClass cls={cls} /> : (
    <div className="page">
      <h1>Not found</h1>
      <p className="muted">No such page.</p>
    </div>
  );
  return (
    <MeContext.Provider value={me}>
      <div className="shell">
        <nav className="nav">
          <div className="brand">
            <span className="brand-name">TAPPaaS Environment:</span>
            <div className="brand-site">{env.name}</div>
          </div>
          <ul>
            {NAV.map((n) => (
              <li key={n.to}>
                <Link to={n.to} className={active(path, n.to) ? "nav-item nav-active" : "nav-item"}>
                  {n.label}
                </Link>
              </li>
            ))}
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
