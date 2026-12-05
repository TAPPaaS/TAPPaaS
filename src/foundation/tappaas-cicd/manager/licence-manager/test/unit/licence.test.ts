// licence.test.ts — the licence rules, the signatures and the per-repository helper.

import { KeyObject } from "crypto";
import { repositoryFor, urlForms } from "../../src/git";
import { checkInstall, checkUpdate, Known, Licence, licenceSummary, openLicence, openRevoked, productFor, productText, renewalText, stale } from "../../src/licence";
import * as S from "../../src/sigs";

let passed = 0;
let failed = 0;
function check(cond: boolean, msg: string): void {
  if (cond) {
    passed++;
    console.log(`  ok: ${msg}`);
  } else {
    failed++;
    console.log(`  FAIL: ${msg}`);
  }
}

function signDoc(k: KeyObject, payload: unknown): S.SignedDoc {
  const p = Buffer.from(JSON.stringify(payload), "utf8").toString("base64url");
  return { payload: p, signature: S.signText(k, p), key: S.fingerprint(k) };
}

const home = S.newPrivateKey();
const other = S.newPrivateKey();
const site = S.newPrivateKey();
const siteFp = S.fingerprint(site);
const trusted = new Map<string, KeyObject>([[S.fingerprint(home), S.publicKeyFromRaw(S.publicKeyB64(home))]]);
const now = new Date("2026-12-01T12:00:00Z");

// Keys and fingerprints
check(S.FINGERPRINT_RE.test(siteFp), "a fingerprint has the SHA256:<43 base64> form");
check(S.fingerprint(S.publicKeyFromRaw(S.publicKeyB64(site))) === siteFp, "the raw public key round-trips to the same fingerprint");
check(S.fingerprint(S.privateKeyFromPem(S.privateKeyPem(site))) === siteFp, "the PEM private key round-trips");

// Request signatures
const h = S.signRequest(site, "POST", "/api/licence/v1/sync", '{"a":1}', now.getTime());
const canon = S.canonical("POST", "/api/licence/v1/sync", '{"a":1}', h["X-Tappaas-Time"], h["X-Tappaas-Nonce"], siteFp);
check(S.verifyText(S.publicKeyFromRaw(S.publicKeyB64(site)), canon, h["X-Tappaas-Signature"]), "a signed request verifies with the site's public key");
check(!S.verifyText(S.publicKeyFromRaw(S.publicKeyB64(site)), S.canonical("POST", "/api/licence/v1/sync", '{"a":2}', h["X-Tappaas-Time"], h["X-Tappaas-Nonce"], siteFp), h["X-Tappaas-Signature"]), "…a changed body does not");
check(h["X-Tappaas-Time"] === String(Math.floor(now.getTime() / 1000)), "the time header is in seconds");
const nu = S.newPrivateKey();
const proof = S.rotateProof(nu, siteFp, h);
check(S.verifyText(nu, [S.ROTATE_PROOF, siteFp, S.fingerprint(nu), h["X-Tappaas-Time"], h["X-Tappaas-Nonce"]].join("\n"), proof), "the rotation proof is the new key's signature over both fingerprints");

// Licences
const lic: Licence = {
  v: 1, type: "licence", site: "acme", key: siteFp, issued: "2026-12-01T00:00:00Z", validUntil: "2026-12-22T00:00:00Z", line: "stable",
  products: [
    { product: "tool", module: "tool", path: "solutions/tool", state: "active", paidUntil: "2027-01-01", scope: { site: "acme" } },
    { product: "spare", module: "spare", path: "solutions/spare", state: "grace", paidUntil: "2026-11-20", scope: { site: "acme" } },
  ],
  repositories: [{ url: "https://forgejo.tappaas.org/TAPPaaSBiz/TAPPaaSBiz", branch: "stable" }],
  accounts: { forge: "site-acme", "artifact-keeper": "svc-site-acme" },
};
const opened = openLicence(signDoc(home, lic), trusted, siteFp);
check(opened.ok, "a licence signed by home for this key opens");
check(!openLicence(signDoc(other, lic), trusted, siteFp).ok, "a licence signed by another key is refused");
check(!openLicence(signDoc(home, lic), new Map(), siteFp).ok, "with no home key in the release, nothing opens");
check(!openLicence(signDoc(home, lic), trusted, S.fingerprint(other)).ok, "a licence for another site key is refused");
const tampered = signDoc(home, lic);
tampered.payload = Buffer.from(JSON.stringify({ ...lic, products: [] }), "utf8").toString("base64url");
check(!openLicence(tampered, trusted, siteFp).ok, "a changed payload is refused");
check(productFor(lic, "solutions/tool")?.product === "tool" && productFor(lic, "tool")?.product === "tool", "a module is found by its name or its path");
check(!stale(lic, new Date("2026-12-01T20:00:00Z")) && stale(lic, new Date("2026-12-03T00:00:00Z")), "a licence older than a day is stale");

const revoked = { v: 1, type: "revoked", key: siteFp, site: "acme", reason: "stolen", at: "2026-12-01T00:00:00Z" };
check(openRevoked(signDoc(home, revoked), trusted, siteFp)?.reason === "stolen", "a revocation notice signed by home opens");
check(openRevoked(signDoc(other, revoked), trusted, siteFp) === null, "…a forged one does not");

// Install and update
const k = (x: Partial<Known>): Known => ({ registered: true, licence: lic, revoked: null, ...x });
check(checkInstall(k({}), "tool", now).ok, "install: an active product installs");
check(checkInstall(k({}), "spare", now).ok, "install: a product in grace installs");
check(!checkInstall(k({}), "other", now).ok, "install: a module the licence leaves out is refused");
check(/register/.test(checkInstall(k({ registered: false, licence: null }), "tool", now).message), "install: an unregistered site is told to register");
check(/sync/.test(checkInstall(k({ licence: null }), "tool", now).message), "install: a registered site with no licence yet is told to sync");
check(/not renewed.*needed again by 2026-12-22/.test(checkInstall(k({}), "tool", new Date("2026-12-23T00:00:00Z")).message), "install: a signed copy not renewed refuses, with the date");
check(!checkInstall(k({ revoked: revoked as never }), "tool", now).ok, "install: a revoked key refuses");
check(checkUpdate(k({}), "tool", now).ok, "update: a licensed module updates");
check(!checkUpdate(k({}), "other", now).ok, "update: a module a valid licence leaves out is kept at its version");
check(checkUpdate(k({}), "other", new Date("2026-12-23T00:00:00Z")).ok, "update: an expired licence (home out of reach) does not stop updates");
check(checkUpdate(k({ licence: null }), "tool", now).ok, "update: no licence at all does not stop updates");
check(!checkUpdate(k({ revoked: revoked as never }), "tool", now).ok, "update: a revoked key stops updates");

// The words: the licence is paid-until per product; 21 days is the copy's renewal
check(productText(lic.products[0]) === "active, paid until 2027-01-01" && /in grace, paid until 2026-11-20: renew/.test(productText(lic.products[1])), "a product: active or in grace, with its paid-until");
check(licenceSummary(lic.products) === "spare is in grace, paid until 2026-11-20: renew the subscription", "summary: the product in grace leads");
check(licenceSummary([lic.products[0]]) === "paid until 2027-01-01", "summary: one date, the subscription's");
check(licenceSummary([lic.products[0], { ...lic.products[0], module: "b", paidUntil: "2027-06-30" }]) === "2 subscriptions, paid until 2027-01-01 or later", "summary: different dates, the earliest");
check(licenceSummary([]) === "no paid module yet", "summary: no paid module");
check(renewalText(lic, now) === "signed copy renewed nightly, last on 2026-12-01; needed again by 2026-12-22, works offline until then", "the 21 days: the signed copy's renewal");
check(/not renewed since 2026-12-01.*updates go on/.test(renewalText(lic, new Date("2026-12-23T00:00:00Z"))), "…past it: installs stop, updates go on");

// The per-repository helper
check(urlForms("https://f.example/O/R.git").join(" ") === "https://f.example/O/R https://f.example/O/R.git", "the helper is set for the URL with and without .git");
check(repositoryFor(lic, { protocol: "https", host: "forgejo.tappaas.org", path: "TAPPaaSBiz/TAPPaaSBiz.git" }) !== null, "a request for a licensed repository is answered");
check(repositoryFor(lic, { protocol: "https", host: "forgejo.tappaas.org", path: "TAPPaaSBiz/Other" }) === null, "…another repository on the same forge is not");
check(repositoryFor(lic, { protocol: "https", host: "forgejo.tappaas.org" }) === null, "…a request without a path is not");
check(repositoryFor(lic, { protocol: "http", host: "forgejo.tappaas.org", path: "TAPPaaSBiz/TAPPaaSBiz" }) === null, "…nor one over plain http");

console.log(`licence: ${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
