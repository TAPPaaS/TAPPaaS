// licenceview.ts — the Licence page's words for what licence-manager show says
// (pure, so the unit suite reads it).

export interface Product { product: string; module: string; state: "active" | "grace"; paidUntil: string }
export interface Installed { name: string; module: string; version: string | null; licensed: boolean }
export interface LicenceDoc {
  registered: boolean;
  name: string | null;
  fingerprint: string | null;
  state: "not-registered" | "pending" | "no-licence" | "licensed" | "expired" | "revoked";
  revoked: { reason: string; at: string } | null;
  licence: { issued: string; validUntil: string; expired: boolean; line: string; products: Product[] } | null;
  licenceProblem: string | null;
  installed: Installed[];
  unlicensed: string[];
  lastCall: { at: string; call: string; ok: boolean; result: string } | null;
  lastSuccess: string | null;
}

// The licence's date is each subscription's paid-until. The licence's own
// validUntil (21 days from signing) is only when the signed copy must be
// renewed: a detail line, never the headline.
export function licenceSummary(products: Product[]): { level: "pass" | "warn"; badge: string; text: string } {
  if (!products.length) return { level: "pass", badge: "licensed", text: "Licensed, no paid module yet" };
  const grace = products.filter((p) => p.state === "grace");
  if (grace.length === 1) return { level: "warn", badge: "grace", text: `Licensed: ${grace[0].module} is in grace, paid until ${grace[0].paidUntil}. Renew the subscription.` };
  if (grace.length) return { level: "warn", badge: "grace", text: `Licensed: ${grace.length} of ${products.length} subscriptions in grace. Renew them.` };
  const dates = [...new Set(products.map((p) => p.paidUntil))].sort();
  return { level: "pass", badge: "licensed", text: dates.length === 1 ? `Licensed, paid until ${dates[0]}` : `Licensed: ${products.length} subscriptions, paid until ${dates[0]} or later` };
}

// The signed copy's renewal, in a detail line.
export function renewalLine(l: { issued: string; validUntil: string; expired: boolean }): string {
  return l.expired
    ? `Signed copy not renewed since ${l.issued.slice(0, 10)}; it was needed again by ${l.validUntil.slice(0, 10)}`
    : `Signed copy renewed nightly, last on ${l.issued.slice(0, 10)}; needed again by ${l.validUntil.slice(0, 10)}, works offline until then`;
}

// The state in the operator's words, and its level.
export function licenceHeadline(d: LicenceDoc): { level: "pass" | "warn" | "fail" | "skip"; badge: string; text: string } {
  switch (d.state) {
    case "licensed":
      return licenceSummary(d.licence?.products ?? []);
    case "expired":
      return { level: "warn", badge: "not renewed", text: `The licence has not been renewed since ${d.licence?.issued.slice(0, 10) ?? "?"} (no contact with TAPPaaS): paid modules cannot be installed until a sync reaches TAPPaaS. Updates go on.` };
    case "revoked":
      return { level: "fail", badge: "revoked", text: `This site's key is revoked${d.revoked ? `: ${d.revoked.reason}` : ""}. Paid modules keep running at their version, without updates.` };
    case "pending":
      return { level: "warn", badge: "pending", text: `Registered as ${d.name ?? "?"}, waiting for TAPPaaS to attach the site` };
    case "no-licence":
      return { level: "warn", badge: "no licence", text: d.licenceProblem ? `The licence held cannot be used: ${d.licenceProblem}` : "Registered; no licence yet" };
    default:
      return { level: "skip", badge: "not registered", text: "This site is not registered: only free modules can be installed" };
  }
}

