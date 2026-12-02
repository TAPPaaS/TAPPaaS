// primitives-recovery.test.ts — CliPrimitiveClient.recoveryLink against a fake
// authentik-controller: --json always, --valid-for only when given, the link
// and its expiry parsed, exit 2 is "no recovery flow", any other exit throws.

import "./fake-bin-env";
import { readFileSync, rmSync } from "fs";
import { fakeDir, fakeLog } from "./fake-bin-env";
import { CliPrimitiveClient } from "../../src/primitives";

let passed = 0;
let failed = 0;
function check(cond: boolean, msg: string): void {
  if (cond) passed++;
  else {
    failed++;
    console.error(`  FAIL: ${msg}`);
  }
}
const argv = (): string[] => readFileSync(fakeLog, "utf8").trim().split("\n");

const c = new CliPrimitiveClient();
const r = c.recoveryLink("andreas");
check(r?.link === "http://identity.mgmt.internal:9000/if/flow/tappaas-recovery/?flow_token=T" && r?.expires === "2026-12-05T09:00:00Z", "the link and its expiry");
check(argv().at(-1) === "user-recovery-link andreas --json", `no --valid-for unless given (${argv().at(-1)})`);
c.recoveryLink("andreas", "12h");
check(argv().at(-1) === "user-recovery-link andreas --json --valid-for 12h", "--valid-for passed through");
check(c.recoveryLink("noflow") === null, "exit 2: no recovery flow");
let msg = "";
try { c.recoveryLink("bad", "soon"); } catch (e) { msg = (e as Error).message; }
check(msg.includes("give e.g. 3d"), "another exit throws with the controller's words");

rmSync(fakeDir, { recursive: true, force: true });
console.log(`primitives-recovery: ${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
