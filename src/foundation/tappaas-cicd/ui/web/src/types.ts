// types.ts — the shapes /api/v1 answers in (the backend passes the managers'
// documents through; these name the fields the pages read).

export interface Envelope<T> {
  data: T | null;
  at: string | null;
  ageSeconds: number | null;
  refreshing: boolean;
  error: string | null;
}

export interface Me {
  user: string | null;
  name: string | null;
  groups: string[];
  role: "installer" | "read"; // read: loopback without the gate
  via: "gate" | "local" | "setup-token";
  route: "console";
}

export interface Subject {
  kind: string;
  name: string;
}
export interface GateFinding {
  status: string;
  text: string;
  subject: Subject | null;
}
export interface Gate {
  name: string;
  status: "pass" | "warn" | "fail" | "skip";
  detail: string;
  findings: GateFinding[];
}
export interface AttentionRow {
  gate: string;
  level: "fail" | "warn";
  text: string;
  subject: Subject | null;
}
export interface Health {
  status: string;
  generated: string;
  failed: number;
  warned: number;
  gates: Gate[];
  attention: AttentionRow[];
}

export interface ModuleSummary {
  name: string;
  kind: string;
  vmname: string | null;
  vmid: number | null;
  node: string | null;
  zone0: string | null;
  stack: string | null;
  status: string | null;
  environment: string | null;
  running: string;
  actualNode: string | null;
  badges: {
    run: "running" | "stopped" | "none";
    health: "fail" | "warn" | "pass" | "unknown";
    backup: "covered" | "disabled" | "not-in-job" | "not-opted" | "unknown";
    cve: "ok" | "low" | "medium" | "high" | "critical" | "unknown"; // the CVE risk level of the last scan
    cveScore: number | null;
    maturity: string | null;
  };
  findings: { gate: string; status: string; text: string }[];
  condition?: ModuleHealth; // the worst condition of its objects (ADR-041)
}

export interface ModuleDetail {
  summary: ModuleSummary;
  findings: { gate: string; status: string; text: string }[];
  show: Envelope<Record<string, unknown>>;
  resolve: Envelope<{ module: string; dependsOn?: string[]; integratesWith?: string[]; fields?: Record<string, ResolvedField> }>;
  backup: Envelope<{ policy: Record<string, unknown>; coverage: Record<string, unknown> }> | null;
  activity: { run: string; line: RunLine }[] | null;
  jobs: JobSummary[];
}
export interface ResolvedField {
  value: unknown;
  defaulted?: boolean;
  literal?: unknown;
  notTracking?: boolean;
}

export interface Jump {
  target: string;
  label: string;
  url: string;
}

export interface RunLine {
  at: string;
  level: "error" | "warning";
  text: string;
}
export interface SweepRun {
  start: string;
  end: string | null;
  result: "ok" | "failed" | "running" | "unknown";
  lines: RunLine[];
  truncated: number;
}
export interface Activity {
  runs: SweepRun[];
  ledger: { at: string | null; text: string }[];
  lastResult: Record<string, unknown> | null;
  sweepActive: boolean;
}

// What the firewall's WAN held at the last network update (wan-address.json).
export interface WanAddress {
  ipv4: string | null;
  prefix: number | null;
  ipv6: string[];
  private: boolean;
  observed: string | null;
}

export interface SiteRead {
  site: { name?: string; displayName?: string; channel?: string; version?: string; network?: { publicIp?: string } } & Record<string, unknown>;
  wan?: WanAddress | null;
  // site-manager node list --json: the cluster's nodes, their pvehost instances.
  // Each with its memory (health-manager guests: used and physical bytes), null when the read did not reach it.
  nodes: { name: string; address?: string; storagePools?: string[]; location?: string; memory?: { used: number; total: number } | null; cpu?: { cores: number; threads: number } | null }[] | null;
  repositories: { name: string; branch?: string; url?: string }[] | null;
  running: string | null; // the TAPPaaS version the checkout runs; site.version is the one installed from
  lastSweep: { start_time?: string; end_time?: string; total?: number; succeeded?: number; failed?: number; ok?: boolean; reboot?: string; failed_modules?: string[] } | null;
  // site-manager support list --json: the support bundles kept, newest first; null when not read.
  support?: SupportBundle[] | null;
}

export interface SupportBundle {
  name: string;
  size: number;
  made: string;
  reason: string | null;
  units: string[];
  mailable: boolean;
}

export interface EnvironmentRow {
  name: string;
  displayName?: string;
  zone?: string | null; // the zone naming it (#865)
  domains?: { primary?: string };
  // small | medium | large; absent: the site's size (ADR-044).
  size?: string;
}

export interface ZoneRow {
  name: string;
  vlantag?: number;
  state?: string;
  type?: string;
  tier?: number;
}

// ── the topology document (network-manager topology --json) ──────────
export interface TopoRef {
  kind: string;
  name: string;
  switch?: string;
}
export interface TopoLeg {
  nic: string;
  mac: string;
  speed: string | null;
  up: boolean;
  peer: { switch: string; port: string; known: boolean; via: string } | null;
}
export interface TopoUplink {
  name: "lan" | "wan";
  mode: string;
  bond: string | null;
  mtu: number | null;
  declared: { mode: string | null; ports: string[] } | null;
  legs: TopoLeg[];
}
export interface TopoGuest {
  module: string;
  vmid: number | null;
  kind: string;
  zone: string | null;
  environment: string | null;
  stack: string | null;
  maturity: string | null;
  state: string;
}
// Where a device is: the location it is at and its placement (a rack and unit,
// or loose in a room; null: placed nowhere), and the record it comes from.
export interface TopoPlacement {
  room: string | null;
  rack: string | null;
  u: number | null;
}
export type DeviceSource = "cluster" | "module" | "switch-configuration" | "recorded" | "seen";
export interface TopoPlace {
  location?: string | null;
  placement?: TopoPlacement | null;
  source?: DeviceSource;
}
// What a controller reports behind a switch port.
export interface PortNeighbor {
  mac: string;
  lldp?: { name?: string | null; port?: string | null } | null;
  lease?: { hostname?: string | null; address?: string | null } | null;
}
export interface TopoNode extends TopoPlace {
  name: string;
  storagePools: string[];
  roles: string[];
  ha: { lrm: string } | null;
  corosync: { links: number; disconnected: number } | null;
  lldpd: string | null;
  uplinks: TopoUplink[];
  guests: TopoGuest[];
}
export interface TopoPort {
  port: string;
  role: string;
  type: string | null;
  mode: string;
  native: number;
  tagged: number[];
  zones: string[];
  target: { kind: string; name: string | null; port: string | null } | null;
  description: string | null;
  lag: string | null;
  lagLead?: string | null; // a LAG member: the lead whose VLANs it carries (#854)
  parked?: boolean; // an access port in the park zone, used for nothing (#853)
  link?: string | null;
  drift: string;
  add: number[];
  remove: number[];
  seen: { node: string; nic: string } | null;
  neighbors?: PortNeighbor[];
}
export interface TopoSwitch extends TopoPlace {
  name: string;
  lldpName: string | null;
  vendor: string | null;
  model: string | null;
  managementIp: string | null;
  managed: string | null;
  controller: string | null;
  controllerAddress: string | null;
  ports: TopoPort[];
  lags: { name: string; ports: string[]; formed: boolean; live: string[]; node: string | null; bond: string | null }[];
}
export interface TopoAp extends TopoPlace {
  name: string;
  vendor: string | null;
  model: string | null;
  address: string | null;
  uplink: { switch: string; port: string } | null;
  ssids: { name: string; zone: string | null; vlan: number | null; security: string | null; enabled: boolean }[];
}
export interface TopoZone {
  name: string;
  vlan: number | null;
  state: string | null;
  type: string | null;
  tier: number | null;
}
export interface TopoOutside {
  kind: "buddy" | "satellite";
  name: string;
  role: string | null;
  location: string | null; // its place, as text
  at?: string | null; // the location it names (a satellite)
  tunnel: string | null;
  address: string | null;
  state: "up" | "down" | null;
}
export interface TopoFinding {
  gate: string;
  level: "fail" | "warn";
  text: string;
  on: TopoRef;
  refs: TopoRef[];
}
export interface Topology {
  generated: string;
  site: {
    name: string | null;
    wan: {
      publicIp: string | null;
      discovered?: WanAddress | null;
      ipv6: boolean;
      isp: string | null;
      zone: string | null;
      vlan: number | null;
      handoff: { switch: string; port: string; description: string | null } | null;
      firewall: { module: string; vmid: number | null; node: string | null; standby: string | null } | null;
      paths: { node: string; nic: string; switch: string | null; port: string | null; active: boolean }[];
    };
  };
  nodes: TopoNode[];
  switches: TopoSwitch[];
  accessPoints: TopoAp[];
  zones: TopoZone[];
  outside: TopoOutside[];
  // The machines, the devices a switch port names, the devices asset-manager
  // records (recorded: a modem, an ONT, a UPS, a patch panel; with their ports)
  // and the ones a switch port sees that nobody recorded (source seen).
  devices?: TopoDevice[];
  // Where the hardware is (asset-manager), resolved against the site; null
  // or absent when it was not read.
  positions?: PositionsView | null;
  findings: TopoFinding[];
  sources: { name: string; ok: boolean; error?: string }[];
}

export interface SeenAt {
  switch: string;
  port: string;
  mac: string | null;
  lldp: { name: string; port: string | null } | null;
  lease: { hostname: string | null; address: string | null } | null;
}
export interface TopoDevice extends TopoPlace {
  name: string;
  kind: "machine" | "device" | RecordedKind;
  vendor: string | null;
  model: string | null;
  recorded?: true;
  ports?: string[];
  displayName?: string | null;
  description?: string | null;
  seen?: SeenAt | null;
}

// ── the positions the topology carries (lib/ts positions.ts PositionsView) ──
export type PortKind = "rj45" | "sfp+" | "sfp28" | "poe" | "console" | "power";
// An asset the topology lists as a device (ADR-040 D7): its kind.
export type RecordedKind = "modem" | "ont" | "ups" | "patch-panel" | "pdu" | "other" | "server" | "switch" | "access-point";
export interface PlatePort {
  id: string; // the topology's
  name: string; // the controller's
  kind: PortKind;
  up: boolean | null;
  disabled: boolean;
  lag: string | null;
  zones: string[];
}
export interface ResolvedPlate {
  key: string;
  vendor: string;
  model: string;
  kind: string;
  units: number;
  width: "full" | "half" | "third";
  passive: boolean;
  rows: (PlatePort | null)[][];
  // Where its ports are: blocks side by side, each over [from, to) of the
  // plate's width; absent, a grid right of its name.
  blocks?: PlateBlock<PlatePort>[];
  labels: { text: string; at?: "left" | "right" }[];
  site?: true; // the site's own faceplate
}
export interface PlateBlock<P> {
  from: number;
  to: number;
  rows: (P | null)[][];
}
export interface PlacementInfo {
  device: string;
  kind: "node" | "switch" | "ap" | "machine" | "device" | "passive";
  recorded?: RecordedKind;
  rack: string; // "" for a device loose in a room
  room?: string | null;
  u: number;
  height: number;
  width: "full" | "half" | "third";
  slot: number;
  face: "front" | "rear";
  label: string | null;
  description: string | null;
  faceplate: string | null;
  suggested: boolean;
  plate: ResolvedPlate | null;
  up: boolean | null;
}
export interface RackInfo {
  name: string;
  displayName: string | null;
  units: number;
  width: "19in" | "10in";
  numbering: "bottom-up" | "top-down";
  room: string | null;
  description: string | null;
  location?: string | null; // its room's
  placements: PlacementInfo[];
}
export interface RackCable {
  from: { device: string; port: string; side?: "front" | "rear" }; // side: a patch panel's port
  to: { device: string; port: string; side?: "front" | "rear" };
  // A link split at patch panels: its wires end to end, and the panel ports it runs through.
  segments?: { from: { device: string; port: string; side?: "front" | "rear" }; to: { device: string; port: string; side?: "front" | "rear" } }[];
  via?: { device: string; port: string }[];
  kind: string;
  source: "topology" | "recorded";
  zones: string[];
  lag: string | null;
  up: boolean | null;
  label: string | null;
}
// A room: its racks (by name) and the devices loose in it; recorded false: a
// room only a rack's free text names.
export interface RoomInfo {
  name: string;
  displayName: string | null;
  description: string | null;
  location?: string | null; // its own, else the primary
  recorded: boolean;
  racks: string[];
  loose: PlacementInfo[];
}
// A location of the site: its place, its rooms, the devices at it placed nowhere.
export interface LocationInfo {
  name: string;
  displayName: string | null;
  kind: "site" | "remote";
  primary: boolean;
  place: { country: string | null; city: string | null; address: string | null } | null;
  rooms: string[];
  unplaced: string[];
}
// An asset as the positions view lists it (lib/ts positions.ts AssetView).
export interface AssetInfo {
  name: string;
  kind: string;
  displayName: string | null;
  vendor: string | null;
  model: string | null;
  serial: string | null;
  stage: string;
  role: string | null;
  placed: boolean;
}
export interface PositionsView {
  assets?: AssetInfo[];
  locations?: LocationInfo[];
  racks: RackInfo[];
  rooms?: RoomInfo[];
  unplaced: { device: string; kind: "node" | "switch" | "ap" | "machine" | "device"; recorded?: RecordedKind; seen?: true; vendor: string | null; model: string | null; suggestion: string | null; location?: string | null }[];
  cables: RackCable[];
  outside: { device: string; faceplate: string | null; plate: ResolvedPlate | null }[];
  findings: { text: string; device: string; kind: "gone" | "unplaced"; rack: string | null }[];
}

// ── the storage inventory (storage-manager inventory --json) ──────────
export type StorageState = "ok" | "warn" | "fail";
export interface StorageDisk {
  device: string;
  byId: string | null;
  model: string | null;
  serial: string | null;
  wwn: string | null;
  size: number | null;
  type: "hdd" | "ssd" | "nvme" | "unknown";
  wearout: number | null; // % of life left
  smart: {
    read: boolean;
    health: string | null;
    temperature: number | null;
    reallocated: number | null;
    pending: number | null;
    uncorrectable: number | null;
    mediaErrors: number | null;
    criticalWarning: number | null;
    powerOnHours: number | null;
  } | null;
  zfs: { pool: string; vdev: string; state: string; read: number; write: number; cksum: number; msg: string | null } | null;
  exportedPool: { name: string; health: string | null } | null;
  state: StorageState;
  reasons: string[];
}
export interface StorageVdev {
  name: string;
  type: string; // mirror, raidz1, stripe…
  parity: number | null;
  role: string; // data, log, cache, spare, special
  health: string;
  state: StorageState;
  disks: StorageDisk[];
  missing: { name: string; state: string }[]; // a member ZFS names that is not among the node's disks
}
export interface StorageVolume {
  name: string;
  vmid: number;
  module: string | null;
  guest: string | null;
  kind: "own" | "mirror" | "template" | "orphan";
  runsOn: string | null;
  type: string;
  size: number;
  used: number;
  refer: number;
  snapshots: number;
  replica: string | null;
  mirroredOn: string[];
  note: string | null;
}
export interface StorageDataset {
  name: string;
  kind: "pbs-datastore" | "nfs-share" | "dataset" | "volume";
  label: string;
  mountpoint: string | null;
  used: number;
  exact: boolean;
}
export interface StoragePool {
  name: string;
  declared: boolean;
  present: boolean;
  health: string | null;
  status: string | null;
  size: number | null;
  allocated: number | null;
  free: number | null;
  fragmentation: number | null;
  dedup: number | null;
  compression: string | null;
  compressRatio: number | null;
  usable: { total: number; used: number; avail: number; pct: number } | null;
  scrub: { state: string; last: string | null; errors: number | null; text: string | null };
  vdevs: StorageVdev[];
  volumes: StorageVolume[];
  datasets: StorageDataset[];
  totals: { total: number; own: number; mirror: number; other: number; free: number };
  state: StorageState;
  reasons: string[];
}
export interface StorageReplication {
  id: string;
  vmid: number;
  module: string | null;
  source: string;
  target: string;
  schedule: string | null;
  lastSync: string | null;
  nextSync: string | null;
  failCount: number;
  error: string | null;
  state: StorageState;
  reasons: string[];
}
export interface StorageRoot {
  fs: string;
  name: string;
  source: string;
  usable: { total: number; used: number; avail: number; pct: number } | null;
}
export interface StorageNode {
  name: string;
  reachable: boolean;
  boot: StorageDisk[];
  root?: StorageRoot | null; // absent: an inventory older than the field
  pools: StoragePool[];
  otherDisks: StorageDisk[];
  replication: StorageReplication[];
  state: StorageState;
  reasons: string[];
}
export interface StorageFinding {
  level: "fail" | "warn";
  cause: string;
  on: { kind: "disk" | "pool" | "replication" | "node"; node: string; name: string };
  text: string;
}
export interface StorageInventory {
  version: number;
  generated: string;
  smart: boolean;
  nodes: StorageNode[];
  findings: StorageFinding[];
  sources: { name: string; ok: boolean; error: string | null }[];
}

// ── jobs (ADR-034 D4) ─────────────────────────────────────────────────
export type JobPreview = { kind: "read" } | { kind: "apply-flag"; flag: string } | { kind: "dry-run-flag"; flag: string } | { kind: "none"; touches: string };
export interface JobSummary {
  id: string;
  kind: "preview" | "apply" | "read";
  state: "queued" | "running" | "done" | "refused";
  who: { user: string | null; name: string | null; role: string; via: string };
  route: string;
  origin: "ui" | "assistant";
  assistant?: { conversation: string; turn: number; proposal: string } | null; // the card it came from
  bin: string;
  verb: string;
  argv: string[];
  ran: string[] | null;
  preview: JobPreview;
  previewOf: string | null;
  destructive: boolean;
  object: string; // what the typed confirmation names
  objectLabel?: string; // the object as shown, "<switch>:<port>" (#855)
  created: string;
  started: string | null;
  ended: string | null;
  durationMs: number | null;
  exit: number | null;
  truncated: boolean;
  refused: string | null;
  interrupted?: boolean; // the console stopped while it ran: cut off, no exit code
  // Cancelled by an operator: `was` queued, it never ran; running, it was
  // stopped with these signals to its process group.
  cancelled?: { by: string | null; at: string; was: "queued" | "running"; signals: string[] };
  // An apply asked without a preview of its own: the dry run it ran first, how
  // much of the output is the dry run's, and why it stopped there (no apply ran).
  previewPhase?: { ran: string[]; exit: number | null; durationMs: number | null; outputLength: number; stopped: string | null };
  simulated?: boolean; // TAPPAAS_SIMULATE=1: the preview ran in the apply's place
  // Values its verb made to be shown once (a password link): held for whoever
  // ran it, in the console's memory only, until taken.
  once?: { held: number; taken: boolean };
}
export interface Job extends JobSummary {
  output: string;
}
export interface SweepState {
  active: boolean;
  state: string;
  since: string | null;
  stage: string | null;
}

// ── the verb manifest (GET /api/v1/manifests) ─────────────────────────
export interface ManifestOption {
  flag: string;
  takesValue: boolean;
  arg: string | null;
  choices: string[] | null;
  repeatable: boolean;
  description: string;
}
export interface ManifestVerb {
  verb: string;
  keys: string[][];
  usage: string;
  note: string | null;
  details: string | null;
  positionals: { name: string; optional: boolean; repeatable: boolean }[];
  options: ManifestOption[];
  open: boolean;
  effect: "read" | "write";
  preview: JobPreview;
  destructive: boolean;
  destructiveWhen: string[];
  readWhen: string[];
  writeWhen: { flag: string; touches: string }[]; // a read verb's options that make a call a write with no dry run (test --deep)
  disruptions: { flag: string; consequence: string }[];
  object?: { positional: string; within: string[] }; // the positional a typed confirmation names
}
export interface Manifest {
  name: string;
  version: string;
  tagline: string;
  verbs: ManifestVerb[];
}

// backup-manager list --json
// backup-manager restore list-all --json: each guest's and target's last
// backup and last verify (GET /api/v1/backup-runs).
export interface LastVerify { time: number | null; state: "ok" | "failed" }
export interface JobLastRun { time: number; end: number | null; state: string }
export interface GuestRuns {
  ns: string;
  type: string;
  id: string;
  module: string | null;
  snapshots: number;
  lastBackup: number | null;
  job: string | null;
  bucket: "daily" | "weekly" | "monthly" | null;
  outcome: "ok" | "late" | "not-in-job";
  latestVerify: "ok" | "failed" | "unverified";
  lastVerify: LastVerify | null;
  failedVerifies: number;
}
export interface TargetRuns {
  ns: string;
  kind: "own" | "host" | "pull" | "receive" | "other";
  groups: number;
  snapshots: number;
  lastBackup: number | null;
  lastVerify: LastVerify | null;
  unverified: number;
  failedVerifies: number;
}
export interface BackupRuns {
  reachable: boolean;
  node: string | null;
  store: string | null;
  guests: GuestRuns[];
  targets: TargetRuns[];
  jobs: { id: string; managed: boolean; bucket: string | null; schedule: string; enabled: boolean; guests: number }[];
  runs: { node: string; time: number; end: number | null; state: string; guest: string | null }[];
  verifyJobs: { id: string; schedule: string; lastRun: JobLastRun | null; nextRun: number | null }[];
  syncJobs: { id: string; remote: string; ns: string; schedule: string; lastRun: JobLastRun | null; nextRun: number | null }[];
}

export interface BackupRowView {
  module: string;
  enabled: boolean;
  optedIn?: boolean;
  archived?: boolean;
  inPbsJob?: boolean;
  schedule?: string;
  retention?: string;
}

// ── the assistant (GET /api/v1/assistant/status, ADR-034 D7) ─────────
export interface AssistantStatus {
  available: boolean;
  reason: string;
  model: string | null;
  modelFrom: "console.json" | "default" | "first listed" | null;
  endpoint: string | null;
  keyFile: string | null;
  checkedAt: string;
}

// ── health/* (ADR-041 D5; src/health.ts builds these) ─────────────────
export type HealthStatus = "ok" | "warning" | "critical" | "unknown";

export interface HealthIssue {
  type: string;
  status: HealthStatus;
  reason: string | null;
  message: string | null;
  since: string | null;
  derived: boolean;
  rootCause: string[];
  acknowledged: boolean;
  maintenance: boolean;
  flapping: boolean;
  quiet?: string; // the health rule that quieted it
  hits?: HealthHits; // the events behind it
  heldUntil?: string; // when its hold ends, or "ack": until acknowledged
  heldBy?: string; // the health rule that set the hold
}

/** What a source that counts events saw: how many, the first and the last, the
 *  alert rules and the query of their log lines. */
// A threat's held findings (ADR-050 D12): each is acknowledged on its own.
export interface HeldFinding { alert: string; status: HealthStatus; count: number; first: string; last: string; heldUntil: string; query?: string; cve?: string }
export interface HealthHits { count: number; first: string; last: string; alerts?: string[]; query?: string; findings?: HeldFinding[] }

export interface HealthView {
  status: HealthStatus;
  type: string | null;
  reason: string | null;
  since: string | null;
  acknowledged: boolean;
  maintenance: boolean;
  flapping: boolean;
}

export interface HealthNode extends HealthView {
  id: string;
  class: string;
  name: string;
  label: string;
  environment: string | null;
  module: string | null;
  rootCause: string[];
  isRoot: boolean;
  types: Record<string, HealthStatus>;
  issues: HealthIssue[];
}

export interface HealthEdge {
  id: string;
  type: string;
  from: string;
  to: string;
}

export interface RootCondition {
  type: string;
  status: HealthStatus;
  reason: string | null;
  message: string | null;
  since: string | null;
  acknowledged: boolean;
  maintenance: boolean;
  hits?: HealthHits;
  heldUntil?: string;
  heldBy?: string;
}

export interface HealthRoot {
  id: string;
  class: string;
  name: string;
  label: string;
  type: string | null;
  types?: string[]; // every type it is a root in (absent from a lens's own list)
  conditions?: RootCondition[];
  environment?: string | null;
  maintenance?: boolean;
  status: HealthStatus;
  reason: string | null;
  message: string | null;
  since: string | null;
  acknowledged: boolean;
  flapping: boolean;
  impactedCount: number;
  impacted: string[];
  environments: string[];
}

// `acknowledged`: the silenced conditions (acknowledged or in maintenance); the rest count objects.
export type HealthCounts = Record<HealthStatus | "acknowledged", number>;

export interface TreeRollup {
  status: HealthStatus;
  notOk: number;
  unknown: number;
  acknowledged: boolean;
  maintenance: boolean;
  flapping: boolean;
  types: Record<string, HealthStatus>;
  classes: string[];
  environments: string[];
}

export interface TreeNode extends TreeRollup {
  id: string;
  class: string;
  name: string;
  label: string;
  isRoot: boolean;
  children: number;
}

export interface TreeMatch extends TreeNode {
  where: string;
}

export interface HealthTree {
  generated: string;
  hasConditions: boolean;
  site: string | null;
  counts: HealthCounts;
  roots: HealthRoot[];
  facets: TreeNode[];
}

export interface EgoNode extends HealthNode {
  more: boolean;
}

export interface EgoGroup {
  key: string;
  anchor: string;
  type: string;
  direction: "out" | "in";
  side: "up" | "down";
  label: string;
  neighbours: string[];
}

export interface HealthEgo {
  generated: string;
  at: string | null;
  id: string;
  center: EgoNode;
  nodes: EgoNode[];
  groups: EgoGroup[];
  edges: HealthEdge[];
}

export interface PathEdge {
  id: string;
  type: string;
  provider: string;
  dependant: string;
  virtual: boolean;
}

export interface HealthPath {
  generated: string;
  at: string | null;
  id: string;
  to: "root" | "impact";
  nodes: EgoNode[];
  edges: PathEdge[];
}

export interface HealthPatch {
  topology: string;
  relayout: boolean;
  generated: string;
  patches: HealthNode[];
  rollups: Record<string, TreeRollup>;
  roots: HealthRoot[];
  counts: HealthCounts;
  hasConditions: boolean;
}

export interface ModuleHealth extends HealthView {
  objects: number;
  issues: (HealthIssue & { object: string; label: string })[];
}

export interface HealthSummary {
  available: boolean;
  generated: string | null;
  site: HealthView | null;
  counts: HealthCounts;
  roots: HealthRoot[];
  byType: Record<string, { status: HealthStatus; items: { id: string; label: string; class: string; status: HealthStatus; reason: string | null; since: string | null; silenced: boolean }[] }>;
  attention: { id: string; label: string; class: string; module: string | null; type: string; status: HealthStatus; text: string; root: boolean }[];
}

export interface HealthCondition extends HealthIssue {
  source: string | null;
  lastChecked: string | null;
  ack: { by?: string; note?: string; until?: string | null; sticky?: boolean } | null;
  window: { until?: string | null; note?: string } | null;
  quieted?: { rule: string; since?: string; via?: string[] };
  raw?: { status: HealthStatus; since?: string; rule: string };
  rule?: string;
}

/** health-manager rules list --json: one installed rule. */
export interface HealthRule {
  id: string;
  kind: "classify" | "propagate" | "combine" | "explain" | "follow" | "rollup" | "notify";
  description?: string;
  when: Record<string, unknown>;
  enabled?: boolean;
  overrides?: string[];
  origin: string;
  sentence: string;
  state: string;
  decidesNow?: number;
  [outcome: string]: unknown;
}

export interface HealthRules {
  records: HealthRule[];
  scenarios: { id: string; description: string; retired?: { by: string; at: string; note: string }; upstream?: string }[];
  installed: boolean;
}

/** health-manager rules show --json and diff --json. */
export interface HealthRuleDetail {
  show: {
    id: string;
    origin: string;
    state: string;
    sentence: string;
    record: HealthRule | null;
    released: HealthRule | null;
    overrides: string[];
    overriddenBy: string[];
    decidesNow?: number;
    local: { local?: string; by?: string; at?: string; note?: string; upstream?: string; held?: { why: string; detail: string } } | null;
  };
  diff: { field: string; released: string | null; here: string | null; now: string | null; mark: "here" | "upstream" | "both" | "" }[];
}

/** health-manager rules explain <ci> --json. */
export interface HealthWhy {
  object: { id: string; class: string; name: string };
  conditions: {
    type: string;
    status: HealthStatus;
    reason: string;
    how: "root" | "derived" | "sum" | "covered" | "impact" | "follows" | "roll-up" | "ok";
    rootCause?: string;
    rule?: string;
    ruleText?: string;
    impacts?: number;
    path?: { from: string; to: string; relation?: string; status: string; type: string; rule: string; lost: { id: string; by: string; why: string }[] }[];
  }[];
}

export interface HealthObject {
  id: string;
  class: string;
  ancestors: string[];
  name: string;
  label: string;
  module: string | null;
  view: HealthView;
  conditions: HealthCondition[];
  drift: unknown;
  relations: { id: string; type: string; direction: "in" | "out"; other: { id: string; class: string; name: string; status: HealthStatus | null } }[];
  history: { at: string; type: string; from: HealthStatus | null; to: HealthStatus; reason: string | null; message: string | null; source: string }[];
  changes: { id: number; kind: string; source: string; job: string | null; verb: string | null; actor: string | null; time: string }[];
  isRoot?: boolean;
  rootCauses: { id: string; class: string; label: string; reason: string | null }[];
  impacts: { id: string; class: string; label: string; status: HealthStatus }[];
  logs?: ObjectLogs;
}

/** Grafana Explore on an object's lines (its host), and per condition whose
 *  source names a query (a threat's rule) that query. */
export interface ObjectLogs { host: string | null; url: string | null; rules: { type: string; alert: string; url: string }[] }

// GET cmdb/ci/<id> (the backend's cipanel.ts): a CI's record.
export interface CiEnd {
  id: string;
  class: string;
  name: string;
}
export interface CiRecord {
  id: string;
  class: string;
  ancestors: string[];
  name: string;
  label: string;
  attributes: { name: string; value: unknown; source: string; since: string }[];
  relations: { id: string; type: string; direction: "in" | "out"; other: CiEnd; source: string | null; since: string | null; attributes?: Record<string, unknown> | null }[];
  drift: unknown;
  events: { type: string; status: HealthStatus; reason: string | null; message: string | null; since: string | null; source: string | null; derived: boolean; acknowledged: boolean; maintenance: boolean }[];
}
// GET cmdb/ci/<id>/history: the newest first.
export interface CiHistoryRow {
  at: string;
  what: "attribute" | "relation" | "change";
  name: string;
  value: unknown;
  source: string | null;
  until: string | null;
  detail: string | null;
  drift: boolean;
}
// GET cmdb/ci/<id>/trace: the CI first, then up.
export interface CiTraceStep {
  class: string;
  name: string;
  id: string | null;
  relation: string | null;
  link: string | null;
}

// GET modules/<m>/sections (the backend's sections.ts): a module's page as the
// layers composed it, each section with its data.
export type SectionFormat = "text" | "bytes" | "mib" | "percent" | "module" | "status";
export interface SectionColumn {
  key: string;
  label: string;
  format?: SectionFormat;
}
export interface SectionGauge {
  label: string;
  value: number;
  max: number;
  format?: SectionFormat;
  level?: "pass" | "warn" | "fail" | "skip";
}
export type SectionBlock =
  | { kind: "kv"; title?: string; rows: { label: string; value: unknown; format?: SectionFormat }[] }
  | { kind: "table"; title?: string; columns: SectionColumn[]; rows: Record<string, unknown>[]; empty?: string }
  | { kind: "gauges"; title?: string; gauges: SectionGauge[]; empty?: string }
  | { kind: "text"; title?: string; text: string }
  | { kind: "note"; text: string };
export interface SectionOperation {
  label: string;
  bin: string;
  verb: string;
  fixed: string[];
  note: string | null;
  kind: "danger" | null;
}
export interface ModuleSection {
  id: string;
  title: string;
  layer: "generic" | "kind" | "module";
  generic: boolean;
  source: string | null;
  at: string | null;
  error: string | null;
  summary?: { label: string; value: number; max: number; format?: SectionFormat } | null;
  blocks: SectionBlock[];
  operations: SectionOperation[];
  operationErrors: string[];
}

// GET security/threats (the backend's threats.ts): the Threats tab.
export interface ThreatRow {
  id: string;
  class: string;
  name: string;
  label: string;
  module: string | null;
  environment: string | null;
  status: HealthStatus;
  reason: string | null;
  message: string | null;
  since: string | null;
  hits?: HealthHits;
  heldUntil?: string;
  heldBy?: string;
  acknowledged: boolean;
  maintenance: boolean;
  cve: { status: HealthStatus; reason: string | null; message: string | null; open: boolean } | null;
  logs?: ObjectLogs;
}
export interface ThreatAck { id: string; class: string; label: string; by: string; note: string; at: string; until: string | null }
export interface ThreatsView {
  generated: string | null;
  hasConditions: boolean;
  counts: { critical: number; warning: number; silenced: number };
  open: ThreatRow[];
  silenced: ThreatRow[];
  acks: ThreatAck[];
}

// The header's counts under the Health page's filters (GET health/counts).
export interface FilteredCounts { counts: HealthCounts; roots: number; rootsAll: number; filtered: boolean }

// What changed on each root cause in the last day (GET health/changes).
export interface RootChanges { windowHours: number; changes: Record<string, OpsChange[]>; changesError: Record<string, string>; changesSkipped: string[] }

// ── open events, changes, the sweep (src/openevents.ts builds these) ──
export interface OpsCondition {
  type: string;
  status: "critical" | "warning";
  reason: string | null;
  message: string | null;
  since: string | null;
  flapping: boolean;
}

export interface OpsEvent extends OpsCondition {
  id: string;
  class: string;
  name: string;
  label: string;
  environment: string | null;
  module: string | null;
  conditions: OpsCondition[];
  isRoot: boolean;
  rootCause: string[];
}

export interface OpsGroup {
  root: string;
  status: "critical" | "warning";
  since: string | null;
  events: OpsEvent[];
  impact: { count: number; objects: { id: string; class: string; label: string; status: HealthStatus }[] };
}

export interface OpsChange {
  id: number;
  time: string;
  kind: string;
  source: string;
  verb: string | null;
  job: string | null;
  actor: string | null;
  drift: boolean;
  what: string[];
}

export interface Operations {
  generated: string | null;
  hasConditions: boolean;
  counts: { critical: number; warning: number; groups: number; silenced: number };
  groups: OpsGroup[];
  windowHours: number;
  changes: Record<string, OpsChange[]>;
  changesError: Record<string, string>;
  changesSkipped: string[];
}

export interface SweepDifference {
  kind: string;
  class: string;
  name: string;
  id: string | null;
  source: string;
  attribute: string | null;
  before: unknown;
  after: unknown;
  expected: boolean;
}

export interface DiscoverySweep {
  id: number | null;
  time: string | null;
  since: string | null;
  status: string;
  counts: Record<string, number>;
  sources: { source: string; ok: boolean; fallback: boolean; error: string | null; seconds: number | null }[];
  findings: SweepDifference[];
  findingsTotal: number;
  expectedTotal: number;
}

export interface DiscoverySweepState {
  last: DiscoverySweep | null;
  lastError: string | null;
  running: { started: string; by: string | null } | null;
  failed: { at: string; error: string } | null;
}

// GET assets/tree (the backend's assets.ts): every asset by where it stands.
export interface AssetTreeItem {
  device: string;
  asset: string | null; // null: a device no asset records, or one a switch port only sees
  kind: string;
  at: string | null; // "U12-13 front" in a rack
  seen: boolean;
}
export interface AssetTreeRack {
  name: string;
  displayName: string | null;
  units: number;
  items: AssetTreeItem[];
}
export interface AssetTreeRoom {
  name: string; // "" for the racks that stand in no room
  displayName: string | null;
  recorded: boolean;
  racks: AssetTreeRack[];
  loose: AssetTreeItem[];
}
export interface AssetTreeLocation {
  name: string;
  displayName: string | null;
  primary: boolean;
  rooms: AssetTreeRoom[];
  unplaced: AssetTreeItem[];
  disposed: AssetTreeItem[];
}
export interface AssetTreePort {
  name: string;
  kind?: string;
  speed?: string;
  standard?: string;
  bands?: string[];
  module?: string;
  role?: string;
  mac?: string;
  side?: string;
  listed: boolean; // false: a port only a cable names
  cables: { to: string; kind: string; source: string; label: string | null; via: string[] }[];
}
export interface AssetRow {
  name: string;
  kind: string;
  displayName: string | null;
  vendor: string | null;
  model: string | null;
  serial: string | null;
  assetTag?: string | null;
  stage: string;
  faulty?: boolean;
  faultNote?: string | null;
  role: string | null;
  location?: string | null;
  placed: boolean;
  in?: { asset: string; bay: string | null }; // a disk's: the asset it is in
  disk?: { kind?: string; bus?: string; wwn?: string; size?: number; firmware?: string }; // a disk's own record
  placedAs: string;
  where: { location: string; room: string | null; rack: string | null; at: string | null };
  ports: AssetTreePort[];
  disks: AssetTreeDisk[]; // the disks in it, by bay
  unrecordedDisks: UnrecordedDisk[]; // the disks its CI lists that no asset records
  asDisk: AssetTreeDisk | null; // a disk's own row
  cmdb: { id: string; allocatedTo: string | null } | null;
  allocationDrift: boolean;
}
export interface AssetTree {
  locations: AssetTreeLocation[];
  assets: AssetRow[];
  allocationsError: string | null;
  disksError: string | null; // the CMDB's disks were not read: no health, no pool
}
// A disk's state as the views colour it (the backend's assets.ts DiskState).
export type DiskState = "ok" | "warn" | "fail" | "unknown";
// A disk as the asset it is in lists it (the backend's assets.ts TreeDisk).
export interface AssetTreeDisk {
  name: string; // its tag, dsk-NN
  displayName: string | null; // its by-id name
  serial: string | null;
  size: number | null; // bytes
  kind: string | null; // nvme, ssd, hdd, usb
  stage: string;
  faulty: boolean;
  host: string | null; // the asset it is in; null: in stock
  bay: string | null;
  ci: string | null; // its live disk CI's id
  health: string | null; // Proxmox's word: PASSED, FAILED, UNKNOWN
  state: DiskState;
  reason: string | null;
  pool: { name: string; node: string | null; vdev: string | null } | null;
}
// A disk a server's CI lists that no asset records: what disk adopt records.
export interface UnrecordedDisk {
  name: string;
  serial: string | null;
  model: string | null;
  size: number | null;
  type: string | null;
}
// GET assets/disk/<disk>/placements: which assets a disk has been in.
export interface DiskPlacement {
  asset: string;
  bay: string | null;
  ci: string;
  from: string;
  until: string | null; // null: it is there now
}
