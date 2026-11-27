# Dynamic public DNS for wildcard domains (#383) — design

**Status:** proposal, 2026-10-13. Not built: hrossen cannot test it (per-service certificates,
DNS at one.com without an API); the first site to build and test it on is one with a wildcard
domain at a DNS-API provider (makerfloss, or a test domain).

## Problem

A domain in `dnsMode: wildcard` has public `@` and `*` A records pointing at the WAN address,
written once. When the ISP changes the WAN address — a new lease, re-provisioning, a new edge
device — they keep pointing at the old one, and every published name of that domain is
unreachable from outside until someone corrects them by hand. Inbound IPv6 (ADR-030 D9, built)
adds the same problem for the AAAA record: a dynamic WAN's IPv6 address can change too.

## Decision (proposed)

**The firewall keeps the records current, with OPNsense's own dynamic-DNS client.**

- **Where:** `os-ddclient`, which TAPPaaS already installs on every firewall (#254). It runs on
  the firewall, reads the address **from the WAN interface** (no external "what is my IP"
  service), and updates on change and on a timer (`daemon_delay`).
- **What:** one ddclient account per wildcard domain, updating the domain's `@` and `*` records:
  A from the WAN's IPv4 address; AAAA from its IPv6 address when the site runs IPv6
  (`site.json` `ipv6`, and `allowipv6` on the client). The account is TAPPaaS's: named
  `TAPPaaS: <domain>`, so it is reconciled and removed like any other managed object.
- **Credentials:** the DNS-API credential the domain's wildcard certificate already uses
  (DNS-01, `acme-setup.sh`) — one provider, one token per domain. The providers both support:
  Cloudflare, Hetzner, INWX, Gandi, OVH, Porkbun, deSEC (dyndns2). A provider ddclient does not
  support keeps manual records, and the network update says so.
- **Who writes it:** a converge step in the network update (as `ipv6-manager` and
  `unbound-manager dnssec` are): for every environment domain in wildcard mode, the account
  exists and matches; for a domain that left wildcard mode, the account is removed.
- **Per-service domains** (HTTP-01) are unchanged: TAPPaaS writes no public records for them;
  the operator keeps A (and, with IPv6, AAAA) where the domain is hosted.

## What it does not do

- It does not make public records for names TAPPaaS does not publish.
- It does not move DNS hosting, or create zones: the domain's records must already be at a
  provider with an API.
- It does not change split horizon: inside the site, published names still answer the DMZ
  gateway (and its IPv6 address).

## Open points for the operator

1. **The credential's scope.** A DNS-01 token can usually edit TXT records only, or the whole
   zone; ddclient needs A/AAAA write. Either the operator issues a token with both, or a second
   token for ddclient — which is simpler to reason about, but another secret.
2. **Where the credential lives.** On the firewall (ddclient's config) — unavoidable for this
   design — versus only on the mothership today. Acceptable for a credential limited to the
   domain's records.
3. **IPv6 on a dynamic WAN.** With a dynamic WAN the AAAA follows the WAN's IPv6 address
   automatically; with a static one it never changes and the account is still harmless.

## Test plan (on a wildcard site)

1. Create the account through the converge step; check the provider shows `@` and `*` at the
   WAN addresses.
2. Change the record at the provider by hand to a wrong address; ddclient corrects it within
   `daemon_delay`.
3. Switch the domain to per-service; the account is removed, the records stay as they were.
4. With `ipv6: true`, the AAAA records appear and follow the WAN's IPv6 address.

---

# Per-service names: public records written by TAPPaaS — design

**Status:** accepted by the operator 2026-11-27, built (experimental verbs). First target: hrossen.dk at
Simply.com (provider `simply`, type `dns_simply`, registered on hrossen 2026-11-27). Second
driver: Cloudflare (type `cloudflare` / `dns_cf`), for zones hosted there.

## Problem

In `dnsMode: per-service` every published name needs its own public A (and, with IPv6, AAAA)
record before Caddy can get its certificate by HTTP-01. Today the operator makes it by hand at
the domain's DNS host, and removes it by hand when the module goes. Without it the name is not
published (no route, reachable only at its `.internal` name). hrossen has ~25 such names, all
made by hand.

## Decision (proposed)

**`ca-manager` writes the public records, through the domain's registered provider;
`network:proxy` asks for them.** The provider record and its credential already live in
`ca-manager` (one provider per domain, secret in the key dir), so no second credential store and
no second "which provider serves this domain" rule.

### Who writes, and when

- New verbs on `ca-manager`, **experimental**: their names, options and output may change
  without notice until the first sites have run them through a release. Their help says
  so, and they are listed under "Experimental" in the module's README.
  - `record converge --owner <owner> [<fqdn>…] [--check]` — make the owner's public records
    exactly these names: create what is missing, correct an address that changed, remove the
    owner's records not listed. An empty list removes all of the owner's records.
  - `record sync [--check]` — re-apply every owned record with the site's current addresses
    (for a WAN address change).
  - `record list [--json]` — owned records, with their state at the provider (ok, drifted,
    missing, changed by hand).
  - `record adopt <fqdn> --owner <owner>` — take an existing hand-made record into TAPPaaS's
    care (explicit, one name at a time; never automatic).
- `network:proxy` install and update call `record converge --owner "TAPPaaS: <module>"` with
  the module's names: `proxyDomain`, each `proxyRoutes` name, each `proxyAliases` entry. This
  happens **before** the existing public-record check, so a new module's name exists publicly
  by the time the check (against the authoritative servers) and Caddy's HTTP-01 run. The proxy
  waits up to 2 minutes for the authoritative servers to answer the new name (Simply.com publishes in batches: ~35 s for a new record, 1–2 minutes for a removal, seen 2026-11-27).
- `network:proxy` delete (and the "not published" withdrawal) calls `record converge` with no
  names: the module's records go.
- The network update calls `record sync` after it writes `wan-address.json`, so a dynamic WAN's
  new address reaches every owned record (the per-service counterpart of the ddclient design
  above).
- Only environments in `per-service` mode (or a module with `proxyTls: http01`). `wildcard` and
  `local` call nothing (the wildcard part above, and nothing public, respectively).

### API client

A small driver per provider type inside `ca-manager` (TypeScript, Node's `fetch`): list, create,
update, delete A/AAAA records in a zone. `dns_simply` first (Simply API v2,
`https://api.simply.com/2/my/products/<zone>/dns/records/`, Bearer key; labels relative to the
zone, `@` for the apex; records carry a comment). `cloudflare` second (API v4,
`https://api.cloudflare.com/client/v4`, Bearer API token; the zone id is looked up once per run
from the zone's name, records are full names, a flattened apex CNAME lists as CNAME, and every
record TAPPaaS writes is DNS-only (`proxied: false`), since TLS ends on the site). Other types
(Hetzner, deSEC) are one driver each, added when a site needs them.

Not chosen: **lexicon** has no Simply.com provider and would add Python to the mothership;
**acme.sh dnsapi scripts** only add and remove TXT records.

### Credential scope

The provider's existing credential. Simply keys are account-wide (no per-domain or record-type
scope), so the key could edit every domain in the account. Guard in code: a record is written
only in a zone the provider is registered for (`--domain`), and a provider registered for "any
domain" is refused for records. The zone is the provider domain that contains the name
(`tappaas.hrossen.dk` names go into the `hrossen.dk` zone as `docs.tappaas`).

Cloudflare tokens can be scoped: give the token Zone:DNS:Edit (and Zone:Read) for exactly the
zones the provider is registered for. A global API key is not used for records.

### Addresses, TTL

- A: `site.json` `network.publicIp` when it is an address; with `auto`, the WAN's IPv4 from
  `/var/lib/tappaas/wan-address.json`. A WAN behind another router (`private: true`) has no
  public address TAPPaaS knows: no record, an Info line.
- AAAA: only with `site.json` `ipv6: true`: `network.wan.ipv6.address` when static, else the
  first WAN IPv6 address in `wan-address.json`.
- TTL 300 (what hrossen's zone uses now; a WAN change is visible within 5 minutes).

### Aliases, www, apex

Each `proxyAliases` entry gets records like the primary, under the same rules: inside a zone of
the provider, and only where no record TAPPaaS does not own is in the way. The apex (`@`) and
`www` are aliases like any other: on hrossen the apex A and the `www` CNAME are hand-made, so
they are left alone and reported (`exists, not TAPPaaS's: leave as is, or adopt`).

### Ownership guard

TAPPaaS removes or changes only records it created or was told to adopt.

- The authority is a list in `config/public-dns.json`: per record, the name, type, zone, value,
  the provider's record id and the owner. Provider-independent, kept in config history.
- At providers with a comment field the record also carries `TAPPaaS <site>: <module>`, so the
  panel shows who made it.
- Before a change or removal the record at the provider must still match the list (same id,
  value and comment). A record changed by hand is left as it is, with a warning.
- A name that already has a record TAPPaaS does not own (any A, AAAA or CNAME) is never written
  over. Same value: reported as "hand-made, already right". Other value: a warning.
- A name with a hand-made record of the other family pointing elsewhere (an A to another host,
  no AAAA) gets no record of the missing family either: IPv4 and IPv6 clients would reach
  different hosts. Left, with a warning.
- Records of other types (MX, TXT, SRV, a CNAME at another name) are never changed or removed,
  so a mail domain's records stay exactly as they are.

### No provider, or a provider without a driver

`record converge` exits 3 and `network:proxy` goes on exactly as today. Its lines go to the debug
log: on a site with no provider every update of every module would otherwise repeat them. A name
that then has no public record gets the existing "not published" warning, which now also says to
make the record at the DNS host or to register the domain's provider. A provider API failure
(network, 401, 429) is a warning; the install goes on, and the public check decides published or
not, as today.

### Dry run

Every `record` verb takes `--check`: it lists create / update / remove / leave per record and
calls only the provider's read endpoint. `TAPPAAS_SIMULATE` makes the proxy's call a `--check`.

## What it does not do

- It creates no zones, and touches no record type other than A and AAAA (no MX, TXT, CNAME,
  CAA).
- It does not change the inside answers (split horizon stays the DMZ gateway).
- `network:nat`'s `natDomain` (coturn's `turn.<domain>`) can use the same verb later. Not in the
  first build.

## Test plan (hrossen, with the operator's go)

1. Unit tests: the Simply driver against a recorded fake API, `converge` planning (create,
   update, remove, hand-made in the way, changed by hand, foreign zone refused), address choice.
2. `record converge --check` for a throwaway name `pubdns-test-<date>.hrossen.dk`: plans one A
   and one AAAA.
3. Real converge: Simply's servers answer the A and AAAA; `record list` shows ok.
4. Change the A at Simply by hand: converge refuses to touch it, warns.
5. Teardown: `record converge --owner <test owner>` with no names. Leftover check: no record
   for the test name at Simply, nothing for the owner in `config/public-dns.json`. Every other
   hrossen.dk record count and value unchanged (before/after list diff).
6. Then one real module (a small one) through `network:proxy` update, with the same teardown.
