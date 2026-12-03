// platformmove.ts — the platform-move gate: a site on Codeberg main moving to the forge.
//
// TAPPaaS main on Codeberg no longer changes. A site that followed it registers
// with TAPPaaS and, once approved, licence-manager points its TAPPaaS repository
// at the forge. licence-manager writes where that stands to
// config/platform-move.json; this gate shows it. Never FAIL: the site still
// runs, and the update goes on.
//
//   no file                       skip (the site never followed Codeberg main)
//   moved; approved (the next night moves it)   pass
//   any other state               warn, one row on the site, in the file's words

import { existsSync, readFileSync } from "fs";
import { join } from "path";
import { CheckResult, CheckSubject } from "./types";

const NAME = "platform-move";
const SUBJECT: CheckSubject = { kind: "site", name: "platform" };

const STATES: Record<string, string> = {
  pending: "waiting for TAPPaaS to approve the site",
  "name-taken": "the site's name is taken at TAPPaaS",
  "bad-name": "the site's name cannot be a TAPPaaS site name",
  refused: "TAPPaaS did not approve the site",
  unreachable: "TAPPaaS could not be reached to register the site",
  "waiting-platform": "approved, waiting for the platform's repository",
  "switch-failed": "approved, the move to the forge failed",
};

export function checkPlatformMove(configDir: string): CheckResult {
  const f = join(configDir, "platform-move.json");
  if (!existsSync(f)) return { name: NAME, status: "skip", detail: "this site does not follow TAPPaaS main on Codeberg" };
  let d: { state?: unknown; message?: unknown; since?: unknown; to?: unknown };
  try {
    d = JSON.parse(readFileSync(f, "utf8")) as typeof d;
  } catch {
    return { name: NAME, status: "warn", detail: `${f} is not readable JSON`, rows: [{ status: "warn", text: `${f} is not readable JSON`, subject: SUBJECT }], judged: [SUBJECT] };
  }
  const state = typeof d.state === "string" ? d.state : "";
  if (state === "approved") return { name: NAME, status: "pass", detail: typeof d.message === "string" ? d.message : "approved: the next nightly update moves the site", judged: [SUBJECT] };
  if (state === "moved") return { name: NAME, status: "pass", detail: `moved off Codeberg main${typeof d.to === "string" ? `: TAPPaaS follows ${d.to}` : ""}`, judged: [SUBJECT] };
  const short = STATES[state] ?? `state ${state || "unknown"}`;
  const since = typeof d.since === "string" ? ` (since ${d.since.slice(0, 10)})` : "";
  const text = typeof d.message === "string" && d.message ? d.message : `moving off Codeberg main: ${short}`;
  return { name: NAME, status: "warn", detail: `moving off Codeberg main: ${short}${since}`, rows: [{ status: "warn", text, subject: SUBJECT }], judged: [SUBJECT] };
}
