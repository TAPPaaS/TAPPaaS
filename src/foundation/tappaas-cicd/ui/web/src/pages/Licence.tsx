// Licence — what this site's licence from TAPPaaS says: the subscriptions and
// their state, the paid modules installed (one the licence leaves out keeps
// running at its version, without updates), the site's name and key, and the
// last call home. A site without a licence asks for one in a short wizard: a
// site name checked with TAPPaaS, a contact e-mail, and Submit (licence-manager
// subscribe --apply, which registers; once TAPPaaS attaches the request, the
// nightly update brings the licence and moves the repositories). Sync now only
// syncs. The page itself never calls home and never shows a token.

import { useState } from "react";
import { get, useRead } from "../api";
import { JobOutput, JobStatusLine } from "../jobs";
import { OperateButton } from "../operate";
import { useJobRun } from "../run";
import { Step } from "../stepform";
import { AFTER_REQUEST, LicenceDoc, NameAnswer, emailProblem, licenceHeadline, nameCheckText, nameProblem, planMoves, renewalLine, requestSentText } from "../licenceview";
import { Badge, ReadState, Section, Tag, canOperate, since, useMe, when } from "../ui";
import { Wizard } from "../wizard";
import { runFailure } from "../wizards";

const SYNC: Step = { title: "Sync with TAPPaaS", bin: "licence-manager", verb: "sync", hide: ["--nightly"], labels: { "--no-repositories": "leave the site's repositories as they are" }, descriptions: { "--no-repositories": "" } };

// The request: a name TAPPaaS checks, a contact e-mail, Submit. Then the result
// in plain words, and what happens once TAPPaaS approves it.
function RequestWizard({ d, onClose }: { d: LicenceDoc; onClose: () => void }) {
  const me = useMe();
  const [name, setName] = useState((d.request?.name ?? d.name ?? "").toLowerCase());
  const [email, setEmail] = useState(d.request?.email ?? "");
  const [check, setCheck] = useState<{ name: string; answer: NameAnswer | null; error: string | null; busy: boolean } | null>(null);
  const [sentAs, setSentAs] = useState<string | null>(null);
  const run = useJobRun({ onDone: (ok) => ok && setSentAs(name) });
  const job = run.job;
  const nProblem = nameProblem(name);
  const eProblem = emailProblem(email.trim());
  const checked = check && check.name === name ? check : null;
  const taken = checked?.answer?.available === false;
  const doCheck = async () => {
    const n = name;
    setCheck({ name: n, answer: null, error: null, busy: true });
    try {
      const e = await get<NameAnswer>(`licence-name?name=${encodeURIComponent(n)}`, false);
      setCheck({ name: n, answer: e.data ?? null, error: e.data ? null : (e.error ?? "no answer"), busy: false });
    } catch (e) {
      setCheck({ name: n, answer: null, error: (e as Error).message, busy: false });
    }
  };
  const submit = () => void run.apply(["licence-manager", "subscribe", "--name", name, "--email", email.trim(), "--apply"]);
  const blocked = !canOperate(me) ? "you can look, not change" : nProblem ? "fix the site name" : taken ? "the name is taken: pick another" : eProblem ? "fix the e-mail address" : null;
  const ct = checked?.answer ? nameCheckText(checked.answer) : null;
  const moves = planMoves(d.plan);
  return (
    <Wizard title="Ask TAPPaaS for a licence" onClose={onClose} running={run.live ? ["Sending the licence request"] : []}>
      {sentAs ? (
        <>
          <p><Badge level="pass">sent</Badge> {requestSentText(sentAs)}</p>
          {moves.length ? (
            <>
              <h3>What happens once approved</h3>
              <ul className="small">{moves.map((m) => <li key={m}>{m}</li>)}</ul>
              <p className="muted small">Only the repositories TAPPaaS controls move. Your own repositories stay as they are.</p>
            </>
          ) : null}
          {job ? <JobOutput job={job} fold="closed" summary="What licence-manager printed" /> : null}
          <div className="actions"><button className="btn btn-primary" onClick={onClose}>Close</button></div>
        </>
      ) : (
        <>
          <p className="small">TAPPaaS needs a name for this site and a way to reach you. Submitting makes this site's key and sends TAPPaaS the request; nothing is paid here, and TAPPaaS gets back to you about the licence.</p>
          <div className="form">
            <label className="form-row">
              <span>site name *</span>
              <span className="name-check">
                <input value={name} disabled={run.live} onChange={(e) => setName(e.target.value.trim().toLowerCase())} aria-label="site name" />
                <button className="btn" type="button" disabled={!!nProblem || run.live || !!check?.busy} onClick={() => void doCheck()}>{check?.busy && check.name === name ? "Checking…" : "Check"}</button>
              </span>
              <small className="muted">
                {nProblem ? <span className="ff-error">{nProblem}. </span> : ct ? <><Badge level={ct.level}>{ct.badge}</Badge> {ct.text}. </> : checked?.error ? <span className="ff-error">The name could not be checked: {checked.error}. </span> : null}
                Unique among TAPPaaS sites, and kept for good. Lower-case letters, digits and dashes.
              </small>
            </label>
            <label className="form-row">
              <span>contact e-mail *</span>
              <input type="email" value={email} disabled={run.live} onChange={(e) => setEmail(e.target.value)} aria-label="contact e-mail" />
              <small className="muted">{email && eProblem ? <span className="ff-error">{eProblem}. </span> : null}Where TAPPaaS answers your request.</small>
            </label>
          </div>
          {job && run.finished && !run.ok ? <p className="readstate readstate-fail">The request was not sent: {runFailure(job)}.</p> : null}
          {run.error ? <p className="readstate readstate-fail">{run.error}</p> : null}
          {job && run.live ? <JobStatusLine job={job} label="Sending the licence request" /> : null}
          {job && !run.live && !run.ok ? <JobOutput job={job} fold="tail" tail={8} /> : null}
          <div className="actions">
            <button className="btn btn-primary" disabled={!!blocked || run.live} onClick={submit}>{run.live ? "Sending…" : "Submit licence request"}</button>
            {blocked && !run.live ? <span className="muted small">{blocked}</span> : null}
          </div>
        </>
      )}
    </Wizard>
  );
}

// Shown until the site holds a licence: what TAPPaaS is free for, and what a
// licence pays for. The TAPPaaS team's own words.
function WhyLicence() {
  return (
    <div>
      <p>
        TAPPaaS is a Free and Open Source project (FLOSS) under the <a href="https://www.mozilla.org/MPL/2.0/" target="_blank" rel="noreferrer">Mozilla Public License 2.0</a>. You can keep using this installation without paying us anything. We, the TAPPaaS organisation, are happy if you enjoy it or find it useful in your daily life.
      </p>
      <p>To keep up the work, we rely on revenue from a marketplace of add-on solutions, professional support, and fast delivery of security patches.</p>
      <p>
        To get these services, buy a licence and register it here. Details on the licence, support models and add-on capabilities are at <a href="https://tappaas.biz" target="_blank" rel="noreferrer">TAPPaaS.biz</a>.
      </p>
      <p>Thank you for your support,<br />The TAPPaaS team</p>
    </div>
  );
}

export function Licence() {
  const r = useRead<LicenceDoc | null>("licence", 300_000);
  const d = r.env?.data ?? null;
  const head = d ? licenceHeadline(d) : null;
  const [asking, setAsking] = useState(false);
  return (
    <div className="page">
      <div className="page-head">
        <h1>Licence</h1>
        <span className="muted">the paid modules this site may run · read {since(r.env?.at)}</span>
      </div>
      <ReadState env={r.env} failure={r.failure} what="the licence" />
      {r.env && !d && !r.env.refreshing && !r.env.error ? <div className="readstate">This mothership has no licence manager yet: update TAPPaaS.</div> : null}
      {d && head ? (
        <>
          <Section title="This site" aside={d.registered ? <OperateButton label="Sync now" steps={[SYNC]} /> : undefined}>
            <p><Badge level={head.level}>{head.badge}</Badge> {head.text}</p>
            {d.name ? <p>Name <b>{d.name}</b>{d.fingerprint ? <> · key <span className="mono small wrap">{d.fingerprint}</span></> : null}</p> : null}
            {d.state === "pending" ? <p className="muted">{AFTER_REQUEST}</p> : null}
            {d.state === "pending" && planMoves(d.plan).length ? (
              <div>
                <p className="small"><b>What happens once approved</b></p>
                <ul className="small">{planMoves(d.plan).map((m) => <li key={m}>{m}</li>)}</ul>
              </div>
            ) : null}
            {d.licence ? <p className="muted">Line {d.licence.line} · {renewalLine(d.licence)}</p> : null}
            {!d.licence ? <WhyLicence /> : null}
            {d.state === "not-registered" ? (
              <div className="actions">
                <button className="btn btn-primary" onClick={() => setAsking(true)}>Ask for a licence…</button>
                <span className="muted small">a site name and a contact e-mail; TAPPaaS gets back to you</span>
              </div>
            ) : null}
            {asking ? <RequestWizard d={d} onClose={() => setAsking(false)} /> : null}
          </Section>
          {d.licence ? (
            <Section title="Subscriptions" aside={`${d.licence.products.length} module(s)`}>
              <table className="table compact">
                <thead><tr><th>module</th><th>state</th><th>paid until</th></tr></thead>
                <tbody>
                  {d.licence.products.map((p) => (
                    <tr key={p.module}>
                      <td><b>{p.module}</b>{p.product !== p.module ? <span className="muted small"> · {p.product}</span> : null}</td>
                      <td className="wrap">{p.state === "grace" ? <><Badge level="warn">grace</Badge><span className="muted small">renew the subscription</span></> : <Badge level="pass">active</Badge>}</td>
                      <td className="nowrap">{p.paidUntil}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </Section>
          ) : null}
          {d.installed.length ? (
            <Section title="Paid modules installed" aside={d.unlicensed.length ? `${d.unlicensed.length} of ${d.installed.length} without a subscription` : undefined}>
              <table className="table compact">
                <tbody>
                  {d.installed.map((m) => (
                    <tr key={m.name}>
                      <td><b>{m.name}</b></td>
                      <td className="muted nowrap">{m.version ?? ""}</td>
                      <td className="wrap">{d.unlicensed.includes(m.name) ? <><Badge level="warn">no subscription</Badge><span className="muted small">keeps running at its version, without updates</span></> : m.licensed ? <Badge level="pass">licensed</Badge> : <span className="muted">no valid licence to check it against; updates go on</span>}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </Section>
          ) : null}
          <Section title="Calls home">
            {d.lastCall ? (
              <p>
                <Tag level={d.lastCall.ok ? "pass" : "fail"} /> {when(d.lastCall.at)} · {d.lastCall.call}: {d.lastCall.result}
                {!d.lastCall.ok && d.lastSuccess ? <span className="muted"> · last successful call {when(d.lastSuccess)}</span> : null}
              </p>
            ) : <p className="muted">No call home yet. A site that never registered never calls.</p>}
          </Section>
        </>
      ) : null}
    </div>
  );
}
