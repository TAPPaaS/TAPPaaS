// wan-failover.test.ts — the firewall's failover readiness (assess-observations
// judgeWan): each node its HA rule allows must carry the WAN — a port in its wan
// bridge with a link. Fixtures: ready, a standby not ready, the host not ready,
// no standby ready; and the switch's end of a WAN cable.

import { AssessResult, assess } from "../../src/assess";
import { CmdbItem, CmdbRel, Condition } from "../../src/assess-model";
import { CheckResult } from "../../src/types";
import { NOW, StubIO, cond, obj, rel } from "./assess-fixture";

let passed = 0;
let failed = 0;
function check(c: boolean, name: string): void {
  if (c) { passed++; console.log(`  ✓ ${name}`); }
  else { failed++; console.log(`  ✗ ${name}`); }
}
const site = obj("site", "home");
const run = (items: CmdbItem[], rels: CmdbRel[] = []): AssessResult => assess(new StubIO([site, ...items], rels), {}, NOW);
const got = (r: AssessResult, o: CmdbItem, type = "capacity"): Condition | undefined => r.objects.find((x) => x.id === o.id)?.conditions.find((c) => c.type === type);
const is = (r: AssessResult, o: CmdbItem, status: string, reason: string, type = "capacity"): boolean => got(r, o, type)?.status === status && got(r, o, type)?.reason === reason;
const says = (r: AssessResult, o: CmdbItem, re: RegExp, type = "capacity"): boolean => re.test(got(r, o, type)?.message ?? "");

// A node with its wan bridge's members as `node network show` reports them.
const port = (name: string, carrier: boolean): Record<string, unknown> => ({ name, mac: "aa:bb:cc:dd:ee:01", state: carrier ? "up" : "down", carrier });
const node = (name: string, wan: Record<string, unknown>[] | null): CmdbItem =>
  obj("machine", name, wan === null ? {} : { network: { node: name, live: { wan: { members: wan }, lan: { members: [] } } } });
const firewall = (nodes = ["tappaas1:2", "tappaas3:1"]): CmdbItem =>
  obj("vm", "network", { vmid: 110, wanNic: true, haNodes: nodes.map((e) => ({ node: e.split(":")[0], priority: Number(e.split(":")[1]) })) });

// ── ready: the host and the standby both carry the WAN ──
{
  const t1 = node("tappaas1", [port("nic4", true)]);
  const t3 = node("tappaas3", [port("enp3s0", true)]);
  const fw = firewall();
  const r = run([t1, t3, fw], [rel("runs-on", fw, t1)]);
  check(is(r, fw, "ok", "ok") && says(r, fw, /can fail over to tappaas3/), "ready: the firewall can fail over");
  check(is(r, t1, "ok", "ok") && says(r, t1, /carries the firewall's internet \(WAN on nic4\)/), "ready: the host carries the internet");
  check(is(r, t3, "ok", "ok") && says(r, t3, /can fail over to tappaas3 \(WAN on enp3s0\)/), "ready: the standby can take it");
  check(got(r, fw, "operational")?.status !== "critical", "readiness is not an outage of the firewall");
}

// ── a standby not ready: its wan bridge has no port (2026-12-04 on tappaas3) ──
{
  const t1 = node("tappaas1", [port("nic4", true)]);
  const t3 = node("tappaas3", []);
  const fw = firewall();
  const r = run([t1, t3, fw], [rel("runs-on", fw, t1)]);
  check(is(r, t3, "warning", "wan-ready") && says(r, t3, /^the firewall cannot fail over to tappaas3: its WAN bridge has no port$/), "standby without a wan port: the node warns, in plain words");
  check(is(r, fw, "critical", "wan-failover") && says(r, fw, /cannot fail over — tappaas3: its WAN bridge has no port/), "…and with no other standby the firewall is critical");
  check(!/ADR|#\d/.test(got(r, fw)!.message + got(r, t3)!.message), "no ADR or issue references in the wording");
}

// ── a standby whose WAN cable has no link: the switch's end is named ──
{
  const t1 = node("tappaas1", [port("nic4", true)]);
  const t3 = node("tappaas3", [port("enp3s0", false)]);
  const sw = obj("network-device", "usw");
  const p7 = obj("port", "7", { assignment: { switch: "USW Pro XG 10 PoE", zone: "wan", type: "device", target: "tappaas3", targetPort: "enp3s0", actual: { link: "down" } } });
  const p6 = obj("port", "6", { assignment: { switch: "USW Pro XG 10 PoE", zone: "wan", type: "device", target: "tappaas1", targetPort: "nic4", actual: { link: "up" } } });
  const fw = firewall();
  const r = run([t1, t3, sw, p6, p7, fw], [rel("runs-on", fw, t1), rel("part-of", p7, sw), rel("part-of", p6, sw)]);
  check(is(r, t3, "warning", "wan-ready") && says(r, t3, /no cable with a link on enp3s0 \(switch USW Pro XG 10 PoE port 7: no link\)/), "no carrier: the node names its port and the switch port");
  check(is(r, p7, "warning", "wan-port-down", "operational") && says(r, p7, /port 7: the WAN cable to tappaas3 enp3s0 has no link — the firewall cannot fail over to tappaas3/, "operational"), "the switch's wan port to a standby warns");
  check(is(r, p6, "ok", "ok", "operational"), "…the host's wan port with a link is ok");
}

// ── the host not ready: the internet is down ──
{
  const t1 = node("tappaas1", [port("nic4", true)]);
  const t3 = node("tappaas3", []);
  const fw = firewall();
  const r = run([t1, t3, fw], [rel("runs-on", fw, t3)]);
  check(is(r, t3, "critical", "wan-ready") && says(r, t3, /tappaas3 runs the firewall, but its WAN bridge has no port: the internet is down/), "host without a wan port: the node is critical");
  check(is(r, fw, "critical", "wan-failover") && says(r, fw, /network runs on tappaas3, but its WAN bridge has no port: the internet is down/), "…and so is the firewall");
  check(is(r, t1, "ok", "ok"), "…the standby it can go back to is ok");
}

// ── no standby ready, more than one standby; and one of two not ready ──
{
  const t1 = node("tappaas1", [port("nic4", true)]);
  const t3 = node("tappaas3", [port("enp3s0", false)]);
  const t4 = node("tappaas4", []);
  const fw = firewall(["tappaas1:3", "tappaas3:2", "tappaas4:1"]);
  const r = run([t1, t3, t4, fw], [rel("runs-on", fw, t1)]);
  check(is(r, fw, "critical", "wan-failover") && says(r, fw, /tappaas3: no cable with a link on enp3s0; tappaas4: its WAN bridge has no port/), "no standby ready: critical, naming each");
  const t4ok = node("tappaas4", [port("eno2", true)]);
  const r2 = run([t1, t3, t4ok, fw], [rel("runs-on", fw, t1)]);
  check(is(r2, fw, "warning", "wan-failover") && says(r2, fw, /cannot fail over to tappaas3 .*; it can to tappaas4/), "one standby of two not ready: a warning");
}

// ── what is not judged, and what cannot be told ──
{
  const t1 = node("tappaas1", [port("nic4", true)]);
  const t3 = node("tappaas3", null);
  const fw = firewall();
  const r = run([t1, t3, fw], [rel("runs-on", fw, t1)]);
  check(is(r, fw, "unknown", "wan-failover") && is(r, t3, "unknown", "wan-ready"), "no network read from a standby: unknown, not ok");
  const lone = firewall(["tappaas1:1"]);
  const r2 = run([node("tappaas1", []), lone], []);
  check(!got(r2, lone), "a firewall with no failover declared is not judged");
  const other = obj("vm", "app", { vmid: 200, haNodes: [{ node: "tappaas1", priority: 2 }, { node: "tappaas3", priority: 1 }] });
  const r3 = run([node("tappaas1", []), node("tappaas3", []), other], []);
  check(!got(r3, other), "a guest with no wan NIC is not judged");
}

// ── the live shape (hrossen, 6 Dec): the node's capacity is the memory gate's
// ok, stored with a blank message. The WAN readiness is what it says — in a
// full run (the gate ok first) and in an --only run (its message not held). ──
{
  const gate = (name: string, status: CheckResult["status"], extra: Partial<CheckResult> = {}): CheckResult => ({ name, status, detail: `${name} ${status}`, rows: [], ...extra });
  const prior = [cond("capacity", "ok", "ok", { owner: "memory-commitment", message: "" })];
  // Fresh objects per run: StubIO writes a run's conditions back into them.
  const t1 = obj("machine", "tappaas1");
  const t3 = obj("machine", "tappaas3");
  const fw = firewall();
  const mk = (mem: CheckResult["status"] = "pass"): StubIO => {
    const a1 = obj("machine", "tappaas1", { ...node("tappaas1", [port("nic4", true)]).attributes, conditions: [...prior] });
    const a3 = obj("machine", "tappaas3", { ...node("tappaas3", [port("enp3s0", true)]).attributes, conditions: [...prior] });
    const io = new StubIO([obj("site", "home"), a1, a3, firewall()], [rel("runs-on", fw, a3)]);
    io.checks = () => [gate("memory-commitment", mem, { findings: ["tappaas3", "tappaas1"].map((n) => ({ status: mem, text: `${n}  12/64G committed`, subject: { kind: "node" as const, name: n } })) })];
    return io;
  };
  const full = assess(mk(), {}, NOW);
  check(says(full, t3, /^tappaas3 carries the firewall's internet \(WAN on enp3s0\)$/) && got(full, t3)?.owner === "observations", "full run: the host's WAN readiness, not the memory gate's ok");
  check(says(full, t1, /^the firewall can fail over to tappaas1 \(WAN on nic4\)$/), "full run: the standby's too");
  const only = assess(mk(), { only: "tappaas3" }, NOW);
  check(says(only, t3, /carries the firewall's internet/), "--only: its message, not the blank one stored");
  check(only.report?.objects?.some((o) => o.name === "tappaas3") === true, "--only: written, since the condition changed");
  const memWarn = assess(mk("warn"), {}, NOW);
  check(got(memWarn, t3)?.status === "warning" && got(memWarn, t3)?.owner === "memory-commitment", "a memory warning still outranks the WAN's ok");
  // Once stored, the same source's ok keeps its message (no history per run).
  const was = "tappaas3 carries the firewall's internet (WAN on eth9)";
  const held = obj("machine", "tappaas3", { ...node("tappaas3", [port("enp3s0", true)]).attributes, conditions: [cond("capacity", "ok", "ok", { owner: "observations", message: was })] });
  const again = assess(new StubIO([obj("site", "home"), obj("machine", "tappaas1", node("tappaas1", [port("nic4", true)]).attributes), held, firewall()], [rel("runs-on", fw, held)]), {}, NOW);
  check(got(again, held)?.message === was, "the same source's ok keeps its stored message: no history row per run");
}

console.log(`\nResults: ${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
