# network:nat service

Provides destination-NAT (port-forward) rules on OPNsense so a module can
expose an internal service port on the firewall's WAN interface — or, for a
module a satellite relays, on that satellite's tunnel (see the mail scenario).

This is the foundation service for when a module needs a raw TCP
or UDP port reachable from the internet (e.g. SSH, not HTTP), it depends on
`network:nat` and declares the port mappings. The reverse-proxy service
(`network:proxy`) remains the right choice for HTTP(S) — use `network:nat`
only for non-HTTP ports.

Each rule is created as an **rdr-pass** rule on OPNsense (the port-forward's
"Filter rule association: Pass"): OPNsense translates the destination *and*
passes the traffic in a single atomic rule, so no separate WAN filter rule is
needed.

## How a module uses it

Add `network:nat` to `dependsOn` and declare the mappings under the
`network:nat` config block:

```jsonc
{
  "vmname": "forgejo",
  "zone0": "dmz",
  "dependsOn": [
    "cluster:vm",
    "network:rules",
    "network:dns",
    "network:proxy",   // web UI at https://forgejo.<domain>
    "network:nat"      // raw SSH on the WAN IP
  ],
  "config": {
    "network:nat": {
      "natRules": [
        { "externalPort": 2022, "internalPort": 22, "protocol": "TCP",
          "description": "SSH" }
      ]
    }
  }
}
```

With the above, connecting to `mydomain.org:2022` over SSH is forwarded to the
forgejo VM's port 22.

**A port forward reaches only a zone that accepts the internet** — one whose
`pinhole-allowed-from` lists `internet`, which the `dmz` does. A module in any other
zone has its forwards refused at install and update, and the message names the zone
change that would allow them. The one exception is the control plane
(`tappaas-cicd`), whose SSH an operator may expose as the way in.

### `natRules` fields

| Field          | Required | Default         | Description                                            |
|----------------|----------|-----------------|--------------------------------------------------------|
| `externalPort` | yes      | —               | Port exposed on the firewall WAN interface             |
| `internalPort` | no       | `externalPort`  | Service port on the target host                        |
| `protocol`     | no       | `TCP`           | `TCP`, `UDP`, or `TCP/UDP`                              |
| `description`  | no       | `<proto> <ext>` | Human label; combined with the module name for identity|

### Target resolution

All rules for a module forward to one internal target, resolved in order:

1. the module's `ip` field (a static reservation), otherwise
2. DNS lookup of `<vmname>.<zone0>.internal`.

If neither resolves, install fails with a clear error.

## A mail server: direct, or through a satellite

A mail module declares its ports once, in `natRules` (25, 465, 587, 993, 995), plus an
egress to the internet on TCP 25 (`network:rules`) for the mail it sends. Where the ports
arrive is the Site's choice, not the module's:

- **Direct** — the firewall's WAN address can do mail (port 25 open, reverse DNS set): the
  forwards are on the WAN as above, and outbound mail leaves by the default route.
- **Through a satellite** — the ISP blocks port 25 or gives no reverse DNS: a managed satellite
  with the `mail-relay` role names the module in its `mailRelay.modules`
  ([satellite/INSTALL.md](../../../satellite/INSTALL.md), ADR-010 §8.4.11). The forwards are
  then made on that satellite's tunnel interface (`SAT_<NAME>`), addressed to the tunnel's
  home end (`10.255.0.1`), instead of on the WAN. They are not rdr-pass: each has a filter
  rule of the same description passing only the module's port, with reply-to the tunnel's
  gateway (`SAT_<NAME>_GW`) — the clients keep their own addresses, so replies must go back
  through the satellite, not out of the WAN. `network:rules` routes the module's egress on TCP
  25 to that gateway; the satellite sends it on under its own address.

The module is the same in both: no listener or port changes. The satellite forwards exactly
the declared ports and reads them from here, so they are never restated.

**A relayed module never falls back to the WAN.** It is relayed when a satellite names it or
its `natVia` is `satellite` — which the satellite sets on the modules it names, and which stays
when the satellite goes. While no satellite tunnel is ready for it (none names it, the tunnel is
not wired yet, the satellite is being taken down) it is **held**: no port forwards at all, and
no outbound TCP 25 rule, with a warning; its install and update still succeed. To keep a module
off the WAN before any satellite exists, set `natVia` first:
`module-manager module modify <module> --set natVia=satellite`. To put a once-relayed module
on the WAN: `--set natVia=wan`. The satellite's update re-runs this service for the modules it
relays, or relayed.

## The same name inside the site (`natDomain`)

Port forwards serve clients outside. Inside the site there is no NAT reflection,
so a client that resolves the public name to the public address cannot use it.
A module names its public name in `natDomain`, and that name gets its own inside
DNS record pointing at the module's address:

```json
"config": {
  "network:nat": {
    "natDomain": "mail.example.org",
    "natRules": [ { "externalPort": 993, "protocol": "TCP", "description": "IMAPS" } ]
  }
}
```

- Inside clients then connect straight to the module, on the **internal** ports.
  With `externalPort` equal to `internalPort` (as for mail) the name works the
  same from everywhere, with the same certificate.
- The firewall must let them: the module declares those ports as `network:rules`
  ingress from each zone whose clients connect, as coturn does. The dmz accepts
  openings only from the zones its `pinhole-allowed-from` lists — by default
  `internet` and `home` — so a server zone such as `srvWork` cannot open into the
  dmz until the site adds it there (`network-manager modify dmz --set
  'pinhole-allowed-from=[...]'`).
- Every other name and record type of the domain (MX, TXT, SPF, DKIM, DMARC)
  is answered by public DNS, inside as outside, so the module can read its own
  records.
- The name must be one of its own: a name the module publishes through
  `network:proxy` points at the reverse proxy, and `natDomain` refuses it.

The record is written at install and update (also while the forwards are held),
moved when `natDomain` changes, and removed when it is unset, when the module
has no `natRules`, and at delete.

## Lifecycle

| Script               | Behaviour                                                                 |
|----------------------|--------------------------------------------------------------------------|
| `install-service.sh` | Creates a port-forward per `natRules` entry, applies once; the `natDomain` record. |
| `update-service.sh`  | Clean sweep: removes all `TAPPaaS: <module>` rules, recreates from config; reconciles the `natDomain` record.|
| `delete-service.sh`  | Removes all `TAPPaaS: <module>` port-forwards and the `natDomain` record. |
| `test-service.sh`    | Verifies each configured rule exists (deep mode also checks ports).       |

Rules are identified by a `TAPPaaS: <module> ...` description, so operations are
idempotent and cleanup is reliable even after the config changes.

When `firewallType` is `NONE` (no OPNsense deployed), every script prints the
rules to configure manually and exits successfully.

## Implementation

The scripts drive the `nat-manager` CLI (from the `opnsense-controller`
package), which wraps the OPNsense `firewall/d_nat` API via the
oxl-opnsense-client `raw` module. See
`src/foundation/tappaas-cicd/opnsense-controller/src/opnsense_controller/nat_manager.py`.

Port-forward and redirect rules, reconciled against OPNsense the same way
[`network:rules`](../rules/README.md) reconciles filter rules: the whole
set for this module is re-derived and anything no longer declared is removed.

<!-- BEGIN GENERATED FIELDS -- edit the manifest, not this block -->

## Fields

`network:nat` owns **3** declared field(s). Each table below carries the field's full definition and, where the service applies it, what a change to it does (in place, a restart, a rebuild).

### `natRules`

Destination-NAT (port-forward) mappings that expose an internal service port on the firewall's WAN interface. Each entry is compiled into an OPNsense rdr-pass rule (translate + allow in one rule). Use this for non-HTTP ports (e.g. SSH); use network:proxy for HTTP(S). All rules forward to this module's single target (its 'ip', or <vmname>.<zone0>.internal).

| Attribute | Value |
|---|---|
| Type | `array` |
| Default | *(none)* |
| Example | `[{"externalPort": 2022, "internalPort": 22, "protocol": "TCP", "description": "SSH"}]` |
| Required by | *(none)* |
| Used by | `network:nat` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**About the field.** Activated when network:nat is in dependsOn. Rules are created as rdr-pass on the WAN interface, so no separate network:rules ingress entry is needed for the forwarded port. A module a satellite relays (its mailRelay.modules names it, or natVia is satellite) has its forwards on that satellite's tunnel instead, each with a filter rule passing only the target port and replying through the tunnel; the satellite forwards exactly these ports from its public address. While no satellite tunnel is ready for it, it has none (natVia).

**Why this change class.** Each entry publishes an inside service on an outside address/port. A NAT change is a live firewall change: existing connections may reset, but no guest is rebooted, so it needs no disruption authorization.

### `natVia`

Where the module's port forwards arrive: wan (the default) — on the firewall's WAN address; satellite — only through a satellite with the mail-relay role that names the module (its tunnel), and never on the WAN: while no such satellite's tunnel is ready (none names the module, it is not wired yet, or it is being taken down) the module has no port forwards at all, and its outbound SMTP (an egress to the internet on TCP 25) no rule. The module's install and update go on either way.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `wan` |
| Allowed values | `wan` — On the WAN, unless a satellite relays the module<br>`satellite` — Through a relaying satellite only; held (no forwards) while none is ready |
| Example | `satellite` |
| Required by | *(none)* |
| Used by | `network:nat`, `network:rules` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**About the field.** A satellite sets it to satellite on the modules in its mailRelay.modules, and keeps it when the satellite goes: a module once relayed stays off the home line until the operator decides otherwise. Set it before declaring natRules to keep a module off the WAN from the start: module-manager module modify mailserver --set natVia=satellite. Back to the WAN: --set natVia=wan.

**Why this change class.** Moves or removes the module's port forwards and its outbound SMTP rule on the firewall; no guest is rebooted.

### `natDomain`

The public name clients use for the forwarded ports (e.g. mail.example.org). Inside the site it resolves to the module's own address, so the same name — and the certificate issued for it — works from inside and outside: an inside client connects straight to the module on the internal ports, without the port forward. Unset: the module's ports get no inside name from network:nat.

| Attribute | Value |
|---|---|
| Type | `string` |
| Example | `mail.example.org` |
| Required by | *(none)* |
| Used by | `network:nat` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**About the field.** Pick a name of its own: the name a module publishes through network:proxy points at the reverse proxy and is not given to the forwarded ports. Inside clients use the internal ports, so a forward whose externalPort differs from its internalPort is reached inside on the internalPort. The firewall must also let inside clients reach the module on those ports: the module declares them as network:rules ingress, for each zone that connects (the dmz accepts openings from the zones its pinhole-allowed-from lists; by default internet and home). Every other name and record type of the domain — MX, TXT, SPF, DKIM, DMARC — is answered by public DNS, inside as outside.

**Why this change class.** Adds, moves or removes one inside DNS record; nothing on the guest changes.

<!-- END GENERATED FIELDS -->
