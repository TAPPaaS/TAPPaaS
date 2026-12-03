// checks.ts — the health gates aggregated under `validate`.
//
// Per ADR-007 §Health, health `validate` is SPECIAL: it does not check that
// config is well-formed (that's the other managers) — it ASSERTS THE LIVE SYSTEM
// IS HEALTHY by running the health gates against the running cluster and exiting
// non-zero if any fail. The current check-*.sh scripts become these checks.
//
// Gates ported here:
//   - disk-threshold   (= check-disk-threshold.sh, READ-ONLY subset — see note)
//   - memory-commitment (#569: physical RAM vs what running guests are entitled to)
//   - guest-memory      (per guest: declared vs allocated vs used)
//   - backup-status    (was check-backup-status.sh; reads `backup-manager list --json`)
//   - backup-keys      (#874: does a key stick hold the escrow's keys as they are — WARN)
//   - service-liveness (guest-agent ping / running-state — see TODO)
//   - pending-reboot   (#730: guests whose update is waiting for a reboot)
//   - guest-system     (ADR-050 P2: a NixOS guest runs a system TAPPaaS did not build — FAIL)
//   - cve-status       (ADR-011: the last security scan — WARN, never FAIL)
//   - switch-ports     (#853: a switch port unrecorded and not parked, or set
//                       otherwise than its record — WARN)
//   - signature-status (ADR-033 D10: is what each repository runs a signed release)
//   - mlag-pairs        (#847: a LAG across an MLAG pair has a member on each
//                       peer and the mlag-id its record has — WARN)
//   - control-plane-trust (ADR-035 D7: a module's controller from an unverified
//                       repository in a foundation manager — WARN)
//   - ipv6-egress       (#875: the firewall's IPv6 router and a public IPv6
//                       address answering from inside the site — WARN)
//   - mail-queue        (#946: a node's Postfix holds mail it has not delivered
//                       for over an hour — the site's notices — WARN)

import { spawnGuarded } from "../../../lib/ts/src/exec";
import { join } from "path";
import { isManaged, loadConfigModules, readModuleJson, siteNodeHostnames } from "./config";
import { CheckResult, CheckRow, CheckStatus, CheckSubject, ClusterClient, ConfigModule, GuestMemory, HealthReport, NodeCapacity, StoragePool } from "./types";
import { existsSync, readFileSync } from "fs";
import { checkCveStatus } from "./security";
import { checkSignatureStatus } from "./signatures";
import { checkOpenAlerts } from "./alerts";
import { checkControlPlaneTrust } from "./controlplane";
import { checkPlatformMove } from "./platformmove";
import { checkCmdb } from "./cmdbsweep";
import { checkMlagPairs } from "./mlag";
import { checkIpv6Egress } from "./ipv6egress";
import { checkInternet } from "./internet";
import { primaryLocation } from "../../../lib/ts/src/locations";
import { countedMem } from "./memcount";

// Resolve a guest's `<vmname>.<zone0>.internal` target, as check-disk-threshold.sh
// does (defaulting zone0 to "mgmt"), for the gates that probe a guest over SSH.
const mod = (name: string): CheckSubject => ({ kind: "module", name });
const nodeOf = (name: string): CheckSubject => ({ kind: "node", name });

export function guestTarget(configDir: string, module: string): string | null {
  const raw = readModuleJson(join(configDir, `${module}.json`));
  if (!raw) return null;
  // The firewall (OPNsense) has no tappaas user: its own controller reaches it
  // as root. Probing it as tappaas failed every gate's every run, four sshd
  // "Invalid user" lines each time, which a brute-force rule reads (ADR-050).
  if (/\/network\/?$/.test(String(raw.moduleSource ?? raw.location ?? ""))) return null;
  // Pattern A keeps zone0 (and possibly vmname) under .config: a flat read
  // sent every such guest to <name>.mgmt.internal, which does not resolve.
  const vn = configField(raw, "vmname");
  const z0 = configField(raw, "zone0");
  const vmname = typeof vn === "string" && vn ? vn : module;
  const zone0 = typeof z0 === "string" && z0 ? z0 : "mgmt";
  return `${vmname}.${zone0}.internal`;
}

// The target a guest's probes run against: its DNS name, or for an LXC module
// `lxc:<node>:<vmid>` (`kind: lxc`, or a module on cluster:lxc), which the client
// reaches through `pct exec` on the node it runs on (#901) — a container needs no SSH of its own, as the security scan.
export function probeTarget(client: ClusterClient, configDir: string, m: ConfigModule): string | null {
  const raw = readModuleJson(join(configDir, `${m.module}.json`));
  const deps = raw && Array.isArray(raw.dependsOn) ? (raw.dependsOn as unknown[]) : [];
  if (raw && (configField(raw, "kind") === "lxc" || deps.includes("cluster:lxc"))) {
    return `lxc:${client.actualNode(m.node, m.vmid) || m.node}:${m.vmid}`;
  }
  return guestTarget(configDir, m.module);
}

// ── disk-threshold gate ───────────────────────────────────────────────
// check-disk-threshold.sh ALSO auto-grows the disk by 50% when over threshold.
// That is a MUTATION and does NOT belong in a read-only health assertion, so the
// gate here only ASSERTS usage < threshold (the resize stays in the .sh / an ops
// tool). A guest over threshold = FAIL; unreachable = SKIP (matches the .sh,
// which warns + exits 0 when a VM is unreachable).
export function checkDiskThreshold(
  client: ClusterClient,
  configDir: string,
  defaultNode: string,
  threshold: number,
): CheckResult {
  const modules = loadConfigModules(configDir, defaultNode).filter(isManaged);
  const over: string[] = [];
  const findings: CheckRow[] = [];
  const judged: CheckSubject[] = [];
  let probed = 0;
  for (const m of modules) {
    const target = probeTarget(client, configDir, m);
    if (!target) continue;
    const pct = client.diskUsagePct(target);
    if (pct === null) continue; // unreachable → skip this guest
    probed++;
    judged.push(mod(m.module));
    if (pct >= threshold) {
      over.push(`${m.module} (${pct}%)`);
      findings.push({ status: "fail", text: `/ at ${pct}%, over ${threshold}%`, subject: mod(m.module) });
    }
  }
  if (probed === 0) {
    return { name: "disk-threshold", status: "skip", detail: "no reachable guests probed" };
  }
  if (over.length > 0) {
    return {
      name: "disk-threshold",
      status: "fail",
      detail: `over ${threshold}%: ${over.join(", ")}`,
      findings,
      judged,
    };
  }
  return {
    name: "disk-threshold",
    status: "pass",
    detail: `${probed} guest(s) under ${threshold}%`,
    judged,
  };
}

// ── backup-status gate (was check-backup-status.sh) ───────────────────
// Shells out to the TS `backup-manager list --json` (which replaced the retired
// backup-status.sh — a JSON array of {module, environment, enabled, retention,
// residency, optedIn, archived, inPbsJob}) and flags modules that are DISABLED
// or opted-in-but-not-in-the-PBS-job. Skips cleanly when the backup tooling is
// unavailable (preserves the historical exit-0 behavior).
//
// #627 split the DECLARATION (optedIn) from real job membership (inPbsJob).
// Before that this gate had only the merged flag, and read it as membership:
// every module that had never declared backup:vm — `cluster`, `templates`,
// anything provider-only — was reported "not in PBS job", so the gate stood
// FAIL on a healthy cluster and the failure carried no information. Backup is
// OPT-IN (ADR-012 §3.1); only a module that asked and did not get it is a
// finding.
export function checkBackupStatus(configDir: string): CheckResult {
  const bin = process.env.BACKUP_MANAGER_BIN ?? "backup-manager";
  const r = spawnGuarded(bin, ["list", "--config-dir", configDir, "--json"], {
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  if (r.error || r.status !== 0) {
    return { name: "backup-status", status: "skip", detail: "backup tooling unavailable" };
  }
  let arr: unknown;
  try {
    arr = JSON.parse(r.stdout ?? "");
  } catch {
    return { name: "backup-status", status: "skip", detail: "backup status not parseable" };
  }
  if (!Array.isArray(arr)) {
    return { name: "backup-status", status: "skip", detail: "no backup entries" };
  }
  // A backup-manager that predates the split cannot answer this: its inPbsJob
  // IS the declaration, so "opted in but not a member" is not expressible.
  // Say so rather than passing an unasked question (or re-raising the old
  // false FAIL).
  if (arr.length > 0 && !("optedIn" in (arr[0] as Record<string, unknown>))) {
    return {
      name: "backup-status",
      status: "skip",
      detail: "backup status predates the optedIn/inPbsJob split",
    };
  }
  const disabled: string[] = [];
  const onPurpose: string[] = [];
  const uncovered: string[] = [];
  const findings: CheckRow[] = [];
  for (const e of arr) {
    const o = e as Record<string, unknown>;
    const mod = typeof o.module === "string" ? o.module : "?";
    const reason = typeof o.reason === "string" ? o.reason.trim() : "";
    // Off with a reason is a decision (a guest rebuilt from config): told, not
    // failed. Off without one is still a failure.
    if (o.enabled === false && reason !== "") {
      onPurpose.push(mod);
      findings.push({ status: "pass", text: `not backed up on purpose: ${reason}`, subject: { kind: "module", name: mod } });
    } else if (o.enabled === false) {
      disabled.push(mod);
      findings.push({ status: "fail", text: "backup disabled", subject: { kind: "module", name: mod } });
    }
    // archived: the VM was deliberately destroyed and its snapshots kept, so
    // absence from the job is the correct state, not a coverage gap.
    else if (o.enabled === true && o.optedIn === true && o.archived !== true && o.inPbsJob === false) {
      uncovered.push(mod);
      findings.push({ status: "fail", text: "opted in, not in the PBS job", subject: { kind: "module", name: mod } });
    }
  }
  const offNote = onPurpose.length ? `; off on purpose: ${onPurpose.join(", ")}` : "";
  if (disabled.length === 0 && uncovered.length === 0) {
    return {
      name: "backup-status",
      status: "pass",
      detail: `${arr.length - onPurpose.length} module(s) covered${offNote}`,
      ...(findings.length ? { findings } : {}),
    };
  }
  const parts: string[] = [];
  if (disabled.length) parts.push(`disabled: ${disabled.join(", ")}`);
  if (onPurpose.length) parts.push(`off on purpose: ${onPurpose.join(", ")}`);
  if (uncovered.length) parts.push(`not in PBS job: ${uncovered.join(", ")}`);
  return { name: "backup-status", status: "fail", detail: parts.join("; "), findings };
}

// ── service-liveness gate ─────────────────────────────────────────────
// TODO(question): "service liveness" is listed in ADR-007 §Health ("…, service
// liveness, …") but there is no check-service-liveness.sh today. The DESIGN.md
// mentions `qm guest cmd <vmid> ping` (guest-agent health). Two candidate
// definitions: (a) every MANAGED config module's VM is in pvesh status=running;
// (b) additionally guest-agent ping responds. This first pass implements (a)
// from clusterResources() — a configured-but-not-running managed module = FAIL.
// PARKED: confirm whether (a) suffices or guest-agent ping is required.
export const SUSPENDED_STALE_DAYS = 14;

// Days since a module's updateTime (YYYYMMDD-HH:MM:SS); 0 when unknown.
export function daysSince(updateTime: string | undefined, now: Date): number {
  const m = /^(\d{4})(\d{2})(\d{2})-(\d{2}):(\d{2}):(\d{2})$/.exec(updateTime ?? "");
  if (!m) return 0;
  const t = new Date(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]).getTime();
  return (now.getTime() - t) / 86_400_000;
}

export function checkServiceLiveness(
  client: ClusterClient,
  configDir: string,
  defaultNode: string,
  now: Date = new Date(),
): CheckResult {
  const running = new Set(
    client.clusterResources().filter((g) => g.status === "running").map((g) => g.vmid),
  );
  // A suspended module is stopped on purpose (#428): reported, never "down".
  const all = loadConfigModules(configDir, defaultNode).filter(isManaged);
  const suspended = all.filter((m) => m.suspended).map((m) => m.module);
  const managed = all.filter((m) => !m.suspended);
  const paused = suspended.length > 0 ? `; suspended: ${suspended.join(", ")}` : "";
  const down = managed.filter((m) => !running.has(m.vmid)).map((m) => m.module);
  // The nightly update patches a suspended module (#890); one it has not
  // reached for SUSPENDED_STALE_DAYS — it never fitted on its node — is said.
  // A config with no updateTime is not judged: it says nothing about when.
  const stale = all.filter((m) => m.suspended && !m.suspendedNoUpdate && daysSince(m.updateTime, now) > SUSPENDED_STALE_DAYS);
  const findings: CheckRow[] = [
    ...down.map((m): CheckRow => ({ status: "fail", text: "not running", subject: mod(m) })),
    ...suspended.map((m): CheckRow => {
      const s = stale.find((x) => x.module === m);
      return s
        ? { status: "warn", text: `suspended, not patched since ${s.updateTime} — it has not fitted on its node to be patched`, subject: mod(m) }
        : { status: "skip", text: "suspended", subject: mod(m) };
    }),
  ];
  const judged = all.map((m) => mod(m.module));
  if (down.length > 0) {
    return { name: "service-liveness", status: "fail", detail: `not running: ${down.join(", ")}${paused}`, findings, judged };
  }
  if (stale.length > 0) {
    return {
      name: "service-liveness",
      status: "warn",
      detail: `${managed.length} managed module(s) running${paused}; not patched for over ${SUSPENDED_STALE_DAYS} days: ${stale.map((m) => m.module).join(", ")}`,
      findings,
      judged,
    };
  }
  // Report the population, not just the verdict: a bare "all managed modules
  // running" over an EMPTY set read as PASS for as long as #441 was live.
  if (managed.length === 0) {
    return { name: "service-liveness", status: "skip", detail: "no managed modules configured" };
  }
  return {
    name: "service-liveness",
    status: "pass",
    detail: `${managed.length} managed module(s) running${paused}`,
    ...(findings.length > 0 ? { findings } : {}),
    judged,
  };
}

export interface ValidateOpts {
  configDir: string;
  defaultNode: string;
  threshold: number;
  // #569: percent of a node's physical RAM that committed memory may reach
  // before the gate fails. 100 = "promised more than it has".
  memoryThreshold: number;
  timed?: (gate: string, ms: number) => void; // told each gate's duration (assess --timing)
}

// Aggregate all gates; `failed` counts FAIL (not skip). Caller maps failed>0 → exit 1.
// ── memory-commitment gate (#569) ─────────────────────────────────────
// Answering "is this node overcommitted, and by how much" needed raw SSH before
// this: module-manager knows each module's declared memory but never aggregates
// it, and site-manager lists nodes without their capacity.
//
// COMMITTED, not used. Without ballooning a guest's declared memory is pinned by
// the host whether the guest wants it or not, so `committed` is the number that
// decides whether another guest fits — and `used` can exceed it perfectly
// legitimately, because ZFS ARC and host overhead live outside any guest.
//
// Over 100% is a FAIL: the node has promised more than it has. A node at 0% (no
// running guests) is reported, not hidden — an empty node next to a full one is
// a placement problem worth seeing.
const GIB = 1024 ** 3;
const gib = (b: number): string => (b / GIB).toFixed(1);

export function checkMemoryCommitment(client: ClusterClient, threshold: number): CheckResult {
  let caps: NodeCapacity[];
  try {
    caps = client.nodeCapacity();
  } catch (e) {
    return {
      name: "memory-commitment",
      status: "skip",
      detail: `cluster capacity unavailable: ${(e as Error).message}`,
    };
  }
  if (caps.length === 0) {
    return { name: "memory-commitment", status: "skip", detail: "no nodes reported" };
  }
  const parts: string[] = [];
  const over: string[] = [];
  const findings: CheckRow[] = [];
  for (const c of caps) {
    const pct = c.physicalMem > 0 ? (100 * c.committedMem) / c.physicalMem : 0;
    parts.push(`${c.node} ${gib(c.committedMem)}/${gib(c.physicalMem)}G ${pct.toFixed(0)}%`);
    if (pct >= threshold) over.push(`${c.node} at ${pct.toFixed(0)}%`);
    findings.push({
      status: pct >= threshold ? "fail" : "pass",
      text: `${gib(c.committedMem)}/${gib(c.physicalMem)}G committed, ${pct.toFixed(0)}%`,
      subject: nodeOf(c.node),
    });
  }
  if (over.length > 0) {
    return {
      name: "memory-commitment",
      status: "fail",
      detail: `committed memory at or over ${threshold}% of physical: ${over.join(", ")} — [${parts.join("; ")}]`,
      findings,
    };
  }
  return { name: "memory-commitment", status: "pass", detail: parts.join("; "), findings };
}

// ── update-capacity pre-flight (#833, #880, #891) ──────────────────────
// What a node WILL commit once the sweep has converged every guest: a running
// guest counts at what it commits (countedMem: a VM its memory, a container its
// week of use) with the memory its config asks for. The memory-commitment gate
// counts the live size, which is too late for a sweep about to grow a guest —
// on a 2.0 site with sizes tuned in Proxmox, the first converge took identity
// 1.75G→4G and the node out of memory, killing cicd's own VM mid-sweep. The
// sweep runs this before it touches a module.
//
// Growth is the only thing it acts on. A node already over `threshold` that the
// update does not grow is running that way today: refusing the update would
// leave it as full and unpatched, so it warns (#880). Growth that fits warns
// too (the operator sees RAM change). Growth that does not fit is HELD (#891):
// smallest growth first, each that keeps the node under the threshold is let
// through, the rest are named in `held` — the sweep updates those modules with
// their current memory and the next update tries again. Nothing else on the
// node, or on any other node, waits for it. `adding` names a module about to be
// installed (install-module.sh): its configured memory lands on its node as
// new, and an install that takes its node to the threshold is refused — there
// is no current size to keep.
const MIB = 1024 ** 2;

export interface HeldGrowth {
  module: string;
  node: string;
  from: number; // bytes it has now
  to: number; // bytes its config asks for
}

export interface UpdateCapacityResult extends CheckResult {
  held: HeldGrowth[];
}

export function checkUpdateCapacity(
  client: ClusterClient,
  configDir: string,
  defaultNode: string,
  threshold: number,
  adding?: string,
): UpdateCapacityResult {
  let caps: NodeCapacity[];
  try {
    caps = client.nodeCapacity();
  } catch (e) {
    return { name: "update-capacity", status: "skip", detail: `cluster capacity unavailable: ${(e as Error).message}`, held: [] };
  }
  if (caps.length === 0) return { name: "update-capacity", status: "skip", detail: "no nodes reported", held: [] };
  const wanted = new Map<number, { module: string; mem: number }>();
  let added: { module: string; node: string; mem: number; vmid: number } | undefined;
  for (const m of loadConfigModules(configDir, defaultNode).filter(isManaged)) {
    const raw = readModuleJson(join(configDir, `${m.module}.json`)) ?? {};
    const mem = Number(configField(raw, "memory"));
    if (!Number.isFinite(mem) || mem <= 0) continue;
    wanted.set(m.vmid, { module: m.module, mem: mem * MIB });
    if (m.module === adding) {
      added = { module: m.module, node: String(configField(raw, "node") ?? "") || m.node, mem: mem * MIB, vmid: m.vmid };
    }
  }
  // Already a running guest: a re-install adds nothing. A stopped one (a
  // suspended module about to be resumed and patched, #890) lands on the node
  // it is on, at its configured memory.
  //
  // #946: a stopped guest is also judged against what its node has in use NOW
  // (the guests, the ZFS ARC, the host): the commitment above counts only what
  // running guests are promised, and a node at 80% committed with a large ARC
  // had no room for one more — the OOM killer took a running VM instead. Not
  // for a new install: a guest that does not exist yet is the commitment's.
  const guest = added ? caps.flatMap((c) => c.guests).find((g) => g.vmid === added!.vmid) : undefined;
  let resuming = false;
  if (added && guest?.status === "running") added = undefined;
  else if (added && guest) {
    added = { ...added, node: guest.node, mem: countedMem(guest, added.mem) };
    resuming = true;
  }
  const rows: CheckRow[] = [];
  const held: HeldGrowth[] = [];
  const rank: Record<CheckStatus, number> = { skip: 0, pass: 1, warn: 2, fail: 3 };
  let worst: CheckStatus = "pass";
  for (const c of caps) {
    const limit = (threshold / 100) * c.physicalMem;
    let current = 0;
    const growths: { module: string; delta: number; from: number; to: number }[] = [];
    for (const g of c.guests.filter((x) => x.status === "running")) {
      const now = countedMem(g);
      current += now;
      const w = wanted.get(g.vmid);
      if (!w || w.mem <= g.declaredMem) continue;
      // A container's raised limit commits nothing until it is used.
      const next = countedMem(g, w.mem);
      if (next > now) growths.push({ module: w.module, delta: next - now, from: g.declaredMem, to: w.mem });
    }
    let projected = current;
    const grows: string[] = [];
    const heldHere: string[] = [];
    for (const gr of growths.sort((a, b) => a.delta - b.delta || a.module.localeCompare(b.module))) {
      if (projected + gr.delta < limit || c.physicalMem === 0) {
        projected += gr.delta;
        grows.push(`${gr.module} ${gib(gr.from)}→${gib(gr.to)}G`);
      } else {
        held.push({ module: gr.module, node: c.node, from: gr.from, to: gr.to });
        heldHere.push(`${gr.module} ${gib(gr.from)}→${gib(gr.to)}G`);
      }
    }
    let installOver = false;
    let inUseNote = "";
    if (added && added.node === c.node) {
      projected += added.mem;
      grows.push(`${resuming ? "start" : "new"} ${added.module} ${gib(added.mem)}G`);
      installOver = projected >= limit;
      if (resuming && c.usedMem > 0 && c.physicalMem > 0) {
        const live = c.usedMem + added.mem;
        const livePct = (100 * live) / c.physicalMem;
        if (live >= limit) {
          installOver = true;
          inUseNote = ` (in use now ${gib(c.usedMem)}G, guests, ZFS ARC and host: starting ${added.module} would reach ${livePct.toFixed(0)}%)`;
        }
      }
    }
    const pct = c.physicalMem > 0 ? (100 * projected) / c.physicalMem : 0;
    const over = pct >= threshold;
    const status: CheckStatus = installOver ? "fail" : over || grows.length || heldHere.length ? "warn" : "pass";
    if (rank[status] > rank[worst]) worst = status;
    const nowPct = c.physicalMem > 0 ? (100 * current) / c.physicalMem : 0;
    rows.push({
      status,
      text: `${c.node}: ${gib(projected)}/${gib(c.physicalMem)}G ${pct.toFixed(0)}% after the update` +
        (grows.length ? ` (grows ${grows.join(", ")}; ${nowPct.toFixed(0)}% now)` : "") +
        (heldHere.length ? ` (holds back ${heldHere.join(", ")})` : "") +
        (over && !grows.length && !heldHere.length ? " (already so, nothing grows)" : "") +
        inUseNote,
      subject: nodeOf(c.node),
    });
  }
  const bad = rows.filter((r) => r.status === "fail");
  const notes: string[] = [];
  if (held.length) {
    notes.push(`${held.map((h) => `${h.module} on ${h.node} ${gib(h.from)}→${gib(h.to)}G`).join("; ")} — does not fit under ${threshold}%: ` +
      "updated with its current memory; the next update applies the growth once there is room (lower a guest's memory, move one with modify --set node=, or add RAM)");
  }
  const overNoGrowth = rows.filter((r) => r.status === "warn" && r.text.includes("already so"));
  const growing = rows.filter((r) => r.status === "warn" && r.text.includes("(grows"));
  if (overNoGrowth.length) notes.push(`${overNoGrowth.map((r) => r.text).join("; ")} — over ${threshold}% but the update adds nothing: rebalance when you can`);
  if (growing.length) notes.push(`${growing.map((r) => r.text).join("; ")} — memory changes`);
  return {
    name: "update-capacity",
    status: worst,
    detail: bad.length > 0
      ? resuming
        ? `${bad.map((r) => r.text).join("; ")} — starting ${adding} would reach ${threshold}% of its node's RAM: it stays stopped; give it less memory, move it or another module to a node with room, or add RAM`
        : `${bad.map((r) => r.text).join("; ")} — starting ${adding} would reach ${threshold}%: put it on another node, give it less memory, or move a module off first`
      : notes.length > 0
        ? notes.join(" · ")
        : `every node under ${threshold}% of its RAM after the update`,
    rows,
    held,
  };
}

// ── guest-memory report ───────────────────────────────────────────────
// Three numbers per guest, because two cannot tell the cases apart:
//
//   declared - allocated memory the guest has NEVER TOUCHED. QEMU backs a page
//                        on first write, so this costs nothing and ballooning
//                        has nothing to reclaim from it.
//   allocated - used     memory the guest touched and then freed, or keeps as
//                        page cache. The host still holds it. THIS is the only
//                        part a balloon driver could give back.
//
// Measured on hrossen: 60G declared, 31.9G allocated, ~20G used. A two-column
// report would have said "balloon everything"; the third column says most of
// the gap was never taken in the first place.
//
// An UNMEASURED guest is reported as such and never as a number. Without an
// agent Proxmox reports the host's own view as the guest's usage, so a FreeBSD
// firewall using 1.15G of 8G read as 8.0G of 8.0G — "full", and precisely
// backwards. Printing that figure would send an operator away from the one VM
// on the system with real memory to reclaim.
//
// `used` is what the guest cannot give up: total minus available from the
// balloon statistics (balloon.ts). Proxmox's own figure is total minus MemFree,
// which counts page cache as used, so every busy Linux guest read about 90% and
// a Nix builder with 1G in use read 93% of 16G. The row shows the cache, because
// that is the part the guest gives up the moment anything asks: it counts in the
// gap and not in `used`. A VM with no available figure (Windows) keeps Proxmox's
// and the row says so. A container's figure leaves out file cache already.
export function checkGuestMemory(client: ClusterClient): CheckResult {
  let caps: NodeCapacity[];
  try {
    caps = client.nodeCapacity();
  } catch (e) {
    return { name: "guest-memory", status: "skip", detail: `unavailable: ${(e as Error).message}` };
  }
  const guests = caps.flatMap((c) => c.guests);
  if (guests.length === 0) {
    return { name: "guest-memory", status: "skip", detail: "no guests" };
  }

  // A module is short of memory when it is USING most of what it was given.
  // Over-declaring is waste, not danger, and must not be dressed as either.
  const CRITICAL = 90;
  const WARN = 75;
  const pad = (t: string, n: number): string => (t.length >= n ? t : t + " ".repeat(n - t.length));
  const col = (b: number): string => pad(`${gib(b)}G`, 8);

  const cacheNote = (g: GuestMemory): string =>
    g.availableMem === undefined ? ", cache counts as used" : g.cacheMem === undefined ? "" : `, cache ${gib(g.cacheMem)}G`;

  type Row = { g: GuestMemory; gap: number; pct: number; status: CheckStatus };
  const rows: Row[] = guests.map((g) => {
    const running = g.status === "running";
    const gap = running && g.measured && g.residentMem > g.usedMem ? g.residentMem - g.usedMem : 0;
    const pct = running && g.measured && g.declaredMem > 0 ? (100 * g.usedMem) / g.declaredMem : -1;
    let status: CheckStatus = "pass";
    if (!running) status = "skip";
    else if (g.residentMem > 0 && g.residentMem > g.declaredMem * 1.05) status = "fail";
    else if (!g.measured) status = "skip";
    else if (pct >= CRITICAL) status = "fail";
    else if (pct >= WARN) status = "warn";
    return { g, gap, pct, status };
  });
  // Largest gap first: the reader's eye should land on the most reclaimable.
  rows.sort((a, b) => b.gap - a.gap || b.g.declaredMem - a.g.declaredMem);

  const out: CheckRow[] = rows.map(({ g, gap, pct, status }) => {
    const name = pad(g.name || String(g.vmid), 16);
    const subject = g.name ? { subject: mod(g.name) } : {};
    if (g.status !== "running") return { status, text: `${name}${pad("(stopped)", 30)}`, ...subject };
    const used = g.measured ? col(g.usedMem) : pad("unmeasured", 8);
    const note = !g.measured
      ? "  usage figure is the host's, not the guest's"
      : g.type === "lxc"
        ? `  ${pct.toFixed(0)}% of its LXC limit`
        : `  ${pct.toFixed(0)}% of declared, gap ${gib(gap)}G${cacheNote(g)}`;
    return { status, text: `${name}${col(g.declaredMem)}${col(g.residentMem)}${used}${note}`, ...subject };
  });

  // TWO totals, because the columns do not mean the same thing for both kinds.
  // A VM's declared memory is an ALLOCATION the host must find; an LXC's is a
  // LIMIT it may never reach. Adding them produces a number that describes
  // nothing — 106G on an estate whose VMs were promised 60G.
  const run = rows.filter((r) => r.g.status === "running");
  const vms = run.filter((r) => r.g.type !== "lxc");
  const cts = run.filter((r) => r.g.type === "lxc");
  const sum = (rs: Row[], f: (r: Row) => number): number => rs.reduce((a, r) => a + f(r), 0);
  const line = (label: string, rs: Row[], tail: string): CheckRow => ({
    status: "pass",
    text:
      `${pad(label, 16)}${col(sum(rs, (r) => r.g.declaredMem))}` +
      `${col(sum(rs, (r) => r.g.residentMem))}` +
      `${col(sum(rs, (r) => (r.g.measured ? r.g.usedMem : 0)))}  ${tail}`,
  });
  if (vms.length > 0) {
    out.push(line("── VM totals", vms, `reclaimable ${gib(sum(vms, (r) => r.gap))}G`));
  }
  if (cts.length > 0) {
    out.push(line("── LXC totals", cts, "declared is a limit, not an allocation"));
  }

  // Nothing running means nothing measured — the rows still list what is there,
  // but the gate asserts nothing.
  const worst: CheckStatus =
    run.length === 0
      ? "skip"
      : rows.some((r) => r.status === "fail")
        ? "fail"
        : rows.some((r) => r.status === "warn")
          ? "warn"
          : "pass";
  // The header names the columns and the ordering. What the numbers MEAN — why
  // the gap is the only reclaimable part, where the WARN and FAIL bands sit —
  // belongs in README/DESIGN, not in every run of the report.
  const detail = "declared / allocated / used, largest gap first";
  return { name: "guest-memory", status: worst, detail, rows: out };
}

// ── pending-reboot gate (#730) ─────────────────────────────────────────
// A guest whose update is waiting for a reboot: automaticReboot=false, a backup
// holding it, or the controller updating itself (update-os.sh skips all three
// and says DEFERRED:). Since #728 that can be a whole release move staged for
// the next boot, not just a kernel — the guest still RUNS the old release. A
// switched one runs the new userspace on the old kernel; the row says which.
//
// WARN, never FAIL: a pending reboot is debt, not an outage, and a site that
// reboots by hand in its own window is healthy while it waits. Derived on the
// guest (see PendingReboot), so a reboot by any route clears it.
const release = (v: string): string => /^\d+\.\d+/.exec(v)?.[0] ?? "";

export function checkPendingReboot(
  client: ClusterClient,
  configDir: string,
  defaultNode: string,
): CheckResult {
  const modules = loadConfigModules(configDir, defaultNode).filter(isManaged);
  const rows: CheckRow[] = [];
  const judged: CheckSubject[] = [];
  let probed = 0;
  for (const m of modules) {
    const target = probeTarget(client, configDir, m);
    if (!target) continue;
    const p = client.pendingReboot(target);
    if (p === null) continue; // unreachable → skip this guest
    probed++;
    judged.push(mod(m.module));
    if (!p.pending) continue;
    const from = release(p.booted);
    const to = release(p.next);
    const what =
      p.os !== "nixos"
        ? "the OS asks for a reboot"
        : from && to && from !== to
          ? p.active
            ? `release move ${from} -> ${to} active, still on the ${from} kernel`
            : `release move ${from} -> ${to} staged, still running ${from}`
          : `booted ${p.booted || "?"}, next boot ${p.next || "?"}`;
    rows.push({ status: "warn", text: `${m.module.padEnd(16)}${what}`, subject: mod(m.module) });
  }
  if (probed === 0) {
    return { name: "pending-reboot", status: "skip", detail: "no reachable guests probed" };
  }
  if (rows.length === 0) {
    return { name: "pending-reboot", status: "pass", detail: `${probed} guest(s) booted on their current system`, judged };
  }
  return {
    name: "pending-reboot",
    status: "warn",
    detail: `${rows.length} of ${probed} guest(s) waiting for a reboot — health-manager reboot <module>`,
    rows,
    judged,
  };
}

// ── guest-system gate (ADR-050 P2) ────────────────────────────────────
// A NixOS guest runs, and will boot, only systems TAPPaaS activated or staged
// there: update-os.sh records each in config/.guest-systems/<vmname> (the last
// 20, so TAPPaaS's own rollback to an earlier one is still known). A system
// that is not in that list was built or activated by someone else: a
// `nixos-rebuild` by hand, or a changed store. A guest with no record yet (none
// since this gate exists) is not judged until its next update records one.
export const GUEST_SYSTEMS_DIR = (configDir: string): string => process.env.TAPPAAS_GUEST_SYSTEMS ?? join(configDir, ".guest-systems");

export function knownSystems(dir: string, vmname: string): Set<string> | null {
  const f = join(dir, vmname);
  if (!/^[A-Za-z0-9-]+$/.test(vmname) || !existsSync(f)) return null;
  const lines = readFileSync(f, "utf8").split("\n").map((l) => l.trim()).filter((l) => l.startsWith("/nix/store/"));
  return lines.length ? new Set(lines) : null;
}

// A system as an operator tells two apart: the start of its store hash.
const sysName = (p: string): string => p.replace(/^\/nix\/store\/([a-z0-9]{8})[a-z0-9]*-nixos-system-(.*)$/, "$2 ($1…)");

export function checkGuestSystem(client: ClusterClient, configDir: string, defaultNode: string): CheckResult {
  const dir = GUEST_SYSTEMS_DIR(configDir);
  const rows: CheckRow[] = [];
  const judged: CheckSubject[] = [];
  for (const m of loadConfigModules(configDir, defaultNode).filter(isManaged)) {
    const target = probeTarget(client, configDir, m);
    if (!target || target.startsWith("lxc:")) continue;
    const known = knownSystems(dir, target.split(".")[0]);
    if (!known) continue;
    const p = client.systemPaths(target);
    if (!p) continue; // unreachable, or not NixOS
    judged.push(mod(m.module));
    const strange = [
      !known.has(p.profile) ? `system profile ${sysName(p.profile)}` : "",
      !known.has(p.current) && p.current !== p.booted ? `running ${sysName(p.current)}` : "",
    ].filter(Boolean);
    if (strange.length) rows.push({ status: "fail", text: `${m.module.padEnd(16)}${strange.join(", ")}: not a system TAPPaaS built for it`, subject: mod(m.module) });
  }
  if (!judged.length) return { name: "guest-system", status: "skip", detail: "no NixOS guest with a recorded system answered" };
  if (!rows.length) return { name: "guest-system", status: "pass", detail: `${judged.length} guest(s) run what TAPPaaS built`, judged };
  return { name: "guest-system", status: "fail", detail: `${rows.length} guest(s) run a system TAPPaaS did not build — who rebuilt it? (the next update puts TAPPaaS's back)`, rows, judged };
}

// ── storage-pools gate (#100) ─────────────────────────────────────────
// Every guest-disk pool on every node. Automatic disk growth stops at its
// pool ceiling (80%) and says so per module; this is the cluster-wide view of
// the same limit: warn at 80% used, fail at 90% — a full ZFS pool fails writes
// for every guest on it, and slows down well before. A pool whose disks add up
// to more than it holds (thin disks, #773) is a warning however empty it is.
export const POOL_WARN = 80;
export const POOL_FAIL = 90;

export function checkStoragePools(client: ClusterClient): CheckResult {
  let pools: StoragePool[];
  try {
    pools = client.storagePools();
  } catch (e) {
    return { name: "storage-pools", status: "skip", detail: `unavailable: ${(e as Error).message}` };
  }
  if (pools.length === 0) return { name: "storage-pools", status: "skip", detail: "no pools reported" };
  const rank: Record<CheckStatus, number> = { pass: 0, skip: 0, warn: 1, fail: 2 };
  let worst: CheckStatus = "pass";
  const rows: CheckRow[] = [];
  for (const p of [...pools].sort((a, b) => a.node.localeCompare(b.node) || a.storage.localeCompare(b.storage))) {
    const pct = (100 * p.used) / p.total;
    let status: CheckStatus = pct >= POOL_FAIL ? "fail" : pct >= POOL_WARN ? "warn" : "pass";
    let detail = `${pct.toFixed(0)}% used (${gib(p.used)}/${gib(p.total)}G)`;
    if (p.provisioned > p.total) {
      // The reason first: the warning is the overcommit, not how full it is now.
      detail = `overcommitted: its thin disks can grow to ${gib(p.provisioned)}G, more than the ${gib(p.total)}G it holds (${pct.toFixed(0)}% used now)`;
      if (status === "pass") status = "warn";
    }
    rows.push({ status, text: `${p.node}/${p.storage}: ${detail}`, subject: { kind: "pool", name: `${p.node}/${p.storage}` } });
    if (rank[status] > rank[worst]) worst = status;
  }
  const bad = rows.filter((r) => r.status !== "pass");
  const detail = bad.length === 0
    ? `${rows.length} pool(s) under ${POOL_WARN}%`
    : bad.map((r) => r.text).join("; ");
  return { name: "storage-pools", status: worst, detail, rows };
}

// ── storage-replication gate ──────────────────────────────────────────
// The replication jobs (an HA guest's mirror copy on its other node), as
// storage-manager inventory judges them: in error or behind their schedule,
// each on its module. The disks are judged from their CIs now (assess,
// assess-observations.ts) and the pools from their zfsState, so the inventory
// is read without SMART (--no-smart), which is what made this gate slow; it
// stays a gate until the sweep carries the replication state.
// WARN, never FAIL: the guests still run, one more failure takes data with it.
interface InventoryDoc {
  nodes?: { name: string; replication?: { id: string; module: string | null; state: string; reasons: string[]; source: string; target: string }[] }[];
}

export function storageReplicationResult(doc: unknown): CheckResult {
  const inv = (doc ?? {}) as InventoryDoc;
  if (!Array.isArray(inv.nodes)) {
    return { name: "storage-replication", status: "skip", detail: "storage-manager inventory gave no document" };
  }
  const rows: CheckRow[] = [];
  for (const n of inv.nodes) {
    for (const j of n.replication ?? []) {
      if (j.state === "ok") continue;
      rows.push({
        status: "warn",
        text: `${j.module ?? j.id}: replication ${j.source} → ${j.target} ${j.reasons.join("; ")}`,
        subject: j.module ? mod(j.module) : { kind: "node", name: n.name },
      });
    }
  }
  const jobs = inv.nodes.reduce((k, n) => k + (n.replication ?? []).length, 0);
  if (rows.length === 0) return { name: "storage-replication", status: "pass", detail: `${jobs} replication job(s) on ${inv.nodes.length} node(s) on schedule` };
  return { name: "storage-replication", status: "warn", detail: `${rows.length} replication job(s) in error or behind — storage-manager inventory`, rows };
}

export function checkStorageReplication(configDir: string): CheckResult {
  const bin = process.env.STORAGE_MANAGER_BIN ?? "storage-manager";
  const r = spawnGuarded(bin, ["inventory", "--json", "--no-smart"], {
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
    timeout: 180_000,
    env: { ...process.env, CONFIG_DIR: configDir },
  });
  if (r.error || r.status !== 0) return { name: "storage-replication", status: "skip", detail: "storage-manager inventory did not answer" };
  try {
    return storageReplicationResult(JSON.parse(r.stdout ?? ""));
  } catch {
    return { name: "storage-replication", status: "skip", detail: "storage-manager inventory --json not parseable" };
  }
}

// ── backup-keys gate (#874) ───────────────────────────────────────────
// A key that changes after the last USB key stick was written is in no copy off
// the machine, and the warning printed when it changed scrolled past in a sweep.
// `backup-manager key status --json` compares the escrow's fingerprint with the
// one recorded when a stick was last written (or read back); this gate repeats
// the warning until they match. WARN, never FAIL: the backups themselves are fine.
interface KeyStatusDoc {
  escrowed?: number;
  fingerprint?: string | null;
  stick?: { fingerprint?: string; written?: string; label?: string } | null;
  current?: boolean;
}

export function backupKeysResult(doc: unknown): CheckResult {
  const d = (doc ?? {}) as KeyStatusDoc;
  if (typeof d.escrowed !== "number" || typeof d.current !== "boolean") {
    return { name: "backup-keys", status: "skip", detail: "backup-manager key status gave no document" };
  }
  if (d.escrowed === 0) return { name: "backup-keys", status: "skip", detail: "no backup keys escrowed" };
  const day = (d.stick?.written ?? "").slice(0, 10);
  if (d.current) {
    return { name: "backup-keys", status: "pass", detail: `the key stick of ${day || "?"} holds all ${d.escrowed} key(s)` };
  }
  const text = d.stick
    ? `the keys changed after the key stick of ${day || "?"} was written — write it again: backup-manager key export --usb`
    : "no key stick has been written — a full-site restore has nothing to decrypt with: backup-manager key export --usb";
  return { name: "backup-keys", status: "warn", detail: text, findings: [{ status: "warn", text, subject: mod("backup") }] };
}

export function checkBackupKeys(configDir: string): CheckResult {
  const bin = process.env.BACKUP_MANAGER_BIN ?? "backup-manager";
  const r = spawnGuarded(bin, ["key", "status", "--config-dir", configDir, "--json"], {
    encoding: "utf8",
    timeout: 60_000,
  });
  if (r.error || r.status !== 0) return { name: "backup-keys", status: "skip", detail: "backup tooling unavailable" };
  try {
    return backupKeysResult(JSON.parse(r.stdout ?? ""));
  } catch {
    return { name: "backup-keys", status: "skip", detail: "backup-manager key status --json not parseable" };
  }
}

// ── cpu-impact report (#827) ──────────────────────────────────────────
// What an HA guest gives up when haCpu common puts it on the CPU level its two
// nodes share. Measured, not guessed, for the instructions that can be: the
// kernel records per process how long ago it last used AVX-512, so a guest
// still running `host` on an AVX-512 node shows which of its processes would
// lose it. Nothing to measure for lower levels (no counter), nor once the
// guest already runs the common level. Never fails: it tells the operator
// whether to benchmark before restarting the guest onto the shared level.

interface CpuInventory {
  levels?: Record<string, number>;
  levelFlags?: Record<string, string[]>;
  nodes?: { node: string; level: string | null }[];
  matrix?: { from: string; to: string; liveSafe: boolean }[];
}

// A field anywhere in a module config (flat, or Pattern A under .config).
export function configField(raw: Record<string, unknown>, field: string): unknown {
  if (field in raw) return raw[field];
  const stack: unknown[] = [raw.config];
  while (stack.length > 0) {
    const o = stack.pop();
    if (!o || typeof o !== "object") continue;
    const rec = o as Record<string, unknown>;
    if (field in rec) return rec[field];
    stack.push(...Object.values(rec));
  }
  return undefined;
}

// The model haCpu common gives a pair (mirrors cluster/lib/ha-cpu-lib.sh):
// `host` when moves are live-safe both ways, else the lower of their levels.
export function haCommonCpu(inv: CpuInventory, a: string, b: string): string | null {
  const safe = (inv.matrix ?? []).filter(
    (m) => (m.from === a && m.to === b) || (m.from === b && m.to === a));
  if (safe.length === 2 && safe.every((m) => m.liveSafe)) return "host";
  const lv = (n: string) => (inv.nodes ?? []).find((x) => x.node === n)?.level ?? null;
  const la = lv(a), lb = lv(b), r = inv.levels ?? {};
  if (!la || !lb || r[la] === undefined || r[lb] === undefined) return null;
  return r[la] <= r[lb] ? la : lb;
}

export function checkCpuImpact(client: ClusterClient, configDir: string, defaultNode: string): CheckResult {
  const invPath = join(configDir, "cluster-cpu.json");
  if (!existsSync(invPath)) {
    return { name: "cpu-impact", status: "skip", detail: "no CPU inventory (proxmox-controller cpu-inventory --apply)" };
  }
  let inv: CpuInventory;
  try {
    inv = JSON.parse(readFileSync(invPath, "utf8")) as CpuInventory;
  } catch {
    return { name: "cpu-impact", status: "skip", detail: "CPU inventory unreadable" };
  }
  const rows: CheckRow[] = [];
  let worst: CheckStatus = "pass";
  for (const m of loadConfigModules(configDir, defaultNode).filter(isManaged)) {
    const raw = readModuleJson(join(configDir, `${m.module}.json`)) ?? {};
    const deps = configField(raw, "dependsOn");
    if (!Array.isArray(deps) || !deps.includes("cluster:ha")) continue;
    if ((configField(raw, "haCpu") ?? "common") === "host") {
      rows.push({ status: "pass", text: `${m.module}: haCpu host — keeps its node's full CPU`, subject: mod(m.module) });
      continue;
    }
    // The defaults cluster:ha applies: node = the first site node, HANode =
    // the first other one (get_default_ha_node).
    const siteNodes = siteNodeHostnames(configDir);
    const nodeField = configField(raw, "node");
    const node = typeof nodeField === "string" && nodeField ? nodeField : siteNodes[0] ?? m.node;
    const haField = configField(raw, "HANode");
    const ha = typeof haField === "string" && haField ? haField : siteNodes.find((n) => n !== node);
    const level = typeof ha === "string" ? haCommonCpu(inv, node, ha) : null;
    if (!level) continue;
    const flags = level === "host" ? null : inv.levelFlags?.[level] ?? null;
    if (level === "host" || (flags && flags.includes("avx512f"))) {
      rows.push({ status: "pass", text: `${m.module}: ${level} keeps AVX-512 — nothing measurable lost`, subject: mod(m.module) });
      continue;
    }
    const target = guestTarget(configDir, m.module);
    const use = target ? client.avx512Use(target) : null;
    if (!use) {
      rows.push({ status: "pass", text: `${m.module}: not measured (no answer from ${target ?? "its guest"}) — ${level} drops AVX-512`, subject: mod(m.module) });
      continue;
    }
    let row: CheckRow;
    if (!use.available) {
      row = { status: "pass", text: `${m.module}: its CPU offers no AVX-512 now — ${level} takes nothing it uses` };
    } else if (use.recent.length > 0) {
      row = {
        status: "warn",
        text: `${m.module}: ${use.recent.length} process(es) used AVX-512 in the last minute (${use.recent.slice(0, 6).join(", ")}) — ${level} removes it; benchmark before restarting it onto ${level}, or set haCpu: host`,
      };
    } else if (use.earlier.length > 0) {
      row = { status: "pass", text: `${m.module}: AVX-512 used earlier, not in the last minute (${use.earlier.slice(0, 6).join(", ")}) — ${level} costs little` };
    } else {
      row = { status: "pass", text: `${m.module}: no process uses AVX-512 — ${level} costs nothing measurable` };
    }
    rows.push({ ...row, subject: mod(m.module) });
    if (row.status === "warn") worst = "warn";
  }
  if (rows.length === 0) return { name: "cpu-impact", status: "skip", detail: "no HA guest to assess" };
  const warns = rows.filter((r) => r.status === "warn").length;
  return {
    name: "cpu-impact",
    status: worst,
    detail: warns === 0 ? `${rows.length} HA guest(s): no measurable loss` : `${warns} of ${rows.length} HA guest(s) use instructions their shared CPU level drops`,
    rows,
  };
}

// ── pulse gate (ADR-031) ───────────────────────────────────────────────
// The backup node watches this site's buddies and this site itself, and mails
// when something stops answering. The gate says whether that watcher runs and
// what it reports down. WARN, never FAIL: the pulse has already mailed.
export function checkPulse(client: ClusterClient, configDir: string): CheckResult {
  const backup = readModuleJson(join(configDir, "backup.json"));
  const node = typeof backup?.node === "string" ? backup.node : "";
  if (!node) return { name: "pulse", status: "skip", detail: "no backup node recorded" };
  // A cluster node is a `kind: machine` module too (pvehost): ask site.json. A
  // debianhost machine is reached by its address; a satellite has no pulse yet.
  let target = node;
  if (!siteNodeHostnames(configDir).includes(node)) {
    const host = readModuleJson(join(configDir, `${node}.json`));
    if (/\/satellite\/?$/.test(String(host?.moduleSource ?? ""))) {
      return { name: "pulse", status: "skip", detail: `${node} is a satellite — no pulse there yet` };
    }
    if (typeof host?.address !== "string" || !host.address) {
      return { name: "pulse", status: "skip", detail: `${node} has no address to reach it by` };
    }
    target = host.address;
  }
  const p = client.pulse(target);
  if (!p) return { name: "pulse", status: "skip", detail: `${node} did not answer` };
  if (p.timer !== "active") {
    return { name: "pulse", status: "warn", detail: `the pulse is not running on ${node} (${p.timer || "not installed"}) — the backup update installs it` };
  }
  const down = p.targets.filter((t) => t.state === "DOWN").map((t) => t.id);
  const findings = p.targets.map((t): CheckRow => ({
    status: t.state === "DOWN" ? "warn" : "pass",
    text: `${t.id} ${t.state}`,
    subject: pulseSubject(t.id),
  }));
  if (down.length > 0) {
    return { name: "pulse", status: "warn", detail: `down: ${down.join(", ")} — backup-manager pulse`, findings };
  }
  return { name: "pulse", status: "pass", detail: `${p.targets.length} target(s) answering, on ${node}`, findings };
}

// What a pulse target watches (backup/scripts/tappaas-pulse): this site's own
// parts by role, a buddy by its name — `pulled-by-<buddy>` when it pulls from us.
export function pulseSubject(id: string): CheckSubject {
  const own: Record<string, string> = { firewall: "network", mothership: "tappaas-cicd", pbs: "backup" };
  if (own[id]) return mod(own[id]);
  if (id === "uplink") return { kind: "site", name: "uplink" };
  return { kind: "peer", name: id.replace(/^pulled-by-/, "") };
}

// ── quorum gate (#835) ─────────────────────────────────────────────────
// Two nodes are two votes and a quorum of two: when either is down the other is
// not quorate and HA fences it — the whole site, firewall included. A QDevice on
// a third machine is the third vote. WARN: a healthy two-node site is running,
// it is only one failure away from being down.
export function checkQuorum(client: ClusterClient): CheckResult {
  const q = client.quorum();
  if (!q) return { name: "quorum", status: "skip", detail: "no node answered pvecm status" };
  const judged: CheckSubject[] = [{ kind: "site", name: "quorum" }];
  if (q.expectedVotes === 2 && !q.qdevice) {
    return {
      name: "quorum",
      status: "warn",
      detail: "two votes, no QDevice: one node down and the other loses quorum and is fenced — add one: site-manager node qdevice add <host> — or a third node",
      findings: [{ status: "warn", text: "two votes, no QDevice", subject: { kind: "site", name: "quorum" } }],
      judged,
    };
  }
  return { name: "quorum", status: "pass", detail: `${q.expectedVotes} vote(s)${q.qdevice ? " incl. a QDevice" : ""}`, judged };
}

// ── lan-uplink gate (#40) ──────────────────────────────────────────────
// A node's lan bridge carries management, corosync, backup sync and its guests.
// On one port behind one switch a port or switch failure takes all of it down,
// and with the HA watchdog armed the node resets. The rules (fencing armed on a
// single port, a leg down, no LAG, both legs on one switch, MTU, drift from the
// declaration) live in the cluster module's lan-uplink.sh; this collects them.
// WARN, never FAIL: every one of them is a running node one failure from down.
export function checkLanUplink(client: ClusterClient): CheckResult {
  const rows: CheckRow[] = [];
  const judged: CheckSubject[] = [];
  let probed = 0;
  let warned = 0;
  const modes: string[] = [];
  for (const node of client.reachableNodes()) {
    const u = client.lanUplink(node);
    if (!u) continue;
    probed++;
    judged.push(nodeOf(node));
    modes.push(`${node} ${u.mode}${u.ports.length > 1 ? ` (${u.ports.join("+")})` : ""}`);
    for (const f of u.findings) {
      if (f.level === "warn") warned++;
      rows.push({ status: f.level === "warn" ? "warn" : "skip", text: `${node.padEnd(16)}${f.text}`, subject: nodeOf(node) });
    }
  }
  if (probed === 0) return { name: "lan-uplink", status: "skip", detail: "no node's lan uplink could be read (lan-uplink.sh)" };
  if (warned === 0) {
    return { name: "lan-uplink", status: "pass", detail: modes.join(", "), judged, ...(rows.length > 0 ? { rows } : {}) };
  }
  return {
    name: "lan-uplink",
    status: "warn",
    detail: `${warned} finding(s) on ${probed} node(s) — site-manager node network show <node>`,
    rows,
    judged,
  };
}

// ── site-timezone gate (#837) ──────────────────────────────────────────
// The site's timezone (site.json, its primary location's) is answered once, at the first install, and
// the guests are converged to it on every OS update. Nothing compares it with
// what the nodes run, and a site created with the template's location keeps a
// wrong one: either side may be the wrong one, so the row says how to fix each.
// WARN, never FAIL: a clock in another zone is wrong logs, not an outage.
export function checkSiteTimezone(client: ClusterClient, configDir: string, defaultNode: string): CheckResult {
  // The site's timezone is its primary location's (ADR-036 D1).
  const primary = primaryLocation(configDir);
  const want = primary?.timezone ?? "";
  const fix = `site-manager location modify ${primary?.name ?? "<primary>"} --timezone <tz>`;
  if (!want) {
    return {
      name: "site-timezone",
      status: "warn",
      detail: `site.json records no timezone on its primary location — guests fall back to UTC; set it: ${fix}`,
    };
  }
  const rows: CheckRow[] = [];
  const judged: CheckSubject[] = [];
  let probed = 0;
  for (const node of client.reachableNodes()) {
    const tz = client.nodeTimezone(node);
    if (tz === null) continue;
    probed++;
    judged.push(nodeOf(node));
    if (tz !== want) {
      rows.push({ status: "warn", text: `${`node ${node}`.padEnd(16)}${tz} — the next cluster update sets ${want}`, subject: nodeOf(node) });
    }
  }
  for (const m of loadConfigModules(configDir, defaultNode).filter(isManaged)) {
    const target = guestTarget(configDir, m.module);
    if (!target) continue;
    const tz = client.guestTimezone(target);
    if (tz === null) continue;
    probed++;
    judged.push(mod(m.module));
    if (tz !== want) {
      rows.push({ status: "warn", text: `${m.module.padEnd(16)}${tz} — the next update of ${m.module} sets ${want}`, subject: mod(m.module) });
    }
  }
  if (probed === 0) return { name: "site-timezone", status: "skip", detail: "no node or guest answered" };
  if (rows.length === 0) return { name: "site-timezone", status: "pass", detail: `${probed} node(s)/guest(s) on ${want}`, judged };
  return {
    name: "site-timezone",
    status: "warn",
    detail: `${rows.length} of ${probed} not on the site's ${want}; if the site's own is wrong: ${fix}`,
    rows,
    judged,
  };
}

// ── mail-queue gate (#946) ─────────────────────────────────────────────
// Every site notice (a failed sweep, a log alert, the alert watchdog, a health
// notice) leaves through a node's Postfix. A node that takes the mail and cannot
// pass it on keeps it in its queue — behind an ISP that blocks outbound port 25,
// for days — and nobody hears of anything. Mail deferred for over an hour is a
// finding per node, with the reason Postfix gives and what to do about it.
// WARN, never FAIL: nothing is down, but the site's alerts do not reach anyone.
export const MAIL_STUCK_S = 3600;

export interface StuckMail {
  count: number; // messages deferred for longer than MAIL_STUCK_S
  oldestS: number; // the oldest one's age, seconds
  reason: string; // the deferral reason most of them give
}

/** The deferred mail older than MAIL_STUCK_S in a `postqueue -j` answer. */
export function parseMailQueue(raw: string, nowS: number): StuckMail {
  let count = 0;
  let oldestS = 0;
  const reasons = new Map<string, number>();
  for (const line of raw.split("\n")) {
    if (!line.trim().startsWith("{")) continue;
    let m: Record<string, unknown>;
    try {
      m = JSON.parse(line) as Record<string, unknown>;
    } catch {
      continue;
    }
    if (m.queue_name !== "deferred") continue;
    const age = nowS - Number(m.arrival_time ?? nowS);
    if (!Number.isFinite(age) || age < MAIL_STUCK_S) continue;
    count++;
    oldestS = Math.max(oldestS, age);
    const rcpts = Array.isArray(m.recipients) ? (m.recipients as Record<string, unknown>[]) : [];
    const why = String(rcpts.find((r) => typeof r.delay_reason === "string")?.delay_reason ?? "").trim();
    if (why) reasons.set(why, (reasons.get(why) ?? 0) + 1);
  }
  const reason = [...reasons.entries()].sort((a, b) => b[1] - a[1])[0]?.[0] ?? "";
  return { count, oldestS, reason };
}

/** What a deferral reason asks of the operator. */
export function mailHint(reason: string): string {
  if (/alias database unavailable/i.test(reason)) return "the node's alias database is missing — the next cluster update rebuilds it (newaliases)";
  if (/:25\b|port 25/i.test(reason) && /timed out|unreachable|refused/i.test(reason)) {
    return "outbound port 25 does not get through (an ISP block?) — send the nodes' mail through a relay (smarthost)";
  }
  return "postqueue -p on the node lists it; postqueue -f tries again";
}

function ageWords(s: number): string {
  return s >= 2 * 86400 ? `${Math.floor(s / 86400)} days` : s >= 7200 ? `${Math.floor(s / 3600)} h` : `${Math.floor(s / 60)} min`;
}

export function checkMailQueue(client: ClusterClient, nowS: number = Math.floor(Date.now() / 1000)): CheckResult {
  const rows: CheckRow[] = [];
  const judged: CheckSubject[] = [];
  let probed = 0;
  for (const node of client.reachableNodes()) {
    const raw = client.mailQueue(node);
    if (raw === null) continue;
    probed++;
    judged.push(nodeOf(node));
    const q = parseMailQueue(raw, nowS);
    if (q.count === 0) continue;
    const why = q.reason ? `: ${q.reason.length > 160 ? `${q.reason.slice(0, 157)}...` : q.reason}` : "";
    rows.push({
      status: "warn",
      text: `${node.padEnd(16)}${q.count} mail(s) not delivered, the oldest for ${ageWords(q.oldestS)}${why} — ${mailHint(q.reason)}`,
      subject: nodeOf(node),
    });
  }
  if (probed === 0) return { name: "mail-queue", status: "skip", detail: "no node's mail queue could be read" };
  if (rows.length === 0) return { name: "mail-queue", status: "pass", detail: `no mail waiting over an hour on ${probed} node(s)`, judged };
  return {
    name: "mail-queue",
    status: "warn",
    detail: `${rows.length} node(s) hold mail they have not delivered for over an hour — the site's notices may not reach anyone`,
    rows,
    judged,
  };
}

// ── switch-ports gate (#853) ───────────────────────────────────────────
// A switch port TAPPaaS does not use is parked: an access port in iotLocal,
// where a device gets an address and reaches nothing. Two findings, from
// switch-manager's own list-ports (the delta's rules, read-only, over the
// switch as it was last read — reconcile reads it again):
//   - a port with no record that is not parked — on the controller's default
//     profile anything plugged in reaches every network;
//   - a port the switch sets otherwise than its record (parked or in use).
// Both judge the switch as last read; the read after every sweep (#860,
// tappaas-switch-read) keeps that recent, and a read older than a day — or none
// — is a finding of its own: the rest then says little.
// WARN, never FAIL: nothing is down, a port is open or not as recorded.
export interface SwitchPortRow {
  port: string;
  type: string | null;
  zone: string | null;
  mode: string;
  nativeVlan: number;
  taggedVlans: number[];
  desired: { mode: string; nativeVlan: number; taggedVlans: number[] } | null;
  drift: string; // in-sync | drift | unmanaged
  add: number[];
  remove: number[];
  lagLead?: string | null;
  parked?: boolean;
  link?: string | null;
  disabled?: boolean;
}

export const SWITCH_READ_MAX_AGE_H = 26; // a nightly read, with slack

function ageText(hours: number): string {
  return hours < 1 ? `${Math.round(hours * 60)} min` : hours < 48 ? `${Math.round(hours)} h` : `${Math.round(hours / 24)} days`;
}

export function switchPortsResult(doc: unknown, now: number = Date.now()): CheckResult {
  if (!Array.isArray(doc)) return { name: "switch-ports", status: "skip", detail: "switch-manager list-ports gave no switch list" };
  const switches = doc as { switch: string; lastRead?: string | null; ports: SwitchPortRow[] }[];
  if (switches.length === 0) return { name: "switch-ports", status: "skip", detail: "no switch in the inventory" };
  const rows: CheckRow[] = [];
  let total = 0;
  let parked = 0;
  let unrecorded = 0;
  let differ = 0;
  let stale = 0;
  let oldest: number | null = null;
  for (const s of switches) {
    const read = s.lastRead ? Date.parse(s.lastRead) : NaN;
    const subject: CheckSubject = { kind: "switch", name: s.switch };
    if (Number.isNaN(read)) {
      stale++;
      rows.push({ status: "warn", subject, text: `${s.switch}: never read — its ports are judged on nothing; switch-manager interrogate --no-park` });
    } else {
      const h = (now - read) / 3_600_000;
      oldest = oldest === null ? h : Math.max(oldest, h);
      if (h > SWITCH_READ_MAX_AGE_H) {
        stale++;
        rows.push({ status: "warn", subject, text: `${s.switch}: last read ${ageText(h)} ago — the read after each sweep did not run; switch-manager interrogate --no-park` });
      }
    }
    for (const p of s.ports ?? []) {
      total++;
      if (p.parked) parked++;
      const at = `${s.switch} port ${p.port}`;
      const subject: CheckSubject = { kind: "port", name: `${s.switch}:${p.port}` };
      if (p.drift === "unmanaged" && !p.disabled && !p.lagLead) {
        unrecorded++;
        rows.push({ status: "warn", subject, text: `${at}: no record and not parked${p.link === "up" ? " (a link is up)" : ""} — park it: switch-manager update-port '${s.switch}' ${p.port} --park, or register it: add-port` });
      } else if (p.drift === "drift" && p.desired) {
        differ++;
        const has = p.mode === "access" ? `access vlan ${p.nativeVlan}` : `${p.mode} native ${p.nativeVlan}`;
        const want = p.desired.mode === "trunk"
          ? `its trunk wants +${p.add.join(",") || "-"} -${p.remove.join(",") || "-"}`
          : p.parked ? `parked in ${p.zone ?? "?"} (access vlan ${p.desired.nativeVlan}), the switch has ${has}` : `access vlan ${p.desired.nativeVlan}, the switch has ${has}`;
        rows.push({ status: "warn", subject, text: `${at}: set otherwise than its record — ${want}; switch-manager reconcile previews the change` });
      }
    }
  }
  const asOf = oldest === null ? "" : `, read ${ageText(oldest)} ago`;
  if (rows.length === 0) {
    return { name: "switch-ports", status: "pass", detail: `${total} port(s) on ${switches.length} switch(es) as recorded, ${parked} parked${asOf}` };
  }
  const parts = [`${unrecorded} port(s) unrecorded and not parked`, `${differ} set otherwise than recorded`];
  if (stale > 0) parts.push(`${stale} switch(es) not read in ${SWITCH_READ_MAX_AGE_H} h`);
  return {
    name: "switch-ports",
    status: "warn",
    detail: `${parts.join(", ")}${asOf} — switch-manager list-ports`,
    rows,
  };
}

export function checkSwitchPorts(configDir: string): CheckResult {
  const bin = process.env.SWITCH_CONTROLLER_BIN ?? "switch-manager";
  const r = spawnGuarded(bin, ["list-ports", "--json"], {
    encoding: "utf8",
    maxBuffer: 16 * 1024 * 1024,
    timeout: 60_000,
    env: { ...process.env, CONFIG_DIR: configDir },
  });
  if (r.error || r.status !== 0) return { name: "switch-ports", status: "skip", detail: "switch-manager list-ports did not answer" };
  try {
    return switchPortsResult(JSON.parse(r.stdout ?? ""));
  } catch {
    return { name: "switch-ports", status: "skip", detail: "switch-manager list-ports --json not parseable" };
  }
}

export function runHealthGates(client: ClusterClient, opts: ValidateOpts): HealthReport {
  // Each gate timed on its own when asked: where an assess spends its time.
  const gate = (f: () => CheckResult): CheckResult => {
    const t0 = Date.now();
    const r = f();
    opts.timed?.(r.name, Date.now() - t0);
    return r;
  };
  const checks: CheckResult[] = [
    gate(() => checkServiceLiveness(client, opts.configDir, opts.defaultNode)),
    gate(() => checkDiskThreshold(client, opts.configDir, opts.defaultNode, opts.threshold)),
    gate(() => checkMemoryCommitment(client, opts.memoryThreshold)),
    gate(() => checkStoragePools(client)),
    gate(() => checkStorageReplication(opts.configDir)),
    gate(() => checkCpuImpact(client, opts.configDir, opts.defaultNode)),
    gate(() => checkGuestMemory(client)),
    gate(() => checkBackupStatus(opts.configDir)),
    gate(() => checkBackupKeys(opts.configDir)),
    gate(() => checkPendingReboot(client, opts.configDir, opts.defaultNode)),
    gate(() => checkGuestSystem(client, opts.configDir, opts.defaultNode)),
    gate(() => checkSiteTimezone(client, opts.configDir, opts.defaultNode)),
    gate(() => checkQuorum(client)),
    gate(() => checkLanUplink(client)),
    gate(() => checkMailQueue(client)),
    gate(() => checkInternet()),
    gate(() => checkIpv6Egress(opts.configDir, opts.defaultNode)),
    gate(() => checkSwitchPorts(opts.configDir)),
    gate(() => checkMlagPairs(opts.configDir)),
    gate(() => checkPulse(client, opts.configDir)),
    gate(() => checkOpenAlerts(opts.configDir)),
    gate(() => checkCveStatus(opts.configDir, Date.now())),
    gate(() => checkSignatureStatus(opts.configDir, Date.now())),
    gate(() => checkControlPlaneTrust(opts.configDir)),
    gate(() => checkPlatformMove(opts.configDir)),
    gate(() => checkCmdb(Date.now())),
  ];
  const failed = checks.filter((c: CheckResult): boolean => c.status === ("fail" as CheckStatus)).length;
  return { checks, failed };
}
