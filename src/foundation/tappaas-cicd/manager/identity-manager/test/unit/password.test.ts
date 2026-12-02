// password.test.ts — user reset-password: the link by default, the password
// from stdin on request, and what is refused.

import { formatExpiry, passwordProblem, resetModeOf, resetPassword, validForOf } from "../../src/password";
import { FakeClient } from "./fake-client";

const asIs = (link: string) => ({ link, public: true });

let passed = 0;
let failed = 0;
function check(cond: boolean, msg: string): void {
  if (cond) passed++;
  else {
    failed++;
    console.error(`  FAIL: ${msg}`);
  }
}
const fails = (f: () => unknown): string => {
  try { f(); return ""; } catch (e) { return (e as Error).message; }
};

check(resetModeOf([]) === "link", "no flag: a link");
check(resetModeOf(["--link"]) === "link" && resetModeOf(["--password-stdin"]) === "stdin", "each flag its mode");
check(typeof resetModeOf(["--link", "--password-stdin"]) === "object", "both flags is refused");
check((resetModeOf(["--bogus"]) as { error: string }).error.includes("--bogus"), "a stray option is refused by name");
check(resetModeOf(["--valid-for", "12h"]) === "link" && resetModeOf(["--link", "--valid-for=2d"]) === "link", "--valid-for goes with a link");
check(typeof resetModeOf(["--password-stdin", "--valid-for", "2d"]) === "object", "--valid-for with --password-stdin is refused");
check(typeof resetModeOf(["--valid-for"]) === "object" && typeof resetModeOf(["--valid-for", "--link"]) === "object", "--valid-for needs a value");
check(JSON.stringify(validForOf(["--link", "--valid-for", "12h"])) === JSON.stringify({ validFor: "12h", rest: ["--link"] }), "validForOf takes the value out");
check(validForOf(["--link"]).hasOwnProperty("validFor") && (validForOf(["--link"]) as { validFor?: string }).validFor === undefined, "no --valid-for: the controller's default");
check(formatExpiry("2026-12-05T09:00:00Z", "Europe/Copenhagen") === "2026-12-05 10:00 CET", `expiry in local time (${formatExpiry("2026-12-05T09:00:00Z", "Europe/Copenhagen")})`);
check(formatExpiry("2026-07-05T09:00:00Z", "UTC") === "2026-07-05 09:00 UTC", "expiry in UTC");
check(formatExpiry("not a time") === "not a time", "a time that does not parse is shown as given");
check(passwordProblem("short") !== null && passwordProblem("long-enough-1") === null && passwordProblem("tab\there-ok") !== null, "8 characters or more, printable");

const c = new FakeClient();
c.seedUser({ name: "lars", email: "l@x", displayName: "Lars", groups: [], roles: [], inactive: false } as never);
let r = resetPassword(c, "lars", "link", () => { throw new Error("stdin must not be read in link mode"); }, asIs);
check(r.link === "https://sso.example/recovery/?flow_token=tok-lars" && r.lines[0] === r.link, "link mode prints the one-time link first");
check(c.log.includes("recoveryLink lars"), "no --valid-for: none passed to the controller");
r = resetPassword(c, "lars", "link", () => "", asIs, "12h", "Europe/Copenhagen");
check(c.log.includes("recoveryLink lars 12h"), "--valid-for is passed to the controller");
check(r.lines[1].startsWith("valid until 2026-12-05 10:00 CET; one-time"), `the expiry is printed with the link (${r.lines[1]})`);
r = resetPassword(c, "lars", "stdin", () => "Pa55word-here\nignored second line\n");
check(r.link === null && c.log.includes("setPassword lars *************") && !r.lines.join().includes("Pa55word"), "stdin mode sets the first line and never prints it");
check(fails(() => resetPassword(c, "lars", "stdin", () => "short\n")).includes("8 to 1024"), "a short password is refused before Authentik is asked");
c.recoveryFlow = false;
check(fails(() => resetPassword(c, "lars", "link", () => "", asIs)).includes("no recovery flow"), "no recovery flow: says so and points at --password-stdin");
check(fails(() => resetPassword(c, "nobody", "stdin", () => "Pa55word-here\n")).includes("not found"), "an unknown user is the client's error");

console.log(`password: ${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
