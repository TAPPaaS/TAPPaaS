// reconcile.ts — converge the resolved backup cascade → PBS (port of
// backup-manager.sh `reconcile`). The manager RESOLVES the Site→Environment→
// Module policy here (pure planning); the controller OWNS the PBS write
// (Client.addToJob / Client.applySchedule). NO PBS API is reimplemented here.
//
// Division of labour (ADR-007 verb-alignment #3, approved):
//   manager (this file)  : resolve the cascade, decide which modules belong in
//                          the shared PBS job + what schedule each resolves to,
//                          build the plan, drive apply.
//   controller           : add-to-job <vmid> / apply-schedule <spec> — the
//                          actual PBS mutation (reuses pbs_ensure_vmid etc.).
//
// reconcile is WHOLE-CLUSTER (iterates every deployed module) and PREVIEW by
// default; --apply commits. It is idempotent (the controller's add-to-job is a
// no-op when the vmid is already covered), so it is safe to run anytime.

import {
  listBackupModules,
  listModules,
  moduleArchived,
  moduleOptedIntoVmBackup,
  moduleVmid,
  resolvePolicy,
} from "./config";
import { readFileSync } from "fs";
import { join } from "path";
import { Action, Client, JobStatus, Plan, ScheduleBucket } from "./types";

// vmid → the bucket job that holds it, over EVERY managed bucket (ADR-012 D16).
// A coverage or idempotency question answered from the daily job alone reads
// `false` for a weekly- or monthly-scheduled guest that is backed up perfectly
// well — the second direction of #627.
//
// Legacy fallback: a pbs-controller that predates `.buckets` reports only
// the daily job's `vmids`. The manager and the controller are installed by
// different modules, so the manager can be the newer one; reading an empty
// bucket list as "nobody is in any job" would make it report every module as
// unbacked and re-add them all. The daily list stands in until the controller
// catches up.
export function jobBucketIndex(job: JobStatus): Map<string, ScheduleBucket> {
  const idx = new Map<string, ScheduleBucket>();
  if (job.buckets.length === 0) {
    for (const v of job.vmids) idx.set(v, "daily");
    return idx;
  }
  for (const b of job.buckets) {
    for (const v of b.vmids) idx.set(v, b.bucket);
  }
  return idx;
}

// The deprecated alwaysBackup list in backup.json, read while the shell still
// honours it, so reconcile never takes out a guest the backup module puts in.
function alwaysBackupVmids(configDir: string): string[] {
  try {
    const b = JSON.parse(readFileSync(join(configDir, "backup.json"), "utf8")) as { alwaysBackup?: unknown };
    const names = Array.isArray(b.alwaysBackup) ? b.alwaysBackup.filter((x): x is string => typeof x === "string") : [];
    return names.map((n) => moduleVmid(configDir, n)).filter((v): v is string => !!v);
  } catch {
    return [];
  }
}

export function computePlan(configDir: string, job: JobStatus, metricsState: string | null = null): Plan {
  const actions: Action[] = [];
  const warnings: string[] = [];

  if (!job.reachable) {
    warnings.push("PBS / cluster not reachable — reconcile is preview-only (controller offline)");
  }

  const liveBucketOf = jobBucketIndex(job);

  // Each module's resolved schedule decides WHICH job it belongs in — one
  // cluster backup job per distinct frequency (ADR-012 D16). The controller's
  // add-to-job carries the bucket, so a schedule change is a move between jobs.
  const buckets = new Set<string>();
  // Every vmid that belongs in a managed job: what the loop below places, plus
  // modules it only warns about, which must not be taken out for that.
  const keep = new Set<string>(alwaysBackupVmids(configDir));

  // Target discovery is the opted-in set (#544): real modules, shape-detected,
  // that declare a backup capability under dependsOn or integratesWith. It used
  // to be every *.json in config/ minus a five-name deny-list, which swept up
  // state files as phantom modules.
  for (const module of listBackupModules(configDir)) {
    const pol = resolvePolicy(configDir, module);
    if (!pol.enabled) continue; // disabled modules are not job members
    if (!moduleOptedIntoVmBackup(configDir, module)) continue; // backup:vm opt-in (not filesystem)
    // An archived module keeps its declaration so a restore re-wires itself,
    // but its VM is gone — adding it back makes vzdump error on a missing
    // guest (#627). delete-service.sh removed it on purpose; leave it out.
    if (moduleArchived(configDir, module)) continue;

    const vmid = moduleVmid(configDir, module);
    if (vmid) keep.add(vmid);
    if (!vmid) {
      warnings.push(`module '${module}' is wired into the PBS job but has no vmid — skipped`);
      continue;
    }

    if (!pol.scheduleBucket) {
      warnings.push(
        `module '${module}' has unsupported schedule '${pol.schedule}' — skipped ` +
          `(use daily | weekly | monthly | HH:MM; see 'backup-manager validate')`,
      );
      continue;
    }
    buckets.add(pol.scheduleBucket);

    // ensure-job-member: idempotent. Skip only when the vmid is already in the
    // job it RESOLVES to — a member sitting in another bucket needs the move,
    // which add-to-job performs (pbs_place_vmid adds here, removes there).
    if (job.reachable && liveBucketOf.get(vmid) === pol.scheduleBucket) continue;

    actions.push({
      kind: "ensure-job-member",
      target: `module '${module}' (vmid ${vmid}) → ${pol.scheduleBucket} PBS job (retention ${pol.retention})`,
      apply: (client: Client) => client.addToJob(vmid, pol.retention, pol.scheduleBucket ?? "daily"),
    });
  }

  // The other direction: a member of a managed job that no longer belongs in
  // one leaves it — its backup turned off, its backup:vm opt-in gone, or the
  // module archived. Its snapshots stay on PBS. A vmid no module owns is left
  // in place and reported: a guest nobody declared is never dropped unseen.
  if (job.reachable) {
    const owner = new Map<string, string>();
    for (const m of listModules(configDir)) {
      const v = moduleVmid(configDir, m);
      if (v) owner.set(v, m);
    }
    for (const [vmid, bucket] of Array.from(liveBucketOf.entries()).sort((a, b) => Number(a[0]) - Number(b[0]))) {
      if (keep.has(vmid)) continue;
      const module = owner.get(vmid);
      if (!module) {
        warnings.push(`vmid ${vmid} is in the ${bucket} PBS job but no module owns it — left in place`);
        continue;
      }
      const why = moduleArchived(configDir, module)
        ? "archived"
        : !moduleOptedIntoVmBackup(configDir, module)
          ? "no longer opts into backup:vm"
          : "backup turned off";
      actions.push({
        kind: "remove-job-member",
        target: `module '${module}' (vmid ${vmid}) ← ${bucket} PBS job (${why}; its backups stay)`,
        apply: (client: Client) => client.removeFromJob(vmid, bucket),
      });
    }
  }

  // Each distinct bucket in use gets its schedule asserted on its own job.
  // Several distinct schedules is now the NORMAL case, not a warning — that is
  // what buckets are for.
  for (const bucket of Array.from(buckets).sort()) {
    actions.push({
      kind: "apply-schedule",
      target: `${bucket} PBS job schedule`,
      apply: (client: Client) => client.applySchedule(bucket),
    });
  }

  // PBS's metric server (ADR-046 D1): pointed at the logging VM's metrics store
  // while the site's performance level is not off, removed when it is.
  if (metricsState !== null && metricsState !== "in-sync" && metricsState !== "absent") {
    actions.push({
      kind: "metrics-target",
      target:
        metricsState === "unwanted"
          ? "PBS metric server → remove (the site's performance level is off)"
          : `PBS metric server → push to the logging VM's metrics store (${metricsState === "missing" ? "not set" : "differs"})`,
      apply: (client: Client) => client.applyMetricsTarget?.(),
    });
  }

  return { actions, warnings };
}

export interface ApplyOutcome {
  applied: number;
  total: number;
  failures: { target: string; message: string }[];
}

// Apply a plan via the client (the controller mutations), continuing past a
// failing action so one bad mutation cannot silently strand the rest of the
// plan — the caller reports "applied N of M" and fails on any failure.
export function applyPlan(client: Client, plan: Plan): ApplyOutcome {
  const failures: { target: string; message: string }[] = [];
  let applied = 0;
  for (const a of plan.actions) {
    try {
      a.apply(client);
      applied++;
    } catch (e) {
      failures.push({
        target: `${a.kind}: ${a.target}`,
        message: e instanceof Error ? e.message : String(e),
      });
    }
  }
  return { applied, total: plan.actions.length, failures };
}
