// Licence — what this site's licence from TAPPaaS says: the subscriptions and
// their state, the paid modules installed (one the licence leaves out keeps
// running at its version, without updates), the site's name and key, and the
// last call home. Sync now and Register… run licence-manager; the page itself
// never calls home and never shows a token.

import { useRead } from "../api";
import { OperateButton } from "../operate";
import { Step } from "../stepform";
import { LicenceDoc, licenceHeadline } from "../licenceview";
import { Badge, ReadState, Section, Tag, since, when } from "../ui";

const SYNC: Step = { title: "Sync with TAPPaaS", bin: "licence-manager", verb: "sync", hide: ["--nightly"], labels: { "--no-repositories": "leave the site's repositories as they are" }, descriptions: { "--no-repositories": "" } };
const REGISTER: Step = { title: "Register this site with TAPPaaS", bin: "licence-manager", verb: "register", labels: { "--name": "site name" }, placeholders: { "--name": "the name TAPPaaS knows this site by" }, descriptions: { "--name": "Lower-case letters, digits and dashes. A name another site holds is refused." } };

export function Licence() {
  const r = useRead<LicenceDoc | null>("licence", 300_000);
  const d = r.env?.data ?? null;
  const head = d ? licenceHeadline(d) : null;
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
          <Section title="This site" aside={d.registered ? <OperateButton label="Sync now" steps={[SYNC]} /> : <OperateButton label="Register…" kind="primary" steps={[REGISTER]} />}>
            <p><Badge level={head.level}>{head.text}</Badge></p>
            {d.name ? <p>Name <b>{d.name}</b>{d.fingerprint ? <> · key <span className="mono small wrap">{d.fingerprint}</span></> : null}</p> : null}
            {d.state === "pending" ? <p className="muted">Send TAPPaaS the name or the key, with your order.</p> : null}
            {d.licence ? <p className="muted">Line {d.licence.line} · issued {when(d.licence.issued)}; the nightly update renews it</p> : null}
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
