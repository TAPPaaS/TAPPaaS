// licence.test.ts — the Licence page's headline, and the read in fixture mode.

import { licenceHeadline, LicenceDoc } from "../../web/src/licenceview";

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
check(licenceHeadline(base).text === "Licensed until 2026-12-21" && licenceHeadline(base).level === "pass", "licensed: the date it runs to");
check(/ran out on 2026-12-21.*Updates go on/.test(licenceHeadline({ ...base, state: "expired" }).text), "expired: installs stop, updates go on");
check(licenceHeadline({ ...base, state: "revoked", revoked: { reason: "stolen", at: "" } }).level === "fail" && /stolen/.test(licenceHeadline({ ...base, state: "revoked", revoked: { reason: "stolen", at: "" } }).text), "revoked: the reason, as a failure");
check(/waiting for TAPPaaS/.test(licenceHeadline({ ...base, state: "pending", licence: null }).text), "pending: waiting for TAPPaaS");
check(/only free modules/.test(licenceHeadline({ ...base, registered: false, state: "not-registered", licence: null }).text), "not registered: only free modules");

console.log(`licence: ${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
