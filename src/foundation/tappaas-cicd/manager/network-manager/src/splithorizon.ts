// ── split-horizon target resolution (ADR-021 D5) ──────────────────────
//
// THE single place that answers "what address does a published name resolve to
// on the inside?". Before this existed the rule was transcribed into three
// writers — network:proxy's update-service.sh, acme-setup.sh, and
// environment-manager's clients.ts — which each derived it from a different
// zone and disagreed on a live site (#577). Every writer now calls
// `network-manager split-horizon-target <domain>` instead of re-deriving it.
//
// The rule itself is ADR-021 D2 and is deliberately trivial: the answer is the
// DMZ zone's gateway, for every caller, always. Authorization is not encoded in
// the address — Caddy's access list and the Authentik identity gate decide who
// may use a service, and the firewall's caddy-reach rule (D3) decides who can
// reach Caddy at all.
//
// The resolver also owns the R3 question — is this name published? — so that
// too is answered once. A name with no public DNS record cannot get an ACME
// certificate, so there is nothing for Caddy to serve and no split-horizon
// record to write. That is a supported configuration, not an error, and it must
// be reported as its own state rather than as a failed lookup.

import { existsSync, readdirSync, readFileSync } from "fs";
import { join } from "path";
import { spawnSync } from "child_process";
import type { Zone, ZonesDoc } from "./types";

export const DMZ_ZONE = "dmz";

export type SplitHorizonTarget =
  | { status: "ok"; ip: string; zone: string }
  // The name resolves nowhere public: no cert, no Caddy handler, no record.
  | { status: "unpublished"; domain: string; reason: string }
  // The site cannot express a split-horizon answer at all.
  | { status: "error"; reason: string };

// First host address of a CIDR — the zone's gateway, where OPNsense (and
// therefore os-caddy) listens. Mirrors zone_manager.py's `gateway_ip`.
export function gatewayIpOf(cidr: string | undefined): string | undefined {
  if (!cidr) return undefined;
  const [addr, bits] = cidr.split("/");
  if (!addr || !bits) return undefined;
  const octets = addr.split(".").map((o) => Number(o));
  if (octets.length !== 4 || octets.some((o) => !Number.isInteger(o) || o < 0 || o > 255)) {
    return undefined;
  }
  const prefix = Number(bits);
  if (!Number.isInteger(prefix) || prefix < 0 || prefix > 32) return undefined;
  const asInt = ((octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]) >>> 0;
  const mask = prefix === 0 ? 0 : (0xffffffff << (32 - prefix)) >>> 0;
  const network = (asInt & mask) >>> 0;
  const gw = (network + 1) >>> 0;
  return [(gw >>> 24) & 255, (gw >>> 16) & 255, (gw >>> 8) & 255, gw & 255].join(".");
}

// A name under an environment that holds its own wildcard certificate needs no
// public record: the certificate is there and the site's resolver answers the
// name, so the proxy serves it. That is what lets a site with no public DNS
// publish its services to the admin VPN and its own zones.
export function coveredBySiteWildcard(envDir: string, domain: string): boolean {
  if (!existsSync(envDir)) return false;
  const name = domain.toLowerCase();
  return readdirSync(envDir)
    .filter((f) => f.endsWith(".json"))
    .some((f) => {
      try {
        const d = (JSON.parse(readFileSync(join(envDir, f), "utf8")) as { domains?: { primary?: string; dnsMode?: string } }).domains;
        const primary = d?.primary?.toLowerCase();
        return (d?.dnsMode === "wildcard" || d?.dnsMode === "local") && !!primary && (name === primary || name.endsWith(`.${primary}`));
      } catch {
        return false;
      }
    });
}

// The pure core (ADR-021 Testing: "the resolver as a pure function"). Whether
// the name is published is an INPUT here, so the decision is testable without
// touching the network; the CLI supplies it from a public DNS lookup.
export function resolveSplitHorizonTarget(
  doc: ZonesDoc,
  domain: string,
  published: boolean,
): SplitHorizonTarget {
  if (!published) {
    return {
      status: "unpublished",
      domain,
      reason:
        `no public DNS record for '${domain}' — ACME cannot issue for a name ` +
        `that does not resolve publicly, so there is no certificate and nothing ` +
        `for Caddy to serve`,
    };
  }
  const dmz: Zone | undefined = doc.zones.get(DMZ_ZONE);
  if (!dmz) {
    return {
      status: "error",
      reason:
        `no '${DMZ_ZONE}' zone in zones.json — the split-horizon answer is the ` +
        `DMZ gateway, so a site without one cannot publish a name ` +
        `internally at all`,
    };
  }
  const ip = gatewayIpOf(dmz.ip);
  if (!ip) {
    return {
      status: "error",
      reason: `zone '${DMZ_ZONE}' has no usable 'ip' (got ${JSON.stringify(dmz.ip)})`,
    };
  }
  return { status: "ok", ip, zone: DMZ_ZONE };
}

// ── the I/O half, kept separate so the rule above stays pure ──────────
// Never asks the site's Unbound whether the name exists: Unbound holds the
// split-horizon override itself, so it would answer "yes" for every name we
// already wrote a record for — the test would confirm its own past output.
//
// The zone's AUTHORITATIVE nameservers are asked first, and when one answers
// its answer is the verdict. A public resolver keeps a negative answer for the
// zone's SOA minimum, so a record created minutes after an earlier lookup read
// as absent there — and the install that had looked first rolled back. The
// zone is the first of the name's labels, walking up, that has NS records
// (biz.tappaas.example.org → tappaas.example.org → example.org): the parent
// label is not a zone in general. The public resolvers are the fallback for
// when no authoritative server answers.
export const PUBLIC_RESOLVERS = ["1.1.1.1", "9.9.9.9"];

// The names to ask for NS records, nearest first: the domain itself, then each
// parent with at least two labels (never a bare TLD).
export function zoneCandidates(domain: string): string[] {
  const labels = domain.replace(/\.$/, "").split(".").filter((l) => l !== "");
  const out: string[] = [];
  for (let i = 0; i + 1 < labels.length; i++) out.push(labels.slice(i).join("."));
  return out;
}

// Synchronous form, for the CLI. `run()` is sync by design (every other verb
// is), so rather than make the whole entry point async for one DNS lookup we
// re-enter node for it. A non-zero exit (including a crash or a timeout kill)
// reads as "not publicly resolvable", which is the safe direction: it degrades
// to UNPUBLISHED and skips publishing rather than writing a record for a name
// that cannot hold a certificate.
export function isPubliclyResolvableSync(
  domain: string,
  timeoutMs = 5000,
  servers: string[] = PUBLIC_RESOLVERS,
): boolean {
  const name = domain.replace(/\.$/, "");
  const script = `
const P = require('dns').promises;
const T = ${timeoutMs}, PUB = ${JSON.stringify(servers)}, D = ${JSON.stringify(name)};
const ZONES = ${JSON.stringify(zoneCandidates(name))};
const mk = (s) => { const r = new P.Resolver({ timeout: T, tries: 1 }); if (s) r.setServers(s); return r; };
const DEFINITE_NO = new Set(['ENODATA', 'ENOTFOUND']);
(async () => {
  const lookups = [mk(null), mk(PUB)];
  let ns = [];
  for (const z of ZONES) {
    for (const r of lookups) { try { ns = await r.resolveNs(z); } catch (e) { ns = []; } if (ns.length) break; }
    if (ns.length) break;
  }
  const ips = [];
  for (const n of ns) for (const r of lookups) { try { ips.push(...await r.resolve4(n)); break; } catch (e) {} }
  for (const ip of ips) {
    try { const a = await mk([ip]).resolve4(D); process.exit(a.length > 0 ? 0 : 1); }
    catch (e) { if (DEFINITE_NO.has(e.code)) process.exit(1); }
  }
  try { const a = await mk(PUB).resolve4(D); process.exit(a.length > 0 ? 0 : 1); }
  catch (e) { process.exit(1); }
})().catch(() => process.exit(1));
`;
  // Bounded: a resolver that never answers must not hang the CLI.
  const r = spawnSync(process.execPath, ["-e", script], {
    stdio: "pipe",
    timeout: timeoutMs * 12,
  });
  return r.status === 0;
}
