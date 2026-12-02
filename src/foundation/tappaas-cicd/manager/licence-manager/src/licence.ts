// licence.ts — what a licence says, and the rules the site applies to it.
//
//   valid      signed by one of home's keys, for this site's key, and not past
//              its valid-until (21 days from issue; the nightly sync renews it)
//   install    a paid module installs only when it is in a valid licence,
//              active or in grace — no licence, no install
//   update     refused only when a valid licence leaves the module out, or the
//              key is revoked: an expired licence (home out of reach) does not
//              stop updates while the forge and Artifact Keeper accept them
//   lapse      an installed module the licence leaves out keeps running at its
//              version; it is shown as unlicensed, and nothing is uninstalled

import { KeyObject } from "crypto";
import { openDoc } from "./sigs";

export interface Product {
  product: string;
  module: string;
  path: string | null;
  state: "active" | "grace";
  paidUntil: string;
  scope: { site: string };
}

export interface Repository {
  url: string;
  branch: string;
}

export interface Licence {
  v: number;
  type: "licence";
  site: string;
  key: string;
  issued: string;
  validUntil: string;
  line: string;
  products: Product[];
  repositories: Repository[];
  accounts: { forge?: string; "artifact-keeper"?: string };
}

export interface Revoked {
  v: number;
  type: "revoked";
  key: string;
  site: string;
  reason: string;
  at: string;
}

export type Opened = { ok: true; licence: Licence } | { ok: false; why: string };

export function openLicence(doc: unknown, trusted: Map<string, KeyObject>, myKey: string): Opened {
  if (!trusted.size) return { ok: false, why: "this release carries no key of home's to check a licence with" };
  const l = openDoc<Licence>(doc, trusted);
  if (!l) return { ok: false, why: "the licence is not signed by home" };
  if (l.type !== "licence" || l.v !== 1) return { ok: false, why: "not a licence" };
  if (l.key !== myKey) return { ok: false, why: "the licence is for another site key" };
  if (!Array.isArray(l.products) || !Array.isArray(l.repositories)) return { ok: false, why: "the licence cannot be read" };
  return { ok: true, licence: l };
}

export function openRevoked(doc: unknown, trusted: Map<string, KeyObject>, myKey: string): Revoked | null {
  const r = openDoc<Revoked>(doc, trusted);
  return r && r.type === "revoked" && r.key === myKey ? r : null;
}

export function expired(l: Licence, now = new Date()): boolean {
  return !(Date.parse(l.validUntil) > now.getTime());
}

export function stale(l: Licence | null, now = new Date()): boolean {
  return !l || now.getTime() - Date.parse(l.issued) > 86400_000;
}

export function productFor(l: Licence, module: string): Product | undefined {
  return l.products.find((p) => p.module === module || p.path === module || (p.path ?? "").endsWith(`/${module}`));
}

export interface Verdict {
  ok: boolean;
  message: string;
}

export interface Known {
  registered: boolean;
  licence: Licence | null; // verified, possibly expired
  revoked: Revoked | null;
}

export function checkInstall(k: Known, module: string, now = new Date()): Verdict {
  if (k.revoked) return { ok: false, message: `this site's key is revoked (${k.revoked.reason}): ${module} cannot be installed` };
  if (!k.registered) return { ok: false, message: `${module} is a paid module and this site has no licence: register it first (licence-manager register --name <site name>)` };
  if (!k.licence) return { ok: false, message: `${module} is a paid module and this site has no licence yet: once TAPPaaS has attached the site, run licence-manager sync` };
  if (expired(k.licence, now)) return { ok: false, message: `this site's licence ran out on ${k.licence.validUntil.slice(0, 10)} (no contact with home since ${k.licence.issued.slice(0, 10)}): ${module} cannot be installed until licence-manager sync reaches home` };
  const p = productFor(k.licence, module);
  if (!p) return { ok: false, message: `this site has no subscription for ${module}` };
  return { ok: true, message: `${module}: ${p.state}, paid until ${p.paidUntil}` };
}

export function checkUpdate(k: Known, module: string, now = new Date()): Verdict {
  if (k.revoked) return { ok: false, message: `this site's key is revoked (${k.revoked.reason}): ${module} is kept at its version` };
  if (k.licence && !expired(k.licence, now) && !productFor(k.licence, module)) return { ok: false, message: `this site has no subscription for ${module} any more: it keeps running at its version, without updates` };
  return { ok: true, message: k.licence && !expired(k.licence, now) ? `${module} is licensed` : `${module}: no valid licence to say otherwise; updates go on while the forge and Artifact Keeper accept them` };
}
