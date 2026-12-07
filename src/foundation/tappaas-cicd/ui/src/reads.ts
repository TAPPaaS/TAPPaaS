// reads.ts — every read the console serves, each one a manager verb's --json
// (ADR-034 D1, D4 "P1 is read-only"). One cache per read with its own timer:
// health 10 minutes, the module list and the topology 5, drift on demand, the
// storage inventory when looked at and older than 10 minutes. The
// only files read directly are the sweep's own record (last-update-result.json
// and the failures ledger), its journal, which no manager prints, and
// zones.json through lib/ts zones.ts — the same parse network-manager's own
// `list` and `show` run, read once instead of one process per zone.

import { existsSync, mkdirSync, readFileSync, readdirSync } from "fs";
import { dirname, join } from "path";
import { writeJsonAtomic } from "../../lib/ts/src/config-io";
import { WanAddress, readWanAddress, wanAddressFile } from "../../lib/ts/src/wan-address";
import { DESCRIBE_ARGS, versionFromDescribe } from "../../lib/ts/src/version";
import { environmentZoneIn, readZonesFile, sharedZonesIn } from "../../lib/ts/src/zones";
import { parseJournal, parseLedger, sweepRuns, SweepRun } from "./activity";
import { Cached, CachedMap, Entry } from "./cache";
import { Cmdb, CmdbClassRow, CmdbError, CmdbHistory, CmdbRelationRow, CmdbShow } from "./cmdb";
import { AssetPositions, AssetTree, DiskFacts, DiskPlacement, assetTree, diskPlacements } from "./assets";
import { Backbone, CiHistoryRow, CiRecord, ModuleRef, TraceStep, adrRefs, ciHistory, ciRecord, adrLink, issuesUrl, walkTrace, webUrlOf } from "./cipanel";
import { RootChanges, SweepRunner, rootChanges } from "./openevents";
import { RepositoryCatalog, moduleSourceOf, repositoryCatalog } from "./catalog";
import { ModuleFields, moduleFieldRows, moduleSchema, schemaDoc } from "./fields";
import { composeFields } from "../../lib/ts/src/compose-fields";
import { DefaultRule, FieldDef, FieldKind, FieldManifest, FormMode, RefContext, backupDefs, buildManifest, environmentDefaults, environmentDefs, flattenSchema, moduleAddDefaults, moduleDefs, zoneAddDefaults, zoneDefs } from "./fieldmanifest";
import { Runner, runJson } from "./run";
import { SetupInputs, gatherSetup } from "./setup";
import { GoPublicRead, Resolve, loadGoPublic, publicResolver } from "./gopublic";
import { HealthGraph, HealthObject, HealthRoot, RelationType, buildHealth, healthObject } from "./health";
import { ObjectLogs, objectLogs } from "./jumps";
import { ModuleIcon, moduleIcon } from "./icons";
import { CONSOLE_SCHEMA, readConsoleFile } from "./consolefile";
import { CmdbView, KindInput, NodeLive, kindSections } from "./kindsections";
import { Manifests } from "./manifest";
import { GENERIC, Placed, Section, compose, moduleLayer } from "./sections";
import { BackupRow, BackupRunsDoc, EnvironmentRow, HealthDoc, ModuleList, ModuleRow, StorageDoc, TopologyDoc } from "./model";

// The positions the topology carries (network-manager topology .positions), the parts read here.
export interface PositionsRead {
  racks: {
    name: string; displayName: string | null; units: number; width: string; numbering: string; room: string | null; description: string | null;
    placements: { device: string; rack: string; u: number; height: number; width: string; slot: number; face: string; faceplate: string | null; suggested: boolean; label: string | null; description: string | null }[];
  }[];
  unplaced: { device: string; suggestion: string | null; location?: string | null }[];
  rooms?: { name: string; displayName: string | null; description: string | null; location?: string | null; recorded: boolean; loose?: (PositionsRead["racks"][number]["placements"][number] & { room?: string | null })[] }[];
}

// Every device the topology names: what a placement may name.
export function topologyDevices(t: Record<string, unknown> | null): string[] {
  const names = (k: string) => (Array.isArray(t?.[k]) ? (t![k] as { name?: unknown }[]) : []).map((x) => x.name).filter((n): n is string => typeof n === "string");
  return [...new Set([...names("nodes"), ...names("switches"), ...names("accessPoints"), ...names("devices")])].sort((a, b) => a.localeCompare(b, "en", { numeric: true }));
}

// The location a device is at (ADR-036 D2): the topology's word on it, else
// the view's for a device placed nowhere, else the primary.
export function deviceLocationIn(t: Record<string, unknown> | null, device: string, primary: string | null): string | null {
  for (const k of ["nodes", "switches", "accessPoints", "devices"]) {
    const d = (Array.isArray(t?.[k]) ? (t![k] as { name?: unknown; location?: unknown }[]) : []).find((x) => x.name === device);
    if (typeof d?.location === "string" && d.location) return d.location;
  }
  const u = ((t?.positions as PositionsRead | null | undefined)?.unplaced ?? []).find((x) => x.device === device);
  return u?.location ?? primary;
}

// Where a device can be placed: the rooms at its location, and the racks in
// them (a rack in no room only at the primary location, where validate puts it).
export function placesAt(view: PositionsRead | null, location: string | null, primary: string | null): { rooms: string[]; racks: string[] } {
  const rooms = (view?.rooms ?? []).filter((r) => (r.location ?? primary) === location);
  const names = new Set(rooms.map((r) => r.name));
  return {
    rooms: rooms.filter((r) => r.recorded).map((r) => r.name).sort(),
    racks: (view?.racks ?? []).filter((r) => (r.room ? names.has(r.room) : location === primary)).map((r) => r.name).sort(),
  };
}

const MIN = 60_000;

export const TTL = {
  health: 10 * MIN,
  modules: 5 * MIN,
  topology: 5 * MIN,
  zones: 5 * MIN,
  aps: 5 * MIN,
  ssids: 5 * MIN,
  environments: 5 * MIN,
  site: 5 * MIN,
  backup: 10 * MIN,
  backupKeys: 5_000, // the key-stick record, while the key wizard looks
  security: 10 * MIN,
  licence: 10 * MIN,
  peers: 10 * MIN,
  activity: 5 * MIN,
  moduleDetail: 5 * MIN,
  identity: 5 * MIN,
  setup: 10 * MIN,
  schema: 10 * MIN,
  catalogs: 10 * MIN,
  faceplates: 10 * MIN,
  storage: 10 * MIN,
  backupRuns: 10 * MIN,
  icons: 10 * MIN,
  ipv6: 10 * MIN,
  nodeProgress: 10_000, // while a node is being added
  nodeUsb: 5_000, // the sticks in a node, while a wizard looks
  nodeNetwork: 10_000, // a node's uplinks, while Add node's stage 5 looks
  media: 10_000, // the boot medium on the mothership, while Add a node looks
  drift: 0, // on demand
  guests: 5 * MIN, // one ssh per node; no timer of its own: read when a module page looks
  sectionRead: 60_000, // a console.json's verb, and what a module page reads of the CMDB
  snapshots: 5 * MIN,
  healthGraph: 0, // until the change stream says something changed (healthlive.ts)
};

// How many open events' histories the Operations view reads per answer.
export const OPERATIONS_HISTORIES = 40;

export interface ReadsConfig {
  // Cluster membership for the Setup checklist (lib/ts cluster.ts by default).
  clusterNodes?: (siteNodes: string[]) => string[] | null;
  configDir: string;
  // The repository the managers run from (its schemas/), /home/tappaas/TAPPaaS.
  repoRoot?: string;
  stateDir: string; // where the health document is handed to `topology --health`
  // What the firewall's WAN held at the last network update (default
  // $TAPPAAS_WAN_ADDRESS_FILE or /var/lib/tappaas/wan-address.json): shown
  // beside network.publicIp "auto".
  wanAddressFile?: string;
  run: Runner;
  journalDays: number;
  now?: () => number;
  cmdb?: Cmdb | null; // the CMDB's API (cmdb.ts); absent: no conditions, every page keeps `health`
  resolve?: Resolve; // public DNS for Day 1's go-public check (gopublic.ts); default the public resolvers
}

// The site's IPv6 prefix, the one each zone's /64 is numbered in: site.json
// `ipv6` and `network.wan.ipv6`, and for a dynamic WAN the prefix the
// firewall holds now (`ipv6-manager wan --json`, over ssh). No prefix (IPv6
// off, the WAN takes none, or the firewall holds none or did not answer) is
// an answer, with why. Beside it the WAN's own IPv6 address: the one the
// internet reaches Caddy at (IPV6.md, "Reaching Caddy from the internet"),
// the public AAAA of every published name. A static WAN's is site.json's,
// a dynamic WAN's the firewall's answer, else what wan-address.json held.
export interface Ipv6Read {
  on: boolean;
  mode: string; // dynamic | static | none
  prefix: string | null;
  source: "delegated" | "site.json" | null;
  address: string | null; // the WAN's IPv6 address: Caddy's, no mask
  error?: string;
}

// A node being added (site-manager node add), as the records show it:
// its provisioning registration, the PXE window, cluster membership, site.json.
export interface NodeProgress {
  name: string;
  registration: "pending" | "answered" | "none";
  pxe: { enabled: boolean | null; text: string };
  inCluster: boolean | null; // null: no node answered
  cluster: string[] | null;
  inSite: boolean;
  siteNodes: string[];
}

// site-manager node usb <node> --json: the USB sticks in a node.
export interface NodeUsb {
  node: string;
  reachable: boolean;
  sticks: { device: string; size: number; vendor: string | null; model: string | null; serial: string | null; inUse: boolean; why: string | null; keyStick: boolean }[];
}

// site-manager node network show <node> --json: its ports (state, speed, the
// switch port LLDP sees), the lan and wan uplinks declared and live.
export interface NodePort {
  name: string; mac: string; state: string; speed: number; usb: boolean;
  lldp: { chassis: string; name: string; port: string } | null;
}
export interface NodeNetwork {
  node: string;
  live: { ports: NodePort[]; lan: { mode: string; bond: string; members: NodePort[] }; wan: { members: NodePort[] }; corosync: { links: number; disconnected: number } | null } | null;
  declared: { lan?: { ports: string[]; mode?: string; primary?: string }; wan?: { ports: string[] } } | null;
  findings: { level?: string; text?: string }[];
}

// site-manager node media --json: the boot medium on the mothership (the
// netboot assets and the installer stick image), and what prepare would run.
export interface BootMedia {
  directory: string;
  staged: boolean;
  current: boolean;
  source: string;
  sourcePresent: boolean;
  stickImage: { path: string; present: boolean; size: number; modified: string | null };
  xorriso: boolean;
  ready: boolean;
  problems: string[];
  prepare: { argv: string[]; minutes: string } | null;
}

// backup-manager key status --json: the escrow's key set against the stick
// last written (its stamp), and whether they are the same.
export interface BackupKeyStatus {
  escrowed: number;
  fingerprint: string;
  stick: { fingerprint: string; keys: number; written: string; label: string } | null;
  current: boolean;
}

// A node name as site-manager accepts one.
export const NODE_NAME = /^[A-Za-z0-9_][A-Za-z0-9_-]{0,62}$/;
// Any object a form names: a module, zone, environment, identity object (a
// group may carry a space: "authentik Admins").
export const OBJECT_NAME = /^[A-Za-z0-9_][A-Za-z0-9 _.-]{0,62}$/;

export interface Activity {
  runs: SweepRun[];
  ledger: { at: string | null; text: string }[];
  lastResult: Record<string, unknown> | null;
  sweepActive: boolean;
}

// A module name as the managers spell one; anything else never reaches an argv.
export const MODULE_NAME = /^[a-z0-9][a-z0-9-]{0,62}$/;

export const IDENTITY_KINDS = ["org", "group", "user", "role"];

// A resolve value is a string; a list or an object is its JSON.
function parseMaybe(v: string): unknown {
  if (!/^[[{]/.test(v) && v !== "true" && v !== "false" && v !== "null" && !/^-?\d+$/.test(v)) return v;
  try {
    return JSON.parse(v);
  } catch {
    return v;
  }
}

export class Reads {
  readonly health: Cached<HealthDoc>;
  readonly modules: Cached<ModuleList>;
  readonly backup: Cached<BackupRow[]>;
  readonly backupKeys: Cached<BackupKeyStatus>;
  readonly topology: Cached<TopologyDoc & Record<string, unknown>>;
  readonly zones: Cached<Record<string, unknown>[]>;
  readonly aps: Cached<Record<string, unknown>[]>;
  readonly ssids: Cached<Record<string, unknown>[]>;
  readonly environments: Cached<EnvironmentRow[]>;
  readonly site: Cached<Record<string, unknown>>;
  readonly security: Cached<Record<string, unknown> | null>;
  readonly licence: Cached<Record<string, unknown> | null>;
  readonly peers: Cached<Record<string, unknown>[]>;
  readonly activity: Cached<Activity>;
  readonly moduleShow: CachedMap<Record<string, unknown>>;
  readonly moduleResolve: CachedMap<Record<string, unknown>>;
  readonly moduleBackup: CachedMap<Record<string, unknown>>;
  readonly moduleDrift: CachedMap<Record<string, unknown>>;
  readonly moduleFields: CachedMap<Record<string, unknown>>;
  readonly identity: Cached<Record<string, string[]>>;
  readonly identityRecords: Cached<Record<string, Record<string, unknown>[]>>;
  readonly schemas: CachedMap<Record<string, unknown>>;
  readonly nodeProgress: CachedMap<NodeProgress>;
  readonly nodeUsb: CachedMap<NodeUsb>;
  readonly nodeNetwork: CachedMap<NodeNetwork>;
  readonly media: Cached<BootMedia>;
  readonly catalogs: Cached<RepositoryCatalog[]>;
  readonly faceplates: Cached<{ key: string; kind: string; units: number; width: string; site?: boolean }[]>;
  readonly storage: Cached<StorageDoc>;
  readonly backupRuns: Cached<BackupRunsDoc>;
  readonly moduleIcons: CachedMap<ModuleIcon | null>;
  readonly setup: Cached<SetupInputs>;
  readonly ipv6: Cached<Ipv6Read>;
  readonly healthGraph: Cached<HealthGraph>;
  readonly guests: Cached<NodeLive[]>;
  readonly sectionReads: CachedMap<unknown>;
  readonly moduleSnapshots: CachedMap<string>;
  readonly moduleCmdb: CachedMap<CmdbView | null>;
  readonly objectHistory: CachedMap<CmdbHistory>;
  readonly allocations: Cached<CmdbRelationRow[]>;
  readonly disks: Cached<DiskFacts>;
  readonly sweeps: SweepRunner | null; // the discovery sweep the Assets page starts
  private classRows: CmdbClassRow[] | null = null;
  private relationTypes: RelationType[] | null = null;

  constructor(private readonly cfg: ReadsConfig) {
    const run = cfg.run;
    const now = cfg.now ?? Date.now;
    const j = <T>(bin: string, args: string[], okRcs: number[] = [0], timeoutMs = 2 * MIN): Promise<T> =>
      runJson<T>(run, bin, args, { okRcs, timeoutMs });

    // validate exits 1 when a gate fails; the document is complete either way.
    this.health = new Cached("health", TTL.health, () => j<HealthDoc>("health-manager", ["validate", "--json"], [0, 1], 10 * MIN), now);
    this.modules = new Cached("modules", TTL.modules, () => j<ModuleList>("module-manager", ["list", "--json"]), now);
    this.backup = new Cached("backup", TTL.backup, () => j<BackupRow[]>("backup-manager", ["list", "--json"]), now);
    // The escrow's keys against the stick last written (backup-manager key
    // status --json): what Day 2's key wizard shows right after a write, without
    // waiting for the next health check.
    this.backupKeys = new Cached("backup-keys", TTL.backupKeys, async () => {
      const d = await j<BackupKeyStatus>("backup-manager", ["key", "status", "--json"], [0], 60_000);
      if (!d || typeof d.escrowed !== "number" || typeof d.current !== "boolean") throw new Error("backup-manager key status --json gave no status (no escrowed, current)");
      return d;
    }, now);
    this.topology = new Cached("topology", TTL.topology, () => this.loadTopology(), now);
    this.zones = new Cached("zones", TTL.zones, () => this.loadZones(), now);
    // The access points and the SSIDs each maps to a zone (Setup's WiFi).
    this.aps = new Cached("aps", TTL.aps, () => j<Record<string, unknown>[]>("ap-manager", ["list", "--json"]), now);
    // The site-wide SSIDs: zone, security, the APs that broadcast each, and
    // whether its passphrase is set — never the passphrase (#889).
    this.ssids = new Cached("ssids", TTL.ssids, () => j<Record<string, unknown>[]>("ap-manager", ["ssid", "list", "--json"]), now);
    this.environments = new Cached("environments", TTL.environments, async () => {
      // The environment names no zone; the zone naming it is its zone (#865).
      // A shared service zone listing it is not its zone, and is listed apart (#876).
      const envs = await j<EnvironmentRow[]>("environment-manager", ["list", "--json"]);
      const zones = this.zoneEntries();
      return envs.map((e) => ({ ...e, zone: environmentZoneIn(zones, e.name), sharedZones: sharedZonesIn(zones, e.name) }));
    }, now);
    this.site = new Cached("site", TTL.site, () => this.loadSite(), now);
    // Not timed: the firewall is read when a page asks, at most every TTL.
    this.ipv6 = new Cached("ipv6", TTL.ipv6, () => this.loadIpv6(), now);
    // No scan yet is an answer (null), not a failure.
    this.security = new Cached("security", TTL.security, async () => {
      const r = await run("health-manager", ["report", "security", "--json"]);
      if (r.ran && r.rc !== 0 && /no security scan yet/.test(r.stderr + r.stdout)) return null;
      return runJson<Record<string, unknown>>(async () => r, "health-manager", ["report", "security", "--json"]);
    }, now);
    // The licence as this site holds it (licence-manager show; it never calls
    // home and never prints a token). A mothership without the manager: null.
    this.licence = new Cached("licence", TTL.licence, async () => {
      const r = await run("licence-manager", ["show", "--json"]);
      if (!r.ran) return null;
      return runJson<Record<string, unknown>>(async () => r, "licence-manager", ["show", "--json"]);
    }, now);
    this.peers = new Cached("peers", TTL.peers, () => j<Record<string, unknown>[]>("backup-manager", ["peers", "--json"]), now);
    this.activity = new Cached("activity", TTL.activity, () => this.loadActivity(), now);
    this.moduleShow = new CachedMap("show", TTL.moduleDetail, (m) => j<Record<string, unknown>>("module-manager", ["show", m, "--json"]), now);
    this.moduleResolve = new CachedMap("resolve", TTL.moduleDetail, (m) => j<Record<string, unknown>>("module-manager", ["resolve", m, "--json"]), now);
    this.moduleBackup = new CachedMap("backup", TTL.backup, async (m) => {
      const [policy, coverage] = await Promise.all([
        j<Record<string, unknown>>("backup-manager", ["show", m, "--json"]),
        j<Record<string, unknown>>("backup-manager", ["coverage", m, "--json"]).catch((e: Error) => ({ error: e.message })),
      ]);
      return { policy, coverage };
    }, now);
    // What `modify --set` may change, with each field's ADR-020 change class.
    this.moduleFields = new CachedMap("fields", TTL.moduleDetail, (m) => j<Record<string, unknown>>("module-manager", ["fields", m, "--json"]), now);
    // The field schemas a form reads (zones-fields.json, environment-fields.json).
    this.schemas = new CachedMap("schema", TTL.schema, async (n) => schemaDoc(cfg.repoRoot ?? "/home/tappaas/TAPPaaS", n), now);
    // The group list has the groups a module or Authentik declares beside the
    // model's, the user list Authentik's own users (akadmin, an outpost's
    // account); "group-declared" and "user-declared" name those (no config
    // file: not editable, and no reference a form may offer).
    this.identity = new Cached("identity", TTL.identity, async () => {
      const out: Record<string, string[]> = {};
      await Promise.all(IDENTITY_KINDS.map(async (k) => (out[k] = await j<string[]>("identity-manager", [k, "list", "--json"]))));
      await Promise.all(
        ["group", "user"].map(async (k) => {
          const declared = await j<{ name?: unknown }[]>("identity-manager", [k, "list", "--declared", "--json"]).catch(() => []);
          out[`${k}-declared`] = (Array.isArray(declared) ? declared : []).map((d) => d?.name).filter((n): n is string => typeof n === "string");
        }),
      );
      return out;
    }, now);
    // What each registered repository offers, and which of it is installed.
    this.catalogs = new Cached("catalogs", TTL.catalogs, async () => {
      const [repos, mods] = await Promise.all([j<Record<string, unknown>[]>("site-manager", ["repository", "list", "--json"]), this.modules.get()]);
      const instances = (mods.value?.modules ?? []).map((m) => ({ name: m.name, source: moduleSourceOf(cfg.configDir, m.name) }));
      return (Array.isArray(repos) ? repos : []).map((r) => repositoryCatalog(r, instances));
    }, now);
    // The faceplate catalog: the keys a placement's faceplate may name, the site's own first.
    this.faceplates = new Cached("faceplates", TTL.faceplates, () => j<{ key: string; kind: string; units: number; width: string; site?: boolean }[]>("asset-manager", ["faceplates", "list", "--json"]), now);
    // The disks and pools of every node, with SMART (≈15 s on three nodes): no
    // timer of its own, read when a page asks and the answer is older than
    // its TTL.
    this.storage = new Cached("storage", TTL.storage, () => this.loadStorage(), now);
    // Each guest's and target's last backup and last verify: one ssh to the PBS
    // Host and one to a node. Like the storage inventory, no timer of its own:
    // read when the Backup page asks and the answer is older than its TTL.
    this.backupRuns = new Cached("backup-runs", TTL.backupRuns, async () => {
      const d = await j<BackupRunsDoc>("backup-manager", ["restore", "list-all", "--json"]);
      if (!d || typeof d.reachable !== "boolean" || !Array.isArray(d.guests) || !Array.isArray(d.targets)) {
        throw new Error("backup-manager restore list-all --json gave no runs (no reachable, guests, targets)");
      }
      return d;
    }, now);
    // A module's icon file (icons.ts): read once per ten minutes at most.
    this.moduleIcons = new CachedMap("icon", TTL.icons, async (m) => moduleIcon(cfg.configDir, m), now);
    this.nodeProgress = new CachedMap("node-progress", TTL.nodeProgress, (n) => this.loadNodeProgress(n), now);
    // The USB sticks plugged into a node (site-manager node usb --json): what a
    // key stick or an installer stick can be written to.
    this.nodeUsb = new CachedMap("node-usb", TTL.nodeUsb, async (n) => {
      const d = await j<NodeUsb>("site-manager", ["node", "usb", n, "--json"], [0], 30_000);
      if (!d || typeof d.reachable !== "boolean" || !Array.isArray(d.sticks)) throw new Error(`site-manager node usb ${n} --json gave no sticks (no reachable, sticks)`);
      return d;
    }, now);
    // A node's uplinks (site-manager node network show --json): what Add node's
    // lan and WAN stages offer and show.
    this.nodeNetwork = new CachedMap("node-network", TTL.nodeNetwork, async (n) => {
      const d = await j<NodeNetwork>("site-manager", ["node", "network", "show", n, "--json"], [0], 60_000);
      if (!d || typeof d.node !== "string") throw new Error(`site-manager node network show ${n} --json gave no node`);
      return d;
    }, now);
    // The boot medium on the mothership (site-manager node media --json): what
    // Add a node's stage 0 shows, and whether it has to be prepared first.
    this.media = new Cached("media", TTL.media, async () => {
      const d = await j<BootMedia>("site-manager", ["node", "media", "--json"], [0], 30_000);
      if (!d || typeof d.staged !== "boolean" || !Array.isArray(d.problems)) throw new Error("site-manager node media --json gave no status (no staged, problems)");
      return d;
    }, now);
    // Every identity object's record, for the graph of their relations: each
    // kind's list, then `show` per object (a name from the manager's own list).
    this.identityRecords = new Cached("identity-records", TTL.identity, async () => {
      const lists = (await this.identity.get()).value ?? {};
      const out: Record<string, Record<string, unknown>[]> = {};
      await Promise.all(IDENTITY_KINDS.map(async (k) => {
        const names = (lists[k] ?? []).filter((n) => typeof n === "string" && n !== "" && !n.startsWith("-"));
        out[k] = await Promise.all(names.map((n) => j<Record<string, unknown>>("identity-manager", [k, "show", n, "--json"]).catch((e: Error) => ({ name: n, error: e.message }))));
      }));
      return out;
    }, now);
    // The Setup checklist's records: read on demand. The module tests behind
    // three of its steps run only through refreshSetup (the explicit refresh).
    this.setup = new Cached("setup", TTL.setup, () =>
      gatherSetup({
        configDir: cfg.configDir,
        stateDir: cfg.stateDir,
        run,
        clusterNodes: cfg.clusterNodes ?? (() => null),
        // What the health read has now: Day 1 never waits for a validate run.
        health: async () => {
          const h = this.health.peek();
          if (h.at === null || this.health.stale()) void this.health.refresh();
          return (h.value?.gates as { name: string; status: string; detail: string }[] | undefined) ?? null;
        },
        stacks: async () => {
          const m = await this.modules.get();
          return [...new Set((m.value?.modules ?? []).map((x) => x.stack).filter((x): x is string => !!x && x !== "foundation"))].sort();
        },
      }), now);
    this.healthGraph = new Cached("health-graph", TTL.healthGraph, () => this.loadHealthGraph(null), now);
    // Each guest's memory and volumes (health-manager guests --json), by node.
    this.guests = new Cached("guests", TTL.guests, async () => {
      const d = await j<{ nodes?: NodeLive[] }>("health-manager", ["guests", "--json"], [0], 90_000);
      if (!Array.isArray(d?.nodes)) throw new Error("health-manager guests --json gave no nodes");
      return d.nodes;
    }, now);
    // A console.json's read, its argv the key (argv checked by sections.ts readArgv).
    this.sectionReads = new CachedMap("section", TTL.sectionRead, (key) => {
      const [bin, ...args] = JSON.parse(key) as string[];
      return j<unknown>(bin, args, [0], 60_000);
    }, now);
    // snapshot-vm has no --json: its list as it prints it.
    this.moduleSnapshots = new CachedMap("snapshots", TTL.snapshots, async (m) => {
      const r = await run("module-manager", ["snapshot-vm", m, "--list"], 60_000);
      if (!r.ran || r.rc !== 0) throw new Error((r.stderr || r.stdout).trim().split("\n").pop() || `exit ${r.rc}`);
      return r.stdout.replace(/\x1b\[[0-9;]*m/g, "");
    }, now);
    this.moduleCmdb = new CachedMap("module-cmdb", TTL.sectionRead, (key) => this.loadModuleCmdb(key), now);
    // An open event's history, for what changed beside it: a minute old at most.
    this.objectHistory = new CachedMap("object-history", TTL.sectionRead, (id) => this.cmdbClient().history(id), now);
    // The CMDB's allocations (asset allocated-to node): the Assets view's
    // tree, beside the role asset-manager's record gives each asset.
    this.allocations = new Cached("allocations", MIN, () => this.cmdbClient().relations({ type: "allocated-to" }), now);
    // The CMDB's disks (ADR-042): the disk CIs (health), what the pools are
    // built on, and the server CIs whose disks[] no asset may record yet.
    this.disks = new Cached("disks", MIN, async () => {
      const cmdb = this.cmdbClient();
      const [disks, builtOn, servers] = await Promise.all([cmdb.query({ class: "disk" }), cmdb.relations({ type: "built-on" }), cmdb.query({ class: "server" })]);
      return { disks, builtOn, servers };
    }, now);
    const cmdb = cfg.cmdb ?? null;
    this.sweeps = cmdb ? new SweepRunner({ sweep: () => cmdb.sweep(), lastSweep: () => cmdb.lastSweep() }, () => undefined, now) : null;
    this.moduleDrift = new CachedMap("drift", TTL.drift, (m) => j<Record<string, unknown>>("module-manager", ["drift", m, "--json"], [0, 1, 2], 5 * MIN), now);
  }

  // ── the field manifest of an add or modify form (fieldmanifest.ts) ──

  private schemaFile(file: string): Record<string, unknown> {
    const p = join(this.cfg.repoRoot ?? "/home/tappaas/TAPPaaS", "src", "foundation", "schemas", file);
    return existsSync(p) ? (JSON.parse(readFileSync(p, "utf8")) as Record<string, unknown>) : {};
  }

  // The module field schema: the site's registered repositories composed, and
  // the repository the console runs from winning for the fields it defines (on
  // a site they are the same checkout), so references read as that release
  // has them.
  private moduleSchemaDoc(): Record<string, unknown> {
    const foundation = join(this.cfg.repoRoot ?? "/home/tappaas/TAPPaaS", "src", "foundation");
    const site = composeFields(foundation, this.cfg.configDir).schema;
    const own = composeFields(foundation, join(foundation, ".no-site")).schema;
    return { ...site, fields: { ...(site.fields as Record<string, unknown>), ...(own.fields as Record<string, unknown>) } };
  }

  private configJson(name: string): Record<string, unknown> | null {
    return this.readJson(`${name}.json`);
  }

  // The defined objects a `references` field may name. The racks' kinds also
  // name the topology's devices, the racks and the faceplates.
  private async refContext(racks = false): Promise<RefContext> {
    const [envs, site, ids] = await Promise.all([this.environments.get(), this.site.get(), this.identity.get()]);
    let zones: string[] = [];
    try {
      zones = readZonesFile(join(this.cfg.configDir, "zones.json")).entries
        .filter(([, z]) => !["Disabled", "Inactive"].includes(String(z.state ?? "")))
        .map(([n]) => n)
        .sort();
    } catch {
      zones = [];
    }
    const nodes = (Array.isArray(site.value?.nodes) ? (site.value!.nodes as { name?: unknown; storagePools?: unknown }[]) : [])
      .filter((n) => typeof n.name === "string")
      .map((n) => ({ name: n.name as string, pools: Array.isArray(n.storagePools) ? n.storagePools.filter((p): p is string => typeof p === "string") : [] }))
      .sort((a, b) => a.name.localeCompare(b.name));
    const list = (k: string) => (ids.value?.[k] ?? []).filter((n) => typeof n === "string" && n !== "" && !n.startsWith("-")).sort();
    let rackRefs = { devices: [] as string[], racks: [] as string[], rooms: [] as string[], faceplates: [] as string[] };
    if (racks) {
      const [t, f] = await Promise.all([this.topology.get(), this.faceplates.get()]);
      const view = (t.value?.positions ?? null) as { racks?: { name: string }[]; rooms?: { name: string; recorded: boolean }[] } | null;
      rackRefs = {
        devices: topologyDevices(t.value ?? null),
        racks: (view?.racks ?? []).map((r) => r.name).sort(),
        rooms: (view?.rooms ?? []).filter((r) => r.recorded).map((r) => r.name).sort(),
        // The site's own plates first, as the list gives them, then the shipped ones.
        faceplates: [...(f.value ?? []).filter((x) => x.site).map((x) => x.key).sort(), ...(f.value ?? []).filter((x) => !x.site).map((x) => x.key).sort()],
      };
    }
    const locations = Object.keys(((site.value?.site ?? {}) as { locations?: Record<string, unknown> }).locations ?? {}).sort();
    return {
      ...rackRefs,
      locations,
      zones,
      environments: (envs.value ?? []).map((e) => e.name).sort(),
      nodes,
      organizations: list("org"),
      users: list("user").filter((n) => !list("user-declared").includes(n)),
      groups: list("group").filter((n) => !list("group-declared").includes(n)),
      roles: list("role"),
    };
  }

  // The primary domain of an environment, for a template's <domain>.
  private async domainOf(env: string | null): Promise<string | null> {
    const envs = (await this.environments.get()).value ?? [];
    const site = (await this.site.get()).value?.site as { defaultEnvironment?: string } | undefined;
    const e = envs.find((x) => x.name === (env ?? site?.defaultEnvironment));
    return (e as { domains?: { primary?: string } } | undefined)?.domains?.primary ?? null;
  }

  async fieldManifest(kind: FieldKind, name: string | null, mode: FormMode): Promise<FieldManifest> {
    let refs = await this.refContext(kind === "rack" || kind === "placement" || kind === "room");
    const vars: Record<string, string | null> = { name };
    let defs: FieldDef[] = [];
    let record: Record<string, unknown> | null = null;
    let defaults: Record<string, unknown> | undefined;
    let classes: Record<string, { class: string; apply?: string | null; coordinate?: string; settable: boolean; reason: string | null; offRelease?: boolean }> | undefined;
    let services: string[] | undefined;
    let moduleClasses: Record<string, { class?: string; apply?: string; changeNote?: string }> | undefined;
    let defaultBy: Record<string, DefaultRule[]> | undefined;
    switch (kind) {
      case "module": {
        const schema = this.moduleSchemaDoc();
        defs = moduleDefs(schema);
        moduleClasses = (this.schemaFile("fields.json").fields ?? {}) as Record<string, { class?: string; apply?: string; changeNote?: string }>;
        if (mode === "modify" && name) {
          const [f, r] = await Promise.all([this.moduleFields.of(name).get(), this.moduleResolve.of(name).get()]);
          if (f.error && !f.value) throw new Error(f.error);
          classes = {};
          for (const x of Array.isArray(f.value?.fields) ? (f.value!.fields as Record<string, unknown>[]) : []) {
            if (typeof x.field === "string") classes[x.field] = { class: typeof x.class === "string" ? x.class : "", apply: typeof x.apply === "string" ? x.apply : null, coordinate: typeof x.coordinate === "string" ? x.coordinate : undefined, settable: x.settable === true, reason: typeof x.reason === "string" ? x.reason : null };
          }
          // The value in effect: configured, or the default resolve applied.
          record = {};
          defaults = {};
          for (const [k, v] of Object.entries((r.value?.fields ?? {}) as Record<string, { value?: unknown; defaulted?: boolean; notTracking?: boolean }>)) {
            const val = typeof v.value === "string" ? parseMaybe(v.value) : v.value;
            // resolve's .orig note: the field is kept off its release on purpose
            if (v.notTracking === true && classes[k]) classes[k].offRelease = true;
            if (v.defaulted === false) record[k] = val;
            else if (val !== null && val !== undefined) defaults[k] = val;
          }
          // No node configured: cluster:vm creates it on the site's first node.
          if (record.node === undefined && defaults.node === undefined) {
            const nodes = ((await this.site.get()).value?.nodes ?? []) as { name?: unknown }[];
            if (typeof nodes[0]?.name === "string") defaults.node = `${nodes[0].name}, the site's first node`;
          }
          const own = this.configJson(name) ?? {};
          vars.vmname = typeof own.vmname === "string" ? own.vmname : name;
          vars.zone0 = typeof own.zone0 === "string" ? own.zone0 : null;
          vars.domain = await this.domainOf(typeof own.environment === "string" ? own.environment : null);
        } else if (name) {
          // An add: the catalogue module's own JSON is what an empty field gets.
          const cat = ((await this.catalogs.get()).value ?? []).flatMap((c) => c.modules).find((m) => m.name === name);
          if (!cat) throw new Error(`no module '${name}' in the repositories' catalogues`);
          const own = existsSync(cat.json) ? (JSON.parse(readFileSync(cat.json, "utf8")) as Record<string, unknown>) : {};
          defaults = Object.fromEntries(Object.entries(own).filter(([k]) => k !== "config"));
          services = [...(Array.isArray(own.dependsOn) ? own.dependsOn : []), ...(Array.isArray(own.integratesWith) ? own.integratesWith : [])].filter((x): x is string => typeof x === "string");
          // What module-manager add computes for a field left empty: the VM's
          // name and id, its node and zone0.
          const [envs, site] = await Promise.all([this.environments.get(), this.site.get()]);
          const nodes = Array.isArray(site.value?.nodes) ? (site.value!.nodes as { name?: unknown }[]) : [];
          const computed = moduleAddDefaults({
            module: name,
            own,
            defaultEnv: ((site.value?.site as { defaultEnvironment?: string } | undefined)?.defaultEnvironment) ?? null,
            envs: [{ name: "mgmt", zone: "mgmt" }, ...(envs.value ?? []).filter((e) => e.name !== "mgmt").map((e) => ({ name: e.name, zone: e.zone ?? null }))],
            firstNode: typeof nodes[0]?.name === "string" ? nodes[0].name : null,
            usedVmids: this.configVmids(`${name}.json`),
            primaryLocation: ((site.value?.site as { primaryLocation?: string } | undefined)?.primaryLocation) ?? null,
          });
          defaults = { ...defaults, ...computed.defaults };
          defaultBy = computed.by;
          vars.vmname = typeof own.vmname === "string" ? own.vmname : name;
          vars.zone0 = typeof own.zone0 === "string" ? own.zone0 : null;
          vars.domain = await this.domainOf(null);
        }
        break;
      }
      case "backup": {
        defs = backupDefs(this.moduleSchemaDoc());
        if (!name) throw new Error("fields/backup/<module>");
        record = ((this.configJson(name) ?? {}).backup as Record<string, unknown> | undefined) ?? {};
        // The cascade's answer (site → environment → module) is what an unset field gets.
        const show = await this.moduleBackup.of(name).get();
        const policy = (show.value?.policy ?? {}) as Record<string, unknown>;
        defaults = Object.fromEntries(["enabled", "retention", "exclude", "schedule"].filter((k) => policy[k] !== undefined && policy[k] !== null).map((k) => [k, policy[k]]));
        break;
      }
      case "zone": {
        defs = zoneDefs(this.schemaFile("zones-fields.json"));
        if (name) {
          const z = readZonesFile(join(this.cfg.configDir, "zones.json")).entries.find(([n]) => n === name);
          record = z ? z[1] : null;
          if (!record && mode === "modify") throw new Error(`no zone '${name}'`);
        }
        // network-manager add's own rules for what is left empty: the plain
        // Service zone, else what --archetype, --from-zone or the typeId give.
        if (mode === "add") {
          let zones: Array<[string, Record<string, unknown>]> = [];
          try {
            zones = readZonesFile(join(this.cfg.configDir, "zones.json")).entries;
          } catch {
            zones = [];
          }
          const archetypes = (this.schemaFile("zones-fields.json").archetypes ?? {}) as { catalog?: Record<string, unknown> };
          const computed = zoneAddDefaults(zones, archetypes.catalog ?? {});
          defaults = computed.defaults;
          defaultBy = computed.by;
        }
        break;
      }
      case "environment": {
        defs = environmentDefs(this.schemaFile("environment-fields.json"));
        // The record as environment-manager shows it, every field pre-filled,
        // and its zone: the zone naming it.
        if (name && mode === "modify") {
          record = await runJson<Record<string, unknown>>(this.cfg.run, "environment-manager", ["show", name, "--json"]);
          record = { ...record, zone: environmentZoneIn(this.zoneEntries(), name) };
        }
        const siteBackup = ((((await this.site.get()).value?.site ?? {}) as Record<string, unknown>).backup ?? {}) as Record<string, unknown>;
        defaults = environmentDefaults(name && mode === "modify" ? "modify" : "add", { firstOrg: refs.organizations[0] ?? null, siteBackup, record });
        break;
      }
      case "org":
      case "group":
      case "user":
      case "role": {
        const file = { org: "organization", group: "group", user: "user", role: "role" }[kind];
        defs = flattenSchema(this.schemaFile(`${file}-fields.json`));
        // identity-manager <kind> add names the object for itself when no display name is given.
        if (mode === "add") defaults = { displayName: "<name>" };
        if (name && mode === "modify") {
          const all = (await this.identityRecords.get()).value ?? {};
          record = (all[kind] ?? []).find((x) => x.name === name) ?? null;
          if (!record) throw new Error(`no ${kind} '${name}'`);
        }
        break;
      }
      case "site": {
        defs = flattenSchema(this.schemaFile("site-fields.json"));
        record = ((await this.site.get()).value?.site ?? null) as Record<string, unknown> | null;
        break;
      }
      case "location": {
        // site-fields.json's $defs.location; the record from site.json's locations.
        defs = flattenSchema(((this.schemaFile("site-fields.json").$defs ?? {}) as Record<string, unknown>).location);
        if (name) {
          const site = ((await this.site.get()).value?.site ?? {}) as { locations?: Record<string, Record<string, unknown>> };
          record = site.locations?.[name] ?? null;
          if (!record && mode === "modify") throw new Error(`no location '${name}'`);
        }
        if (mode === "add") defaults = { displayName: "<name>", kind: "site" };
        break;
      }
      case "rack":
      case "placement":
      case "room": {
        // positions-fields.json's $defs; the record as the topology resolves it.
        const $defs = (this.schemaFile("positions-fields.json").$defs ?? {}) as Record<string, unknown>;
        defs = flattenSchema($defs[kind]);
        const topo = (await this.topology.get()).value ?? null;
        const view = (topo?.positions ?? null) as PositionsRead | null;
        const primary = ((((await this.site.get()).value?.site ?? {}) as { primaryLocation?: unknown }).primaryLocation as string | undefined) ?? null;
        // A room is at the primary location unless it names another.
        if (kind === "room" && mode === "add" && primary) defaults = { location: `${primary}, the primary location` };
        // A device is placed only in a room, or a rack, at its own location.
        if (kind === "placement" && name) refs = { ...refs, ...placesAt(view, deviceLocationIn(topo as unknown as Record<string, unknown> | null, name, primary), primary) };
        if (kind === "rack" && name) {
          const r = (view?.racks ?? []).find((x) => x.name === name);
          if (!r && mode === "modify") throw new Error(`no rack '${name}'`);
          if (r) record = Object.fromEntries(Object.entries({ displayName: r.displayName, units: r.units, width: r.width, numbering: r.numbering, room: r.room, description: r.description }).filter(([, v]) => v !== null && v !== undefined));
        }
        if (kind === "room" && name) {
          const r = (view?.rooms ?? []).find((x) => x.name === name && x.recorded);
          if (!r && mode === "modify") throw new Error(`no room '${name}'`);
          if (r) record = Object.fromEntries(Object.entries({ displayName: r.displayName, description: r.description, location: r.location }).filter(([, v]) => v !== null && v !== undefined));
        }
        if (kind === "placement" && name) {
          const m = (view?.racks ?? []).flatMap((r) => r.placements).find((x) => x.device === name);
          const loose = (view?.rooms ?? []).flatMap((r) => r.loose ?? []).find((x) => x.device === name);
          if (!m && !loose && mode === "modify") throw new Error(`${name} is placed nowhere`);
          if (loose) {
            record = Object.fromEntries(Object.entries({ room: loose.room, faceplate: loose.suggested ? null : loose.faceplate, label: loose.label, description: loose.description }).filter(([, v]) => v !== null && v !== undefined));
            if (loose.suggested && loose.faceplate) defaults = { faceplate: `${loose.faceplate}, the catalog's suggestion` };
          } else if (m) {
            record = Object.fromEntries(Object.entries({ rack: m.rack, u: m.u, height: m.height, width: m.width, slot: m.width === "full" ? null : m.slot, face: m.face, faceplate: m.suggested ? null : m.faceplate, label: m.label, description: m.description }).filter(([, v]) => v !== null && v !== undefined));
            if (m.suggested && m.faceplate) defaults = { faceplate: `${m.faceplate}, the catalog's suggestion` };
          } else {
            const u = (view?.unplaced ?? []).find((x) => x.device === name);
            if (u?.suggestion) defaults = { faceplate: `${u.suggestion}, the catalog's suggestion` };
          }
        }
        break;
      }
    }
    return buildManifest({ kind, name, mode, defs, record, defaults, classes, moduleClasses, services, refs, vars, defaultBy });
  }

  // The VM ids the site's module configs hold but the instance's own
  // (install-module.sh's used_vmids, without the cluster's own list).
  private configVmids(own: string): number[] {
    try {
      return readdirSync(this.cfg.configDir)
        .filter((f) => f.endsWith(".json") && f !== own)
        .map((f) => {
          try {
            const o = JSON.parse(readFileSync(join(this.cfg.configDir, f), "utf8")) as { vmid?: unknown; config?: { vmid?: unknown } };
            return Number(o.vmid ?? o.config?.vmid);
          } catch {
            return NaN;
          }
        })
        .filter((n) => Number.isInteger(n) && n > 0);
    } catch {
      return [];
    }
  }

  // A module's fields for its Modify form: class, owner, type, value, default.
  async moduleFieldsOf(m: string): Promise<Entry<ModuleFields>> {
    const [f, r] = await Promise.all([this.moduleFields.of(m).get(), this.moduleResolve.of(m).get()]);
    // The released schema (references), else the site's composed one; the
    // module-level classes as the console's release declares them.
    let schema: Record<string, unknown>;
    try {
      schema = (this.moduleSchemaDoc().fields ?? {}) as Record<string, unknown>;
    } catch {
      schema = moduleSchema(this.cfg.configDir);
    }
    let classes: Record<string, { class?: string; apply?: string; changeNote?: string }> = {};
    try {
      classes = (this.schemaFile("fields.json").fields ?? {}) as Record<string, { class?: string; apply?: string; changeNote?: string }>;
    } catch {
      classes = {};
    }
    const value = f.value && r.value ? moduleFieldRows(f.value, r.value, schema, classes) : null;
    return { at: f.at, value, error: f.error ?? r.error, loading: f.loading || r.loading };
  }

  get stateDir(): string {
    return this.cfg.stateDir;
  }

  get configDir(): string {
    return this.cfg.configDir;
  }

  // The reads with timers, refreshed in the background from the start.
  timed(): Cached<unknown>[] {
    return [this.health, this.modules, this.backup, this.topology, this.zones, this.environments, this.site, this.security, this.peers, this.activity] as Cached<unknown>[];
  }

  start(): void {
    for (const c of this.timed()) {
      void c.refresh();
      c.start();
    }
  }

  stop(): void {
    for (const c of this.timed()) c.stop();
  }

  // Refresh one read, or every read, now (the explicit refresh endpoint).
  async refresh(what: string): Promise<string[]> {
    const all: Record<string, Cached<unknown>> = {
      health: this.health, modules: this.modules, backup: this.backup, topology: this.topology,
      zones: this.zones, aps: this.aps, ssids: this.ssids, environments: this.environments, site: this.site, security: this.security, licence: this.licence,
      peers: this.peers, activity: this.activity, storage: this.storage, "backup-runs": this.backupRuns, ipv6: this.ipv6,
      allocations: this.allocations, disks: this.disks,
    } as Record<string, Cached<unknown>>;
    if (what === "all") {
      this.moduleShow.clear();
      this.moduleIcons.clear();
      this.moduleResolve.clear();
      this.moduleBackup.clear();
      this.moduleDrift.clear();
      this.moduleFields.clear();
      this.sectionReads.clear();
      this.moduleSnapshots.clear();
      this.moduleCmdb.clear();
      this.objectHistory.clear();
      // health first: the topology places its findings
      await this.health.refresh();
      // the storage inventory (SMART on every disk), the backup runs and the
      // firewall's IPv6 only once someone has looked
      const looked = (k: string) => !["storage", "backup-runs", "ipv6", "allocations", "disks"].includes(k) || all[k].peek().at !== null;
      await Promise.all(Object.entries(all).filter(([k]) => k !== "health" && looked(k)).map(([, c]) => c.refresh()));
      if (this.catalogs.peek().at !== null) await this.catalogs.refresh();
      if (this.healthGraph.peek().at !== null) await this.healthGraph.refresh();
      if (this.guests.peek().at !== null) await this.guests.refresh();
      // The Setup checklist holds the health gates it read: Check again on its
      // health step showed the old result until its own timer ran out.
      if (this.setup.peek().at !== null) await this.setup.refresh();
      return Object.keys(all);
    }
    const c = all[what];
    if (!c) throw new Error(`unknown read '${what}' (one of: all, ${Object.keys(all).join(", ")})`);
    await c.refresh();
    if (what === "health") {
      void this.topology.refresh();
      if (this.setup.peek().at !== null) void this.setup.refresh();
    }
    return [what];
  }

  // A test job wrote a result (recordSetupTest): the checklist follows, if
  // anyone has looked at it.
  setupTestRecorded(): Promise<void> {
    return this.setup.peek().at !== null || this.setup.peek().loading ? this.setup.refreshAfterChange() : Promise.resolve();
  }

  // A key stick was written (backup-manager key export, a job): the record
  // says so now, and the health check does not wait for its timer.
  backupKeysChanged(): Promise<void> {
    return Promise.all([this.backupKeys.refreshAfterChange(), this.health.refreshAfterChange()]).then(() => undefined);
  }

  // After a job changed the site: what it may have changed is read again now
  // (health keeps its own ten-minute timer; validate takes half a minute). A
  // load already running read before the change: each read runs again after it.
  refreshAfterJob(): Promise<void> {
    this.moduleShow.clear();
    this.moduleIcons.clear();
    this.moduleResolve.clear();
    this.moduleBackup.clear();
    this.moduleDrift.clear();
    this.moduleFields.clear();
    this.sectionReads.clear();
    this.moduleSnapshots.clear();
    this.moduleCmdb.clear();
    this.objectHistory.clear();
    // The Setup checklist is records only (no module test runs here, ever):
    // re-read if someone has looked, so the step a job just completed shows.
    const setup = this.setup.peek().at !== null ? [this.setup] : [];
    // The identity records follow the lists they are read from.
    const identity = this.identity.refresh().then(() => (this.identityRecords.peek().at !== null ? this.identityRecords.refresh() : undefined));
    // The catalogues mark what is installed: after the module list.
    const modules = this.modules.refresh().then(() => (this.catalogs.peek().at !== null ? this.catalogs.refresh() : undefined));
    // A faceplate added or changed: the forms' plates follow.
    const plates = this.faceplates.peek().at !== null ? [this.faceplates] : [];
    return Promise.all([identity, modules, ...[...setup, ...plates, this.topology, this.zones, ...(this.aps.peek().at !== null ? [this.aps] : []), ...(this.ssids.peek().at !== null ? [this.ssids] : []), ...(this.storage.peek().at !== null ? [this.storage] : []), ...(this.backupRuns.peek().at !== null ? [this.backupRuns] : []), ...(this.healthGraph.peek().at !== null ? [this.healthGraph] : []), ...(this.guests.peek().at !== null ? [this.guests] : []), ...(this.allocations.peek().at !== null ? [this.allocations] : []), ...(this.disks.peek().at !== null ? [this.disks] : []), this.environments, this.site, this.backup, this.peers, this.activity].map((c) => (c as Cached<unknown>).refreshAfterChange())]).then(() => undefined);
  }

  private cmdbClient(): Cmdb {
    if (!this.cfg.cmdb) throw new CmdbError("this console has no CMDB client");
    return this.cfg.cmdb;
  }

  // Every object with its conditions, and the relations between them (now, or
  // as of a moment: the time slider). The metamodel is read until it answers; a
  // CMDB that does not say leaves the class tree the console ships, and no
  // containment or dependency to walk.
  async loadHealthGraph(at: string | null): Promise<HealthGraph> {
    const cmdb = this.cmdbClient();
    const when = at ? { at } : {};
    if (!this.classRows) this.classRows = await cmdb.classes().catch(() => null);
    if (!this.relationTypes) {
      const rules = await cmdb.rules().catch(() => null);
      this.relationTypes = rules?.relations.map((r) => ({ name: r.name, dependant: r.dependant ?? null, tree: r.tree ?? null })) ?? null;
    }
    const [objects, relations, modules] = await Promise.all([cmdb.query({ ...when, limit: 100000 }), cmdb.relations({ ...when }), this.modules.get()]);
    return buildHealth({
      objects,
      relations,
      classes: this.classRows ?? [],
      relationTypes: this.relationTypes ?? [],
      modules: (modules.value?.modules ?? []).map((m) => m.name),
      now: at ? Date.parse(at) : (this.cfg.now ?? Date.now)(),
      at,
    });
  }

  // The CI panel of one object: its record and history, and what the graph
  // says about it.
  async healthObjectOf(id: string): Promise<HealthObject & { logs: ObjectLogs }> {
    const cmdb = this.cmdbClient();
    const [show, history, graph, m, e] = await Promise.all([cmdb.show(id), cmdb.history(id), this.healthGraph.get(), this.modules.get(), this.environments.get()]);
    const o = healthObject(show, history.attributes, history.changes, graph.value, (this.cfg.now ?? Date.now)());
    const ctx = { topology: this.topology.peek().value, modules: m.value?.modules ?? [], environments: e.value ?? [], mgmtDomain: "", pbsStore: "" };
    return { ...o, logs: objectLogs(ctx, o, o.conditions) };
  }

  // A CI's panel (ADR-040 D10): by id, or by name and class.
  async ciRecordOf(ref: { id: string } | { name: string; cls?: string }): Promise<CiRecord> {
    const cmdb = this.cmdbClient();
    const show = "id" in ref ? await cmdb.show(ref.id) : await cmdb.find(ref.name, ref.cls);
    return ciRecord(show, (this.cfg.now ?? Date.now)());
  }

  // The Assets view (ADR-040 D10): the assets by where they stand, from the
  // positions the topology carries, the CMDB's allocations and its disks.
  async assetTree(): Promise<Entry<AssetTree>> {
    const [t, a, d] = await Promise.all([this.topology.get(), this.cfg.cmdb ? this.allocations.get() : null, this.cfg.cmdb ? this.disks.get() : null]);
    const pos = (t.value?.positions ?? null) as AssetPositions | null;
    const alloc = a === null ? new Error("this console has no CMDB client") : a.value ?? new Error(a.error ?? "the CMDB's allocations were not read");
    const disks = d === null ? new Error("this console has no CMDB client") : d.value ?? new Error(d.error ?? "the CMDB's disks were not read");
    return { ...t, value: t.value ? assetTree(pos, alloc, disks) : null };
  }

  // A disk's placements (ADR-042 D6): every disk CI of its name, live or
  // ended, and the asset each was part of — which servers it has been in.
  async diskPlacementsOf(name: string): Promise<DiskPlacement[]> {
    const cmdb = this.cmdbClient();
    const cis = (await cmdb.query({ class: "disk", where: { name }, includeEnded: true })).filter((o) => o.name === name);
    const histories = new Map<string, CmdbHistory>();
    await Promise.all(cis.map(async (o) => histories.set(o.id, await cmdb.history(o.id))));
    return diskPlacements(cis, histories);
  }

  async ciHistoryOf(id: string): Promise<CiHistoryRow[]> {
    return ciHistory(await this.cmdbClient().history(id));
  }

  // Up the backbone: the CMDB for the CIs, the repositories for the module.
  async ciTraceOf(id: string): Promise<TraceStep[]> {
    const cmdb = this.cmdbClient();
    return walkTrace(await cmdb.show(id), (x) => cmdb.show(x), (b, ci) => this.moduleRefOf(b, ci));
  }

  // The module a CI is an instance of, from the repositories' catalogues: its
  // version, its open issues on the forge, the ADRs its design names.
  private async moduleRefOf(b: Backbone, ci: CmdbShow): Promise<ModuleRef | null> {
    const repos = (await this.catalogs.get()).value ?? [];
    const hit = repos.flatMap((r) => r.modules.map((m) => ({ r, m }))).find(({ m }) => (b.release ? m.name === b.release.module : m.instances.includes(ci.name)));
    if (!hit) return b.release ? { name: b.release.module, version: null, issues: null, adrs: [] } : null;
    const { r, m } = hit;
    const dir = dirname(m.json);
    const read = (f: string): string => {
      try {
        return readFileSync(f, "utf8");
      } catch {
        return "";
      }
    };
    let version: string | null = null;
    try {
      const v = (JSON.parse(read(m.json) || "{}") as { version?: unknown }).version;
      version = typeof v === "string" ? v : null;
    } catch {
      /* no version */
    }
    const web = webUrlOf(r.url);
    const adrDir = r.path ? join(r.path, "docs", "ADR") : null;
    let files: string[] = [];
    try {
      files = adrDir ? readdirSync(adrDir).filter((f) => f.endsWith(".md")) : [];
    } catch {
      /* no ADR directory in this repository */
    }
    const adrs = adrRefs(["DESIGN.md", "README.md"].map((f) => read(join(dir, f))).join("\n") + read(m.json)).map((name) => {
      const file = files.find((f) => f.startsWith(name) && !/[0-9a-z]/i.test(f.charAt(name.length)));
      return { name, link: file ? adrLink(r.name, web, r.branch, file) : null };
    });
    return { name: m.name, version, issues: issuesUrl(web, m.name), adrs };
  }

  // What changed on each root cause in the last day, from its history: the
  // first OPERATIONS_HISTORIES roots in the list's order (the Health page's
  // "changed 2 h ago by …" line).
  async rootChanges(doc: HealthGraph | null): Promise<RootChanges> {
    const now = (this.cfg.now ?? Date.now)();
    const ids = [...new Set((doc?.roots ?? []).map((r) => r.id))];
    const read = ids.slice(0, OPERATIONS_HISTORIES);
    const skipped = ids.slice(OPERATIONS_HISTORIES);
    const histories = new Map<string, CmdbHistory | Error>();
    const one = async (id: string): Promise<void> => {
      if (!this.cfg.cmdb) return void histories.set(id, new CmdbError("this console has no CMDB client"));
      const e = await this.objectHistory.of(id).get();
      histories.set(id, e.value ?? new Error(e.error ?? "no history"));
    };
    // A few at a time: the controller is one process, and the page waits.
    for (let i = 0; i < read.length; i += 8) await Promise.all(read.slice(i, i + 8).map(one));
    return rootChanges(histories, skipped, now);
  }

  // health-manager roots --json; the graph's own list when the verb cannot
  // answer (a site that has not installed it).
  // The health rules (ADR-049): what the site runs, one rule, and why a CI's
  // conditions are what they are. Read on demand: health-manager decides, the
  // console only shows (it computes no root of its own).
  async healthRules(): Promise<{ records: Record<string, unknown>[]; scenarios: Record<string, unknown>[]; installed: boolean }> {
    const records = await runJson<Record<string, unknown>[]>(this.cfg.run, "health-manager", ["rules", "list", "--json"], { timeoutMs: 2 * MIN });
    let scenarios: Record<string, unknown>[] = [];
    let installed = true;
    try {
      scenarios = await runJson<Record<string, unknown>[]>(this.cfg.run, "health-manager", ["rules", "scenario", "list", "--json"], { timeoutMs: MIN });
    } catch {
      installed = false; // no merge has run yet: the release's core records run
    }
    return { records, scenarios, installed };
  }

  async healthRule(id: string): Promise<{ show: Record<string, unknown>; diff: Record<string, unknown>[] }> {
    const [show, diff] = await Promise.all([
      runJson<Record<string, unknown>>(this.cfg.run, "health-manager", ["rules", "show", id, "--json"], { timeoutMs: 2 * MIN }),
      runJson<Record<string, unknown>[]>(this.cfg.run, "health-manager", ["rules", "diff", id, "--json"], { timeoutMs: MIN }).catch(() => []),
    ]);
    return { show, diff };
  }

  async healthWhy(id: string): Promise<Record<string, unknown>> {
    return runJson<Record<string, unknown>>(this.cfg.run, "health-manager", ["rules", "explain", id, "--json"], { timeoutMs: 2 * MIN });
  }

  async healthRoots(): Promise<{ roots: unknown[]; from: "health-manager" | "graph"; error: string | null }> {
    try {
      return { roots: await this.cmdbClient().roots(), from: "health-manager", error: null };
    } catch (e) {
      const g = await this.healthGraph.get();
      return { roots: (g.value?.roots ?? []) as HealthRoot[], from: "graph", error: (e as Error).message };
    }
  }

  // A module's node object and what its relations reach ("<class>/<name>").
  private async loadModuleCmdb(key: string): Promise<CmdbView | null> {
    const cmdb = this.cmdbClient();
    const [cls, name] = key.split("/");
    const self = (await cmdb.query({ class: cls, where: { name }, limit: 1 })).find((o) => o.class === cls && o.name === name);
    if (!self) return null;
    const show = await cmdb.show(self.id);
    const assetEnd = show.relations.find((r) => r.type === "allocated-to" && r.direction === "in")?.other ?? null;
    const assetShow = assetEnd ? await cmdb.show(assetEnd.id) : null;
    // A port is part of its asset, and so is a disk (ADR-042): only the ports.
    const portEnds = (assetShow?.relations ?? []).filter((r) => r.type === "part-of" && r.direction === "in" && r.other.class === "port").map((r) => r.other);
    const ids = new Set(portEnds.map((p) => p.id));
    const connects = ids.size ? (await cmdb.relations({ type: "connects" })).filter((r) => ids.has(r.from.id) || ids.has(r.to.id)) : [];
    const owners = new Map((ids.size ? await cmdb.relations({ type: "part-of" }) : []).map((r) => [r.from.id, r.to.name]));
    const ends = [...show.relations.map((r) => r.other), ...(assetEnd ? [assetEnd] : []), ...portEnds, ...connects.flatMap((c) => [c.from, c.to])];
    const classes = [...new Set(ends.map((e) => e.class))];
    const wanted = new Set(ends.map((e) => e.id));
    const rows = (await Promise.all(classes.map((c) => cmdb.query({ class: c })))).flat().filter((o) => wanted.has(o.id));
    const objects = new Map(rows.map((o) => [o.id, o]));
    const clusterEnd = show.relations.find((r) => r.type === "member-of" && r.direction === "out" && r.other.class === "cluster")?.other;
    const members = clusterEnd ? (await cmdb.relations({ type: "member-of", to: clusterEnd.id })).filter((r) => r.to.id === clusterEnd.id).map((r) => r.from) : [];
    return {
      self,
      relations: show.relations,
      objects,
      asset: assetEnd ? objects.get(assetEnd.id) ?? null : null,
      ports: portEnds.map((p) => objects.get(p.id) ?? { id: p.id, class: p.class, name: p.name, attributes: {} }),
      connects,
      owners,
      members,
    };
  }

  // A module's page (ADR-034 D11): the generic sections, its kind's over them,
  // its console.json's over those. Every read behind it is cached on its own.
  async moduleSections(m: ModuleRow, manifests: Manifests | null): Promise<Section[]> {
    const kind = kindSections(await this.kindInputs(m));
    const file = readConsoleFile(moduleSourceOf(this.cfg.configDir, m.name), this.schemaFile(CONSOLE_SCHEMA));
    const declared = await moduleLayer(file, m.name, manifests, async (argv) => {
      const e = await this.sectionReads.of(JSON.stringify(argv)).get();
      return { value: e.value, at: e.at, error: e.error };
    });
    const kinds: Placed<Section>[] = kind.map((s) => ({ id: s.id, item: s }));
    return compose(GENERIC, [kinds, declared]);
  }

  // What the kind's sections read, and nothing a kind has no use for.
  private async kindInputs(m: ModuleRow): Promise<KindInput> {
    const none = <T>(): Promise<Entry<T>> => Promise.resolve({ value: null, at: null, error: null, loading: false });
    const guest = m.kind === "vm" || m.kind === "lxc";
    const hasCmdb = !!this.cfg.cmdb && (guest || m.kind === "machine" || m.kind === "device");
    const [cmdb, live, modules, topology, storage, backup, runs, snapshots, ssids] = await Promise.all([
      hasCmdb ? this.moduleCmdb.of(`${m.kind}/${m.name}`).get() : none<CmdbView | null>(),
      guest || m.kind === "machine" ? this.guests.get() : none<NodeLive[]>(),
      this.modules.get(),
      m.kind === "machine" || m.kind === "device" ? this.topology.get() : none<TopologyDoc & Record<string, unknown>>(),
      m.kind === "machine" ? this.storage.get() : none<StorageDoc>(),
      guest ? this.moduleBackup.of(m.name).get() : none<Record<string, unknown>>(),
      guest ? this.backupRuns.get() : none<BackupRunsDoc>(),
      guest ? this.moduleSnapshots.of(m.name).get() : none<string>(),
      m.kind === "device" ? this.ssids.get() : none<Record<string, unknown>[]>(),
    ]);
    return {
      module: m,
      cmdb: cmdb.value,
      cmdbError: cmdb.error ?? (this.cfg.cmdb ? null : "this console has no CMDB client"),
      live: live.value,
      liveError: live.error,
      modules: modules.value?.modules ?? [],
      topology: topology.value,
      storage: storage.value,
      backup: backup.value,
      runs: runs.value,
      snapshots: snapshots.value,
      snapshotsError: snapshots.error,
      ssids: ssids.value,
    };
  }

  private async loadStorage(): Promise<StorageDoc> {
    const d = await runJson<StorageDoc>(this.cfg.run, "storage-manager", ["inventory", "--json"], { timeoutMs: 3 * MIN });
    if (!d || !Array.isArray(d.nodes) || !Array.isArray(d.findings)) throw new Error("storage-manager inventory --json gave no inventory (no nodes, no findings)");
    return d;
  }

  private async loadTopology(): Promise<TopologyDoc & Record<string, unknown>> {
    // The topology places the health findings: hand it the document this cache
    // already holds rather than have it run validate a second time.
    const h = await this.health.get();
    let args = ["topology", "--json", "--no-health"];
    if (h.value) {
      mkdirSync(this.cfg.stateDir, { recursive: true });
      const f = join(this.cfg.stateDir, "health.json");
      writeJsonAtomic(f, h.value);
      args = ["topology", "--json", "--health", f];
    }
    return runJson<TopologyDoc & Record<string, unknown>>(this.cfg.run, "network-manager", args, { timeoutMs: 3 * MIN });
  }

  // Each zone as `network-manager show <name> --json` prints it, plus its name:
  // zones.json read once (lib/ts zones.ts, the manager's own parse and rule).
  // zones.json's zones, or none when it cannot be read.
  private zoneEntries(): Array<[string, Record<string, unknown>]> {
    try {
      return readZonesFile(join(this.cfg.configDir, "zones.json")).entries;
    } catch {
      return [];
    }
  }

  private async loadZones(): Promise<Record<string, unknown>[]> {
    const { entries } = readZonesFile(join(this.cfg.configDir, "zones.json"));
    return entries.map(([name, z]) => {
      const { name: _n, ...rest } = z;
      return { name, ...rest };
    });
  }

  private async loadNodeProgress(name: string): Promise<NodeProgress> {
    const dir = join(this.cfg.configDir, "provision");
    const registration = existsSync(join(dir, `${name}.json`)) ? "pending" : existsSync(join(dir, `${name}.json.consumed`)) ? "answered" : "none";
    const [list, pxe] = await Promise.all([
      runJson<{ name?: string }[]>(this.cfg.run, "site-manager", ["node", "list", "--json"]).catch(() => []),
      this.cfg.run("node-provisioner", ["status"], 30_000),
    ]);
    const siteNodes = list.map((n) => n.name).filter((n): n is string => typeof n === "string");
    const cluster = (this.cfg.clusterNodes ?? (() => null))(siteNodes);
    return {
      name,
      registration,
      // status exits 0 only when the window is fully open.
      pxe: { enabled: pxe.ran ? pxe.rc === 0 : null, text: (pxe.stdout + pxe.stderr).trim() },
      inCluster: cluster ? cluster.includes(name) : null,
      cluster,
      inSite: siteNodes.includes(name),
      siteNodes,
    };
  }

  // What add-stack would do, each module with its description: its dry run,
  // read fresh each time, so what was just installed shows as installed.
  stackPlan(stack: string, environment: string | null): Promise<unknown> {
    return runJson<unknown>(this.cfg.run, "module-manager", ["add-stack", stack, ...(environment ? ["--environment", environment] : []), "--dry-run", "--json"], { timeoutMs: 60_000 });
  }

  // What repository add would find at a URL (its branches, the one it checks
  // out, whether that one is verified and signs), read fresh each time.
  repositoryProbe(url: string, branch: string | null): Promise<unknown> {
    return runJson<unknown>(this.cfg.run, "site-manager", ["repository", "probe", url, ...(branch ? ["--branch", branch] : []), "--json"], { timeoutMs: 60_000 });
  }

  // Whether TAPPaaS would give this site name (licence-manager name-available: one
  // unsigned question to home, rate-limited there), read fresh each time.
  licenceName(name: string): Promise<unknown> {
    return runJson<unknown>(this.cfg.run, "licence-manager", ["name-available", name, "--json"], { timeoutMs: 30_000 });
  }

  // Where Rest of foundation puts each guest, read fresh each time: every
  // machine is asked once for its pools, bridges and guests.
  foundationPlacement(): Promise<unknown> {
    return runJson<unknown>(this.cfg.run, "rest-of-foundation.sh", ["--proposal"], { timeoutMs: 2 * MIN });
  }

  private async loadSite(): Promise<Record<string, unknown>> {
    const run = this.cfg.run;
    const [site, listed, repositories, guests, support] = await Promise.all([
      runJson<Record<string, unknown>>(run, "site-manager", ["site", "show", "--json"]),
      runJson<unknown[]>(run, "site-manager", ["node", "list", "--json"]).catch(() => null),
      runJson<unknown[]>(run, "site-manager", ["repository", "list", "--json"]).catch(() => null),
      // Each node's memory and processors (health-manager guests --json); a
      // node the read did not reach, or a failed read, has neither.
      this.guests.get().then((g) => g.value ?? []),
      // The support bundles kept on the mothership (site-manager support list):
      // null when the read failed, never a failed site read.
      runJson<{ bundles?: unknown[] }>(run, "site-manager", ["support", "list", "--json"]).then((d) => (Array.isArray(d?.bundles) ? d.bundles : null)).catch(() => null),
    ]);
    const nodes = listed === null ? null : listed.map((n) => {
      if (!n || typeof n !== "object") return n;
      const live = guests.find((g) => g.node === (n as { name?: unknown }).name);
      const memory = live && typeof live.usedMem === "number" && typeof live.physicalMem === "number" ? { used: live.usedMem, total: live.physicalMem } : null;
      return { ...(n as Record<string, unknown>), memory, cpu: live?.cpu ?? null };
    });
    // The TAPPaaS version the site runs, from its checkout (ADR-028 D13):
    // site.json's `version` is only the release it was installed from.
    const repo = (repositories ?? []).find((r) => (r as { name?: unknown }).name === "TAPPaaS") as { path?: unknown } | undefined;
    const described = await run("git", ["-C", typeof repo?.path === "string" ? repo.path : "/home/tappaas/TAPPaaS", ...DESCRIBE_ARGS]).catch(() => null);
    const running = described?.ran && described.rc === 0 ? versionFromDescribe(described.stdout) : null;
    // A missing or unreadable record is no address, not a failed site read.
    let wan: WanAddress | null = null;
    try {
      wan = readWanAddress(this.cfg.wanAddressFile ?? wanAddressFile());
    } catch {
      wan = null;
    }
    return { site, nodes, repositories, running, lastSweep: this.readJson("last-update-result.json"), wan, support };
  }

  // The default environment's names under its domain: each module of it with a
  // VM, at its proxyDomain or <vmname>.<domain> (the proxy's default).
  // Not cached: the dialog asks as it opens and on Check again, the step's form
  // without the DNS lookups (dns false).
  async goPublic(dns: boolean): Promise<GoPublicRead> {
    const inputs = (await this.setup.get()).value;
    const siteRead = (await this.site.get()).value;
    const env = inputs?.defaultEnv ?? null;
    const domain = inputs?.defaultDomain ?? null;
    const names: string[] = [];
    if (env && domain) {
      for (const f of readdirSync(this.cfg.configDir).filter((x) => x.endsWith(".json")).sort()) {
        let m: Record<string, unknown>;
        try {
          m = JSON.parse(readFileSync(join(this.cfg.configDir, f), "utf8")) as Record<string, unknown>;
        } catch {
          continue;
        }
        if (m.environment !== env || typeof m.vmname !== "string" || !m.vmname) continue;
        const pd = typeof m.proxyDomain === "string" && m.proxyDomain ? m.proxyDomain : `${m.vmname}.${domain}`;
        if (!names.includes(pd)) names.push(pd);
      }
    }
    return loadGoPublic(
      { env, domain, dnsMode: inputs?.dnsMode ?? null, names, site: (siteRead?.site ?? null) as Record<string, unknown> | null, wan: (siteRead?.wan ?? null) as WanAddress | null },
      this.cfg.run,
      dns ? this.cfg.resolve ?? publicResolver() : null,
    );
  }

  private async loadIpv6(): Promise<Ipv6Read> {
    const siteRead = (await this.site.get()).value;
    const site = (siteRead?.site ?? {}) as { ipv6?: unknown; network?: { wan?: { ipv6?: { mode?: string; prefix?: string; address?: string } } } };
    const wan = site.network?.wan?.ipv6 ?? {};
    const mode = wan.mode ?? "dynamic";
    // The address the last network update recorded (wan-address.json), when the firewall is not asked or does not answer.
    const held = ((siteRead?.wan as WanAddress | null | undefined)?.ipv6 ?? [])[0] ?? null;
    if (site.ipv6 !== true || mode === "none") return { on: site.ipv6 === true, mode, prefix: null, source: null, address: null };
    if (mode === "static") return { on: true, mode, prefix: wan.prefix || null, source: wan.prefix ? "site.json" : null, address: (wan.address ?? "").split("/")[0] || held };
    const r = await this.cfg.run("ipv6-manager", ["wan", "--json"], 90_000);
    if (!r.ran || r.rc !== 0) {
      const why = (r.stderr || r.stdout).trim().split("\n").pop() || `exit ${r.rc}`;
      return { on: true, mode, prefix: null, source: null, address: held, error: `ipv6-manager wan: ${why}` };
    }
    try {
      const d = JSON.parse(r.stdout) as { prefix?: unknown; address?: unknown };
      const prefix = String(d.prefix ?? "").trim();
      const address = String(d.address ?? "").trim().split("/")[0] || held;
      return { on: true, mode, prefix: prefix || null, source: prefix ? "delegated" : null, address, ...(prefix ? {} : { error: "the firewall holds no delegated prefix" }) };
    } catch {
      return { on: true, mode, prefix: null, source: null, address: held, error: "ipv6-manager wan: not JSON" };
    }
  }

  private async loadActivity(): Promise<Activity> {
    const run = this.cfg.run;
    const [journal, active] = await Promise.all([
      run("journalctl", ["-u", "update-tappaas.service", "--since", `-${this.cfg.journalDays}d`, "-o", "short-iso", "--no-pager"], 60_000),
      run("systemctl", ["is-active", "update-tappaas.service"], 10_000),
    ]);
    if (!journal.ran || (journal.rc !== 0 && journal.stdout === "")) {
      throw new Error(`journalctl -u update-tappaas.service: ${journal.stderr.trim() || `exit ${journal.rc}`}`);
    }
    const ledgerFile = join(this.cfg.configDir, "update-tappaas.failures");
    return {
      runs: sweepRuns(parseJournal(journal.stdout)),
      ledger: existsSync(ledgerFile) ? parseLedger(readFileSync(ledgerFile, "utf8")) : [],
      lastResult: this.readJson("last-update-result.json"),
      sweepActive: active.ran && ["active", "activating"].includes(active.stdout.trim()),
    };
  }

  private readJson(file: string): Record<string, unknown> | null {
    const f = join(this.cfg.configDir, file);
    if (!existsSync(f)) return null;
    try {
      return JSON.parse(readFileSync(f, "utf8")) as Record<string, unknown>;
    } catch {
      return null;
    }
  }
}
