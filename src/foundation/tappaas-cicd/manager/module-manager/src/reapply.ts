// reapply.ts — when a dependency's re-apply can be skipped (#943).
//
// A quiet site update used to re-run every dependsOn provider's
// update-service.sh for every module: on hrossen that was 21 of a 41-minute
// sweep, re-wiring proxy routes, rules, backups and SSO apps that had not
// changed. A coordinate is now re-applied only when something that goes into
// it changed since its last successful apply:
//
//   - the consuming module's config and the provider's config (updateTime,
//     which every update rewrites, left out);
//   - the site files the providers read (site, zones, network, shares,
//     certificates, backup, positions);
//   - the code: the git trees of the provider's directory, the consumer's
//     directory and tappaas-cicd. A tree with local changes is never skipped.
//
// Only a service that opts in (a `reapply-when-changed` file beside its
// test-service.sh) is ever skipped: most providers' verifiers do not yet check
// everything their apply writes, and some applies do time-based work.
//
// The record (one file per module, coordinate → hash) is written only after a
// reconcile that succeeded, and is at most a week old before a full re-apply
// is due again. A skipped coordinate is still VERIFIED by the provider's own
// test-service.sh after Step 3, and re-applied when that finds drift — so
// a skip never hides a plane that is wrong, only re-work on one that is right.

import { createHash } from "crypto";
import { existsSync, readFileSync } from "fs";
import { dirname, join } from "path";
import { mkdirGuarded, rmGuarded, writeJsonAtomic } from "../../../lib/ts/src/config-io";
import { captureResult } from "../../../lib/ts/src/exec";

export const REAPPLY_FORMAT = 1;
export const REAPPLY_MAX_AGE_MS = 7 * 24 * 3600 * 1000;

// Site files a provider's apply may read besides the two module configs.
export const REAPPLY_SITE_FILES = [
  "site.json",
  "zones.json",
  "network.json",
  "shares.json",
  "certificates.json",
  "backup.json",
  "positions.json",
];

// site.json fields that steer the update itself — when it runs, how many
// modules at once, which channel and code it takes (the code is hashed as git
// trees) — and never reach what a provider applies. Changing one must not make
// every module re-apply every dependency.
export const SITE_FIELDS_IGNORED = [
  "updateConcurrency",
  "updateSchedule",
  "channel",
  "repositories",
  "requireSigned",
  "snapshotRetention",
  "version",
];

// Fields that change on every update without changing what is applied.
const VOLATILE_FIELDS = ["updateTime"];

export function reapplyStateDir(): string {
  return process.env.TAPPAAS_RECONCILE_STATE_DIR ?? "/var/lib/tappaas/reconcile";
}

export interface ReapplyRecord {
  hash: string;
  at: string; // ISO time of the apply this hash was recorded after
  seconds?: number; // how long that apply took
}
export type ReapplyRecords = Record<string, ReapplyRecord>;

// JSON with sorted keys, so a rewrite that only reorders keys is no change.
export function canonical(v: unknown): string {
  if (Array.isArray(v)) return `[${v.map(canonical).join(",")}]`;
  if (v && typeof v === "object") {
    const o = v as Record<string, unknown>;
    return `{${Object.keys(o)
      .sort()
      .map((k) => `${JSON.stringify(k)}:${canonical(o[k])}`)
      .join(",")}}`;
  }
  return JSON.stringify(v) ?? "null";
}

export function configForHash(cfg: Record<string, unknown> | null): string {
  if (!cfg) return "null";
  const copy: Record<string, unknown> = { ...cfg };
  for (const f of VOLATILE_FIELDS) delete copy[f];
  return canonical(copy);
}

// A file's content for the hash: canonical JSON when it parses (top-level
// `ignore` fields and the volatile ones left out), else the raw text; "-" when
// absent. network.json and backup.json are site files AND the network and
// backup modules' own configs: their updateTime changes on every update, and
// hashing it made every coordinate look changed on every sweep.
export function fileForHash(path: string, ignore: string[] = []): string {
  let text: string;
  try {
    text = readFileSync(path, "utf8");
  } catch {
    return "-";
  }
  try {
    const v: unknown = JSON.parse(text);
    if (v && typeof v === "object" && !Array.isArray(v)) {
      const copy: Record<string, unknown> = { ...(v as Record<string, unknown>) };
      for (const f of [...VOLATILE_FIELDS, ...ignore]) delete copy[f];
      return canonical(copy);
    }
    return canonical(v);
  } catch {
    return text;
  }
}

export interface CoordinateInputs {
  dep: string;
  consumer: Record<string, unknown> | null;
  provider: Record<string, unknown> | null;
  site: string[]; // fileForHash of each REAPPLY_SITE_FILES entry, in order
  trees: string; // gitTrees() of the code that applies it
}

export function coordinateHash(i: CoordinateInputs): string {
  const text = [
    `format ${REAPPLY_FORMAT}`,
    `dep ${i.dep}`,
    `consumer ${configForHash(i.consumer)}`,
    `provider ${configForHash(i.provider)}`,
    ...i.site.map((s, n) => `site ${REAPPLY_SITE_FILES[n]} ${s}`),
    `trees ${i.trees}`,
  ].join("\n");
  return createHash("sha256").update(text).digest("hex");
}

// The committed tree ids of `paths` (one checkout), or null when any is not in
// git or has uncommitted changes — the code that applies can then not be named,
// so nothing is skipped.
export function gitTrees(paths: string[]): string | null {
  if (paths.length === 0) return null;
  // git names each path's checkout and its place in it (symlinks resolved).
  let root = "";
  const rels: string[] = [];
  for (const p of paths) {
    const r = captureResult("git", ["-C", p, "rev-parse", "--show-toplevel", "--show-prefix"]);
    if (!r.ran || r.rc !== 0) return null;
    const [top, prefix = ""] = r.stdout.split("\n");
    if (root === "") root = top;
    else if (top !== root) return null;
    rels.push(prefix.replace(/\/$/, "") || ".");
  }
  const dirty = captureResult("git", ["-C", root, "status", "--porcelain", "--", ...rels]);
  if (!dirty.ran || dirty.rc !== 0 || dirty.stdout.trim() !== "") return null;
  const ids = captureResult("git", [
    "-C", root, "rev-parse", ...rels.map((r) => (r === "." ? "HEAD^{tree}" : `HEAD:${r}`)),
  ]);
  if (!ids.ran || ids.rc !== 0) return null;
  return ids.stdout.trim().split("\n").join(" ");
}

// tappaas-cicd's directory in the checkout that holds `dir`, when there is one.
export function cicdDirFor(dir: string): string | null {
  for (let d = dir.replace(/\/+$/, ""); d !== "" && d !== dirname(d); d = dirname(d)) {
    const c = join(d, "src", "foundation", "tappaas-cicd");
    if (existsSync(c)) return c;
  }
  return null;
}

export function readRecords(module: string, dir = reapplyStateDir()): ReapplyRecords {
  try {
    const v: unknown = JSON.parse(readFileSync(join(dir, `${module}.json`), "utf8"));
    if (!v || typeof v !== "object" || Array.isArray(v)) return {};
    const out: ReapplyRecords = {};
    for (const [k, r] of Object.entries(v as Record<string, unknown>)) {
      const rec = r as Partial<ReapplyRecord>;
      if (rec && typeof rec.hash === "string" && typeof rec.at === "string") {
        out[k] = { hash: rec.hash, at: rec.at, ...(typeof rec.seconds === "number" ? { seconds: rec.seconds } : {}) };
      }
    }
    return out;
  } catch {
    return {};
  }
}

// Best-effort: a state dir that cannot be written only costs the next skip.
export function writeRecords(module: string, recs: ReapplyRecords, dir = reapplyStateDir()): boolean {
  try {
    mkdirGuarded(dir, { recursive: true });
    writeJsonAtomic(join(dir, `${module}.json`), recs);
    return true;
  } catch {
    return false;
  }
}

export function removeRecords(module: string, dir = reapplyStateDir()): void {
  try {
    rmGuarded(join(dir, `${module}.json`), { force: true });
  } catch {
    // nothing recorded, nothing to remove
  }
}

// Whether a coordinate with record `rec` and current hash `hash` may be skipped.
export function unchanged(rec: ReapplyRecord | undefined, hash: string, now: number): boolean {
  if (!rec || rec.hash !== hash) return false;
  const at = Date.parse(rec.at);
  return Number.isFinite(at) && at <= now && now - at < REAPPLY_MAX_AGE_MS;
}
