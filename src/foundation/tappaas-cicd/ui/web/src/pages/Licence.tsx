// Licence — what this site's licence from TAPPaaS says: the subscriptions and
// their state, the paid modules installed (one the licence leaves out keeps
// running at its version, without updates), the site's name and key, and the
// last call home. One button gets the licence and moves the repositories
// TAPPaaS controls onto it (licence-manager subscribe); Sync now only syncs.
// The page itself never calls home and never shows a token.

import { useRead } from "../api";
import { OperateButton } from "../operate";
import { Step } from "../stepform";
import { LicenceDoc, licenceHeadline } from "../licenceview";
import { Badge, ReadState, Section, Tag, since, when } from "../ui";

const SYNC: Step = { title: "Sync with TAPPaaS", bin: "licence-manager", verb: "sync", hide: ["--nightly"], labels: { "--no-repositories": "leave the site's repositories as they are" }, descriptions: { "--no-repositories": "" } };
// Registers the site if it is not, syncs, and moves TAPPaaS's own repositories
// onto what the licence gives. The preview lists what moves where and what stays.
function subscribeStep(registered: boolean): Step {
  return {
    title: "Get the licence and move the repositories onto it",
    bin: "licence-manager",
    verb: "subscribe",
    hide: registered ? ["--name"] : [],
    labels: { "--name": "site name" },
    placeholders: { "--name": "only if this site's own name is refused" },
    descriptions: { "--name": "Leave it empty to use this site's own name. Lower-case letters, digits and dashes; a name another site holds is refused." },
    note: "Only the repositories TAPPaaS controls move: TAPPaaS itself, to the line the licence gives, and TAPPaaS's other repositories on Codeberg, to the TAPPaaS forge. Your own repositories stay as they are.",
    button: "Get licence and move",
    failed: "The licence was not taken in full",
  };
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
        To get these services, buy a licence and register it here. Details on the licence, support models and add-on capabilities are at <a href="https://tappaas.org" target="_blank" rel="noreferrer">TAPPaaS.org</a>.
      </p>
      <p>Thank you for your support,<br />The TAPPaaS team</p>
    </div>
  );
}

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
          <Section title="This site" aside={d.registered ? <OperateButton label="Sync now" steps={[SYNC]} /> : undefined}>
            <p><Badge level={head.level}>{head.text}</Badge></p>
            {d.name ? <p>Name <b>{d.name}</b>{d.fingerprint ? <> · key <span className="mono small wrap">{d.fingerprint}</span></> : null}</p> : null}
            {d.state === "pending" ? <p className="muted">Send TAPPaaS the name or the key, with your order. Once TAPPaaS approves it, the nightly update moves the repositories.</p> : null}
            {d.licence ? <p className="muted">Line {d.licence.line} · issued {when(d.licence.issued)}; the nightly update renews it</p> : null}
            {!d.licence ? <WhyLicence /> : null}
            <div className="actions">
              <OperateButton label="Get licence and move repositories…" kind="primary" steps={() => [subscribeStep(!!d.registered)]} />
              <span className="muted small">gets the licence, then moves TAPPaaS onto what it gives; your own repositories stay</span>
            </div>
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
