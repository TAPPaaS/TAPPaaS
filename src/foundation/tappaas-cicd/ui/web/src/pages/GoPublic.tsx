// GoPublic.tsx — Day 1's "Make it public": the DNS provider form and the Go
// public dialog. The dialog names the domain and the environment, says what one
// Apply does, checks what has to be true first (GET /setup/public: the DNS
// provider saved for the domain, the domain's names in public DNS at the
// firewall's WAN address), shows the preview, and runs both steps: the setting
// (environment-manager modify --dns-mode wildcard, which has no dry run), then
// the reconcile that gets the certificate, as a job that previews again and
// applies only a clean preview.

import { useEffect, useRef, useState } from "react";
import { Read, post, useRead } from "../api";
import { acmeProvider } from "../acmeproviders";
import { CheckLine, GoPublicRead, OFFERED, OTHER, ProviderForm, applyWaits, dnsCheck, goPublicRuns, providerCheck, providerName, providerPost } from "../gopublic";
import { Command, JobOutput, JobStatusLine } from "../jobs";
import { useJobRun } from "../run";
import { Dot, Link, Tag, canOperate, useMe } from "../ui";
import { Wizard, jobLabel, jobLive } from "../wizard";
import { previewRefuses, runFailure } from "../wizards";

// What /setup/public answers, never on a timer: the step's form reads the saved
// provider only (dns false); the dialog also asks public DNS, as it opens.
export function useGoPublic(dns: boolean): Read<GoPublicRead> {
  return useRead<GoPublicRead>(dns ? "setup/public" : "setup/public?dns=no", 3_600_000);
}

const CLOUDFLARE_TOKENS = "https://dash.cloudflare.com/profile/api-tokens";

// ── the DNS provider form ─────────────────────────────────────────────

export function DnsProviderForm({ read, onSaved }: { read: Read<GoPublicRead>; onSaved: () => void }) {
  const me = useMe();
  const r = read.env?.data ?? null;
  const [f, setF] = useState<ProviderForm>({ choice: "", other: "", key: "", value: "" });
  const [msg, setMsg] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const known = f.choice === OTHER ? acmeProvider(f.other.trim()) : acmeProvider(f.choice);
  const out = providerPost(f);
  const touched = f.choice !== "" || f.value !== "";
  const save = async () => {
    setMsg(null);
    setError(null);
    setBusy(true);
    const res = await post<{ keys?: string[] }>("secrets/acme-dns", { provider: out.provider, keys: { [out.key]: f.value } });
    setBusy(false);
    if (!res.ok) return setError(res.error);
    setF({ choice: "", other: "", key: "", value: "" });
    setMsg(`Saved: ${known?.label ?? out.provider}, with ${(res.data?.keys ?? [out.key]).join(", ")}.`);
    onSaved();
  };
  return (
    <div className="secret">
      <h3>DNS provider</h3>
      <p className="small">
        The certificate is got through your DNS provider's API: Let's Encrypt asks for one TXT record under the domain, and the firewall writes it with a token you make at the provider. The token is kept by the site's certificate manager and never shown again.
      </p>
      <p className="small">
        {r?.provider ? (
          <><Dot level={r.provider.problem ? "fail" : "pass"} /> Saved: {providerName(r.provider)}{r.domain ? ` for ${r.domain}` : ""}, with {r.provider.keys.join(", ") || "no key"}.{r.provider.problem ? ` It cannot be used: ${r.provider.problem}.` : " Saving again replaces it."}</>
        ) : read.env || read.failure ? (
          <><Dot level="warn" /> Not saved yet.</>
        ) : (
          <span className="muted">Reading the saved provider…</span>
        )}
      </p>
      <div className="form">
        <label className="form-row">
          <span>DNS provider</span>
          <select value={f.choice} onChange={(e) => setF({ ...f, choice: e.target.value, key: "" })}>
            <option value="">choose…</option>
            {OFFERED.map((p) => <option key={p.type} value={p.type}>{p.label}</option>)}
            <option value={OTHER}>Another provider…</option>
          </select>
        </label>
        {f.choice === OTHER ? (
          <label className="form-row">
            <span>its name</span>
            <input type="text" autoComplete="off" placeholder="dns_…" value={f.other} onChange={(e) => setF({ ...f, other: e.target.value })} />
            <small className="muted">The firewall's certificate client names each DNS service dns_… (its list of DNS services shows them).</small>
          </label>
        ) : null}
        {f.choice && !known?.key ? (
          <label className="form-row">
            <span>the token's field</span>
            <input type="text" autoComplete="off" placeholder="dns_…" value={f.key} onChange={(e) => setF({ ...f, key: e.target.value })} />
            <small className="muted">The field the firewall's certificate client asks for this provider, named dns_…</small>
          </label>
        ) : null}
        <label className="form-row">
          <span>API token</span>
          <input type="password" autoComplete="off" value={f.value} onChange={(e) => setF({ ...f, value: e.target.value })} />
          {known?.type === "cloudflare" ? (
            <small className="muted">
              Make a custom token on <a href={CLOUDFLARE_TOKENS} target="_blank" rel="noreferrer noopener">Cloudflare's API tokens page ↗</a> with two permissions, Zone → Zone → Read and Zone → DNS → Edit, and under Zone Resources only this domain{r?.domain ? ` (${r.domain})` : ""}.
            </small>
          ) : known?.token ? (
            <small className="muted">Make {known.token}.</small>
          ) : null}
        </label>
      </div>
      {error ? <p className="readstate readstate-fail">It was not saved: {error}</p> : null}
      <div className="actions">
        <button className="btn btn-primary" disabled={busy || !!out.problem || !canOperate(me)} onClick={() => void save()}>{busy ? "Saving…" : "Save (never shown again)"}</button>
        {!canOperate(me) ? <span className="muted small">only an operator can do this</span> : out.problem ? <span className={`small ${touched ? "ff-error" : "muted"}`}>{out.problem}</span> : null}
        {msg ? <span className="small">{msg}</span> : null}
      </div>
    </div>
  );
}

// ── the dialog ────────────────────────────────────────────────────────

function Check({ line }: { line: CheckLine }) {
  return (
    <li>
      <Tag level={line.level} /> {line.text}
      {line.names?.length ? (
        <ul className="small mono">
          {line.names.map((n) => <li key={n}>{n}</li>)}
        </ul>
      ) : null}
    </li>
  );
}

function GoPublicDialog({ onClose }: { onClose: () => void }) {
  const me = useMe();
  const operator = canOperate(me);
  const read = useGoPublic(true);
  const r = read.env?.data ?? null;
  const env = r?.env ?? "";
  const domain = r?.domain ?? "";
  const runs = goPublicRuns(env, r?.dnsMode ?? null);
  const preview = useJobRun();
  const reconcile = useJobRun();
  const modify = useJobRun({ onDone: (ok) => ok && void reconcile.apply(runs.reconcile) });
  const asked = useRef(false);
  // The reconcile's preview, as the dialog opens: what it would do now.
  useEffect(() => {
    if (!r || !env || !operator || asked.current) return;
    asked.current = true;
    void preview.preview(runs.reconcile);
  }, [r, env, operator]);

  const pj = preview.job;
  const previewing = preview.live;
  const refused = !!pj && preview.finished && pj.state === "done" && previewRefuses(pj);
  const previewFailed = preview.error ?? (pj && preview.finished && pj.state !== "done" ? runFailure(pj) : null);
  const started = modify.id !== null || reconcile.id !== null;
  const waits = applyWaits(r, { operator, previewing, previewRefused: refused, previewFailed });
  const live = [modify.job, reconcile.job].filter((j) => j && jobLive(j)).map((j) => jobLabel(j!));
  const failed = (modify.finished && !modify.ok) || (reconcile.finished && !reconcile.ok);
  const apply = () => {
    if (runs.modify) void modify.apply(runs.modify);
    else void reconcile.apply(runs.reconcile);
  };
  const again = () => {
    modify.retry();
    reconcile.retry();
    asked.current = false;
    preview.retry();
    read.reload();
  };

  return (
    <Wizard title={domain ? `Go public: *.${domain}` : "Go public"} wide={false} onClose={onClose} running={live}>
      {read.failure || read.env?.error ? <p className="readstate readstate-fail">What has to be true first could not be read: {read.failure ?? read.env?.error}</p> : null}
      {!r ? <p className="muted">Reading the DNS provider and public DNS…</p> : !env || !domain ? (
        <p className="readstate readstate-warn">The default environment has no domain yet: the site's domain is set when the site is installed.</p>
      ) : (
        <>
          <p className="small">
            The names of <b>{env}</b> under <b>{domain}</b> get a certificate every browser and phone already trusts, so nobody has to import the site's own certificate authority. One Apply does it, in two steps:
          </p>
          <ol className="small">
            {runs.modify ? <li>{env} is set to use one wildcard certificate for {domain}. This only changes the environment's setting.</li> : <li className="muted">{env} is already set to use one wildcard certificate; Apply goes on with the certificate.</li>}
            <li>The firewall gets <span className="mono">*.{domain}</span> from Let's Encrypt through {r.provider ? providerName(r.provider) : "the saved DNS provider"}, and every route of {env} moves onto it. This takes a few minutes; the output follows here, and the job goes on if you close this.</li>
          </ol>

          <h3>Before it can go</h3>
          <ul className="small">
            <Check line={providerCheck(r)} />
            <Check line={dnsCheck(r)} />
          </ul>
          {!started ? (
            <div className="actions">
              <button className="btn btn-small" disabled={read.loading} onClick={() => read.reload()}>{read.loading ? "Checking…" : "Check again"}</button>
              <span className="muted small">after saving the provider or changing a DNS record</span>
            </div>
          ) : null}

          <h3>Preview</h3>
          {runs.modify ? <Command argv={runs.modify} label="apply runs" /> : null}
          <Command argv={[...runs.reconcile, "--apply"]} label={runs.modify ? "then" : "apply runs"} />
          <p className="muted small">
            {runs.modify
              ? `The setting has no dry run. Below is what reconcile would do now, before ${env}'s setting changes: the certificate is not in it yet. Apply saves the setting, previews again and goes on only if that preview is clean.`
              : "What reconcile will do. Apply previews again and goes on only if that preview is clean."}
          </p>
          {preview.error ? <p className="readstate readstate-fail">The preview was not started: {preview.error}</p> : null}
          {pj ? (
            <div className="jobview">
              <JobStatusLine job={pj} label="preview" {...(preview.finished && pj.state === "done" && !refused && pj.exit === 2 ? { level: "pass", state: "changes pending" } : {})} />
              {pj.refused ? <p className="readstate readstate-fail">{pj.refused}</p> : null}
              <JobOutput job={pj} live={preview.live} fold={started ? "closed" : "open"} />
            </div>
          ) : operator ? <p className="muted small">starting the preview…</p> : null}
          {refused ? <p className="readstate readstate-warn">The preview refuses this change (exit {pj!.exit}): nothing can be applied until what it says is fixed.</p> : null}

          {!started || (failed && !modify.live && !reconcile.live) ? (
            <>
              {modify.error || reconcile.error ? <p className="readstate readstate-fail">It was not started: {modify.error ?? reconcile.error}</p> : null}
              {!started ? (
                <div className="actions">
                  <button className="btn btn-primary" disabled={!!waits || modify.state === "starting"} onClick={apply}>{modify.state === "starting" || reconcile.state === "starting" ? "Starting…" : "Apply"}</button>
                  {waits ? <span className="muted small">{waits}</span> : null}
                </div>
              ) : null}
            </>
          ) : null}

          {modify.job ? (
            <div className="jobview">
              <JobStatusLine job={modify.job} label={`1 · ${env} set to the wildcard`} />
              {modify.finished && !modify.ok ? <p className="readstate readstate-fail">The setting was not changed: {runFailure(modify.job)}. Nothing else ran.</p> : null}
              <JobOutput job={modify.job} fold={modify.finished && !modify.ok ? "tail" : "closed"} tail={8} />
            </div>
          ) : null}
          {reconcile.job ? (
            <div className="jobview">
              <JobStatusLine job={reconcile.job} label={`2 · *.${domain} from Let's Encrypt, the routes moved`} />
              {reconcile.finished && !reconcile.ok ? (
                <p className="readstate readstate-fail">
                  The certificate was not got: {runFailure(reconcile.job)}. {runs.modify || modify.ok ? `${env} is set to the wildcard already; Try again runs only this step.` : "Try again runs this step again."}
                </p>
              ) : null}
              <JobOutput job={reconcile.job} fold={reconcile.finished && !reconcile.ok ? "tail" : "open"} tail={8} />
            </div>
          ) : null}
          {failed && !modify.live && !reconcile.live ? (
            <div className="actions">
              <button className="btn btn-primary" onClick={again}>Try again</button>
              <span className="muted small">checks and previews again first</span>
            </div>
          ) : null}
          {reconcile.ok ? (
            <>
              <p className="small"><Tag level="pass" /> Done: every route of {env} serves <span className="mono">*.{domain}</span>, which devices trust without the site's certificate authority.</p>
              <p className="muted small">Recorded in <Link to="/activity">Activity</Link> with this output.</p>
            </>
          ) : null}
        </>
      )}
    </Wizard>
  );
}

// The step's button. Closing re-reads the page (the step turns done).
export function GoPublicButton({ disabled, hint, onClosed }: { disabled?: boolean; hint?: string; onClosed: () => void }) {
  const [open, setOpen] = useState(false);
  if (!canOperate(useMe())) return null;
  return (
    <>
      <button className="btn btn-primary" disabled={disabled} title={hint} onClick={() => setOpen(true)}>Go public with the wildcard…</button>
      {open ? <GoPublicDialog onClose={() => { setOpen(false); onClosed(); }} /> : null}
    </>
  );
}
