# ca-manager

The site's certificate authorities and the certificates they issue ([ADR-043](../../../../../docs/ADR/ADR-043%20-%20Site%20Certificates.md)).

| | |
|---|---|
| Owns | `config/certificates.json` (each CA and certificate, never a key), `config/site-ca.pem` (the trust bundle) |
| Keys | `TAPPAAS_CA_DIR`, default `/home/tappaas/.tappaas-ca`, mode 700: `ca/<id>.key|pem`, `certs/<name>.key|pem` |
| Runs | `openssl`, on its PATH from its nix build |

## The CAs

| CA | id | May sign | Made by |
|---|---|---|---|
| Internal | `internal` | names under `internal` | `ca-manager init`, once, in the install |
| Domain | `domain-<domain>` | `<domain>` and its subdomains | `ca-manager domain add <domain>` |

Each is a self-signed root valid for 10 years, with a critical name constraint: a stolen key can
sign nothing outside its names. A domain an existing domain CA covers gets no CA of its own
(`test.my-org.tld` under `my-org.tld`); an unrelated domain gets a separate one.

## Verbs

```
ca-manager init [--check]
ca-manager domain add <domain> [--check]
ca-manager cert issue <name> --dns <n>[,<n>…] [--days D] [--check]
ca-manager cert renew [<name>] [--within <days>] [--force] [--check]
ca-manager cert remove <name> [--check]
ca-manager wildcard <environment> --domain <domain> [--check]
ca-manager cert deliver <name> --host <h> --dir <d> --as <file> --group <g> [--reload <unit>,…]
ca-manager provider add <name> --type <t> [--domain <d>,…] < credential
ca-manager provider list|for <domain>|remove <name>
ca-manager acme <environment> --domain <domain> [--staging] [--dns-sleep <s>]
ca-manager status [--json]
ca-manager validate
```

`cert issue` picks the one CA whose constraint covers every name; internal and domain names go in
separate certificates. Certificates last a year, and `cert renew` renews what expires within 60
days. `--days D` gives one a shorter life, which its record keeps: a renewal reissues it for as
long, once a third of it is left (a 30-day certificate with 10 days to go). Every certificate is
good for server and client authentication; `env-control-<environment>`'s 30-day client
certificate is how the foundation peer knows an Environment. `wildcard` serves an environment in `dnsMode: local`: its domain's CA (made if no CA covers the
domain), a wildcard for `*.<domain>` and `<domain>`, both put into the firewall's trust store
through `trust-manager` (the CA without its key), and the wildcard's refid written to
`config/cert-refids.json` for Caddy. `environment-manager reconcile` calls it. A renewed wildcard is
replaced in place on the firewall, so its refid stays, and Caddy is reloaded.

`provider add` records a DNS provider for ACME (D6): its credential on stdin as `dns_…=value`
lines, kept in the key dir (`providers/<name>.env`, mode 600), with only the fields' names in
`certificates.json`. A provider serves the domains it names and their subdomains, or any domain.
`acme` gets an environment's Let's Encrypt wildcard through its domain's provider, with
`acme-manager` on the firewall, and records the refid as `wildcard` does; os-acme-client renews
it. `acme-setup.sh` is a shim over these for one release, and migration 0029 makes an existing
`~/.acme-dns-credentials.txt` a provider.

`cert deliver` puts a certificate and its key on a guest (D5) as root through sudo, the key 0640
root:<group>, and records where; `cert renew` puts a renewed one there again and reloads the
units named. The mothership's pre-update runs `cert renew` on every update. Logging is the first
module to use it (#787).

`cert remove` forgets a certificate and its key, so no renewal makes it or delivers it again: an
Environment's client certificate goes this way with its foundation-manager. A certificate the
firewall serves is refused.

`validate` checks the record against the files: fingerprints, key modes, and that the bundle
holds exactly the recorded CAs.

## Experimental: public DNS records

```
ca-manager record converge --owner <o> [<name>…] [--check]
ca-manager record sync [--check]
ca-manager record list [--json]
ca-manager record adopt <name> --owner <o> [--check]
```

**Experimental:** these verbs' names, options and output may still change.

They keep the public A and AAAA records of published names at the DNS provider registered for
each name's domain (`provider add … --domain`), so a module in an environment with
`dnsMode: per-service` gets its public record when it is published and loses it when it goes.
`network:proxy` calls `record converge` for each module, and the network update calls
`record sync`.

- **Converge** makes an owner's records (the owner is a module) exactly the names given. Missing
  ones are created, a changed address is corrected, and the owner's records no longer named are
  removed. With no names, all of the owner's records go.
- **Addresses.** The A record gets `site.json` `network.publicIp` when that is an address, or else
  the IPv4 the firewall's WAN holds (the network update records it in
  `/var/lib/tappaas/wan-address.json`). The AAAA record exists only when the site runs IPv6: it
  gets the static WAN IPv6 address, or else the WAN's first global one. TTL 300. A WAN behind
  another router has no public address TAPPaaS knows, so no record is made.
- **Only its own records.** `config/public-dns.json` lists every record TAPPaaS made, with the
  provider's id, value and comment. At the provider each record carries the comment
  `TAPPaaS <site>: <module>`. A record is changed or removed only while the provider still holds
  it as listed. One changed by hand is left as it is, with a warning, and dropped from the list
  when its owner no longer wants it. A name that already has a record TAPPaaS did not make (A,
  AAAA or CNAME) is never written over, and no AAAA is added beside a hand-made A that points
  elsewhere (or the reverse). `record adopt` takes such a record into TAPPaaS's care,
  one name at a time.
- **Zones.** A name goes into the zone of the provider domain that holds it (`docs.lab.example.org`
  into `example.org` as `docs.lab`). A provider registered for any domain is never used for
  records.
- **No provider**, or a provider type without a driver: exit 3, and the records stay by hand.
  Drivers exist for: `dns_simply` (Simply.com) and `cloudflare` / `dns_cf` (Cloudflare, with an
  API token in `dns_cf_token`; records are always DNS-only, never proxied).
- **Dry run.** `--check` lists what would be created, changed, removed or left alone, and only
  reads from the provider.
- `record list` shows each owned record and its state at the provider: ok, missing, or changed by
  hand.

The key goes to the provider's API in curl's configuration on stdin, never in an argument or a
log.

## Not yet

From ADR-043's delivery list: `provider test` (against Let's Encrypt staging), `rotate`, and
in the CMDB report the `depends-on` relations of the routes and services a CA signed for, and
`escrowed` (empty until the key escrow takes the CA keys).

## CMDB

`report` sends each CA as a `certificate-authority` CI (ADR-043 D11): its key is its id and its
certificate's fingerprint, so a replaced CA is a new CI. It `runs-on` the mothership and a domain
CA `serves` every environment in its tree; what it issued rides on it. Every changing verb reports
its change the same way.

## Who calls it

- The mothership's install runs `init` before any guest but the firewall and itself is built, and
  its pre-update runs it again, so a site installed earlier gets its internal CA at its next update.
- `site-locale.sh` puts the bundle on every NixOS guest (`tappaas-site.nix`) and every Debian guest;
  the cluster update puts it on every node. Debian hosts get one file per CA under
  `/usr/local/share/ca-certificates/tappaas/`.
- `network:proxy` install, update and delete call `record converge` for the module's names under
  `dnsMode: per-service`; the network update calls `record sync` when TAPPaaS owns records.
- A bundle holding a CA ca-manager did not make is never overwritten: `init` refuses, and says how
  to take it over (`--replace-bundle`).

## Testing

`./test.sh`: the rules as unit tests (the public-record planning and the Simply and Cloudflare
drivers against recorded answers among them), then the CLI with real openssl and, for `record`, a provider kept in
a file (`TAPPAAS_DNS_FAKE`), in a temp config and key dir,
with openssl verifying every certificate it signs.
