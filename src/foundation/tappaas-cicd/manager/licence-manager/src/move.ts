// move.ts — a site that follows TAPPaaS main from Codeberg moves to the forge.
//
// Codeberg's TAPPaaS main no longer moves: TAPPaaS is developed on its own
// forge. A site that follows Codeberg main registers with home under its own
// site name; once TAPPaaS approves it, its licence names the platform's own
// repository on the forge (tappaas/TAPPaaS, branch main), and the sync points
// the site's TAPPaaS repository there, with this manager as its credential
// helper. A site on staging or stable, or on any other repository, is never
// touched.
//
// Where it stands is written to config/platform-move.json (no secret in it),
// which the Health page reads: pending, refused or a taken name leave the site
// where it is, with a plain notice. Nothing here ever fails an update.

import { existsSync, readFileSync } from "fs";
import { join } from "path";
import { readJsonObject, writeJsonAtomic } from "../../../lib/ts/src/config-io";
import { Licence, Repository } from "./licence";

export const CODEBERG_MAIN = "codeberg.org/TAPPaaS/TAPPaaS";
export const MAIN_PLATFORM_PATH = "tappaas/TAPPaaS";

export type MoveState =
  | "pending" // registered, waiting for TAPPaaS
  | "name-taken" // another site holds the name
  | "bad-name" // the site's name cannot be a TAPPaaS site name
  | "refused" // TAPPaaS revoked the registration, or let it expire
  | "unreachable" // home did not answer the registration
  | "waiting-platform" // approved; the licence does not name the platform's repository yet
  | "approved" // approved, with the platform's repository: the next nightly sync moves the site
  | "switch-failed" // approved; pointing the repository at the forge failed
  | "moved"; // the site follows the forge

export interface MoveDoc {
  v: 1;
  state: MoveState;
  site: string;
  from: string;
  to: string | null;
  message: string;
  since: string; // when this state began
  checked: string; // when it was last looked at
}

export function moveFile(cfg: string): string {
  return join(cfg, "platform-move.json");
}

// host/path, as site.json keeps a repository's URL: no scheme, no .git, no slash.
export function bareUrl(url: string): string {
  const s = url.trim().replace(/^[a-z+]+:\/\//i, "").replace(/\/+$/, "").replace(/\.git$/, "");
  const i = s.indexOf("/");
  return i < 0 ? s.toLowerCase() : `${s.slice(0, i).toLowerCase()}${s.slice(i)}`;
}

export function repoPathOf(url: string): string {
  const b = bareUrl(url);
  const i = b.indexOf("/");
  return i < 0 ? "" : b.slice(i + 1);
}

interface SiteRepo {
  name?: string;
  url?: string;
  branch?: string;
}

function platformEntry(cfg: string): SiteRepo | null {
  const site = readJsonObject(join(cfg, "site.json")) as { repositories?: SiteRepo[] } | null;
  return (site?.repositories ?? []).find((r) => r.name === "TAPPaaS") ?? null;
}

export function siteName(cfg: string): string {
  const site = readJsonObject(join(cfg, "site.json")) as { name?: unknown } | null;
  return typeof site?.name === "string" ? site.name.trim().toLowerCase() : "";
}

// Does this site's TAPPaaS repository follow Codeberg main? Only then is it moved.
export function followsCodebergMain(cfg: string): boolean {
  const r = platformEntry(cfg);
  return !!r && typeof r.url === "string" && bareUrl(r.url) === CODEBERG_MAIN && r.branch === "main";
}

// The platform's own repository on the forge, as the licence names it.
export function platformRepo(l: Licence): Repository | undefined {
  return l.repositories.find((r) => repoPathOf(r.url) === MAIN_PLATFORM_PATH);
}

// Does the site's TAPPaaS repository already follow this one?
export function followsRepo(cfg: string, r: Repository): boolean {
  const e = platformEntry(cfg);
  return !!e && typeof e.url === "string" && bareUrl(e.url) === bareUrl(r.url) && e.branch === r.branch;
}

export function readMove(cfg: string): MoveDoc | null {
  const f = moveFile(cfg);
  if (!existsSync(f)) return null;
  try {
    const d = JSON.parse(readFileSync(f, "utf8")) as MoveDoc;
    return d && d.v === 1 && typeof d.state === "string" ? d : null;
  } catch {
    return null;
  }
}

export function writeMove(cfg: string, state: MoveState, message: string, site: string, to: string | null = null, from: string | null = null): MoveDoc {
  const prev = readMove(cfg);
  const now = new Date().toISOString();
  const d: MoveDoc = {
    v: 1,
    state,
    site,
    from: from ?? prev?.from ?? `https://${CODEBERG_MAIN} (main)`,
    to: to ?? prev?.to ?? null,
    message,
    since: prev && prev.state === state ? prev.since : now,
    checked: now,
  };
  writeJsonAtomic(moveFile(cfg), d);
  return d;
}

// What repository modify said was wrong: its error lines, without colour codes.
export function modifyError(out: string): string {
  const lines = out
    .replace(/\x1b\[[0-9;]*m/g, "")
    .split("\n")
    .map((l) => l.trim())
    .filter((l) => l.startsWith("[ERROR]"))
    .map((l) => l.replace(/^\[ERROR\]\s*/, ""));
  return lines.slice(0, 2).join("; ").slice(0, 300);
}

// The plain words the Health page shows, one per state.
export const WORDS = {
  pending: (n: string) => `This site follows TAPPaaS main on Codeberg, which no longer changes. It is registered with TAPPaaS as ${n} and waits for approval; once approved, the nightly update moves it to the TAPPaaS forge.`,
  nameTaken: (n: string) => `This site follows TAPPaaS main on Codeberg, which no longer changes. Its name ${n} is taken at TAPPaaS: register it under another name with licence-manager register --name <name>; the nightly update does the rest.`,
  badName: (n: string) => `This site follows TAPPaaS main on Codeberg, which no longer changes. Its name "${n}" cannot be a TAPPaaS site name (lower-case letters, digits and dashes, up to 32): register it with licence-manager register --name <name>.`,
  refused: (n: string, why: string) => `TAPPaaS did not approve site ${n} (${why}). It stays on Codeberg main, which no longer changes: ask TAPPaaS.`,
  unreachable: (why: string) => `This site follows TAPPaaS main on Codeberg, which no longer changes, and could not register with TAPPaaS (${why}). The next nightly update tries again.`,
  approved: (n: string, to: string) => `Site ${n} is approved: the next nightly update moves TAPPaaS to ${to}.`,
  waitingPlatform: (n: string) => `Site ${n} is approved; TAPPaaS has not yet given it the platform's repository on the forge. The nightly update moves the site once it has.`,
  switchFailed: (to: string, why: string) => `The site is approved, but pointing TAPPaaS at ${to} failed (${why}). It stays where it is; the next nightly update tries again.`,
  moved: (to: string) => `TAPPaaS follows ${to}.`,
};

// ── subscribe: which of the site's repositories move where ───────────
//
// Only the repositories TAPPaaS controls ever move: the platform (TAPPaaS on
// Codeberg, or tappaas/TAPPaaS or TAPPaaSBiz/TAPPaaS on the forge) to the
// platform line the licence names, and the other repositories of TAPPaaS on
// Codeberg (Community, …) to their tappaas/<name> counterpart on the forge, on
// the same branch. Every other repository stays as it is.

export const CODEBERG_ORG = "codeberg.org/TAPPaaS/";
export const SUBSCRIBER_PLATFORM_PATH = "TAPPaaSBiz/TAPPaaS";

export interface PlanItem {
  name: string;
  from: string; // host/path, as site.json has it
  fromBranch: string;
  to: string | null; // host/path; null when it stays
  toBranch: string | null;
  action: "move" | "already" | "stays" | "waits";
  why: string;
  platform: boolean;
}

// The platform line the licence names: the subscriber line, else main.
export function licencePlatform(l: Licence | null): Repository | undefined {
  if (!l) return undefined;
  return l.repositories.find((r) => repoPathOf(r.url) === SUBSCRIBER_PLATFORM_PATH) ?? platformRepo(l);
}

function forgeHostOf(l: Licence | null): string | null {
  const r = l?.repositories[0];
  if (!r) return null;
  const b = bareUrl(r.url);
  return b.slice(0, b.indexOf("/"));
}

export function planRepositories(cfg: string, l: Licence | null): PlanItem[] {
  const site = readJsonObject(join(cfg, "site.json")) as { repositories?: SiteRepo[] } | null;
  const forge = forgeHostOf(l);
  const target = licencePlatform(l);
  const out: PlanItem[] = [];
  for (const r of site?.repositories ?? []) {
    if (typeof r.url !== "string" || typeof r.name !== "string") continue;
    const from = bareUrl(r.url);
    const fromBranch = r.branch ?? "";
    const base = { name: r.name, from, fromBranch, to: null, toBranch: null };
    const host = from.slice(0, from.indexOf("/"));
    const onForge = [MAIN_PLATFORM_PATH, SUBSCRIBER_PLATFORM_PATH].includes(repoPathOf(from)) && (forge ? host === forge : host !== "codeberg.org");
    if (from === CODEBERG_MAIN || onForge) {
      if (!target) {
        out.push({ ...base, action: "waits", why: l ? "the licence names no platform line" : "moves to the platform line the licence names", platform: true });
        continue;
      }
      const to = bareUrl(target.url);
      if (to === from && target.branch === fromBranch) out.push({ ...base, to, toBranch: target.branch, action: "already", why: "already follows the licence", platform: true });
      else out.push({ ...base, to, toBranch: target.branch, action: "move", why: "the platform line the licence names", platform: true });
      continue;
    }
    if (from.startsWith(CODEBERG_ORG)) {
      const repo = from.slice(CODEBERG_ORG.length);
      if (!forge) out.push({ ...base, action: "waits", why: "moves to its tappaas/" + repo + " counterpart on the forge, with the licence", platform: false });
      else out.push({ ...base, to: `${forge}/tappaas/${repo}`, toBranch: fromBranch, action: "move", why: "its counterpart on the forge", platform: false });
      continue;
    }
    out.push({ ...base, action: "stays", why: "not a repository of TAPPaaS", platform: false });
  }
  return out;
}

export function planLine(p: PlanItem): string {
  const at = (u: string, b: string | null): string => `${u}${b ? ` (${b})` : ""}`;
  if (p.action === "move") return `${p.name}: ${at(p.from, p.fromBranch)} → ${at(p.to!, p.toBranch)}`;
  if (p.action === "already") return `${p.name}: stays at ${at(p.from, p.fromBranch)} (${p.why})`;
  if (p.action === "waits") return `${p.name}: ${at(p.from, p.fromBranch)} ${p.why}`;
  return `${p.name}: stays at ${at(p.from, p.fromBranch)} (${p.why})`;
}
