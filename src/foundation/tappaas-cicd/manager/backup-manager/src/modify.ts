// modify.ts — the backup CRUD that WRITES the module `.backup` layer (ADR-007
// verb-alignment #3, approved decision 7). backup-manager OWNS `.backup` writes.
//
//   modify <module> [--enabled true|false] [--retention <spec>] [--exclude a,b]
//       Writes the module's `.backup` {enabled, retention, exclude} onto
//       config/<module>.json. ATOMIC (write temp + rename). Only the flags
//       given are changed; others are preserved. Then the cascade re-resolves
//       (module > environment > site), so this is the per-module override knob.
//
//   add <module>      Manage the module's PBS-job WIRING (dependsOn backup:vm):
//   delete <module>   add ⇒ ensure "backup:vm" ∈ .dependsOn (joins the shared
//                     job at next reconcile); delete ⇒ remove it (leaves the
//                     job). Both are modify-driven .json writes; the live PBS
//                     membership converges on `reconcile`.
//
// install-module keeps calling `resolve` to RECORD the resolved policy after a
// deploy (DESIGN.md) — that path is unchanged; this manager does not duplicate
// it. These verbs are the operator's hand-free way to change the override.

import { existsSync, readFileSync } from "fs";
import { join } from "path";
import { renameGuarded, writeFileGuarded } from "../../../lib/ts/src/config-io";
import { moduleBackupLayer } from "./config";

export interface ModifyOpts {
  enabled?: boolean;
  reason?: string;
  retention?: string;
  exclude?: string[];
}

function moduleFile(configDir: string, module: string): string {
  return join(configDir, `${module}.json`);
}

// Read the module JSON as a mutable object. Throws if absent (you can only
// modify a deployed module's backup policy).
function readModule(configDir: string, module: string): Record<string, unknown> {
  const f = moduleFile(configDir, module);
  if (!existsSync(f)) {
    throw new Error(`no config for module '${module}' in ${configDir} (deploy it first)`);
  }
  const v = JSON.parse(readFileSync(f, "utf8"));
  if (!v || typeof v !== "object" || Array.isArray(v)) {
    throw new Error(`module config ${f} is not a JSON object`);
  }
  return v as Record<string, unknown>;
}

// Atomic write: stringify (2-space, trailing newline) → temp → rename.
function writeModule(configDir: string, module: string, obj: Record<string, unknown>): void {
  const f = moduleFile(configDir, module);
  const tmp = `${f}.tmp`;
  writeFileGuarded(tmp, JSON.stringify(obj, null, 2) + "\n", "utf8");
  renameGuarded(tmp, f);
}

function asObject(v: unknown): Record<string, unknown> {
  return v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
}

// modify: merge the given fields into module .backup. Returns the new .backup.
export function modifyBackup(
  configDir: string,
  module: string,
  opts: ModifyOpts,
): Record<string, unknown> {
  const obj = readModule(configDir, module);
  // Start from the effective layer (a copy left in a config block included),
  // write it to the top level only, and drop the block copies: a policy in two
  // places is ambiguous, and the next update would refuse it.
  const backup = moduleBackupLayer(obj);
  if (opts.enabled !== undefined) backup.enabled = opts.enabled;
  if (opts.retention !== undefined) backup.retention = opts.retention;
  if (opts.exclude !== undefined) backup.exclude = opts.exclude;
  // A reason says why backup is off; it goes when backup comes back on.
  if (opts.reason !== undefined) {
    if (backup.enabled !== false) throw new Error("--reason is for a backup that is off: pass --enabled false with it");
    if (opts.reason.trim() === "") delete backup.reason;
    else backup.reason = opts.reason.trim();
  } else if (backup.enabled !== false) {
    delete backup.reason;
  }
  obj.backup = backup;
  const cfg = asObject(obj.config);
  for (const [coord, block] of Object.entries(cfg)) {
    if (!block || typeof block !== "object" || Array.isArray(block) || !("backup" in block)) continue;
    const rest = { ...(block as Record<string, unknown>) };
    delete rest.backup;
    if (Object.keys(rest).length === 0) delete cfg[coord];
    else cfg[coord] = rest;
  }
  if (cfg === obj.config && Object.keys(cfg).length === 0) delete obj.config;
  writeModule(configDir, module, obj);
  return backup;
}

// add: ensure "backup:vm" ∈ .dependsOn (idempotent). Returns true if changed.
export function addToBackupJob(configDir: string, module: string): boolean {
  const obj = readModule(configDir, module);
  const deps = Array.isArray(obj.dependsOn)
    ? obj.dependsOn.filter((x): x is string => typeof x === "string")
    : [];
  if (deps.includes("backup:vm")) return false;
  deps.push("backup:vm");
  obj.dependsOn = deps;
  writeModule(configDir, module, obj);
  return true;
}

// delete: remove "backup:vm" from .dependsOn (idempotent). Returns true if changed.
export function removeFromBackupJob(configDir: string, module: string): boolean {
  const obj = readModule(configDir, module);
  const deps = Array.isArray(obj.dependsOn)
    ? obj.dependsOn.filter((x): x is string => typeof x === "string")
    : [];
  if (!deps.includes("backup:vm")) return false;
  obj.dependsOn = deps.filter((d) => d !== "backup:vm");
  writeModule(configDir, module, obj);
  return true;
}
