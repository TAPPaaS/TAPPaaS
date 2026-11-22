// capacity.test.ts — the memory-commitment gate (#569).
//
// COMMITTED, not used: without ballooning a guest's declared memory is pinned by
// the host whether the guest wants it or not, so committed is what decides
// whether another guest fits. `used` can legitimately exceed it — ZFS ARC and
// host overhead live outside any guest — which is why the gate must not be
// written against `used`.

import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { applyBalloonStats, parseBalloonStats } from "../../src/balloon";
import { checkGuestMemory, checkMemoryCommitment, checkUpdateCapacity } from "../../src/checks";
import { GuestMemory, NodeCapacity } from "../../src/types";
import { countedMem } from "../../src/memcount";
import { FakeClusterClient } from "./fake-client";

let passed = 0;
let failed = 0;
function check(cond: boolean, name: string): void {
  if (cond) { passed++; console.log(`  ✓ ${name}`); }
  else { failed++; console.log(`  ✗ ${name}`); }
}
const G = 1024 ** 3;
const node = (
  name: string, physical: number, used: number,
  guests: [string, number, string][],
): NodeCapacity => ({
  node: name,
  physicalMem: physical * G,
  usedMem: used * G,
  committedMem: guests.filter((g) => g[2] === "running").reduce((a, g) => a + g[1] * G, 0),
  guests: guests.map((g, i) => ({
    vmid: 100 + i, name: g[0], node: name, status: g[2], type: "qemu",
    declaredMem: g[1] * G, usedMem: 0, residentMem: 0, measured: true,
  })),
});

// ── a node within its means ──────────────────────────────────────────
{
  const c = new FakeClusterClient();
  c.capacity = [node("tappaas1", 64, 30, [["a", 16, "running"], ["b", 8, "running"]])];
  const r = checkMemoryCommitment(c, 100);
  check(r.status === "pass", "a node committing less than it has passes");
  check(r.detail.includes("38%"), `the ratio is reported (got: ${r.detail})`);
}

// ── a node that has promised more than it has ────────────────────────
{
  const c = new FakeClusterClient();
  c.capacity = [node("tappaas1", 31, 25, [["a", 16, "running"], ["b", 17, "running"]])];
  const r = checkMemoryCommitment(c, 100);
  check(r.status === "fail", "committing more than physical fails the gate");
  check(r.detail.includes("tappaas1"), "the failing node is named");
}

// ── a stopped guest holds nothing ────────────────────────────────────
{
  const c = new FakeClusterClient();
  c.capacity = [node("tappaas1", 32, 4, [["live", 8, "running"], ["off", 64, "stopped"]])];
  const r = checkMemoryCommitment(c, 100);
  check(r.status === "pass", "a stopped guest is not counted as committed");
}

// ── used above committed is NOT a failure ────────────────────────────
// ZFS ARC and host overhead are not guest memory. A gate written against
// `used` would fail a perfectly healthy node with a warm cache.
{
  const c = new FakeClusterClient();
  c.capacity = [node("tappaas2", 123, 80, [["a", 54, "running"]])];
  const r = checkMemoryCommitment(c, 100);
  check(r.status === "pass", "a node whose USED exceeds its committed still passes");
}

// ── an idle node is reported, not hidden ─────────────────────────────
{
  const c = new FakeClusterClient();
  c.capacity = [node("busy", 31, 25, [["a", 30, "running"]]), node("idle", 23, 1, [])];
  const r = checkMemoryCommitment(c, 100);
  check(r.detail.includes("idle") && r.detail.includes("0%"),
    `an empty node appears at 0% — a placement problem worth seeing (got: ${r.detail})`);
}

// ── threshold is honoured, and an unreachable cluster skips ──────────
{
  const c = new FakeClusterClient();
  c.capacity = [node("tappaas1", 64, 30, [["a", 48, "running"]])];
  check(checkMemoryCommitment(c, 100).status === "pass", "75% passes a 100% threshold");
  check(checkMemoryCommitment(c, 70).status === "fail", "…and fails a 70% one");

  const d = new FakeClusterClient();
  d.capacityThrows = "No Proxmox nodes reachable";
  const r = checkMemoryCommitment(d, 100);
  check(r.status === "skip", "an unreachable cluster skips rather than failing");
  check(r.detail.includes("No Proxmox nodes reachable"), "…and says why");

  const e = new FakeClusterClient();
  check(checkMemoryCommitment(e, 100).status === "skip", "no nodes reported skips");
}

// ── guest-memory: the three numbers, and the one we must not print ───
// declared/resident/used, in GiB.
const guest = (
  name: string, declared: number, resident: number, used: number,
  measured = true, type = "qemu", status = "running",
) => ({
  vmid: 900, name, node: "tappaas1", status, type,
  declaredMem: declared * G, residentMem: resident * G, usedMem: used * G, measured,
});
const withGuests = (gs: ReturnType<typeof guest>[]): NodeCapacity => ({
  node: "tappaas1", physicalMem: 64 * G, usedMem: 32 * G, committedMem: 0, guests: gs,
});

{
  // Never-touched memory is not reclaimable; touched-then-freed is.
  const c = new FakeClusterClient();
  c.capacity = [withGuests([guest("nextcloud", 8, 1.3, 0.8), guest("cicd", 16, 7.3, 4.9)])];
  const r = checkGuestMemory(c);
  const rows = (r.rows ?? []).map((x) => x.text).join("\n");
  check(r.status === "pass", "a healthy estate passes");
  check(/cicd\s+16\.0G\s+7\.3G\s+4\.9G/.test(rows), `each module gets declared/resident/used (got: ${rows})`);
  check(rows.indexOf("cicd") < rows.indexOf("nextcloud"), "rows are ordered largest gap first");
  // cicd 2.4 + nextcloud 0.5 = 2.9, NOT the 22.9 a declared-minus-used sum would give
  check(/VM totals[\s\S]*reclaimable 2\.9G/.test(rows), `totals count allocated-minus-used only (got: ${rows})`);
  check(/── VM totals\s+24\.0G\s+8\.6G\s+5\.7G/.test(rows), `each column is totalled (got: ${rows})`);
}

{
  // The FreeBSD firewall. Its agent ANSWERS — ping, get-osinfo, all fine — but
  // provides no memory statistics, so Proxmox reports the HOST's view as the
  // guest's. Printing 8.0/8.0 would say "full" about a VM using 1.15G, which is
  // why the signal is `free_mem` in the balloon stats, not agent liveness.
  const c = new FakeClusterClient();
  c.capacity = [withGuests([guest("network", 8, 8, 8, false)])];
  const r = checkGuestMemory(c);
  const rows = (r.rows ?? []).map((x) => x.text).join("\n");
  check(rows.includes("unmeasured"), "a guest reporting no memory statistics is marked unmeasured");
  check(rows.includes("host's, not the guest's"), "…and the row says whose figure it is");
  check(/reclaimable 0\.0G/.test(rows), "…and is never counted as a reclaimable gap");
  check(r.detail === "declared / allocated / used, largest gap first",
    `the header names the columns and nothing else (got: ${r.detail})`);
}

{
  // Page cache is not use. Taken from the node: tappaas-cicd reports its stats,
  // network (FreeBSD) has every stat at 2^64-1, a Windows-like guest has total
  // and free but no available figure, and 999 has no balloon device at all.
  // __dirname is under dist-test here; the fixture stays in the source tree.
  const fixture = ["..", "../../../../.."]
    .map((up) => join(__dirname, up, up === ".." ? "fixtures" : "test/fixtures", "balloon-stats.txt"))
    .find(existsSync) as string;
  const stats = parseBalloonStats(readFileSync(fixture, "utf8"));
  check(stats.get(130)?.available === 15594807296, "the probe's lines parse to bytes");
  check(stats.get(110) === undefined, "2^64-1 is no statistic at all, not 16 EiB");
  check(stats.get(999) === undefined, "a guest with no balloon device has no entry");

  const m = (vmid: number, name: string, used: number, resident: number, measured: boolean): GuestMemory =>
    ({ ...guest(name, 16, resident, used, measured), vmid });
  const cicd = m(130, "tappaas-cicd", 14.8, 15.8, true);
  const net = m(110, "network", 7.5, 7.9, false);
  const win = m(500, "windows", 14.8, 15.8, true);
  const none = m(999, "nodriver", 14.8, 15.8, true);
  for (const g of [cicd, net, win, none]) applyBalloonStats(g, stats.get(g.vmid));

  check(cicd.usedMem === 16765427712 - 15594807296, "used is total minus available");
  check(cicd.measured, "…and the guest stays measured");
  check(net.usedMem === 7.5 * G && !net.measured, "no statistics: the firewall stays unmeasured");
  check(win.usedMem === 14.8 * G && win.measured && win.availableMem === undefined,
    "no available figure: Proxmox's figure stands");
  const bad = m(998, "bad", 3, 4, true);
  applyBalloonStats(bad, { total: 1 * G, available: 2 * G });
  check(bad.usedMem === 3 * G, "available above total is not believed");

  const c = new FakeClusterClient();
  c.capacity = [withGuests([cicd])];
  const r = checkGuestMemory(c);
  const rows = (r.rows ?? []).map((x) => x.text).join("\n");
  check(r.status === "pass", `a builder full of cache is not short of memory (got: ${rows})`);
  check(/tappaas-cicd\s+16\.0G\s+15\.8G\s+1\.1G\s+7% of declared, gap 14\.7G, cache 11\.9G/.test(rows),
    `the row reads its real use and shows the cache (got: ${rows})`);

  const f = new FakeClusterClient();
  f.capacity = [withGuests([win, none])];
  const fr = checkGuestMemory(f);
  const frows = (fr.rows ?? []).map((x) => x.text).join("\n");
  check(fr.status === "fail", `the thresholds still apply to the fallback figure (got: ${frows})`);
  check((fr.rows ?? []).filter((x) => x.text.includes("cache counts as used")).length === 2,
    `…and each row says cache counts as used (got: ${frows})`);

  const l = new FakeClusterClient();
  l.capacity = [withGuests([guest("vllm", 46, 0, 2.1, true, "lxc")])];
  check(!(checkGuestMemory(l).rows ?? []).some((x) => x.text.includes("cache")),
    "a container's figure leaves out file cache: no note");
}

{
  // An LXC limit is not an allocation and needs no agent.
  const c = new FakeClusterClient();
  c.capacity = [withGuests([guest("vllm", 46, 0, 2.1, true, "lxc")])];
  const r = checkGuestMemory(c);
  const rows = (r.rows ?? []).map((x) => x.text).join("\n");
  check(r.status === "pass", "an LXC with a large unused limit is not a problem");
  check(rows.includes("of its LXC limit"), "an LXC row says its figure is a limit");
  check(rows.includes("── LXC totals"), "LXC is totalled separately from VMs");
  check(!/── VM totals/.test(rows), "…and an LXC-only estate reports no VM total");
}

{
  // Resident above declared is the one real anomaly.
  const c = new FakeClusterClient();
  c.capacity = [withGuests([guest("odd", 4, 8, 2)])];
  check(checkGuestMemory(c).status === "fail", "resident above declared fails");
}

{
  const c = new FakeClusterClient();
  c.capacity = [withGuests([guest("off", 8, 0, 0, true, "qemu", "stopped")])];
  const sr = checkGuestMemory(c);
  check(sr.status === "skip", "nothing running: the gate asserts nothing");
  check((sr.rows ?? []).some((x) => x.text.includes("(stopped)")), "…but a stopped module is still listed");
  const d = new FakeClusterClient();
  d.capacityThrows = "unreachable";
  check(checkGuestMemory(d).status === "skip", "an unreachable cluster skips");
}

{
  // Short of memory is a MODULE problem; over-declared is not. The bands must
  // read the guest's use against its own declaration, not against the node.
  const c = new FakeClusterClient();
  c.capacity = [withGuests([
    guest("tight", 4, 3.8, 3.7),   // 92% — critical
    guest("busy", 4, 3.2, 3.1),    // 78% — warn
    guest("roomy", 8, 2.0, 1.0),   // 13% — fine
  ])];
  const r = checkGuestMemory(c);
  const byName = (n: string) => (r.rows ?? []).find((x) => x.text.startsWith(n));
  check(byName("tight")?.status === "fail", "a guest using 92% of its memory is critical");
  check(byName("busy")?.status === "warn", "a guest at 78% warns");
  check(byName("roomy")?.status === "pass", "a guest with room passes");
  check(r.status === "fail", "the gate takes the worst row");
}

{
  // A PVE template is the image modules are cloned from. The client filters it
  // out before the gate ever sees it, so this pins the gate's own behaviour:
  // whatever reaches it is a module, and stopped modules still get a row.
  const c = new FakeClusterClient();
  c.capacity = [withGuests([guest("live", 4, 2, 1), guest("halted", 8, 0, 0, true, "qemu", "stopped")])];
  const rows = (checkGuestMemory(c).rows ?? []).map((x) => x.text).join("\n");
  check(rows.includes("halted") && rows.includes("(stopped)"), "a stopped module is still listed");
}

{
  // Mixed estate: the VM total must not absorb the LXC limit. This is the
  // number that read 106G when the VMs had been promised 60G.
  const c = new FakeClusterClient();
  c.capacity = [withGuests([guest("vm", 8, 4, 3), guest("ct", 46, 0, 2, true, "lxc")])];
  const rows = (checkGuestMemory(c).rows ?? []).map((x) => x.text).join("\n");
  check(/── VM totals\s+8\.0G/.test(rows), `the VM total excludes the LXC limit (got: ${rows})`);
  check(/── LXC totals\s+46\.0G/.test(rows), "the LXC total carries it instead");
}

// ── #833: what the node commits once the update has converged ─────────
// The reporter's 16 GB node: identity tuned to 1.75G in Proxmox, 4G in config.
{
  const dir = mkdtempSync(join(tmpdir(), "hm-cap-"));
  // vmids follow node()'s numbering: 100 cicd, 101 network, 102 identity.
  writeFileSync(join(dir, "tappaas-cicd.json"), JSON.stringify({ vmid: 100, memory: 6144 }));
  writeFileSync(join(dir, "network.json"), JSON.stringify({ vmid: 101, config: { "cluster:vm": { memory: 4096 } } }));
  writeFileSync(join(dir, "identity.json"), JSON.stringify({ vmid: 102, memory: 4096 }));
  const c = new FakeClusterClient();
  c.capacity = [node("tappaas1", 15, 14, [["tappaas-cicd", 6, "running"], ["network", 4, "running"], ["identity", 1.75, "running"]])];
  check(checkMemoryCommitment(c, 100).status === "pass", "today's sizes fit (78%): the live gate cannot see it coming");
  const r = checkUpdateCapacity(c, dir, "tappaas1", 90);
  check(r.status === "warn", "after the update identity is 4G: growth takes the node over 90% — held, not refused (#891)");
  check(r.held.length === 1 && r.held[0].module === "identity" && r.held[0].node === "tappaas1" && r.held[0].to === 4 * G, `the held growth is named for the sweep (got: ${JSON.stringify(r.held)})`);
  check(r.detail.includes("identity on tappaas1 1.8→4.0G") && r.detail.includes("current memory"), `…and the warning says it keeps its current memory (got: ${r.detail})`);
  check(r.rows?.[0].text.includes("holds back identity") === true && r.rows?.[0].text.includes("78% after the update"), `the node's row shows the hold and stays at today's size (got: ${r.rows?.[0].text})`);
  const ok = checkUpdateCapacity(c, dir, "tappaas1", 100);
  check(ok.status === "warn" && (ok.rows?.[0].text.includes("93%") ?? false) && ok.held.length === 0, `growth under the threshold warns, with the projection, and holds nothing (got: ${ok.rows?.[0].text})`);
  check(ok.detail.includes("memory changes") && ok.detail.includes("78% now"), `the warning says memory changes and where it is now (got: ${ok.detail})`);
  writeFileSync(join(dir, "identity.json"), JSON.stringify({ vmid: 102, memory: 1024 }));
  check(checkUpdateCapacity(c, dir, "tappaas1", 90).status === "pass", "a config smaller than live never counts below live (no shrink assumed)");
}

// The makerfloss case: every guest on one node, already past the threshold,
// and the update grows nothing — the update goes ahead with a warning.
{
  const dir = mkdtempSync(join(tmpdir(), "hm-cap-"));
  writeFileSync(join(dir, "tappaas-cicd.json"), JSON.stringify({ vmid: 100, memory: 6144 }));
  writeFileSync(join(dir, "network.json"), JSON.stringify({ vmid: 101, memory: 4096 }));
  const c = new FakeClusterClient();
  c.capacity = [node("tappaas1", 9.5, 10, [["tappaas-cicd", 6, "running"], ["network", 4, "running"]])];
  const r = checkUpdateCapacity(c, dir, "tappaas1", 95);
  check(r.status === "warn", `over the threshold, nothing grows: warn, not refuse (got: ${r.status} ${r.detail})`);
  check(r.detail.includes("already so") && r.detail.includes("rebalance"), `it says so, and what to do (got: ${r.detail})`);

  // A new module on that node: the hard stop.
  writeFileSync(join(dir, "vault.json"), JSON.stringify({ vmid: 140, node: "tappaas1", memory: 2048 }));
  const add = checkUpdateCapacity(c, dir, "tappaas1", 95, "vault");
  check(add.status === "fail" && add.detail.includes("new vault 2.0G"), `installing onto an over-committed node is refused (got: ${add.detail})`);
  check(checkUpdateCapacity(c, dir, "tappaas1", 95).status === "warn", "an un-installed config is not counted by the sweep");

  // The same module placed on an empty node passes.
  c.capacity.push(node("tappaas2", 30, 0, []));
  writeFileSync(join(dir, "vault.json"), JSON.stringify({ vmid: 140, config: { "cluster:vm": { node: "tappaas2", memory: 2048 } } }));
  const elsewhere = checkUpdateCapacity(c, dir, "tappaas1", 95, "vault");
  const t2 = elsewhere.rows?.find((x) => x.text.startsWith("tappaas2"));
  check(t2?.status === "warn" && elsewhere.status === "warn", `on a node with room it is a memory change, not a refusal (got: ${elsewhere.detail})`);
}

// ── #891: one node's growth holds back only what does not fit ─────────
{
  const dir = mkdtempSync(join(tmpdir(), "hm-cap-"));
  // vmids follow node()'s numbering: 100 small, 101 big, 102 base.
  writeFileSync(join(dir, "small.json"), JSON.stringify({ vmid: 100, memory: 3072 }));
  writeFileSync(join(dir, "big.json"), JSON.stringify({ vmid: 101, memory: 8192 }));
  const c = new FakeClusterClient();
  c.capacity = [node("tappaas1", 20, 10, [["small", 2, "running"], ["big", 4, "running"], ["base", 12, "running"]])];
  const r = checkUpdateCapacity(c, dir, "tappaas1", 95);
  // 18G now, limit 19G: even small's +1G reaches it — both held, the node stays as it is.
  check(r.held.map((h) => h.module).join() === "small,big" && (r.rows?.[0].text.includes("18.0/20.0G") ?? false), `growth that does not fit is held (got: ${JSON.stringify(r.held)})`);
  c.capacity = [node("tappaas1", 24, 10, [["small", 2, "running"], ["big", 4, "running"], ["base", 12, "running"]])];
  const r2 = checkUpdateCapacity(c, dir, "tappaas1", 95);
  // 18G now, limit 22.8G: small +1G → 19G fits, big +4G → 23G does not.
  check(r2.held.map((h) => h.module).join() === "big", `the smallest growth goes first; the one that no longer fits is held (got: ${JSON.stringify(r2.held)})`);
  check(r2.rows?.[0].text.includes("grows small 2.0→3.0G") === true && r2.rows?.[0].text.includes("holds back big 4.0→8.0G") === true, `the row shows both (got: ${r2.rows?.[0].text})`);
  check(r2.status === "warn", "a hold is a warning: the sweep goes on");
}

// ── #891: a container counts at its week of use, not its limit ────────
{
  const ct = (name: string, limit: number, peak: number | undefined, status = "running") =>
    ({ vmid: 300, name, node: "tappaas2", status, type: "lxc", declaredMem: limit * G, usedMem: 0, residentMem: 0, measured: true, peakMem: peak === undefined ? undefined : peak * G });
  check(countedMem(ct("vllm", 46, 4)) === 5 * G, "a container used up to 4G in its week counts 5G (peak + 25%)");
  check(countedMem(ct("tiny", 4, 0.1)) === 512 * 1024 ** 2, "…at least 512 MB");
  check(countedMem(ct("busy", 4, 3.8)) === 4 * G, "…at most its limit");
  check(countedMem(ct("new", 8, undefined)) === 8 * G, "…and at its limit with no history yet");
  check(countedMem({ type: "qemu", declaredMem: 8 * G, peakMem: 1 * G }) === 8 * G, "a VM counts at its configured memory, whatever it used");

  const dir = mkdtempSync(join(tmpdir(), "hm-cap-"));
  writeFileSync(join(dir, "vllm.json"), JSON.stringify({ vmid: 300, memory: 61440 }));
  const c = new FakeClusterClient();
  c.capacity = [{ node: "tappaas2", physicalMem: 32 * G, usedMem: 10 * G, committedMem: 5 * G, guests: [ct("vllm", 46, 4)] }];
  const r = checkUpdateCapacity(c, dir, "tappaas2", 95);
  check(r.status === "pass" && r.held.length === 0 && (r.rows?.[0].text.includes("5.0/32.0G") ?? false), `a container over the node's RAM by its limit, raised further, commits its use: pass (got: ${r.rows?.[0].text})`);
}

// ── #946: a stopped guest is started only into memory the node has now ──
// Andreas's case: the commitment fits (two running guests, 14 of 32G), but the
// node has 27G in use (guests, a big ZFS ARC, the host): starting a suspended
// 8G guest there is what the OOM killer answered.
{
  const dir = mkdtempSync(join(tmpdir(), "hm-cap-"));
  writeFileSync(join(dir, "logging.json"), JSON.stringify({ vmid: 100, memory: 4096 }));
  writeFileSync(join(dir, "nextcloud.json"), JSON.stringify({ vmid: 101, memory: 10240 }));
  writeFileSync(join(dir, "immich.json"), JSON.stringify({ vmid: 102, memory: 8192, suspended: true }));
  const c = new FakeClusterClient();
  c.capacity = [node("tappaas1", 32, 27, [["logging", 4, "running"], ["nextcloud", 10, "running"], ["immich", 8, "stopped"]])];
  const r = checkUpdateCapacity(c, dir, "tappaas1", 95, "immich");
  check(r.status === "fail", `committed 69% after the start, but 27G in use + 8G is over 95%: refused (got: ${r.status} ${r.detail})`);
  check(r.rows?.[0].text.includes("in use now 27.0G") === true && r.rows?.[0].text.includes("would reach 109%"), `the row says what is in use and where the start would take it (got: ${r.rows?.[0].text})`);
  check(r.detail.includes("it stays stopped"), `the detail says the guest stays stopped (got: ${r.detail})`);
  c.capacity = [node("tappaas1", 32, 18, [["logging", 4, "running"], ["nextcloud", 10, "running"], ["immich", 8, "stopped"]])];
  const ok = checkUpdateCapacity(c, dir, "tappaas1", 95, "immich");
  check(ok.status === "warn" && ok.rows?.[0].text.includes("start immich 8.0G") === true, `18G in use + 8G fits: started (a memory change, warn) (got: ${ok.status} ${ok.rows?.[0].text})`);
  // A new install is the commitment's alone: the guest does not exist yet.
  writeFileSync(join(dir, "vault.json"), JSON.stringify({ vmid: 140, node: "tappaas1", memory: 2048 }));
  c.capacity = [node("tappaas1", 32, 30, [["logging", 4, "running"], ["nextcloud", 10, "running"]])];
  check(checkUpdateCapacity(c, dir, "tappaas1", 95, "vault").status !== "fail", "a new install is not judged by what is in use now");
}

console.log(`capacity: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
