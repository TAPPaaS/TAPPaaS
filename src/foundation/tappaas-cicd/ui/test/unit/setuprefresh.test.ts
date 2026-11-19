// setuprefresh.test.ts — Check again on the Setup's health step shows the new
// health result: the checklist keeps the gates it read, so a refresh of the
// health read refreshes it too (Hetzner htest, 2026-11-19: "modules: not
// running: logging" stayed red after logging was up).

import { mkdtempSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { Reads } from "../../src/reads";
import { Runner } from "../../src/run";
import { healthStep } from "../../src/setup";
import { check, done } from "./check";

async function main(): Promise<void> {
  const dir = mkdtempSync(join(tmpdir(), "console-setuprefresh-"));
  let loggingUp = false;
  const run: Runner = async (bin, args) => {
    if (bin === "health-manager" && args[0] === "validate") {
      const gate = loggingUp
        ? { name: "service-liveness", status: "pass", detail: "all running" }
        : { name: "service-liveness", status: "fail", detail: "not running: logging" };
      return { rc: loggingUp ? 0 : 1, stdout: JSON.stringify({ gates: [gate] }), stderr: "", ran: true };
    }
    return { rc: 1, stdout: "", stderr: "not in this test", ran: true };
  };
  const reads = new Reads({ configDir: dir, stateDir: join(dir, "state"), run, journalDays: 7 });
  const modulesText = async (): Promise<string> => {
    const s = await reads.setup.get();
    return s.value ? healthStep(s.value).detail.split("; ")[0] : "no setup";
  };

  await reads.health.refresh();
  check((await modulesText()) === "modules: not running: logging", "the checklist shows the failing gate");

  loggingUp = true;
  await reads.refresh("all");
  check((await modulesText()) === "modules: all running", "Check again (refresh all): the checklist shows the new result");

  loggingUp = false;
  await reads.refresh("health");
  await new Promise<void>((r) => setTimeout(r, 50));
  check((await modulesText()) === "modules: not running: logging", "a health refresh alone: the checklist follows too");
  done("setuprefresh");
}

void main();
