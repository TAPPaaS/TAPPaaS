// dnsdriver.ts — talking to a DNS provider's API about A/AAAA records
// (experimental). One driver per provider type; a type without one keeps its
// records by hand.
//
// HTTP goes through an injected function, so the unit tests feed recorded
// answers and the CLI uses curl (ca-manager is synchronous). The credential is
// handed to the transport, never put in an argument.

import { existsSync, readFileSync } from "fs";
import { writeFileGuarded } from "../../../lib/ts/src/config-io";
import { ProviderRec } from "./publicdns";

export interface HttpReq {
  method: "GET" | "POST" | "PUT" | "DELETE";
  url: string;
  bearer: string;
  body?: string;
}
export interface HttpRes {
  status: number;
  body: string;
}
export type Http = (r: HttpReq) => HttpRes;

export interface NewRec {
  name: string; // full name
  type: string;
  data: string;
  ttl: number;
  comment: string | null;
}

export interface Driver {
  list(zone: string): ProviderRec[];
  create(zone: string, r: NewRec): string; // the new record's id
  update(zone: string, id: string, r: NewRec): void;
  remove(zone: string, id: string): void;
}

export class DnsApiError extends Error {}

// The label of `name` in `zone`, as Simply writes it: "@" for the zone itself.
export function labelIn(name: string, zone: string): string {
  if (name === zone) return "@";
  if (!name.endsWith(`.${zone}`)) throw new DnsApiError(`${name} is not in the zone ${zone}`);
  return name.slice(0, -(zone.length + 1));
}

export function nameOf(label: string, zone: string): string {
  const l = label.replace(/\.$/, "").toLowerCase();
  if (l === "@" || l === "") return zone;
  return l === zone || l.endsWith(`.${zone}`) ? l : `${l}.${zone}`;
}

// ── Simply.com, API v2 ───────────────────────────────────────────────
// https://api.simply.com/2/my/products/<zone>/dns/records/ with a Bearer key.
// Labels are relative to the zone; records carry a comment.

export const SIMPLY_API = "https://api.simply.com/2";

export function simplyDriver(key: string, http: Http, base = SIMPLY_API): Driver {
  const url = (zone: string, id?: string) => `${base}/my/products/${encodeURIComponent(zone)}/dns/records/${id ? `${encodeURIComponent(id)}/` : ""}`;
  const call = (method: HttpReq["method"], u: string, body?: unknown): unknown => {
    const r = http({ method, url: u, bearer: key, body: body === undefined ? undefined : JSON.stringify(body) });
    let parsed: unknown = null;
    try {
      parsed = r.body ? JSON.parse(r.body) : null;
    } catch {
      parsed = null;
    }
    if (r.status < 200 || r.status > 299) {
      const msg = parsed && typeof parsed === "object" && "error" in parsed ? String((parsed as { error: unknown }).error) : r.body.slice(0, 120);
      const hint = r.status === 401 ? " (the API key was refused)" : r.status === 403 ? " (the key has no access to this domain)" : r.status === 429 ? " (rate limited: try again later)" : "";
      throw new DnsApiError(`Simply ${method} ${u.replace(base, "")}: HTTP ${r.status || "no answer"}${hint}${msg ? `: ${msg}` : ""}`);
    }
    return parsed;
  };
  const payload = (zone: string, r: NewRec) => ({ name: labelIn(r.name, zone), type: r.type, data: r.data, ttl: r.ttl, priority: null, comment: r.comment });
  return {
    list(zone) {
      const v = call("GET", url(zone)) as { records?: unknown };
      if (!v || !Array.isArray(v.records)) throw new DnsApiError(`Simply listed ${zone} without records`);
      return v.records.map((x) => {
        const o = x as Record<string, unknown>;
        return {
          id: String(o.record_id),
          name: nameOf(String(o.name ?? "@"), zone),
          type: String(o.type),
          data: String(o.data ?? ""),
          ttl: Number(o.ttl),
          comment: typeof o.comment === "string" && o.comment !== "" ? o.comment : null,
        };
      });
    },
    create(zone, r) {
      const v = call("POST", url(zone), payload(zone, r)) as { record?: { id?: unknown } };
      const id = v?.record?.id;
      if (id === undefined || id === null) throw new DnsApiError(`Simply made ${r.name} ${r.type} but returned no id`);
      return String(id);
    },
    update(zone, id, r) {
      call("PUT", url(zone, id), payload(zone, r));
    },
    remove(zone, id) {
      call("DELETE", url(zone, id));
    },
  };
}

// ── Cloudflare, API v4 ───────────────────────────────────────────────
// https://api.cloudflare.com/client/v4 with a Bearer API token. Records are
// addressed by zone id, found once per run from the zone's name; names are full
// names (the apex is the zone itself, a flattened apex CNAME lists as CNAME).
// Records TAPPaaS makes are never proxied: TLS ends on the site, not at Cloudflare.

export const CLOUDFLARE_API = "https://api.cloudflare.com/client/v4";
const CF_PAGE = 100;

export function cloudflareDriver(token: string, http: Http, accountId: string | null = null, base = CLOUDFLARE_API): Driver {
  const zoneIds = new Map<string, string>();
  const call = (method: HttpReq["method"], path: string, body?: unknown): { result: unknown; info: Record<string, unknown> | null } => {
    const r = http({ method, url: `${base}${path}`, bearer: token, body: body === undefined ? undefined : JSON.stringify(body) });
    let parsed: Record<string, unknown> | null = null;
    try {
      const v: unknown = r.body ? JSON.parse(r.body) : null;
      parsed = v && typeof v === "object" ? (v as Record<string, unknown>) : null;
    } catch {
      parsed = null;
    }
    const ok = r.status >= 200 && r.status <= 299 && parsed !== null && parsed.success !== false;
    if (!ok) {
      const errs = Array.isArray(parsed?.errors) ? (parsed!.errors as Array<Record<string, unknown>>) : [];
      const msg = errs.map((e) => `${e.code ?? ""} ${e.message ?? ""}`.trim()).filter(Boolean).join("; ") || r.body.slice(0, 120);
      const hint = r.status === 401 || r.status === 403 ? " (the API token was refused or lacks Zone:DNS:Edit for this zone)" : r.status === 429 ? " (rate limited: try again later)" : "";
      throw new DnsApiError(`Cloudflare ${method} ${path.split("?")[0]}: HTTP ${r.status || "no answer"}${hint}${msg ? `: ${msg}` : ""}`);
    }
    return { result: parsed!.result, info: parsed!.result_info && typeof parsed!.result_info === "object" ? (parsed!.result_info as Record<string, unknown>) : null };
  };
  const zoneId = (zone: string): string => {
    const known = zoneIds.get(zone);
    if (known) return known;
    const q = `name=${encodeURIComponent(zone)}${accountId ? `&account.id=${encodeURIComponent(accountId)}` : ""}`;
    const { result } = call("GET", `/zones?${q}`);
    const hit = Array.isArray(result) ? (result as Array<Record<string, unknown>>).find((z) => String(z.name).toLowerCase() === zone) : undefined;
    if (!hit || typeof hit.id !== "string") throw new DnsApiError(`Cloudflare has no zone ${zone} for this token`);
    zoneIds.set(zone, hit.id);
    return hit.id;
  };
  const recPath = (zone: string, id?: string) => `/zones/${encodeURIComponent(zoneId(zone))}/dns_records${id ? `/${encodeURIComponent(id)}` : ""}`;
  const payload = (zone: string, r: NewRec) => {
    if (r.name !== zone && !r.name.endsWith(`.${zone}`)) throw new DnsApiError(`${r.name} is not in the zone ${zone}`);
    return { type: r.type, name: r.name, content: r.data, ttl: r.ttl, proxied: false, comment: r.comment ?? "" };
  };
  return {
    list(zone) {
      const out: ProviderRec[] = [];
      for (let page = 1; ; page++) {
        const { result, info } = call("GET", `${recPath(zone)}?per_page=${CF_PAGE}&page=${page}`);
        if (!Array.isArray(result)) throw new DnsApiError(`Cloudflare listed ${zone} without records`);
        for (const x of result as Array<Record<string, unknown>>) {
          out.push({
            id: String(x.id),
            name: nameOf(String(x.name ?? zone), zone),
            type: String(x.type),
            data: String(x.content ?? ""),
            ttl: Number(x.ttl),
            comment: typeof x.comment === "string" && x.comment !== "" ? x.comment : null,
          });
        }
        const pages = Number(info?.total_pages ?? 1);
        if (page >= pages || result.length < CF_PAGE) break;
      }
      return out;
    },
    create(zone, r) {
      const body = payload(zone, r);
      const { result } = call("POST", recPath(zone), body);
      const id = (result as { id?: unknown } | null)?.id;
      if (id === undefined || id === null) throw new DnsApiError(`Cloudflare made ${r.name} ${r.type} but returned no id`);
      return String(id);
    },
    update(zone, id, r) {
      const body = payload(zone, r);
      call("PUT", recPath(zone, id), body);
    },
    remove(zone, id) {
      call("DELETE", recPath(zone, id));
    },
  };
}

// The API token (and optional account id) out of a provider's credential fields.
export function cloudflareKey(fields: Record<string, string>): { token: string; accountId: string | null } | null {
  return fields.dns_cf_token ? { token: fields.dns_cf_token, accountId: fields.dns_cf_account_id || null } : null;
}

// ── a provider in a file, for the CLI tests ──────────────────────────
// TAPPAAS_DNS_FAKE=<file>: { "<zone>": [ProviderRec…], "next": n }. Never set on a site.

export function fileDriver(file: string): Driver {
  type State = Record<string, unknown> & { next?: number };
  const load = (): State => (existsSync(file) ? (JSON.parse(readFileSync(file, "utf8")) as State) : {});
  const save = (s: State) => writeFileGuarded(file, JSON.stringify(s, null, 1) + "\n");
  const recs = (s: State, zone: string): ProviderRec[] => {
    if (!Array.isArray(s[zone])) throw new DnsApiError(`fake: no zone ${zone}`);
    return s[zone] as ProviderRec[];
  };
  return {
    list: (zone) => recs(load(), zone),
    create(zone, r) {
      const s = load();
      const id = String((s.next ?? 1000) + 1);
      s.next = Number(id);
      recs(s, zone).push({ id, ...r });
      save(s);
      return id;
    },
    update(zone, id, r) {
      const s = load();
      const l = recs(s, zone);
      const i = l.findIndex((x) => x.id === id);
      if (i < 0) throw new DnsApiError(`fake: no record ${id}`);
      l[i] = { id, ...r };
      save(s);
    },
    remove(zone, id) {
      const s = load();
      s[zone] = recs(s, zone).filter((x) => x.id !== id);
      save(s);
    },
  };
}

// The driver for a provider type, or null: that type's records stay by hand.
export function driverKind(type: string): "simply" | "cloudflare" | null {
  const t = type.toLowerCase().replace(/^dns_/, "");
  if (t === "simply") return "simply";
  if (t === "cloudflare" || t === "cf") return "cloudflare";
  return null;
}

// The API key out of a provider's credential fields.
export function simplyKey(fields: Record<string, string>): string | null {
  return fields.dns_simply_api_key || null;
}

// curl's config syntax for one quoted value.
export function curlQuote(v: string): string {
  return `"${v.replace(/\\/g, "\\\\").replace(/"/g, '\\"').replace(/\n/g, "\\n")}"`;
}

// The config curl reads on stdin: the key and the body never reach argv.
export function curlConfig(r: HttpReq): string {
  const lines = [`header = ${curlQuote(`Authorization: Bearer ${r.bearer}`)}`, `header = ${curlQuote("Accept: application/json")}`];
  if (r.body !== undefined) {
    lines.push(`header = ${curlQuote("Content-Type: application/json")}`);
    lines.push(`data-binary = ${curlQuote(r.body)}`);
  }
  return lines.join("\n") + "\n";
}

// curl's output with `-w '\n%{http_code}'`: the body, then the status.
export function parseCurlOut(out: string): HttpRes {
  const i = out.lastIndexOf("\n");
  const status = Number(out.slice(i + 1).trim());
  return { status: Number.isInteger(status) ? status : 0, body: i < 0 ? "" : out.slice(0, i) };
}
