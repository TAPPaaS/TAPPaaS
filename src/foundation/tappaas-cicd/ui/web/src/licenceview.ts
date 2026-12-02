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

// The state in the operator's words, and its level.
export function licenceHeadline(d: LicenceDoc): { level: "pass" | "warn" | "fail" | "skip"; text: string } {
  switch (d.state) {
    case "licensed":
      return { level: "pass", text: `Licensed until ${d.licence?.validUntil.slice(0, 10) ?? "?"}` };
    case "expired":
      return { level: "warn", text: `The licence ran out on ${d.licence?.validUntil.slice(0, 10) ?? "?"}: paid modules cannot be installed until a sync reaches TAPPaaS. Updates go on.` };
    case "revoked":
      return { level: "fail", text: `This site's key is revoked${d.revoked ? `: ${d.revoked.reason}` : ""}. Paid modules keep running at their version, without updates.` };
    case "pending":
      return { level: "warn", text: `Registered as ${d.name ?? "?"}, waiting for TAPPaaS to attach the site` };
    case "no-licence":
      return { level: "warn", text: d.licenceProblem ? `The licence held cannot be used: ${d.licenceProblem}` : "Registered; no licence yet" };
    default:
      return { level: "skip", text: "This site is not registered: only free modules can be installed" };
  }
}

