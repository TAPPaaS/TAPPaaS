// platformmove.test.ts — the platform-move gate: no file (skip), moved (pass),
// pending / name taken / refused / a failed move (warn, one row on the site, in
// licence-manager's words), and a file that is not JSON (warn).

import { mkdtempSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { checkPlatformMove } from "../../src/platformmove";
import { GATES } from "../../src/assess-sources";

let passed = 0;
let failed = 0;
function check(cond: boolean, name: string): void {
  if (cond) { passed++; console.log(`  ✓ ${name}`); }
  else { failed++; console.log(`  ✗ ${name}`); }
}
function dir(doc: object | string): string {
  const d = mkdtempSync(join(tmpdir(), "hm-pm-"));
  writeFileSync(join(d, "platform-move.json"), typeof doc === "string" ? doc : JSON.stringify(doc));
  return d;
}

{
  const r = checkPlatformMove(mkdtempSync(join(tmpdir(), "hm-pm-")));
  check(r.status === "skip", "no file (a site that never followed Codeberg main) — skip");
}
{
  const r = checkPlatformMove(dir({ v: 1, state: "moved", to: "https://forgejo.tappaas.org/tappaas/TAPPaaS", since: "2026-12-04T02:00:00Z" }));
  check(r.status === "pass" && /forgejo\.tappaas\.org/.test(r.detail) && (r.judged ?? []).length === 1, "moved — pass, judged on the site");
}
{
  const r = checkPlatformMove(dir({ v: 1, state: "approved", message: "Site erik-dev is approved: the next nightly update moves TAPPaaS to x." }));
  check(r.status === "pass" && /next nightly/.test(r.detail), "approved — pass, saying the next night moves it");
}
for (const [state, msg] of [
  ["pending", "It is registered with TAPPaaS as erik-dev and waits for approval"],
  ["name-taken", "Its name taken is taken at TAPPaaS: register it under another name with licence-manager register --name <name>"],
  ["refused", "TAPPaaS did not approve site qw (stolen)."],
  ["switch-failed", "pointing TAPPaaS at x failed (exit 1)."],
] as const) {
  const r = checkPlatformMove(dir({ v: 1, state, message: msg, since: "2026-12-04T02:00:00Z" }));
  const row = (r.rows ?? [])[0];
  check(r.status === "warn" && (r.rows ?? []).length === 1 && row.text === msg && row.subject?.kind === "site", `${state} — warn, one row on the site, in licence-manager's words`);
  check(/2026-12-04/.test(r.detail) && !/ADR|#\d/.test(r.detail + row.text), `${state} — the detail says since when, and cites nothing`);
}
{
  const r = checkPlatformMove(dir("{nope"));
  check(r.status === "warn" && /not readable/.test(r.detail), "a broken file — warn");
}
check(GATES["platform-move"]?.type === "upkeep", "mapped as an upkeep condition");

console.log(`\nplatform-move gate: ${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
