// cmdb-report.ts — what site-manager reports to the CMDB (ADR-040 D4): the site,
// its locations, the cluster, every node (a machine: its pvehost instance) and
// every guest the cluster runs (a vm or lxc; the node CI of the module it is,
// when it is one).
//
// The live reads are one ssh to the first reachable node for the cluster
// (status, guests, their configs from /etc/pve, HA) and one per node for what
// only the node knows (os, addresses, pve version, tank pools): the parse is
// here, the ssh in client.ts. A cluster that does not answer leaves what
// config/ says: the site, its locations, the cluster and its nodes, no guests.

import { join } from "path";
import { CmdbObject, CmdbRelation, CmdbReport } from "../../../lib/ts/src/cmdb";
import { compact, moduleNodeAttributes } from "../../../lib/ts/src/cmdb-source";
import { readJsonObject } from "../../../lib/ts/src/config-io";
import { readLocations } from "../../../lib/ts/src/locations";
import { clusterNodes } from "../../../lib/ts/src/nodes";
import { discoverModules } from "../../../lib/ts/src/module-discovery";
import { POSITIONS_FILE, PositionsDoc, assetNamed } from "../../../lib/ts/src/positions";
import { GuestNic, parseGuestConf } from "../../../lib/ts/src/guest-conf";
import { NodeDiscovery, NodeStorage, discoveryReport, parseCorosync, storageReport } from "./cmdb-discover";

// The guest config parse is shared with module-manager (lib/ts guest-conf.ts).
export type { GuestNic };
export { parseGuestConf };

type Obj = Record<string, unknown>;

export const SOURCE = "site-manager";

export interface GuestRead {
  vmid: number;
  name: string;
  node: string;
  type: "qemu" | "lxc";
  status?: string;
  template?: boolean;
  cores?: number;
  memory?: number; // MiB
  disks?: { storage: string; size: string }[];
  rootfs?: string;
  unprivileged?: boolean;
  haPolicy?: string;
  haNodes?: HaNode[]; // its HA node-affinity rule's nodes, highest priority first
  wanNic?: boolean; // a NIC on the wan bridge: the firewall
  nics?: GuestNic[];
  mountpoints?: { storage: string; size: string }[];
}

/** A node an HA node-affinity rule allows a guest on, with its priority. */
export interface HaNode {
  node: string;
  priority: number;
}

export interface HostRead {
  hostname?: string;
  os?: string;
  osVersion?: string;
  pveVersion?: string;
  addresses?: string[];
  pools?: string[];
  discovery?: NodeDiscovery; // --discover (D15)
  storage?: NodeStorage; // without --discover: its disks and pools, no SMART
  network?: Obj; // `node network show --json`: what network-manager topology reads
}

export interface ClusterRead {
  quorate?: boolean;
  members: { name: string; online?: boolean; ip?: string }[];
  guests: GuestRead[];
  hosts: Record<string, HostRead>;
  corosync?: Record<string, unknown>[]; // --discover
}

// ── the probes ────────────────────────────────────────────────────────
// One ssh prints every cluster-wide read, each after an `@@<section>` line;
// the guest configs come from pmxcfs, which every member holds whole.
export const CLUSTER_PROBE = [
  "echo @@status; pvesh get /cluster/status --output-format json",
  "echo @@resources; pvesh get /cluster/resources --type vm --output-format json",
  "echo @@ha; pvesh get /cluster/ha/resources --output-format json 2>/dev/null || echo []",
  "echo @@harules; pvesh get /cluster/ha/rules --output-format json 2>/dev/null || echo []",
  'for f in /etc/pve/nodes/*/qemu-server/*.conf /etc/pve/nodes/*/lxc/*.conf; do [ -e "$f" ] && echo "@@conf $f" && cat "$f"; done',
].join("; ");

// `report --discover` adds the corosync links to the cluster-wide read.
export const CLUSTER_DISCOVERY = `${CLUSTER_PROBE}; echo @@corosync; corosync-cfgtool -n 2>/dev/null || true`;

export const HOST_PROBE = [
  ". /etc/os-release",
  'echo "os=$ID"',
  'echo "osVersion=$VERSION_ID"',
  'echo "hostname=$(hostname -f)"',
  'echo "addresses=$(hostname -I)"',
  "echo \"pve=$(pveversion 2>/dev/null | sed -n 's|^pve-manager/\\([^/ ]*\\).*|\\1|p')\"",
  "echo \"pools=$(zpool list -H -o name 2>/dev/null | grep '^tank' | tr '\\n' ' ')\"",
].join("; ");

// The line between the host probe's output and its disks and pools'.
export const STORAGE_MARK = "@@@storage";

/** A host read's stdout → the host probe's part and the storage probe's (null
 *  when it has none). */
export function splitStorage(stdout: string): [string, string | null] {
  const lines = stdout.split("\n");
  const i = lines.findIndex((l) => l.trim() === STORAGE_MARK);
  return i < 0 ? [stdout, null] : [lines.slice(0, i).join("\n"), lines.slice(i + 1).join("\n")];
}

function sections(stdout: string): { head: string; body: string }[] {
  const out: { head: string; body: string[] }[] = [];
  for (const line of stdout.split("\n")) {
    if (line.startsWith("@@")) out.push({ head: line.slice(2).trim(), body: [] });
    else if (out.length) out[out.length - 1].body.push(line);
  }
  return out.map((s) => ({ head: s.head, body: s.body.join("\n") }));
}

function json(text: string): unknown {
  try {
    return JSON.parse(text);
  } catch {
    return null;
  }
}

const num = (v: unknown): number | undefined => (typeof v === "number" ? v : typeof v === "string" && /^\d+$/.test(v) ? Number(v) : undefined);

/** The cluster probe's output → members, quorum and guests. */
export function parseClusterProbe(stdout: string): ClusterRead {
  const read: ClusterRead = { members: [], guests: [], hosts: {} };
  const confs = new Map<number, Partial<GuestRead>>();
  const ha = new Map<number, string>();
  let haNodes = new Map<number, HaNode[]>();
  let resources: unknown = null;
  for (const s of sections(stdout)) {
    if (s.head === "status") {
      const arr = json(s.body);
      for (const e of Array.isArray(arr) ? (arr as Obj[]) : []) {
        if (e.type === "cluster") read.quorate = e.quorate === 1 || e.quorate === true;
        if (e.type === "node" && typeof e.name === "string") {
          read.members.push({ name: e.name, online: e.online === 1 || e.online === true, ip: typeof e.ip === "string" ? e.ip : undefined });
        }
      }
    } else if (s.head === "corosync") read.corosync = parseCorosync(s.body);
    else if (s.head === "resources") resources = json(s.body);
    else if (s.head === "ha") {
      const arr = json(s.body);
      for (const e of Array.isArray(arr) ? (arr as Obj[]) : []) {
        const m = /^(?:vm|ct):(\d+)$/.exec(String(e.sid ?? ""));
        if (m) ha.set(Number(m[1]), [e.state, e.group].filter((x) => typeof x === "string" && x).join("/") || "managed");
      }
    } else if (s.head === "harules") haNodes = parseHaRules(s.body);
    else if (s.head.startsWith("conf ")) {
      const m = /\/(\d+)\.conf$/.exec(s.head);
      if (m) confs.set(Number(m[1]), parseGuestConf(s.body));
    }
  }
  for (const e of Array.isArray(resources) ? (resources as Obj[]) : []) {
    if (e.type !== "qemu" && e.type !== "lxc") continue;
    const vmid = num(e.vmid);
    if (vmid === undefined) continue;
    const conf = confs.get(vmid) ?? {};
    read.guests.push({
      vmid,
      name: typeof e.name === "string" ? e.name : `vm${vmid}`,
      node: String(e.node ?? ""),
      type: e.type,
      status: typeof e.status === "string" ? e.status : undefined,
      template: e.template === 1 || e.template === true || conf.template === true,
      cores: conf.cores ?? num(e.maxcpu),
      memory: conf.memory ?? (num(e.maxmem) !== undefined ? Math.round((num(e.maxmem) as number) / 1048576) : undefined),
      disks: conf.disks,
      rootfs: conf.rootfs,
      unprivileged: conf.unprivileged,
      haPolicy: ha.get(vmid),
      haNodes: haNodes.get(vmid),
      wanNic: conf.nics?.some((n) => n.bridge === "wan") || undefined,
      nics: conf.nics,
      mountpoints: conf.mountpoints,
    });
  }
  read.guests.sort((a, b) => a.vmid - b.vmid);
  return read;
}

/** `pvesh get /cluster/ha/rules` → each guest's node-affinity nodes, highest
 *  priority first (a node with no priority is 0). A disabled rule places
 *  nothing; a guest in two rules keeps the first. */
export function parseHaRules(text: string): Map<number, HaNode[]> {
  const out = new Map<number, HaNode[]>();
  const arr = json(text);
  for (const r of Array.isArray(arr) ? (arr as Obj[]) : []) {
    if ((r.type ?? "node-affinity") !== "node-affinity" || r.disable === 1 || r.disable === true) continue;
    const nodes = String(r.nodes ?? "").split(",").map((e) => e.trim()).filter(Boolean).map((e) => {
      const [node, prio] = e.split(":");
      return { node, priority: Number(prio ?? 0) || 0 };
    });
    if (!nodes.length) continue;
    nodes.sort((a, b) => b.priority - a.priority || a.node.localeCompare(b.node));
    for (const sid of String(r.resources ?? "").split(",")) {
      const m = /^(?:vm|ct):(\d+)$/.exec(sid.trim());
      if (m && !out.has(Number(m[1]))) out.set(Number(m[1]), nodes);
    }
  }
  return out;
}

/** A node's host probe → what it says about itself. */
export function parseHostProbe(stdout: string): HostRead {
  const kv = new Map<string, string>();
  for (const line of stdout.split("\n")) {
    const i = line.indexOf("=");
    if (i > 0) kv.set(line.slice(0, i).trim(), line.slice(i + 1).trim());
  }
  const words = (k: string): string[] | undefined => {
    const v = kv.get(k);
    return v === undefined ? undefined : v.split(/\s+/).filter(Boolean);
  };
  return compact({
    os: kv.get("os") || undefined,
    osVersion: kv.get("osVersion") || undefined,
    hostname: kv.get("hostname") || undefined,
    addresses: words("addresses"),
    pveVersion: kv.get("pve") || undefined,
    pools: words("pools")?.sort(),
  }) as HostRead;
}

// ── the report ────────────────────────────────────────────────────────

/** What config/ and the cluster say, as one observation. The cluster's name
 *  is the site's code (cluster/install.sh: pvecm create <site-code>). */
export function siteObservation(configDir: string, live: ClusterRead | null, tappaasVersion: string | null, discover = false): CmdbReport {
  const site = readJsonObject(join(configDir, "site.json")) ?? {};
  const code = typeof site.name === "string" && site.name ? site.name : "site";
  const objects: CmdbObject[] = [];
  const relations: CmdbRelation[] = [];

  // Locations, then the site at its primary one.
  const { locations, primary } = readLocations(site);
  const net = (site.network ?? {}) as Obj;
  for (const l of Object.values(locations)) {
    objects.push({
      ref: `location/${l.name}`,
      class: "location",
      name: l.name,
      attributes: compact({ displayName: l.displayName, kind: l.kind, country: l.country, city: l.city, address: l.address, timezone: l.timezone, latitude: l.latitude, longitude: l.longitude }),
    });
  }
  objects.push({
    ref: "site",
    class: "site",
    name: code,
    attributes: compact({
      desired: { file: "site.json" },
      displayName: typeof site.displayName === "string" ? site.displayName : undefined,
      code,
      version: tappaasVersion ?? undefined,
      publicIp: typeof net.publicIp === "string" && net.publicIp ? net.publicIp : undefined,
      isp: typeof net.isp === "string" && net.isp ? net.isp : undefined,
      ipv6: typeof site.ipv6 === "boolean" ? site.ipv6 : undefined,
      primaryLocation: primary && locations[primary] ? { ref: `location/${primary}` } : undefined,
      stage: "operational",
    }),
  });

  objects.push({ ref: "cluster", class: "cluster", name: code, attributes: compact({ quorum: live?.quorate, stage: "operational", corosyncLinks: discover ? live?.corosync : undefined }) });

  // Nodes: every pvehost instance, and any member the cluster has that no
  // instance records yet (node reconcile registers it).
  const nodes = clusterNodes(configDir);
  const members = new Set(live?.members.map((m) => m.name) ?? []);
  const names = [...new Set([...nodes.map((n) => n.name), ...members])];
  const poolsOf = new Map<string, Set<string>>(); // node → its ZFS pools: what a guest's storage may be
  for (const name of names) {
    const raw = readJsonObject(join(configDir, `${name}.json`)) ?? {};
    const cfg = nodes.find((n) => n.name === name);
    const host = live?.hosts[name];
    const ip = live?.members.find((m) => m.name === name)?.ip;
    const attrs: Obj = {
      ...(cfg ? moduleNodeAttributes(name, raw, "machine") : {}),
      hostname: host?.hostname ?? cfg?.address,
      os: host?.os,
      osVersion: host?.osVersion,
      addresses: host?.addresses ?? (ip ? [ip] : cfg ? [cfg.address] : undefined),
      clusterMember: live ? members.has(name) : true,
      storagePools: host?.pools ?? cfg?.storagePools,
      network: host?.network,
      environment: { class: "environment", name: "mgmt" },
      management: "managed",
      stage: "operational",
    };
    // The node's depth (--discover), else its disks and pools: the disk CIs a
    // server's asset records and what each pool is built on.
    const found = discover && host?.discovery
      ? discoveryReport(configDir, name, `machine/${name}`, host.discovery, attrs)
      : host?.storage ? storageReport(configDir, name, `machine/${name}`, host.storage) : { objects: [], relations: [] };
    objects.push({ ref: `machine/${name}`, class: "machine", name, attributes: compact(attrs) }, ...found.objects);
    const pools = [...(Array.isArray(attrs.storagePools) ? (attrs.storagePools as unknown[]) : []), ...(host?.discovery?.pools ?? host?.storage?.pools ?? []).map((p) => p.name)];
    poolsOf.set(name, new Set(pools.filter((p): p is string => typeof p === "string" && p !== "")));
    relations.push(...found.relations);
    if (!live || members.has(name)) relations.push({ type: "member-of", from: { ref: `machine/${name}` }, to: { ref: "cluster" } });
    const at = cfg?.location ?? (primary && locations[primary] ? primary : undefined);
    if (at && locations[at]) relations.push({ type: "at", from: { ref: `machine/${name}` }, to: { ref: `location/${at}` } });
    // The hypervisor is an app on the machine (D3: pve on tappaas1).
    if (host?.pveVersion) {
      objects.push({ class: "app", name: "pve", attributes: { version: host.pveVersion, onNode: { ref: `machine/${name}` }, upstream: { project: "proxmox-ve" } } });
    }
  }

  // Guests: a module's guest is that module's node CI.
  if (live) {
    const byVmid = new Map<number, { name: string; raw: Obj }>();
    for (const m of discoverModules(configDir)) {
      const v = num(m.raw.vmid);
      if (v !== undefined && m.raw.status !== "archived") byVmid.set(v, m);
    }
    const nameOf = new Map(live.guests.map((g) => [g.vmid, g.name]));
    for (const g of live.guests) {
      const cls = g.type === "lxc" ? "lxc" : "vm";
      const mod = byVmid.get(g.vmid);
      const name = mod?.name ?? g.name;
      const image = mod && mod.raw.imageType === "clone" ? num(mod.raw.image) : undefined;
      const attrs: Obj = {
        ...(mod ? moduleNodeAttributes(mod.name, mod.raw, cls) : {}),
        vmid: g.vmid,
        cores: g.cores,
        memory: g.memory,
        haPolicy: g.haPolicy,
        haNodes: g.haNodes,
        wanNic: g.wanNic,
        state: g.template ? "template" : g.status,
        onNode: g.node ? { class: "machine", name: g.node } : undefined,
        stage: "operational",
      };
      if (cls === "vm") {
        attrs.disks = g.disks;
        if (image !== undefined) attrs.template = nameOf.get(image) ?? String(image);
      } else {
        attrs.rootfs = g.rootfs;
        attrs.unprivileged = g.unprivileged;
        if (discover) attrs.disks = g.mountpoints;
      }
      if (discover) attrs.nics = g.nics;
      const ref = `guest/${g.vmid}`;
      objects.push({ ref, class: cls, name, attributes: compact(attrs) });
      relations.push(...storedOn(ref, g, poolsOf, objects));
    }
  }

  return { source: SOURCE, kind: "observation", objects, relations };
}

/** A guest's `stored-on` relations: one to each ZFS pool of its node that a
 *  disk, its rootfs or a mount point is on (a Proxmox zfspool storage is named
 *  after its pool), and an end to every other pool of every node, so a disk
 *  moved or a guest migrated leaves none behind. A pool this report does not
 *  describe gets a stub, by its name on its node. */
export function storedOn(ref: string, g: GuestRead, poolsOf: Map<string, Set<string>>, objects: CmdbObject[]): CmdbRelation[] {
  const storages = [...(g.disks ?? []), ...(g.mountpoints ?? [])].map((d) => d.storage);
  if (g.rootfs?.includes(":")) storages.push(g.rootfs.split(":")[0]);
  const used = new Set(storages.filter((st) => poolsOf.get(g.node)?.has(st)));
  const out: CmdbRelation[] = [];
  for (const [node, pools] of [...poolsOf].sort(([a], [b]) => a.localeCompare(b))) {
    for (const pool of [...pools].sort()) {
      const poolRef = `pool/${node}/${pool}`;
      if (!objects.some((o) => o.ref === poolRef)) objects.push({ ref: poolRef, class: "storage-pool", name: pool, attributes: { onNode: { ref: `machine/${node}` } } });
      const on = node === g.node && used.has(pool);
      out.push(on ? { type: "stored-on", from: { ref }, to: { ref: poolRef } } : { type: "stored-on", from: { ref }, to: { ref: poolRef }, end: true });
    }
  }
  return out;
}

// ── the cables of a node's lan uplink ─────────────────────────────────
// ADR-019 v1.1: a node's lan is a bond of ports cabled to two switches. Each
// leg's cable is a `connects` from the switch's port to the node's NIC (the
// direction switch-manager reports it in), carrying `redundancyGroup`
// `<node>:<bond>`, so health derivation degrades the node's side while one leg
// is down (ADR-041 D3); a lan of one port clears it (null). The switch end is
// LLDP's answer resolved against switch-manager's inventory
// (switch-configuration-actual.json), else the inventory's record of the
// cable. A leg on a port of an MLAG LAG is left to switch-manager, whose group
// for the LAG is the same cables under the pair's name. Each leg is a report
// of its own: a port the CMDB does not hold yet refuses that leg, not the site.

const UPLINK_ACTUAL = "switch-configuration-actual.json";
const canon = (s: unknown): string => String(s ?? "").toLowerCase().replace(/[^a-z0-9]/g, "");
const isObj = (v: unknown): v is Obj => v !== null && typeof v === "object" && !Array.isArray(v);

interface Leg { name: string; mac?: string; lldp?: { name?: string; port?: string } | null }

/** The switch and port a node's NIC is cabled to, by the switch inventory. */
function peerOf(node: string, leg: Leg, switches: Obj): { sw: string; port: string } | null {
  const portsOf = (sw: string): Obj => (isObj(switches[sw]) && isObj((switches[sw] as Obj).ports) ? ((switches[sw] as Obj).ports as Obj) : {});
  if (leg.lldp?.name) {
    const sw = Object.keys(switches).find((k) => canon(k) === canon(leg.lldp!.name));
    if (!sw) return null;
    const said = String(leg.lldp.port ?? "");
    const port = said in portsOf(sw) ? said : /(\d+)\s*$/.exec(said)?.[1];
    return port !== undefined && port in portsOf(sw) ? { sw, port } : null;
  }
  for (const sw of Object.keys(switches)) {
    for (const [port, v] of Object.entries(portsOf(sw))) {
      if (!isObj(v) || v.type !== "node" || canon(v.target) !== canon(node)) continue;
      const tp = String(v.targetPort ?? "").toLowerCase();
      if (tp === leg.name.toLowerCase() || (leg.mac && tp === leg.mac.toLowerCase())) return { sw, port };
    }
  }
  return null;
}

/** One report per leg of every node's lan uplink that the inventory places. */
export function uplinkReports(configDir: string, live: ClusterRead | null): CmdbReport[] {
  if (!live) return [];
  const doc = (readJsonObject(join(configDir, POSITIONS_FILE)) ?? {}) as unknown as PositionsDoc;
  const actual = readJsonObject(join(configDir, UPLINK_ACTUAL)) ?? {};
  const switches = isObj(actual.switches) ? actual.switches : {};
  const tagOf = (sw: string): string =>
    Object.entries(doc.assets ?? {}).find(([, a]) => a.role === sw && a.kind === "switch" && a.stage !== "disposed")?.[0] ?? sw;
  const out: CmdbReport[] = [];
  for (const node of Object.keys(live.hosts).sort()) {
    const net = live.hosts[node].network;
    const lan = isObj(net) && isObj(net.live) && isObj(net.live.lan) ? net.live.lan : null;
    const hit = assetNamed(doc, node);
    if (!lan || !hit || hit.asset.kind !== "server") continue;
    const legs = (Array.isArray(lan.members) ? lan.members : []).filter((m): m is Leg => isObj(m) && typeof m.name === "string");
    const bond = typeof lan.bond === "string" && lan.bond ? lan.bond : null;
    for (const leg of legs) {
      const peer = peerOf(node, leg, switches);
      if (!peer) continue;
      const sp = ((switches[peer.sw] as Obj).ports as Obj)[peer.port] as Obj;
      if (sp.mlagId !== undefined && sp.mlagId !== null) continue;
      const known = (hit.asset.ports ?? []).find((p) => (leg.mac && p.mac?.toLowerCase() === leg.mac.toLowerCase()) || p.name === leg.name);
      const tag = tagOf(peer.sw);
      out.push({
        source: SOURCE,
        kind: "observation",
        objects: [
          { ref: "server", class: "server", name: hit.key },
          { ref: "nic", class: "port", name: known?.name ?? leg.name, attributes: { asset: { ref: "server" } } },
          { ref: "switch", class: "network-device", name: tag },
          { ref: "port", class: "port", name: peer.port, attributes: { asset: { ref: "switch" } } },
        ],
        relations: [{ type: "connects", from: { ref: "port" }, to: { ref: "nic" }, attributes: { redundancyGroup: bond ? `${node}:${bond}` : null } }],
      });
    }
  }
  return out;
}

/** What a node reconcile read — membership and pools — as an observation:
 *  the side effect of `node reconcile` / `reconcile` (D4: no new polling). */
export function membershipObservation(configDir: string, live: string[], pools: Map<string, string[]>): CmdbReport {
  const site = readJsonObject(join(configDir, "site.json")) ?? {};
  const code = typeof site.name === "string" && site.name ? site.name : "site";
  const objects: CmdbObject[] = [{ ref: "cluster", class: "cluster", name: code }];
  const relations: CmdbRelation[] = [];
  for (const name of live) {
    objects.push({ ref: `machine/${name}`, class: "machine", name, attributes: compact({ clusterMember: true, storagePools: pools.get(name) }) });
    relations.push({ type: "member-of", from: { ref: `machine/${name}` }, to: { ref: "cluster" } });
  }
  return { source: SOURCE, kind: "observation", objects, relations };
}

/** The node CI a node verb touched: config/<name>.json as it is now. */
export function nodeObject(configDir: string, name: string, end = false): CmdbObject {
  const raw = readJsonObject(join(configDir, `${name}.json`)) ?? {};
  const o: CmdbObject = { class: "machine", name, attributes: moduleNodeAttributes(name, raw, "machine") };
  if (end) o.end = true;
  return o;
}

/** The site and its locations as config/ has them: what `site modify` and the
 *  location verbs change. */
export function siteObjects(configDir: string): CmdbObject[] {
  return (siteObservation(configDir, null, null).objects ?? []).filter((o) => o.class === "site" || o.class === "location");
}

/** A SiteClient that keeps what the node slice of a reconcile reads, so it
 *  can be reported after (the client itself is unchanged). */
export function recordingClient<C extends { clusterNodes(c: string[]): string[] | null; nodeStoragePools(n: string): string[] | null }>(
  client: C,
): { client: C; live: () => string[] | null; pools: Map<string, string[]> } {
  let live: string[] | null = null;
  const pools = new Map<string, string[]>();
  const rec = Object.create(client) as C;
  rec.clusterNodes = (c: string[]) => (live = client.clusterNodes(c));
  rec.nodeStoragePools = (n: string) => {
    const p = client.nodeStoragePools(n);
    if (p !== null) pools.set(n, p);
    return p;
  };
  return { client: rec, live: () => live, pools };
}
