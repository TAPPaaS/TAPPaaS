// licence.test.ts — the Licence page's headline, and the read in fixture mode.

import { emailProblem, licenceHeadline, LicenceDoc, nameCheckText, nameProblem, planMoves, renewalLine, requestSentText } from "../../web/src/licenceview";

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

const base: LicenceDoc = { registered: true, name: "rossen", fingerprint: "SHA256:x", state: "licensed", revoked: null, licence: { issued: "2026-11-30T00:00:00Z", validUntil: "2026-12-21T03:00:00Z", expired: false, line: "stable", products: [] }, licenceProblem: null, installed: [], unlicensed: [], lastCall: null, lastSuccess: null };
const prod = (module: string, paidUntil: string, state: "active" | "grace" = "active") => ({ product: module, module, state, paidUntil });
const withP = (...products: ReturnType<typeof prod>[]): LicenceDoc => ({ ...base, licence: { ...base.licence!, products } });
check(licenceHeadline(withP(prod("tool", "2027-06-30"), prod("ledger", "2027-06-30"))).text === "Licensed, paid until 2027-06-30" && licenceHeadline(withP(prod("tool", "2027-06-30"))).level === "pass", "licensed: the subscription's paid-until, not the signed copy's 21 days");
check(licenceHeadline(withP(prod("tool", "2027-06-30"), prod("ledger", "2027-03-31"))).text === "Licensed: 2 subscriptions, paid until 2027-03-31 or later", "licensed, different dates: the earliest");
check(licenceHeadline(withP(prod("tool", "2027-06-30"), prod("ledger", "2026-11-15", "grace"))).level === "warn" && /ledger is in grace, paid until 2026-11-15\. Renew/.test(licenceHeadline(withP(prod("tool", "2027-06-30"), prod("ledger", "2026-11-15", "grace"))).text), "a subscription in grace leads, as a warning");
check(licenceHeadline(base).text === "Licensed, no paid module yet", "licensed, no paid module");
check(!/2026-12-21/.test(licenceHeadline(withP(prod("tool", "2027-06-30"))).text), "the headline never shows the signed copy's date");
check(renewalLine(base.licence!) === "Signed copy renewed nightly, last on 2026-11-30; needed again by 2026-12-21, works offline until then", "detail: the signed copy's renewal");
check(/not renewed since 2026-11-30.*needed again by 2026-12-21/.test(renewalLine({ ...base.licence!, expired: true })), "detail: a copy past its date");
check(/not been renewed since 2026-11-30.*Updates go on/.test(licenceHeadline({ ...base, state: "expired" }).text), "not renewed: installs stop, updates go on");
check(licenceHeadline({ ...base, state: "revoked", revoked: { reason: "stolen", at: "" } }).level === "fail" && /stolen/.test(licenceHeadline({ ...base, state: "revoked", revoked: { reason: "stolen", at: "" } }).text), "revoked: the reason, as a failure");
check(/waiting for TAPPaaS/.test(licenceHeadline({ ...base, state: "pending", licence: null }).text), "pending: waiting for TAPPaaS");
check(/only free modules/.test(licenceHeadline({ ...base, registered: false, state: "not-registered", licence: null }).text), "not registered: only free modules");

// The request wizard's words.
check(nameProblem("makerfloss") === null && nameProblem("") !== null && nameProblem("Maker_Floss") !== null && nameProblem("-x") !== null, "site name: the rule home applies, checked before any call");
check(emailProblem("ops@example.org") === null && /needed/.test(emailProblem("") ?? "") && /e-mail address/.test(emailProblem("ops@") ?? ""), "contact e-mail: needed, and an address");
check(nameCheckText({ name: "makerfloss", available: true, why: "free" }).text === "makerfloss is free" && nameCheckText({ name: "makerfloss", available: true, why: "free" }).level === "pass", "Check: free");
check(nameCheckText({ name: "acme", available: false, why: "pick another" }).text === "pick another name" && nameCheckText({ name: "acme", available: false, why: "pick another" }).badge === "taken" && nameCheckText({ name: "acme", available: false, why: "" }).level === "fail", "Check: the badge says taken, the text does not repeat it");
check(nameCheckText({ name: "acme", available: null, why: "home cannot check names yet: sending the request tells you if it is taken" }).level === "skip", "Check: an older home says it cannot check, not an error");
check(requestSentText("makerfloss") === "Request sent as makerfloss. TAPPaaS attaches it to your customer record; the nightly update then brings the licence and moves the repositories.", "the result in plain words");
check(JSON.stringify(planMoves([{ name: "TAPPaaS", action: "move", line: "TAPPaaS: a → b" }, { name: "mine", action: "stays", line: "mine: stays" }, { name: "C", action: "waits", line: "C: waits" }])) === JSON.stringify(["TAPPaaS: a → b", "C: waits"]) && planMoves(undefined).length === 0, "what happens once approved: the moves, not what stays; none from an older licence-manager");
check(/no licence/.test(licenceHeadline({ ...base, registered: false, state: "not-registered", licence: null }).badge) && /requested as rossen/.test(licenceHeadline({ ...base, state: "pending", licence: null }).text), "headline: no licence; requested as <name>");

console.log(`licence: ${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
