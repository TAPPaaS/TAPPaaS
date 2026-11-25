// backup-status.test.ts — the backup-status gate over a fake `backup-manager
// list --json`: a backup that is off with a reason is information (a passing
// row naming the reason), off without one is a failure, and an opted-in module
// missing from the PBS job is a failure.

import { chmodSync, mkdtempSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { checkBackupStatus } from "../../src/checks";

let passed = 0;
let failed = 0;
function check(cond: boolean, name: string): void {
  if (cond) { passed++; console.log(`  ✓ ${name}`); }
  else { failed++; console.log(`  ✗ ${name}`); }
}

const dir = mkdtempSync(join(tmpdir(), "hm-bs-"));
const fake = join(dir, "backup-manager");
const prev = process.env.BACKUP_MANAGER_BIN;
process.env.BACKUP_MANAGER_BIN = fake;
function listing(rows: unknown[]): void {
  writeFileSync(join(dir, "list.json"), JSON.stringify(rows));
  writeFileSync(fake, `#!/usr/bin/env bash\n[[ "$1" == list ]] || exit 2\ncat "${join(dir, "list.json")}"\n`);
  chmodSync(fake, 0o755);
}
const row = (module: string, extra: Record<string, unknown>) =>
  ({ module, enabled: true, optedIn: true, archived: false, inPbsJob: true, reason: null, ...extra });

listing([row("web", {}), row("testsite", { enabled: false, reason: "rebuilt from config" })]);
let r = checkBackupStatus(dir);
check(r.status === "pass", "off with a reason: the gate passes");
check(/off on purpose: testsite/.test(r.detail) && /1 module\(s\) covered/.test(r.detail), "…and says so beside the covered count");
const f = r.findings?.find((x) => x.subject?.name === "testsite");
check(f?.status === "pass" && /on purpose: rebuilt from config/.test(f.text), "…with a row naming the reason");

listing([row("web", {}), row("scratch", { enabled: false, reason: null })]);
r = checkBackupStatus(dir);
check(r.status === "fail" && /disabled: scratch/.test(r.detail), "off without a reason: still a failure");

listing([row("scratch", { enabled: false, reason: "  " })]);
check(checkBackupStatus(dir).status === "fail", "a blank reason is no reason");

listing([row("testsite", { enabled: false, reason: "test site" }), row("nc", { inPbsJob: false })]);
r = checkBackupStatus(dir);
check(r.status === "fail" && /not in PBS job: nc/.test(r.detail) && /off on purpose: testsite/.test(r.detail),
  "a coverage gap fails, and the module off on purpose is still told apart");

if (prev === undefined) delete process.env.BACKUP_MANAGER_BIN;
else process.env.BACKUP_MANAGER_BIN = prev;
console.log(`backup-status: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
