// password.ts — `user reset-password <name>`: a user who cannot sign in gets a
// new way in. By default a one-time link (Authentik's recovery flow: the user
// sets a password of their own, the link is the authentication); with
// --password-stdin a password the operator chose, read once from stdin and
// never in a command line. The console's Day 2 "Reset a user's password"
// runs both.

import { defaultConfigDir as configRoot } from "../../../lib/ts/src/config-io";
import { PublicLink, publicRecoveryLink } from "./public-link";
import { PrimitiveClient } from "./types";

export type ResetMode = "link" | "stdin";

export interface ResetResult {
  mode: ResetMode;
  link: string | null; // the link, in link mode
  lines: string[]; // what to print, in the operator's words
}

// The link's validity, from --valid-for <d> or --valid-for=<d>: what the
// controller takes (3d, 12h, 90m, 1w or Authentik's days=3;hours=2; 1 minute
// to 30 days). Left to the controller when absent (3 days).
export function validForOf(flags: string[]): { validFor?: string; rest: string[] } | { error: string } {
  const rest: string[] = [];
  let validFor: string | undefined;
  for (let i = 0; i < flags.length; i++) {
    const f = flags[i];
    if (f === "--valid-for" || f.startsWith("--valid-for=")) {
      const v = f === "--valid-for" ? flags[++i] : f.slice("--valid-for=".length);
      if (!v || v.startsWith("--")) return { error: "user reset-password: --valid-for needs a duration, e.g. 3d, 12h or 90m" };
      validFor = v;
    } else rest.push(f);
  }
  return { validFor, rest };
}

export function resetModeOf(flags: string[]): ResetMode | { error: string } {
  const v = validForOf(flags);
  if ("error" in v) return v;
  const link = v.rest.includes("--link");
  const stdin = v.rest.includes("--password-stdin");
  if (link && stdin) return { error: "user reset-password: --link or --password-stdin, not both" };
  if (stdin && v.validFor !== undefined) return { error: "user reset-password: --valid-for is for a link, not --password-stdin" };
  if (stdin && v.rest.includes("--once")) return { error: "user reset-password: --once is for a link, not --password-stdin" };
  const stray = v.rest.filter((f) => f !== "--link" && f !== "--password-stdin" && f !== "--once");
  if (stray.length) return { error: `user reset-password: unknown option ${stray[0]}` };
  return stdin ? "stdin" : "link";
}

// "2026-12-05 10:00 CET": when a link stops working, in the operator's time
// zone (timeZone for tests). The ISO text as given when it is not a time.
export function formatExpiry(iso: string, timeZone?: string): string {
  const d = new Date(iso);
  if (!iso || Number.isNaN(d.getTime())) return iso;
  const parts = new Intl.DateTimeFormat("en-GB", {
    timeZone, year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", hourCycle: "h23", timeZoneName: "short",
  }).formatToParts(d);
  const p = (t: string): string => parts.find((x) => x.type === t)?.value ?? "";
  return `${p("year")}-${p("month")}-${p("day")} ${p("hour")}:${p("minute")} ${p("timeZoneName")}`.trim();
}

export function passwordProblem(p: string): string | null {
  if (!p) return "no password on stdin";
  if (p.length < 8 || p.length > 1024) return "the password is 8 to 1024 characters";
  if (!/^[\x20-\x7e]+$/.test(p)) return "printable characters only";
  return null;
}

// readStdin: the first line of stdin, read only in stdin mode. publicOf moves
// Authentik's link (built on the internal API address) to the identity
// module's public sign-in address (public-link.ts).
export function resetPassword(
  client: PrimitiveClient,
  user: string,
  mode: ResetMode,
  readStdin: () => string,
  publicOf: (link: string) => PublicLink = (l) => publicRecoveryLink(l, configRoot()),
  validFor?: string,
  timeZone?: string,
): ResetResult {
  if (mode === "stdin") {
    const password = readStdin().split(/\r?\n/)[0] ?? "";
    const problem = passwordProblem(password);
    if (problem) throw new Error(`user reset-password --password-stdin: ${problem}`);
    client.setPassword(user, password);
    return { mode, link: null, lines: [`password set for ${user}: hand it over apart from the sign-in address, and have it changed at the first sign-in`] };
  }
  const made = client.recoveryLink(user, validFor);
  if (!made) {
    throw new Error(`user reset-password: Authentik has no recovery flow (identity's update.sh makes one: authentik-controller recovery-flow-ensure) — a password of your own: --password-stdin`);
  }
  const { link, public: reachable } = publicOf(made.link);
  const until = made.expires ? `valid until ${formatExpiry(made.expires, timeZone)}; ` : "";
  const lines = [link, `${until}one-time: ${user} opens it, sets a password of their own, and signs in`];
  if (!reachable) lines.push("this link only works inside the site: the identity module has no public name (no domain for its environment, or a private-use one)");
  return { mode, link, lines };
}
