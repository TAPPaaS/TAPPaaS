// wanhealth.test.ts — the firewall's failover readiness as the Health page reads
// it: health-manager puts a capacity condition on the firewall (wan-failover)
// and on each node it may run on (wan-ready). Both show in Health with their
// own words: the roots, each object's reason, the capacity filter, Attention.

import { Condition, buildHealth, healthSummary } from "../../src/health";
import { check, done } from "./check";
import { relationTypes } from "./fake-cmdb";

const NOW = Date.parse("2026-12-06T12:00:00Z");
const id = (n: number): string => `00000000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const cond = (type: string, status: Condition["status"], reason: string, message: string): Condition => ({
  type, status, reason, message, since: "2026-12-04T10:00:00Z", lastChecked: "2026-12-06T11:55:00Z", source: "health-manager",
  derived: false, rootCause: null, acknowledged: null, maintenance: null,
});
const ok = (type: string): Condition => cond(type, "ok", "ok", "");

const STANDBY = "the firewall cannot fail over to tappaas3: its WAN bridge has no port";
const FIREWALL = "the firewall cannot fail over — tappaas3: its WAN bridge has no port";
const PORT = "USW Pro XG 10 PoE port 7: the WAN cable to tappaas3 enp3s0 has no link — the firewall cannot fail over to tappaas3";

const objects = [
  { id: id(1), class: "site", name: "hrossen", attributes: {
    rootCauses: [{ id: id(4), type: "capacity", impactedCount: 0 }, { id: id(3), type: "capacity", impactedCount: 0 }],
    conditions: [cond("capacity", "critical", "roll-up", "1 of 6 members critical")] } },
  { id: id(2), class: "machine", name: "tappaas1", attributes: { conditions: [ok("operational"), cond("capacity", "ok", "ok", "tappaas1 carries the firewall's internet (WAN on nic4)")] } },
  { id: id(3), class: "machine", name: "tappaas3", attributes: { conditions: [ok("operational"), cond("capacity", "warning", "wan-ready", STANDBY)] } },
  { id: id(4), class: "vm", name: "network", attributes: { vmid: 110, wanNic: true, conditions: [ok("operational"), cond("capacity", "critical", "wan-failover", FIREWALL)] } },
  { id: id(5), class: "network-device", name: "usw", attributes: { conditions: [ok("operational")] } },
  { id: id(6), class: "port", name: "7", attributes: { conditions: [cond("operational", "warning", "wan-port-down", PORT)] } },
];
const relations = [
  { id: 1, type: "runs-on", from: { id: id(4), class: "vm", name: "network" }, to: { id: id(2), class: "machine", name: "tappaas1" }, attributes: null },
  { id: 2, type: "part-of", from: { id: id(6), class: "port", name: "7" }, to: { id: id(5), class: "network-device", name: "usw" }, attributes: null },
];

const g = buildHealth({ objects: objects as never, relations: relations as never, relationTypes: relationTypes(), modules: ["network"], now: NOW });
const node = (n: number) => g.nodes.find((x) => x.id === id(n))!;

check(node(4).status === "critical" && node(4).type === "capacity" && node(4).reason === FIREWALL, "the firewall: critical, in its own words");
check(node(3).status === "warning" && node(3).type === "capacity" && node(3).reason === STANDBY, "the standby node: warning, naming why");
check(node(2).status === "ok", "the node it runs on, with its WAN: ok");
check(node(6).status === "warning" && node(6).reason === PORT, "the switch's WAN port to the standby: warning");
check(g.roots.map((r) => r.label).join(" ") === "network tappaas3", "both are root causes, the firewall first");
check(node(4).isRoot && node(3).isRoot, "…marked as roots on the page");

const s = healthSummary(g);
check(s.byType.capacity.status === "critical", "the capacity filter carries it");
check(s.byType.capacity.items.some((i) => i.label === "network" && i.reason === FIREWALL), "…with the firewall's line");
check(s.attention.some((a) => a.label === "network" && a.text === FIREWALL && a.root), "Attention names the firewall");
check(s.attention.some((a) => a.label === "tappaas3" && a.text === STANDBY), "…and the node it cannot fail over to");
check(![FIREWALL, STANDBY, PORT].some((m) => /ADR|#\d|site\.json|vmid/.test(m)), "plain words: no ADR, issue, file or vmid");

done("wanhealth");
