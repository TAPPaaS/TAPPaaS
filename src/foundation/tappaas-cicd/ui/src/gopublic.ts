// gopublic.ts — what Day 1's "Go public with the wildcard" checks before its
// Apply (GET /setup/public): the DNS provider the certificate is got through
// (ca-manager provider list: one for the domain, or one for any domain, and a
// type the firewall knows), and what public DNS answers for the domain's names
// against the firewall's WAN address. Pure but for the loader at the end, which
// is given the runner and the resolver (public resolvers on the mothership; the
// fixtures' answers in fixture mode).

import { promises as dnsp } from "dns";
import { WanAddress } from "../../lib/ts/src/wan-address";
import { acmeProvider, providerTypeProblem } from "../../lib/ts/src/acme-providers";
import { Runner } from "./run";

export interface ProviderRow {
  type: string;
  domains: string[];
  keys: string[];
}

export interface GoPublicProvider {
  name: string;
  type: string;
  label: string | null; // the friendly name, for a type the list knows
  keys: string[];
  problem: string | null; // the type cannot be used (a typo saved before the check)
}

export interface NameAnswer {
  name: string;
  probe: boolean; // a name nothing uses: answered only through a * record
  a: string[] | null; // null: the lookup failed (not: no record)
  aaaa: string[] | null;
  state: "ok" | "elsewhere" | "missing" | "unknown";
}

export interface GoPublicRead {
  env: string | null;
  domain: string | null;
  dnsMode: string | null;
  provider: GoPublicProvider | null;
  providerError: string | null; // ca-manager provider list could not be read
  wan: { ipv4: string | null; ipv6: string | null; why: string | null };
  names: NameAnswer[];
  dns: "ok" | "partly" | "elsewhere" | "missing" | "unknown";
}

// The name that only a * record answers.
export const PROBE_LABEL = "tappaas-check";

function within(name: string, tree: string): boolean {
  return name === tree || name.endsWith(`.${tree}`);
}

// The provider ca-manager would use for the domain (ca.ts providerFor): one
// that names it, else one for any domain.
export function providerForDomain(rows: Record<string, ProviderRow>, domain: string): GoPublicProvider | null {
  const ps = Object.entries(rows);
  const hit = ps.find(([, p]) => (p.domains ?? []).some((d) => within(domain, d))) ?? ps.find(([, p]) => !(p.domains ?? []).length);
  if (!hit) return null;
  const [name, p] = hit;
  return { name, type: p.type, label: acmeProvider(p.type)?.label ?? null, keys: p.keys ?? [], problem: providerTypeProblem(p.type) };
}

const PRIVATE4 = /^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)/;

// The address the internet reaches the firewall at: site.json network.publicIp
// when it names one, else what the WAN held at the last network update.
export function wanOf(site: Record<string, unknown> | null, wan: WanAddress | null): GoPublicRead["wan"] {
  const net = (site?.network ?? {}) as Record<string, unknown>;
  const pub = typeof net.publicIp === "string" ? net.publicIp.trim() : "";
  const v6 = site?.ipv6 === true ? (wan?.ipv6 ?? []).find((a) => /^[23]/.test(a))?.toLowerCase() ?? null : null;
  if (pub && pub !== "auto") return { ipv4: pub, ipv6: v6, why: null };
  if (!wan) return { ipv4: null, ipv6: v6, why: "the firewall's WAN address is not recorded yet: the network update records it" };
  if (wan.private === true || (wan.ipv4 && PRIVATE4.test(wan.ipv4))) return { ipv4: null, ipv6: v6, why: "the firewall's WAN is behind another router: its public address is that router's" };
  return { ipv4: wan.ipv4 ?? null, ipv6: v6, why: wan.ipv4 ? null : "the firewall's WAN holds no IPv4 address" };
}

export function judgeName(name: string, probe: boolean, a: string[] | null, aaaa: string[] | null, wan: GoPublicRead["wan"]): NameAnswer {
  let state: NameAnswer["state"];
  if (a === null && aaaa === null) state = "unknown";
  else if (!(a ?? []).length && !(aaaa ?? []).length) state = "missing";
  else if ((wan.ipv4 && (a ?? []).includes(wan.ipv4)) || (wan.ipv6 && (aaaa ?? []).map((x) => x.toLowerCase()).includes(wan.ipv6))) state = "ok";
  else if (!wan.ipv4 && !wan.ipv6) state = "unknown";
  else state = "elsewhere";
  return { name, probe, a, aaaa, state };
}

// One word for all the names: every one at the firewall, some, none
// (elsewhere / missing), or not known.
export function dnsVerdict(names: NameAnswer[]): GoPublicRead["dns"] {
  if (!names.length) return "unknown";
  const ok = names.filter((n) => n.state === "ok").length;
  if (ok === names.length) return "ok";
  if (ok > 0) return "partly";
  if (names.some((n) => n.state === "elsewhere")) return "elsewhere";
  if (names.every((n) => n.state === "missing")) return "missing";
  return "unknown";
}

export type Resolve = (name: string, type: "A" | "AAAA") => Promise<string[] | null>;

export interface GoPublicInput {
  env: string | null;
  domain: string | null;
  dnsMode: string | null;
  names: string[]; // the environment's own names under the domain
  site: Record<string, unknown> | null;
  wan: WanAddress | null;
}

// resolve null: the provider only, no names asked (dns "unknown").
export async function loadGoPublic(i: GoPublicInput, run: Runner, resolve: Resolve | null): Promise<GoPublicRead> {
  const wan = wanOf(i.site, i.wan);
  let provider: GoPublicProvider | null = null;
  let providerError: string | null = null;
  if (i.domain) {
    const r = await run("ca-manager", ["provider", "list", "--json"], 30_000);
    if (!r.ran || r.rc !== 0) providerError = (r.stderr || r.stdout).trim().split("\n").pop() || `exit ${r.rc}`;
    else {
      try {
        provider = providerForDomain(JSON.parse(r.stdout || "{}") as Record<string, ProviderRow>, i.domain);
      } catch {
        providerError = "ca-manager provider list: not JSON";
      }
    }
  }
  const asked = i.domain && resolve ? [`${PROBE_LABEL}.${i.domain}`, ...i.names.filter((n) => within(n, i.domain as string)).slice(0, 8)] : [];
  const names = await Promise.all(asked.map(async (n, k) => {
    const [a, aaaa] = await Promise.all([resolve!(n, "A"), resolve!(n, "AAAA")]);
    return judgeName(n, k === 0, a, aaaa, wan);
  }));
  return { env: i.env, domain: i.domain, dnsMode: i.dnsMode, provider, providerError, wan, names, dns: dnsVerdict(names) };
}

// The mothership's resolver for the check: public resolvers, never the site's
// own Unbound (which answers the inside names with inside addresses).
export function publicResolver(servers = ["1.1.1.1", "9.9.9.9"]): Resolve {
  const r = new dnsp.Resolver({ timeout: 3000, tries: 2 });
  r.setServers(servers);
  return async (name, type) => {
    try {
      return type === "A" ? await r.resolve4(name) : await r.resolve6(name);
    } catch (e) {
      const code = (e as { code?: string }).code;
      return code === "ENODATA" || code === "ENOTFOUND" || code === "NXDOMAIN" ? [] : null;
    }
  };
}
