// config.ts — load the module config domain that health-manager READS.
//
// "config/" means the TARGET system (~tappaas/config), per the ADR-007
// "config/ means the target system" convention. Default path resolves from
// TAPPAAS_CONFIG (or /home/tappaas/config); tests pass an explicit dir.
//
// health-manager owns NO config of its own — it reads the per-module JSONs that
// module-manager writes, plus (for the three-way diff) the git source JSON the
// module's `location` field points at.

import { existsSync, readFileSync, readdirSync } from "fs";
import { join } from "path";
import { defaultConfigDir } from "../../../lib/ts/src/config-io";
import { clusterNodeNames } from "../../../lib/ts/src/nodes";
import { ConfigModule } from "./types";
import { moduleSourceJson, moduleSourceOf } from "../../../lib/ts/src/instance";

export { defaultConfigDir };

// NOT config-io's asString: this one also stringifies numbers (module JSONs
// carry vmid as either "311" or 311); the shared helper returns "" for numbers.
function asString(v: unknown): string {
  if (typeof v === "string") return v;
  if (typeof v === "number") return String(v);
  return "";
}

// Parse one module JSON into a flat Record. inspect-vm.sh runs the on-disk JSON
// through `normalize_module_config` (the bash "Pattern A → flat" normalizer) so
// nested-shape configs resolve the same as flat ones.
// TODO(question): the bash `normalize_module_config` flattens a "Pattern A"
// nested module shape (variant/tier wrapper) into flat keys. This port reads
// flat keys only. Need the exact Pattern-A → flat mapping rules (which keys are
// nested, precedence) before the three-way diff matches inspect-vm.sh on
// nested-shape configs. PARKED — see returned question list.
export function readModuleJson(path: string): Record<string, unknown> | null {
  if (!existsSync(path)) return null;
  try {
    const o = JSON.parse(readFileSync(path, "utf8"));
    return o && typeof o === "object" ? (o as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

// Node hostnames: the cluster's nodes, their pvehost instances (lib/ts
// nodes.ts — the bash `get_all_node_hostnames` reads the same). An empty array
// means "fall back to the tappaas1..9 scan" (the CliClusterClient does that).
// Read here so the inspection logic and the SSH client share one source of truth.
export function siteNodeHostnames(configDir: string): string[] {
  return clusterNodeNames(configDir);
}

// Enumerate the configured modules (the JSONs in config/ that carry a vmid).
// Non-module configs (site.json, firewall.json, zones.json, …) lack a vmid and
// are skipped — exactly as inspect-cluster.sh does.
export function loadConfigModules(configDir: string, defaultNode: string): ConfigModule[] {
  if (!existsSync(configDir)) return [];
  const out: ConfigModule[] = [];
  for (const f of readdirSync(configDir)) {
    if (!f.endsWith(".json")) continue;
    const raw = readModuleJson(join(configDir, f));
    if (!raw) continue;
    const vmidStr = asString(raw.vmid);
    if (!vmidStr) continue;
    const vmid = Number(vmidStr);
    if (!Number.isFinite(vmid)) continue;
    out.push({
      module: f.slice(0, -".json".length),
      vmid,
      node: asString(raw.node) || defaultNode,
      status: asString(raw.status),
      suspended: raw.suspended === true,
      suspendedNoUpdate: raw.suspendedNoUpdate === true,
      updateTime: asString(raw.updateTime) || undefined,
      pauseOk: raw.pauseOk === true,
      pausePriority: Number.isFinite(Number(raw.pausePriority)) && raw.pausePriority !== undefined && raw.pausePriority !== null ? Number(raw.pausePriority) : 50,
      stack: asString(raw.stack).toLowerCase(),
    });
  }
  return out;
}

// Statuses that take a module OUT of the managed lifecycle: `archived` (#215 —
// delete-module.sh --archive removed the VM but kept the config for restore) and
// `external` (#216 — guest managed outside TAPPaaS). Every other value is
// managed, INCLUDING `Deprecated`: unmaintained is not decommissioned, and such
// a VM still has to pass liveness and disk checks.
//
// Do NOT test `status === ""` here (#441): configs carry Production/Testing/
// Development routinely, so an empty-string test excludes every real module and
// silently empties the gates.
const UNMANAGED_STATUSES = new Set(["archived", "external"]);

export function isManaged(m: ConfigModule): boolean {
  return !UNMANAGED_STATUSES.has(m.status.trim().toLowerCase());
}

// Managed and not suspended: what a check that probes the guest itself (a CVE
// scan, a route probe) looks at. A suspended guest is stopped on purpose, so
// probing it only reports that it is stopped; the module check reports the
// suspension itself, which is why isManaged keeps it.
export function isWatched(m: ConfigModule): boolean {
  return isManaged(m) && !m.suspended;
}

// Resolve the git source JSON for an instance via its `location` field — the
// Released column in the three-way diff. The source is the MODULE's JSON,
// <location>/<module>.json with the module named by the directory (ADR-026
// D6.3); the instance name is tried only as a fallback for a layout that does
// not follow the convention. Never `vmname`: that is an instance name too.
// Returns null when absent.
export function resolveGitJson(
  configDir: string,
  instance: string,
): Record<string, unknown> | null {
  const cfg = readModuleJson(join(configDir, `${instance}.json`));
  const location = moduleSourceOf(cfg);
  if (!location) return null;
  for (const cand of [moduleSourceJson(location), join(location, `${instance}.json`)]) {
    const g = readModuleJson(cand);
    if (g) return g;
  }
  return null;
}
