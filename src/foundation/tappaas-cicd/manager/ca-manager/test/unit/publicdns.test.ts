// publicdns.test.ts — public records for published names, offline: which
// address, which zone, what a converge does, and the Simply driver against
// recorded answers.

import { Addresses, OwnedRec, ProviderRec, describe, plan, siteAddresses, zoneFor, commentFor } from "../../src/publicdns";
import { DnsApiError, HttpReq, curlConfig, driverKind, labelIn, nameOf, parseCurlOut, simplyDriver } from "../../src/dnsdriver";
import { ProviderRecord } from "../../src/ca";

let passed = 0;
let failed = 0;
function check(cond: boolean, msg: string): void {
  if (cond) {
    passed++;
    console.log(`  ok: ${msg}`);
  } else {
    failed++;
    console.log(`  FAIL: ${msg}`);
  }
}

// ── addresses ────────────────────────────────────────────────────────
const wan = { ipv4: "80.248.138.190", prefix: 24, ipv6: ["fe80::1", "2a13:e740:292:978c::2"], private: false };
let a = siteAddresses({ network: { publicIp: "auto" }, ipv6: false }, wan);
check(a.A === "80.248.138.190" && a.AAAA === null && a.unknown.length === 0, "auto: the WAN's IPv4; no IPv6 on a site without it");
a = siteAddresses({ network: { publicIp: "auto" }, ipv6: true }, wan);
check(a.AAAA === "2a13:e740:292:978c::2", "a dynamic WAN: its first global IPv6, never link-local");
a = siteAddresses({ network: { publicIp: "auto", wan: { ipv6: { mode: "static", address: "2A13:E740:292:978C::2/64" } } }, ipv6: true }, null);
check(a.AAAA === "2a13:e740:292:978c::2" && a.A === null && a.unknown.includes("A"), "a static WAN IPv6 without a WAN record: AAAA known, A unknown");
a = siteAddresses({ network: { publicIp: "203.0.113.9" } }, wan);
check(a.A === "203.0.113.9", "publicIp set: it wins over the WAN");
a = siteAddresses({ network: { publicIp: "192.168.1.5" } }, wan);
check(a.A === null && a.why[0].includes("not a public"), "a private publicIp is refused");
a = siteAddresses({ network: { publicIp: "auto" } }, { ...wan, private: true });
check(a.A === null && a.why[0].includes("behind another router"), "a WAN behind another router: no address");
a = siteAddresses({ network: {} , ipv6: true }, { ipv4: "100.64.1.2", ipv6: [] });
check(a.A === null && a.AAAA === null && a.unknown.join() === "A,AAAA", "CGNAT and no IPv6: both unknown");

// ── zones ────────────────────────────────────────────────────────────
const providers: Record<string, ProviderRecord> = {
  simply: { type: "dns_simply", domains: ["hrossen.dk"], keys: [], added: "" },
  sub: { type: "dns_simply", domains: ["lab.hrossen.dk"], keys: [], added: "" },
  any: { type: "dns_cf", domains: [], keys: [], added: "" },
};
check(zoneFor(providers, "docs.tappaas.hrossen.dk")?.zone === "hrossen.dk", "a deeper name goes in its domain's zone");
check(zoneFor(providers, "x.lab.hrossen.dk")?.provider === "sub", "the longest provider domain wins");
check(zoneFor(providers, "hrossen.dk")?.zone === "hrossen.dk", "the apex is in its zone");
check(zoneFor(providers, "example.org") === null, "a provider for any domain is never used for records");
check(zoneFor(providers, "nothrossen.dk") === null, "a look-alike domain is not in the zone");

// ── the plan ─────────────────────────────────────────────────────────
const addr: Addresses = { A: "80.248.138.190", AAAA: "2a13:e740:292:978c::2", why: [], unknown: [] };
const zone = "hrossen.dk";
const c = commentFor("rossen", "vaultwarden");
const rec = (id: string, name: string, type: string, data: string, comment: string | null = null, ttl = 300): ProviderRec => ({ id, name, type, data, ttl, comment });
const own = (id: string, name: string, type: "A" | "AAAA", data: string, owner = "vaultwarden", comment: string | null = c): OwnedRec =>
  ({ name, type, zone, provider: "simply", id, data, comment, owner, since: "" });
const run = (names: string[], owned: OwnedRec[], held: ProviderRec[], ad = addr, owner = "vaultwarden") =>
  plan({ owner, names, addr: ad, owned, held: () => held, zoneOf: (n) => zoneFor(providers, n), site: "rossen" });
const kinds = (xs: { kind: string }[]) => xs.map((x) => x.kind).join(",");

let p = run(["vw.hrossen.dk"], [], [rec("1", "hrossen.dk", "A", "80.248.138.190")]);
check(kinds(p) === "create,create", "a new name: A and AAAA created");
check(p[0].kind === "create" && p[0].comment === "TAPPaaS rossen: vaultwarden" && p[0].zone === zone, "…in the zone, with the TAPPaaS comment");

p = run(["VW.hrossen.dk."], [own("5", "vw.hrossen.dk", "A", "80.248.138.190"), own("6", "vw.hrossen.dk", "AAAA", "2a13:e740:292:978c::2")],
  [rec("5", "vw.hrossen.dk", "A", "80.248.138.190", c), rec("6", "vw.hrossen.dk", "AAAA", "2a13:e740:292:978c::2", c)]);
check(kinds(p) === "ok,ok", "owned and right: nothing to do (case and trailing dot ignored)");

p = run(["vw.hrossen.dk"], [own("5", "vw.hrossen.dk", "A", "80.248.138.190")], [rec("5", "vw.hrossen.dk", "A", "80.248.138.190", c)],
  { ...addr, A: "198.51.100.7" });
check(p[0].kind === "update" && p[0].data === "198.51.100.7", "the WAN moved: the owned record follows");

p = run(["vw.hrossen.dk"], [own("5", "vw.hrossen.dk", "A", "80.248.138.190")], [rec("5", "vw.hrossen.dk", "A", "1.2.3.4", c)]);
check(p[0].kind === "leave" && p[0].warn && p[0].why.includes("changed by hand"), "changed by hand at the provider: left, warned");

p = run(["vw.hrossen.dk"], [own("5", "vw.hrossen.dk", "A", "80.248.138.190")], [rec("5", "vw.hrossen.dk", "A", "80.248.138.190", "mine")]);
check(p[0].kind === "leave" && p[0].why.includes("comment"), "its comment changed at the provider: left");

p = run(["vw.hrossen.dk"], [own("5", "vw.hrossen.dk", "A", "80.248.138.190")], []);
check(p[0].kind === "create", "an owned record gone at the provider is made again");

p = run(["console.hrossen.dk"], [], [rec("9", "console.hrossen.dk", "A", "80.248.138.190"), rec("10", "console.hrossen.dk", "AAAA", "2a13::1")]);
check(p[0].kind === "leave" && !p[0].warn && p[0].why.includes("already right"), "hand-made with the same address: left, quietly");
check(p[1].kind === "leave" && p[1].warn, "hand-made with another address: left, warned");

p = run(["www.hrossen.dk"], [], [rec("11", "www.hrossen.dk", "CNAME", "hrossen.dk")]);
check(kinds(p) === "leave,leave" && p.every((x) => x.kind === "leave" && x.why.includes("CNAME")), "a hand-made CNAME blocks A and AAAA");

p = run(["hrossen.dk"], [], [rec("1", "hrossen.dk", "A", "80.248.138.190"), rec("2", "hrossen.dk", "MX", "aspmx.l.google.com")]);
check(p[0].kind === "leave" && p[1].kind === "create", "the apex: its hand-made A stays; an AAAA is added beside it");

p = run(["vw.hrossen.dk"], [own("5", "vw.hrossen.dk", "A", "80.248.138.190", "nextcloud")], []);
check(p[0].kind === "leave" && p[0].why.includes("nextcloud"), "a name another module owns: left");

p = run(["vw.example.org"], [], []);
check(kinds(p) === "leave,leave" && p[0].kind === "leave" && !p[0].warn && p[0].why.includes("no DNS provider"), "no provider for the domain: by hand, no warning");

const gone = [own("5", "vw.hrossen.dk", "A", "80.248.138.190"), own("6", "vw.hrossen.dk", "AAAA", "2a13:e740:292:978c::2"), own("7", "nc.hrossen.dk", "A", "80.248.138.190", "nextcloud")];
const heldAll = [rec("5", "vw.hrossen.dk", "A", "80.248.138.190", c), rec("6", "vw.hrossen.dk", "AAAA", "2a99::1", c), rec("7", "nc.hrossen.dk", "A", "80.248.138.190", "x")];
p = run([], gone, heldAll);
check(kinds(p) === "remove,forget", "no names: the owner's records go; one changed by hand is forgotten, not deleted");
check(!p.some((x) => x.kind === "remove" && x.owned.owner === "nextcloud"), "…another owner's records are never touched");

p = run(["vw.hrossen.dk"], [own("6", "vw.hrossen.dk", "AAAA", "2a13:e740:292:978c::2")], [rec("6", "vw.hrossen.dk", "AAAA", "2a13:e740:292:978c::2", c)],
  { A: "80.248.138.190", AAAA: null, why: [], unknown: [] });
check(p.some((x) => x.kind === "remove" && x.owned.type === "AAAA"), "the site turned IPv6 off: the AAAA goes");

p = run(["vw.hrossen.dk"], [own("6", "vw.hrossen.dk", "AAAA", "2a13:e740:292:978c::2")], [rec("6", "vw.hrossen.dk", "AAAA", "2a13:e740:292:978c::2", c)],
  { A: "80.248.138.190", AAAA: null, why: [], unknown: ["AAAA"] });
check(!p.some((x) => x.kind === "remove"), "an IPv6 address not known right now: the AAAA is kept");

p = run(["vw.hrossen.dk"], [own("5", "vw.hrossen.dk", "A", "80.248.138.190")], [rec("5", "vw.hrossen.dk", "A", "80.248.138.190", c, 3600)], { ...addr, AAAA: null });
check(p[0].kind === "update", "a TTL changed at the provider is put back");
check(describe(p[0]).startsWith("update vw.hrossen.dk A"), "describe names the action");

// ── the Simply driver ────────────────────────────────────────────────
const seen: HttpReq[] = [];
const answers: Array<{ status: number; body: string }> = [];
const http = (r: HttpReq) => {
  seen.push(r);
  return answers.shift() ?? { status: 500, body: "" };
};
const d = simplyDriver("KEY123", http, "https://api.test/2");
answers.push({ status: 200, body: JSON.stringify({ records: [
  { record_id: 1, name: "@", ttl: 300, data: "80.248.138.190", type: "A", priority: null, comment: null },
  { record_id: 2, name: "docs.tappaas", ttl: 300, data: "80.248.138.190", type: "A", priority: null, comment: "TAPPaaS rossen: docs" },
] }) });
const l = d.list("hrossen.dk");
check(seen[0].method === "GET" && seen[0].url === "https://api.test/2/my/products/hrossen.dk/dns/records/" && seen[0].bearer === "KEY123", "list: GET the zone's records with the key");
check(l[0].name === "hrossen.dk" && l[1].name === "docs.tappaas.hrossen.dk" && l[1].id === "2" && l[1].comment === "TAPPaaS rossen: docs", "list: labels become full names, @ the apex");

answers.push({ status: 200, body: JSON.stringify({ record: { id: 77 } }) });
const id = d.create("hrossen.dk", { name: "pubdns-test.hrossen.dk", type: "A", data: "80.248.138.190", ttl: 300, comment: "TAPPaaS rossen: t" });
const body = JSON.parse(seen[1].body ?? "{}");
check(id === "77" && seen[1].method === "POST", "create: POST, the id from record.id");
check(body.name === "pubdns-test" && body.ttl === 300 && body.comment === "TAPPaaS rossen: t" && body.priority === null, "create: a relative label, TTL and comment");

answers.push({ status: 200, body: "{}" });
d.update("hrossen.dk", "77", { name: "hrossen.dk", type: "AAAA", data: "2a13::2", ttl: 300, comment: null });
check(seen[2].method === "PUT" && seen[2].url.endsWith("/dns/records/77/") && JSON.parse(seen[2].body!).name === "@", "update: PUT the whole record, @ for the apex");

answers.push({ status: 200, body: "{}" });
d.remove("hrossen.dk", "77");
check(seen[3].method === "DELETE" && seen[3].url.endsWith("/dns/records/77/") && seen[3].body === undefined, "remove: DELETE by id");

answers.push({ status: 401, body: JSON.stringify({ error: "Invalid account authorization" }) });
let msg = "";
try {
  d.list("hrossen.dk");
} catch (e) {
  msg = e instanceof DnsApiError ? e.message : "";
}
check(msg.includes("401") && msg.includes("refused") && !msg.includes("KEY123"), "a refused key is a clear error, without the key");

let thrown = false;
try {
  labelIn("other.org", "hrossen.dk");
} catch {
  thrown = true;
}
check(thrown, "a name outside the zone is refused before any call");
check(nameOf("www.hrossen.dk.", "hrossen.dk") === "www.hrossen.dk" && nameOf("", "hrossen.dk") === "hrossen.dk", "a full name or an empty label are understood");
check(driverKind("dns_simply") === "simply" && driverKind("simply") === "simply" && driverKind("dns_cf") === null, "only Simply has a driver so far");

// ── curl plumbing ────────────────────────────────────────────────────
const cfg = curlConfig({ method: "POST", url: "u", bearer: 'k"\\y', body: '{"a":"b\\"c"}' });
check(cfg.includes('header = "Authorization: Bearer k\\"\\\\y"'), "the key is quoted for curl's config");
check(cfg.includes('data-binary = "{\\"a\\":\\"b\\\\\\"c\\"}"'), "the body is quoted for curl's config");
check(!curlConfig({ method: "GET", url: "u", bearer: "k" }).includes("data-binary"), "a GET carries no body");
const out = parseCurlOut('{"records":[]}\n200');
check(out.status === 200 && out.body === '{"records":[]}', "curl's output: body, then status");
check(parseCurlOut("\n000").status === 0, "no answer: status 0");

console.log(`publicdns: ${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
