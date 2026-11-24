// fake-client.ts — in-memory Client for offline unit tests (no pbs-controller,
// no PBS, no cluster). Records calls so tests can assert exactly what the manager
// asked the controller to do. Mirrors identity-manager/test/unit/fake-client.ts.

import { JobCoverage, Client, JobStatus, PurgeResult, RawDiscover, RawRuns, ScheduleBucket } from "../../src/types";

export class FakeClient implements Client {
  job: JobStatus = { jobId: null, vmids: [], storage: null, buckets: [], reachable: true };
  snapshots = new Map<string, string[]>();
  log: string[] = [];
  // Method names that throw when called — for failure-path tests (applyPlan
  // must continue past a failing action and report it).
  failOn = new Set<string>();

  seedJob(job: Partial<JobStatus>): void {
    this.job = { ...this.job, ...job };
  }
  seedSnapshots(module: string, snaps: string[]): void {
    this.snapshots.set(module, snaps);
  }

  // Seed a bucket job's membership (#627: coverage is the union over buckets,
  // so a test that only seeds `vmids` is only testing daily).
  seedBucket(bucket: ScheduleBucket, vmids: string[], jobId = `job-${bucket}`): void {
    this.job = {
      ...this.job,
      buckets: [...this.job.buckets.filter((b) => b.bucket !== bucket), { bucket, jobId, vmids }],
    };
    if (bucket === "daily") this.job = { ...this.job, jobId, vmids: [...vmids] };
  }

  jobStatus(): JobStatus {
    this.log.push("job-status");
    return {
      ...this.job,
      vmids: [...this.job.vmids],
      buckets: this.job.buckets.map((b) => ({ ...b, vmids: [...b.vmids] })),
    };
  }
  coverageOf = new Map<string, JobCoverage[] | null>();
  coverage(module: string): JobCoverage[] | null {
    this.log.push(`coverage ${module}`);
    return this.coverageOf.has(module) ? this.coverageOf.get(module)! : [];
  }
  // #789: vmid → what the controller's purge plan says (default: nothing there).
  purgePlans = new Map<string, Omit<PurgeResult, "purged">>();
  purge(vmid: string, yes: boolean): PurgeResult {
    this.log.push(`purge ${vmid}${yes ? " --yes" : ""}`);
    const p = this.purgePlans.get(vmid) ?? { vmid, store: "tappaas_backup", snapshots: 0, bytes: 0, refused: [] };
    return { ...p, refused: [...p.refused], purged: yes && p.refused.length === 0 && p.snapshots > 0 };
  }
  rawRuns: RawRuns = { reachable: false };
  rawDiscover: RawDiscover = { reachable: false };
  discover(): RawDiscover {
    this.log.push("discover");
    return this.rawDiscover;
  }
  runs(): RawRuns {
    this.log.push("runs");
    return this.rawRuns;
  }
  listSnapshots(module: string): string[] {
    this.log.push(`list ${module}`);
    return [...(this.snapshots.get(module) ?? [])];
  }
  removeFromJob(vmid: string, bucket?: string): void {
    if (this.failOn.has("removeFromJob")) throw new Error("simulated removeFromJob failure");
    this.log.push(`remove-from-job ${vmid}${bucket ? ` bucket=${bucket}` : ""}`);
    this.job = {
      ...this.job,
      vmids: this.job.vmids.filter((v) => v !== vmid),
      buckets: this.job.buckets.map((x) =>
        !bucket || x.bucket === bucket ? { ...x, vmids: x.vmids.filter((v) => v !== vmid) } : x,
      ),
    };
  }
  addToJob(vmid: string, retention?: string, bucket?: string): void {
    if (this.failOn.has("addToJob")) throw new Error("simulated addToJob failure");
    this.log.push(
      `add-to-job ${vmid}${retention ? ` retention=${retention}` : ""}${bucket ? ` bucket=${bucket}` : ""}`,
    );
    // Mirror pbs_place_vmid: a guest belongs to exactly ONE bucket, so an add
    // is a move — otherwise a test could not tell a re-add from a placement.
    const b = (bucket ?? "daily") as ScheduleBucket;
    const others = this.job.buckets
      .filter((x) => x.bucket !== b)
      .map((x) => ({ ...x, vmids: x.vmids.filter((v) => v !== vmid) }));
    const cur = this.job.buckets.find((x) => x.bucket === b);
    const merged = cur && cur.vmids.includes(vmid) ? cur.vmids : [...(cur?.vmids ?? []), vmid];
    this.job = {
      ...this.job,
      buckets: [...others, { bucket: b, jobId: cur?.jobId ?? `job-${b}`, vmids: merged }],
    };
    if (b === "daily") this.job = { ...this.job, vmids: merged };
    else this.job = { ...this.job, vmids: this.job.vmids.filter((v) => v !== vmid) };
  }
  applySchedule(spec: string): void {
    if (this.failOn.has("applySchedule")) throw new Error("simulated applySchedule failure");
    this.log.push(`apply-schedule ${spec}`);
  }
  backupRc = 0;
  backupNow(modules: string[]): number {
    this.log.push(`backup ${modules.join(" ")}`);
    return this.backupRc;
  }
  keyList(): void {
    this.log.push("key list");
  }
  keyExport(dest: string): void {
    this.log.push(`key export ${dest}`);
  }
  keyStatus(json: boolean): void {
    this.log.push(`key status${json ? " --json" : ""}`);
  }
  keyStamp(dir: string, label: string | null): void {
    this.log.push(`key stamp ${dir}${label ? ` ${label}` : ""}`);
  }
  keyImport(src: string): void {
    this.log.push(`key import ${src}`);
  }
}
