// publicdns.ts — public A/AAAA records for the names TAPPaaS publishes, written
// through the domain's registered DNS provider (experimental).
//
// Pure: which address a record carries, which zone a name lives in, and what a
// converge does (create, update, remove, leave) given what the provider holds
// and what TAPPaaS owns. The drivers are in dnsdriver.ts, the files in records.ts.
//
// Ownership: config/public-dns.json lists every record TAPPaaS made or was told
// to adopt, with the provider's id, its value and its comment. A record is changed
// or removed only while the provider still holds it as listed; anything else
// at the provider is left as it is.

import { ProviderRecord, within } from "./ca";

export const RECORD_FILE = "public-dns.json";
export const TTL = 300;
export type RType = "A" | "AAAA";

// A record as the provider holds it. `name` is the full name, no trailing dot.
export interface ProviderRec {
  id: string;
  name: string;
  type: string;
  data: string;
  ttl: number;
  comment: string | null;
}

// A record TAPPaaS owns.
export interface OwnedRec {
  name: string;
  type: RType;
  zone: string;
  provider: string;
  id: string;
  data: string;
  comment: string | null;
  owner: string;
  since: string;
}

export interface PublicDnsDoc {
  version: 1;
  records: OwnedRec[];
}

export function emptyPublicDns(): PublicDnsDoc {
  return { version: 1, records: [] };
}

export function publicDnsProblems(v: unknown): string[] {
  if (!v || typeof v !== "object" || Array.isArray(v)) return ["not an object"];
  const d = v as Record<string, unknown>;
  if (d.version !== 1) return ["version is not 1"];
  if (!Array.isArray(d.records)) return ["records is not a list"];
  const out: string[] = [];
  d.records.forEach((r, i) => {
    const o = r as Record<string, unknown>;
    for (const k of ["name", "type", "zone", "provider", "id", "data", "owner"])
      if (typeof o?.[k] !== "string" || !o[k]) out.push(`records[${i}].${k} is missing`);
    if (o?.type !== "A" && o?.type !== "AAAA") out.push(`records[${i}].type is not A or AAAA`);
  });
  return out;
}

// ── names and owners ─────────────────────────────────────────────────

const LABEL = "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";
const HOST = new RegExp(`^${LABEL}(\\.${LABEL})+$`);
export const OWNER = /^[a-z0-9][a-z0-9_.#@-]{0,62}$/i;

export function hostProblem(name: string): string | null {
  return HOST.test(name) ? null : `${name}: not a host name (letters, digits, dashes, dots)`;
}

// The comment a record carries at a provider that keeps one.
export function commentFor(site: string, owner: string): string {
  return `TAPPaaS ${site || "site"}: ${owner}`;
}

// ── addresses ────────────────────────────────────────────────────────

export interface Addresses {
  A: string | null;
  AAAA: string | null;
  why: string[]; // why an address is absent, for the Info line
  // Types the site should have but whose address is not known now: their
  // records are kept as they are, never removed for want of an address.
  unknown: RType[];
}

const IPV4 = /^(25[0-5]|2[0-4]\d|1?\d?\d)(\.(25[0-5]|2[0-4]\d|1?\d?\d)){3}$/;

function ipv4Public(a: string): boolean {
  if (!IPV4.test(a)) return false;
  const [x, y] = a.split(".").map(Number);
  return !(x === 10 || x === 127 || x === 0 || (x === 172 && y >= 16 && y <= 31) || (x === 192 && y === 168) || (x === 100 && y >= 64 && y <= 127) || (x === 169 && y === 254) || x >= 224);
}

function ipv6Global(a: string): boolean {
  const s = a.toLowerCase();
  return s.includes(":") && /^[0-9a-f:]+$/.test(s) && /^[23]/.test(s);
}

// The site's public addresses: site.json network.publicIp when it is an address,
// else the WAN's IPv4 as the network update last read it; IPv6 only on a site
// with ipv6, the static WAN address, else the WAN's first global address.
export function siteAddresses(site: Record<string, unknown> | null, wan: Record<string, unknown> | null): Addresses {
  const why: string[] = [];
  const net = (site?.network ?? {}) as Record<string, unknown>;
  let A: string | null = null;
  const pub = typeof net.publicIp === "string" ? net.publicIp.trim() : "";
  if (pub && pub !== "auto") {
    if (ipv4Public(pub)) A = pub;
    else why.push(`site.json network.publicIp ${pub} is not a public IPv4 address`);
  } else if (!wan) {
    why.push("no WAN address recorded yet (the network update records it)");
  } else if (wan.private === true) {
    why.push("the WAN is behind another router: its public address is that router's");
  } else if (typeof wan.ipv4 === "string" && ipv4Public(wan.ipv4)) {
    A = wan.ipv4;
  } else {
    why.push("the WAN holds no public IPv4 address");
  }
  let AAAA: string | null = null;
  if (site?.ipv6 === true) {
    const v6 = ((net.wan as Record<string, unknown> | undefined)?.ipv6 ?? {}) as Record<string, unknown>;
    const st = v6.mode === "static" && typeof v6.address === "string" ? v6.address.split("/")[0] : "";
    if (st && ipv6Global(st)) AAAA = st.toLowerCase();
    else {
      const list = Array.isArray(wan?.ipv6) ? (wan!.ipv6 as unknown[]).filter((x): x is string => typeof x === "string") : [];
      const g = list.find(ipv6Global);
      if (g) AAAA = g.toLowerCase();
      else why.push("the site runs IPv6 but the WAN holds no global IPv6 address");
    }
  }
  const unknown: RType[] = [];
  if (!A) unknown.push("A");
  if (!AAAA && site?.ipv6 === true) unknown.push("AAAA");
  return { A, AAAA, why, unknown };
}

// ── zones ────────────────────────────────────────────────────────────

// The provider and zone a name is written in: the provider domain that holds
// the name, the longest when several do. A provider registered for "any domain"
// is never used for records: its key could reach every zone of the account.
export function zoneFor(providers: Record<string, ProviderRecord>, name: string): { provider: string; zone: string } | null {
  let best: { provider: string; zone: string } | null = null;
  for (const [p, rec] of Object.entries(providers)) {
    for (const d of rec.domains) {
      if (within(name, d) && (!best || d.length > best.zone.length)) best = { provider: p, zone: d };
    }
  }
  return best;
}

// ── the plan ─────────────────────────────────────────────────────────

export type Action =
  | { kind: "create"; name: string; type: RType; zone: string; provider: string; data: string; comment: string }
  | { kind: "update"; owned: OwnedRec; data: string; comment: string }
  | { kind: "remove"; owned: OwnedRec }
  | { kind: "forget"; owned: OwnedRec; why: string } // drop from the list, leave at the provider
  | { kind: "ok"; owned: OwnedRec }
  | { kind: "leave"; name: string; type: RType; why: string; warn: boolean };

export interface PlanInput {
  owner: string;
  names: string[]; // the owner's names: exactly these get records
  addr: Addresses;
  owned: OwnedRec[]; // the whole list
  held: (zone: string) => ProviderRec[]; // what the provider holds in a zone
  zoneOf: (name: string) => { provider: string; zone: string } | null;
  site: string;
  ttl?: number;
}

// What converging one owner's names does. Pure: `held` only reads.
export function plan(inp: PlanInput): Action[] {
  const ttl = inp.ttl ?? TTL;
  const comment = commentFor(inp.site, inp.owner);
  const out: Action[] = [];
  const types: RType[] = ["A", "AAAA"];
  const want = new Set<string>();
  const byId = (zone: string, id: string) => inp.held(zone).find((r) => r.id === id);
  const handChanged = (o: OwnedRec, r: ProviderRec | undefined): string | null => {
    if (!r) return null;
    if (r.name !== o.name || r.type !== o.type) return "the provider's record with its id is another name now";
    if (r.data !== o.data) return `changed by hand at the provider (${o.data} → ${r.data})`;
    if ((r.comment ?? null) !== (o.comment ?? null)) return "its comment was changed at the provider";
    return null;
  };

  for (const raw of inp.names) {
    const name = raw.toLowerCase().replace(/\.$/, "");
    for (const type of types) {
      const data = inp.addr[type];
      if (!data) {
        if (inp.addr.unknown.includes(type)) want.add(`${name} ${type}`); // kept, see below
        continue;
      }
      want.add(`${name} ${type}`);
      const mine = inp.owned.find((o) => o.name === name && o.type === type);
      if (mine && mine.owner !== inp.owner) {
        out.push({ kind: "leave", name, type, why: `TAPPaaS made it for ${mine.owner}`, warn: true });
        continue;
      }
      if (mine) {
        const r = byId(mine.zone, mine.id);
        const hc = handChanged(mine, r);
        if (hc) {
          out.push({ kind: "leave", name, type, why: hc, warn: true });
          continue;
        }
        if (!r) {
          // Gone at the provider: TAPPaaS still owns the name, so it is made again.
          out.push({ kind: "create", name, type, zone: mine.zone, provider: mine.provider, data, comment });
          continue;
        }
        if (r.data !== data || r.ttl !== ttl || (r.comment ?? null) !== comment) out.push({ kind: "update", owned: mine, data, comment });
        else out.push({ kind: "ok", owned: mine });
        continue;
      }
      const z = inp.zoneOf(name);
      if (!z) {
        out.push({ kind: "leave", name, type, why: "no DNS provider for it", warn: false });
        continue;
      }
      const there = inp.held(z.zone).filter((r) => r.name === name && (r.type === type || r.type === "CNAME"));
      if (there.length) {
        const cname = there.find((r) => r.type === "CNAME");
        const same = !cname && there.every((r) => r.data === data);
        out.push({
          kind: "leave", name, type, warn: !same,
          why: cname ? `a hand-made CNAME (${cname.data}) is there` : same ? "hand-made, already right" : `a hand-made record (${there.map((r) => r.data).join(", ")}) is there`,
        });
        continue;
      }
      // A hand-made record of the other family pointing elsewhere: adding this
      // one would send IPv4 and IPv6 clients to different hosts.
      const other = type === "A" ? "AAAA" : "A";
      const elsewhere = inp.held(z.zone).filter((r) => r.name === name && r.type === other && !inp.owned.some((o) => o.zone === z.zone && o.id === r.id) && r.data.toLowerCase() !== (inp.addr[other] ?? "").toLowerCase());
      if (elsewhere.length) {
        out.push({ kind: "leave", name, type, warn: true, why: `a hand-made ${other} record (${elsewhere.map((r) => r.data).join(", ")}) points elsewhere` });
        continue;
      }
      out.push({ kind: "create", name, type, zone: z.zone, provider: z.provider, data, comment });
    }
  }

  // The owner's records no longer wanted: removed while the provider still holds
  // them as made, forgotten when they were changed by hand.
  for (const o of inp.owned.filter((x) => x.owner === inp.owner && !want.has(`${x.name} ${x.type}`))) {
    const r = byId(o.zone, o.id);
    const hc = handChanged(o, r);
    if (hc) out.push({ kind: "forget", owned: o, why: hc });
    else if (!r) out.push({ kind: "forget", owned: o, why: "already gone at the provider" });
    else out.push({ kind: "remove", owned: o });
  }
  return out;
}

// One line per action, for --check and the log.
export function describe(a: Action): string {
  switch (a.kind) {
    case "create": return `create ${a.name} ${a.type} ${a.data} (zone ${a.zone}, ${a.provider})`;
    case "update": return `update ${a.owned.name} ${a.owned.type} ${a.owned.data} → ${a.data}`;
    case "remove": return `remove ${a.owned.name} ${a.owned.type} ${a.owned.data}`;
    case "forget": return `forget ${a.owned.name} ${a.owned.type}: ${a.why}; left at the provider`;
    case "ok": return `ok ${a.owned.name} ${a.owned.type} ${a.owned.data}`;
    case "leave": return `leave ${a.name} ${a.type}: ${a.why}`;
  }
}
