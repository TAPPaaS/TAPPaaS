// zones.ts — load + CRUD on zones.json (the desired network state network-manager
// owns). Ports the jq-based authoring in zone-controller.sh into typed,
// dependency-free TS.
//
// zones.json lives at ${TAPPAAS_CONFIG:-/home/tappaas/config}/zones.json (it
// does NOT move in this chunk). Doc blocks (keys beginning "_") are preserved
// across writes; only real zones are indexed.

import { existsSync, readFileSync } from "fs";
import { join } from "path";
import { defaultConfigDir, writeJsonAtomic } from "../../../lib/ts/src/config-io";
import { isDocKey, readZonesFile } from "../../../lib/ts/src/zones";
import { ENVIRONMENT_TYPES, Zone, ZonesDoc } from "./types";
import { archetypeByName, archetypeNames } from "./archetypes";
import { MOVE_ADVICE, Occupancy, collisionOf } from "./occupancy";

// Dynamic-allocation VLAN window within a type band (10.<typeId>.<sub>.0/24).
// Matches zone-controller.sh so zone choices are unchanged.
export const ZONE_SUB_MAX = 99;
export const ZONE_SUB_MIN = 60;

// Config-root resolution is the shared lib rule (TAPPAAS_CONFIG > CONFIG_DIR >
// /home/tappaas/config); re-exported so callers keep importing it from here.
export { defaultConfigDir };

export function defaultZonesFile(): string {
  return join(defaultConfigDir(), "zones.json");
}

// The 3-way-merge baseline file (the version of `source` that `current` was last
// merged from). Lives next to zones.json under ${CONFIG_DIR}.
export function defaultOrigFile(): string {
  return join(defaultConfigDir(), "zones.json.orig");
}

// The rename-applied source template (Design A's third file): the repo template
// with THIS installation's zones-init rename applied. Regenerated on demand by
// zones-init / zones-merge; never hand-edited. Lives under ${CONFIG_DIR}.
export function defaultRenameFile(): string {
  return join(defaultConfigDir(), "zones.rename.json");
}

// Resolve the default-environment name — the slug zones-init/zones-merge rename
// `srv` to — from ${CONFIG_DIR}/site.json's `.defaultEnvironment` (#426: the
// zone/env name, decoupled from the neutral site code `.name`; a pre-#426
// site.json falls back to `.name`, which WAS the org/env name). Merge MUST resolve
// the same name init used, or it would rename into a different namespace. Throws a
// clear error if site.json is missing / unreadable / names nothing.
export function readSiteName(configDir: string = defaultConfigDir()): string {
  const site = join(configDir, "site.json");
  if (!existsSync(site)) {
    throw new Error(
      `site.json not found: ${site} — cannot resolve the default-environment name for the zones rename`,
    );
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(site, "utf8"));
  } catch (e) {
    throw new Error(`site.json is not valid JSON: ${site} (${(e as Error).message})`);
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error(`site.json must be a JSON object: ${site}`);
  }
  const rec = parsed as Record<string, unknown>;
  const def = rec["defaultEnvironment"];
  const name = rec["name"];
  const resolved =
    typeof def === "string" && def.length > 0
      ? def
      : typeof name === "string" && name.length > 0
        ? name
        : undefined;
  if (resolved === undefined) {
    throw new Error(`site.json has no string '.defaultEnvironment' or '.name' field: ${site}`);
  }
  return resolved;
}

// The distributed zones.json TEMPLATE shipped alongside the bin. The compiled
// entry (main.js) lives at <out>/lib/manager/network-manager/src/main.js and
// the nix postInstall copies zones.json next to it; __dirname therefore
// resolves the template via the bin's REAL dir (node follows the
// /home/tappaas/bin symlink), exactly as the component locates its own assets.
// An override is allowed for tests / source-tree runs via NM_TEMPLATE.
export function defaultTemplateFile(): string {
  return process.env.NM_TEMPLATE ?? join(__dirname, "zones.json");
}

// Doc-block / comment keys ("_comment" etc.): never treated as zones. The rule
// lives in lib/ts zones.ts (the console reads zones.json through it too);
// re-exported for zonesinit.ts, zonesmerge.ts and serves.ts.
export { isDocKey };

// Load + index zones.json. Throws if the file is missing or not valid JSON.
// The parse and the selection rule (a key not beginning "_", an object with a
// state or a vlantag) are lib/ts readZonesFile; this indexes the result.
export function loadZones(file: string): ZonesDoc {
  const { raw, entries } = readZonesFile(file);
  const zones = new Map<string, Zone>();
  for (const [k, o] of entries) zones.set(k, { ...(o as Zone), name: k });
  return { raw, zones };
}

// Atomically write the raw document back (temp → rename via the shared
// config-io helper), mirroring zone-controller.sh's jq_write safety.
export function saveZones(file: string, doc: ZonesDoc): void {
  writeJsonAtomic(file, doc.raw);
}

export function zoneExists(doc: ZonesDoc, name: string): boolean {
  return doc.zones.has(name);
}

export function getZone(doc: ZonesDoc, name: string): Zone | undefined {
  return doc.zones.get(name);
}

export function listZoneNames(doc: ZonesDoc): string[] {
  return Array.from(doc.zones.keys()).sort();
}

// ── IPv6 subnet numbers (ADR-030 D4) ─────────────────────────────────
// The control plane, the overlays and the WAN hand-off never carry IPv6.
export const NO_IPV6_TYPES = new Set(["Management", "Overlay", "WAN"]);
export const IPV6_SUBNET_MAX = 255;

function ipv6SubnetInUse(doc: ZonesDoc, n: number): boolean {
  for (const z of doc.zones.values()) if (z.ipv6Subnet === n) return true;
  return false;
}

// A zone's IPv6 subnet number: its VLAN tag read as hex where that fits (VLAN
// 310 → 0x31, so the zone's network ends in …31::/64), else the lowest free one.
export function allocateIpv6Subnet(doc: ZonesDoc, vlantag: number): number {
  const typeId = Math.floor(vlantag / 100);
  const sub = vlantag % 100;
  if (sub % 10 === 0 && typeId < 16) {
    const readable = typeId * 16 + sub / 10;
    if (!ipv6SubnetInUse(doc, readable)) return readable;
  }
  for (let n = 1; n <= IPV6_SUBNET_MAX; n++) {
    if (!ipv6SubnetInUse(doc, n)) return n;
  }
  throw new Error(`No free IPv6 subnet number (all ${IPV6_SUBNET_MAX} in use)`);
}

// ── allocation helpers (port of zone-controller.sh) ──────────────────
function vlanInUse(doc: ZonesDoc, tag: number): boolean {
  for (const z of doc.zones.values()) {
    if (typeof z.vlantag === "number" && z.vlantag === tag) return true;
  }
  return false;
}

// Allocate a VLAN tag in band typeId (highest free sub in [MIN,MAX]).
export function allocateVlan(doc: ZonesDoc, typeId: number): number {
  for (let s = ZONE_SUB_MAX; s >= ZONE_SUB_MIN; s--) {
    const vt = typeId * 100 + s;
    if (!vlanInUse(doc, vt)) return vt;
  }
  throw new Error(
    `No free VLAN in type ${typeId} (${typeId}${ZONE_SUB_MIN}-${typeId}${ZONE_SUB_MAX} all used)`,
  );
}

export interface AddZoneOpts {
  fromZone?: string;
  type?: string;
  typeId?: string;
  vlan?: number;
  variant?: string;
  // ADR-014 D5/D3: stamp type/typeId/tier/isolated + the access-to seed from a
  // named archetype instead of copy-pasting a template block. Subsumes D3's
  // `--class` for IoT.
  archetype?: string;
  // ADR-014 D2 / #865: the environment the new zone belongs to (a Service
  // zone's own environment, or the one a Client/IoT/Guest/DMZ zone serves).
  environment?: string | string[];
  // #546: DHCP boot options 66/67. On --from-zone these are inherited from the
  // source zone; these flags override (or set) them on the new zone. Both-or-
  // neither — validate rejects a half-configured pair.
  tftpServerName?: string;
  bootfileName?: string;
  // #862: what the firewall already carries. A tag or subnet it holds on a
  // segment zones.json never knew is refused, never re-allocated.
  occupancy?: Occupancy;
}

// Author a new zone entry into the doc (in memory; caller persists). Ports
// cmd_add's template-resolution + VLAN allocation + entry authoring +
// mgmt.access-to invariant. Returns the created Zone.
export function authorZone(doc: ZonesDoc, name: string, opts: AddZoneOpts): Zone {
  if (!/^[a-z][a-zA-Z0-9]*$/.test(name)) {
    throw new Error(
      `zone name '${name}' must be camelCase (^[a-z][a-zA-Z0-9]*$, no hyphens)`,
    );
  }
  if (zoneExists(doc, name)) {
    throw new Error(`Zone '${name}' already exists`);
  }

  let typeId: string;
  let type: string;
  let bridge: string;
  let accessTo: string[];
  let pinhole: string[];
  let parent = "";
  let tier: number | undefined;
  let isolated = false;
  // #546: DHCP boot options — inherited on --from-zone, then overridable.
  let tftpServer = "";
  let bootfile = "";

  if (opts.archetype) {
    // Archetype wins over the low-level knobs; main.ts rejects the combination
    // up front, so reaching here with both is a programming error.
    const a = archetypeByName(opts.archetype);
    if (!a) {
      throw new Error(
        `unknown archetype '${opts.archetype}' (known: ${archetypeNames().join(", ")})`,
      );
    }
    type = a.type;
    typeId = String(a.typeId);
    bridge = "lan";
    accessTo = [...a.accessTo];
    pinhole = [];
    tier = a.tier;
    isolated = a.isolated;
  } else if (opts.fromZone) {
    const src = getZone(doc, opts.fromZone);
    if (!src) throw new Error(`--from-zone '${opts.fromZone}' not found`);
    typeId = opts.typeId ?? String(src.typeId ?? "");
    type = opts.type ?? String(src.type ?? "");
    bridge = typeof src.bridge === "string" ? src.bridge : "lan";
    accessTo = Array.isArray(src["access-to"]) ? [...(src["access-to"] as string[])] : [];
    pinhole = Array.isArray(src["pinhole-allowed-from"])
      ? [...(src["pinhole-allowed-from"] as string[])]
      : [];
    parent = opts.fromZone;
    // Inherit the source zone's boot options (a clone of a PXE-serving zone
    // should serve PXE too, unless overridden below).
    if (typeof src["tftp-server-name"] === "string") tftpServer = src["tftp-server-name"];
    if (typeof src["bootfile-name"] === "string") bootfile = src["bootfile-name"];
  } else {
    typeId = opts.typeId ?? "2";
    type = opts.type ?? "Service";
    bridge = "lan";
    // ADR-021 D3b: NOT ["internet", "dmz"]. A `dmz` edge grants the whole DMZ
    // subnet — which holds workloads, and whose gateway is this firewall, so it
    // handed every service VM the admin GUI and SSH (#618). Reaching Caddy is
    // the zone_manager caddy-reach rule (DMZ gateway /32, tcp 80+443) instead.
    accessTo = ["internet"];
    pinhole = [];
  }

  if (!/^[0-9]+$/.test(typeId)) {
    throw new Error(`typeId must be numeric (got '${typeId}')`);
  }
  const typeIdNum = parseInt(typeId, 10);

  let vt: number;
  if (opts.vlan !== undefined) {
    vt = opts.vlan;
    if (!Number.isInteger(vt)) throw new Error("--vlan must be numeric");
    if (vlanInUse(doc, vt)) throw new Error(`VLAN ${vt} is already in use`);
  } else {
    vt = allocateVlan(doc, typeIdNum);
  }
  const sub = vt % 100;
  const ip = `10.${typeIdNum}.${sub}.0/24`;
  // #862: zones.json is clear of vt and ip by now; the firewall may still carry
  // them — a segment built by hand, or left by a deleted zone. Detect only:
  // the allocation above is not retried, the operator moves that segment.
  if (opts.occupancy) {
    const c = collisionOf({ vlantag: vt, ip }, opts.occupancy);
    if (c) throw new Error(`${c.reason} — ${MOVE_ADVICE}, then add again`);
  }
  const variant = opts.variant ?? "";
  const arch = opts.archetype ? archetypeByName(opts.archetype) : undefined;
  const descr = variant
    ? `Variant zone for ${variant}${parent ? ` (inherited from ${parent})` : ""}`
    : arch
      // The zone's name in its description: zone-manager falls back to
      // matching a VLAN by description, so two zones of one archetype must
      // not share one (#930: a new environment zone adopted test's VLAN).
      ? `${arch.description} (${name})`
      : `Zone ${name}${parent ? ` (inherited from ${parent})` : ""}`;

  const zone: Zone = {
    name,
    type,
    typeId,
    subId: String(sub),
    vlantag: vt,
    ip,
    bridge,
    state: "Active",
    "access-to": accessTo,
    "pinhole-allowed-from": pinhole,
    description: descr,
  };
  // ADR-014: only stamp the security fields when an archetype supplied them —
  // a --from-zone/--type zone stays untiered (validate notes it) rather than
  // being given a guessed rank.
  if (tier !== undefined) zone.tier = tier;
  if (isolated) zone.isolated = true;
  // ADR-030 D4: every zone gets an IPv6 subnet number unless its type never
  // carries IPv6; `modify --unset ipv6Subnet` opts it out.
  if (!NO_IPV6_TYPES.has(type)) zone.ipv6Subnet = allocateIpv6Subnet(doc, vt);
  if (opts.environment) {
    if (!ENVIRONMENT_TYPES.has(type)) {
      throw new Error(`a ${type} zone does not name an environment (--environment is for Service, Management, Client, IoT, Guest and DMZ zones)`);
    }
    zone.environment = opts.environment;
  }
  if (parent) zone.parent = parent;
  if (variant) zone.variant = variant;

  // #546: boot options — flags override the inherited (--from-zone) values.
  if (opts.tftpServerName !== undefined) tftpServer = opts.tftpServerName;
  if (opts.bootfileName !== undefined) bootfile = opts.bootfileName;
  if (Boolean(tftpServer) !== Boolean(bootfile)) {
    throw new Error(
      "boot options must be set together: --tftp-server-name (DHCP option 66) " +
        "and --bootfile-name (DHCP option 67) are both-or-neither",
    );
  }
  if (tftpServer) zone["tftp-server-name"] = tftpServer;
  if (bootfile) zone["bootfile-name"] = bootfile;

  doc.raw[name] = stripName(zone);
  doc.zones.set(name, zone);
  ensureMgmtAccess(doc, name);
  retireDmzAccess(doc);
  return zone;
}

// Remove a zone from the doc (in memory). Ports cmd_delete's key removal +
// mgmt.access-to invariant cleanup. Returns the deleted zone's vlantag (if any).
// The other zones whose access-to or pinhole-allowed-from names `zone`.
export function zoneReferrers(doc: ZonesDoc, zone: string): string[] {
  return listZoneNames(doc).filter((other) => {
    if (other === zone) return false;
    const r = doc.raw[other];
    if (r === null || typeof r !== "object" || Array.isArray(r)) return false;
    const o = r as Record<string, unknown>;
    return ["access-to", "pinhole-allowed-from"].some(
      (f) => Array.isArray(o[f]) && (o[f] as unknown[]).includes(zone),
    );
  });
}

// Strip every reference to `zone` from every other zone's access-to /
// pinhole-allowed-from (in memory). Returns the zones that changed. Shared by
// `retire` and `delete` (#791): a zone that goes must not stay named elsewhere,
// or `validate` fails and the referring zone's rule outlives it.
export function stripZoneRefs(doc: ZonesDoc, zone: string): string[] {
  const touched: string[] = [];
  for (const name of zoneReferrers(doc, zone)) {
    const r = doc.raw[name] as Record<string, unknown>;
    const z = doc.zones.get(name) as Record<string, unknown> | undefined;
    for (const field of ["access-to", "pinhole-allowed-from"]) {
      if (!Array.isArray(r[field])) continue;
      const next = (r[field] as unknown[]).filter((x) => x !== zone);
      r[field] = next;
      if (z) z[field] = next;
    }
    touched.push(name);
  }
  return touched;
}

export function removeZone(doc: ZonesDoc, name: string): number | undefined {
  const z = getZone(doc, name);
  if (!z) throw new Error(`Zone '${name}' not found`);
  const vt = typeof z.vlantag === "number" ? z.vlantag : undefined;
  removeMgmtAccess(doc, name);
  delete doc.raw[name];
  doc.zones.delete(name);
  return vt;
}

// Set a zone's state (in memory). Used by the delete lifecycle (→ "Disabled"
// before the OPNsense reconcile drops its interface).
export function setZoneState(doc: ZonesDoc, name: string, state: string): void {
  const z = getZone(doc, name);
  if (!z) throw new Error(`Zone '${name}' not found`);
  z.state = state;
  const rawZone = doc.raw[name];
  if (rawZone && typeof rawZone === "object") {
    (rawZone as Record<string, unknown>).state = state;
  }
}

// ── operator state verbs (port of zone-state.sh, #209) ────────────────
// enable/disable/manual flip a zone's `state` field with the transition
// guards; "Mandatory" and "Disabled" are intentionally NOT exposed as verbs
// (Mandatory is the platform security model; Disabled is reserved for the
// delete lifecycle).
export const STATE_VERBS: Record<string, string> = {
  enable: "Active",
  disable: "Inactive",
  manual: "Manual",
};

export interface StateChange {
  from: string;
  to: string;
  changed: boolean; // false ⇒ already in the target state (no-op)
}

// Guarded state change (in memory; caller persists when `changed`). Throws on
// an unknown verb, an unknown zone, a zone without a `state` field, or on
// leaving "Mandatory" without force — exactly zone-state.sh's contract.
export function changeZoneState(
  doc: ZonesDoc,
  name: string,
  verb: string,
  force = false,
): StateChange {
  const to = STATE_VERBS[verb];
  if (!to) {
    throw new Error(`unknown state verb '${verb}' (expected enable|disable|manual)`);
  }
  const z = getZone(doc, name);
  if (!z) {
    throw new Error(
      `Zone '${name}' not found (known zones: ${listZoneNames(doc).join(", ")})`,
    );
  }
  const from = typeof z.state === "string" ? z.state : "";
  if (!from) throw new Error(`Zone '${name}' has no 'state' field`);
  if (from === to) return { from, to, changed: false };
  if (from === "Mandatory" && !force) {
    throw new Error(
      `Zone '${name}' is currently 'Mandatory' — refusing to change without --force ` +
        `(Mandatory zones, e.g. dmz, are required for the platform's security model)`,
    );
  }
  setZoneState(doc, name, to);
  return { from, to, changed: true };
}

// ── mgmt reachability invariant (#372/#373 — operational visibility) ──
// mgmt.access-to must reach every standard zone so the control plane keeps
// operational visibility. Since #375 it says so with the `all` sentinel, which
// the controller expands on read — then there is nothing to append or remove,
// and the invariant cannot drift. A site still on an explicit list keeps the
// old upkeep. Ports ensure_mgmt_access / remove_mgmt_access.
export function ensureMgmtAccess(doc: ZonesDoc, name: string): void {
  const mgmt = doc.raw["mgmt"];
  if (!mgmt || typeof mgmt !== "object") return;
  const m = mgmt as Record<string, unknown>;
  const cur = Array.isArray(m["access-to"]) ? (m["access-to"] as string[]) : [];
  if (cur.includes(name) || cur.includes("all")) return;
  m["access-to"] = [...cur, name];
  const zm = doc.zones.get("mgmt");
  if (zm) zm["access-to"] = m["access-to"] as string[];
}

// ── DMZ retirement invariant (ADR-021 D3b / #618) ──
// No zone may carry `dmz` in access-to. The edge compiles to the whole DMZ
// subnet on every port, and the DMZ gateway is the firewall itself — so it
// grants the admin GUI (8443) and SSH (22) to every host in the source zone.
// Reachability to Caddy is the caddy-reach rule (DMZ gateway /32, tcp 80+443)
// emitted by zone_manager; a service VM that must reach a DMZ *workload*
// declares a pinhole. Authored on every add/modify, like ensureMgmtAccess.
export function retireDmzAccess(doc: ZonesDoc): string[] {
  const stripped: string[] = [];
  for (const [name, raw] of Object.entries(doc.raw)) {
    if (name.startsWith("_") || !raw || typeof raw !== "object") continue;
    const r = raw as Record<string, unknown>;
    const cur = Array.isArray(r["access-to"]) ? (r["access-to"] as string[]) : [];
    if (!cur.includes("dmz")) continue;
    // mgmt is the control plane and the documented exception to the isolation
    // rules; it keeps its full visibility list.
    if (name === "mgmt") continue;
    const next = cur.filter((z) => z !== "dmz");
    r["access-to"] = next;
    const zm = doc.zones.get(name);
    if (zm) zm["access-to"] = next;
    stripped.push(name);
  }
  return stripped;
}

export function removeMgmtAccess(doc: ZonesDoc, name: string): void {
  const mgmt = doc.raw["mgmt"];
  if (!mgmt || typeof mgmt !== "object") return;
  const m = mgmt as Record<string, unknown>;
  const cur = Array.isArray(m["access-to"]) ? (m["access-to"] as string[]) : [];
  m["access-to"] = cur.filter((z) => z !== name);
  const zm = doc.zones.get("mgmt");
  if (zm) zm["access-to"] = m["access-to"] as string[];
}

// Drop the synthetic `name` key before persisting (it is the object key, not a
// stored field).
function stripName(z: Zone): Record<string, unknown> {
  const copy: Record<string, unknown> = { ...z };
  delete copy.name;
  return copy;
}
