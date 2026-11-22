# ADR-010: VPS Satellite for Reverse Proxy and Backup

**Status:** **Accepted — implemented (Debian variant).** `reverse-proxy` and `admin-vpn` are live-validated (reference VPS `37.27.5.237`; makerfloss); the `backup` role is implemented (official PBS on Debian, pull model) with the full pull round-trip pending a live home-PBS test. Two *decided* designs below were reversed during implementation — see the banner and §3.4/§5/§7.3.
**Date:** 2026-06-29
**Deciders:** @LarsRossen
**Refined by:** [ADR-022e](<ADR-022e - Module Scope.md>) (`scope` replaces `tier`) · [ADR-022f](<ADR-022f - Kind Values and Operating System.md>) (`kind: machine`, OS facet) · [ADR-022g](<ADR-022g - Management.md>) (`management`; *external* means outside the Administrative Domain) — see §8
**Related:** [network/DESIGN.md](../../src/foundation/network/DESIGN.md) ("can function with no public IPv4"); [netbird-setup.md](../../src/foundation/firewall/docs/netbird-setup.md) (current remote-access overlay); [ADR-005](ADR-005-variant-domain-architecture.md) (variant/domain + split-horizon DNS, Caddy-on-OPNsense); [backup/README.md](../../src/foundation/backup/README.md) (PBS multi-source pull/push, #227); [ADR-012](ADR-012-backup-enhancement.md) (`backup` module: install-resolved placement states, an externally-managed PBS consumed by URL, subset/retention — consumes this satellite as a pull target, or as the `external` PBS a site with no local datastore pushes to); _TBD — open issue for satellite_
**Changelog:** 2026-11-22 — §8.4.11 amended after the live test (#954–#960): a relayed module never falls back to the WAN (`natVia`, held while no tunnel is ready; decommission holds instead of moving to the WAN); MSS clamped on the satellite's forward path; the satellite waits for its gateway before forwards name it; the InterfaceAssign patch checked before wiring; a failed install undoes its OPNsense wiring; decommission works without a config. 2026-11-21 — `mail-relay` role built (#953, §8.4.11): a managed satellite forwards the relayed modules' `natRules` ports home, routed without source NAT (OPNsense takes them on the tunnel's own interface, reply-to its gateway), and carries their outbound SMTP (policy route, outbound NAT on the tunnel, masquerade on the satellite); refused on a vault; §4.3 and §4.4.2 updated. 2026-10-20 — `sshPort` built (#762, §8.4.10): an allow-list on the satellite (`sshAllow`, required), an OPNsense port forward on the tunnel to the mothership `:22`, the tunnel end exempt from the mothership's per-source penalties; §4.4.2 and §6.4 updated. 2026-09-19 — §8.4.9 as built (#670): public-address management, `vault` field, lockdown via a `remote` peer; §8.4.3 (satellite as the PBS Host) open. 2026-09-19 — §8.4 added: `satellite-manager` retired, the satellite is added, updated, tested and deleted by `module-manager`; **managed by default**, and `--lockdown` makes it the unmanaged pull vault (§7.3 now applies from lockdown; its "uniform application" note superseded); a managed satellite can be the Site's PBS Host (ADR-012 §1.3); `module delete --decommission`; the admin VPN moves to `network-manager wgvpn`; instance naming settled (`config/<instance>.json`, default `satellite`); makerfloss converted by hand. 2026-09-17 — §8 added: the satellite as an ordinary module under ADR-022 (`kind: machine`, `scope: site`, `management: managed`, OS facet), what is mechanically missing, and the instance-naming question. 2026-06-29 — skeleton + Context drafted; §2 TLS passthrough decided (terminate-at-satellite parked); §4 WireGuard tunnel (home dials out, satellite listens) + dedicated `edge` overlay zone decided; §4.4 all decided (`/31` `10.255.0.0/31`; :443 passthrough + :80 redirect-via-Caddy; wg `51820` default/configurable + `443/udp` fallback; automated DNS, split-horizon kept, no IPv6 v1); §5 provisioning/lifecycle drafted (NixOS via nixos-anywhere, `satellite-manager` on tappaas-cicd, optional `satellite` foundation module); §5.3 expanded with Hetzner Cloud reference, **Tier A (portal allocate) = default**, Tier B (hcloud API token) opt-in; nixos-anywhere kexec, no rescue/custom image; §3 Backup drafted — off-site PBS **pull** model (satellite pulls home, `--remove-vanished false`, client-side encryption key stays home, opt-in role + tunnel `edge→PBS:8007`); admin access reworked into the **`admin-vpn`** role (§6, Goal #5): WireGuard terminating on OPNsense → full management-plane reach, satellite as blind UDP relay (Option B); WG-hub rejected; SSH-only passthrough kept as minimal sub-mode; ports/firewall/roles updated throughout; **§7 secrets inventory (~11 creds) + compromise-isolation** added — pull-only data plane + no standing cicd root + ephemeral provisioning + one-directional mgmt + local immutable ZFS snapshots so a hacked cluster can't destroy the vault; §5.8 passthrough forwarder = **nginx `stream`** (HAProxy alt; Caddy-l4/Traefik rejected), PROXY-protocol-v2 required for client-IP, SNI only for future multi-site; §1 Role/trust-boundary summary written; closing sections fleshed out — Consequences, Alternatives, phased Implementation Plan, Testing Strategy, Acceptance (full first draft complete; status stays **draft** pending operator review). 2026-06-30 — module renamed `45-satellite` → `src/foundation/satellite/` and sibling refs de-numbered (`network`/`tappaas-cicd`/`identity`/`backup`) to match the ADR-007 named-module foundation. 2026-06-30 — §3.4 backup storage backend decided: **S3 object storage default** (Hetzner Object Storage, PBS 4.2+) with dedicated-volume alternative; immutability via **S3 Object Lock** (stronger than ZFS snapshots — §7.3); §5.9 added — `README.md`/`INSTALL.md` + conditional install-flow reference. 2026-09-02 — **reconciled to the shipped implementation** and promoted draft → Accepted (implemented, Debian variant): folded the two implementation reversals into the body — **OS NixOS → Debian by default** (impl-doc D19; `--os nixos` retained) and **backup immutability S3 Object Lock → the pull model** (impl-doc D13/D16/Q8; PBS has no working S3 Object Lock, Proxmox #6780) — and corrected §3.4, §5.1, §7.3, Consequences, the Implementation Plan/Testing/Acceptance, and the stale impl-doc/README headers

---

> **⚠ Implementation status & superseded decisions (2026-09-02).** ADR-010 is **implemented and live** as a **Debian** satellite: `reverse-proxy` and `admin-vpn` are live-validated (reference VPS `37.27.5.237`; makerfloss), and the `backup` role is implemented (official PBS on Debian, pull model) with the full pull round-trip pending a live home-PBS test. Two *decided* designs below were **reversed during implementation**; they are kept in place for the record, with corrections inline. See the implementation doc's decision log ([ADR-010-implementation.md](../design/ADR-010-implementation.md): **D19**, **D13/D16**, **Q8**):
>
> 1. **OS: NixOS → Debian by default (§5).** The declarative NixOS path stays available as `--os nixos`, but Debian is the default — it runs official `proxmox-backup-server`, bootstraps trivially, and gives the vault OS-diversity from the (NixOS) cluster.
> 2. **Backup immutability: S3 Object Lock → the pull model (§3.4, §7.3).** PBS does **not** support S3 Object Lock and enabling it *corrupts the datastore* ([Proxmox #6780](https://bugzilla.proxmox.com/show_bug.cgi?id=6780)). Immutability therefore comes from the **pull model** (satellite owns prune/GC; the home cluster holds no delete credential over the vault) — **not** WORM object storage.

## Context

Public reachability is the weakest assumption in the current TAPPaaS network model. Today the design **assumes a reachable public IP on the WAN port** — public ingress (ports 80/443) terminates at **Caddy running on the OPNsense firewall itself**, reached either directly or through a NAT pinhole. That assumption holds for a home/SMB site with a static or DHCP public IPv4. It breaks for a large and growing share of real deployments:

- **CGNAT** — the ISP hands out a private WAN address; ports 80/443 cannot be forwarded inbound at all.
- **Dynamic IP** — the public address changes, breaking DNS A/AAAA records and certificate validation.
- **No inbound allowed** — mobile/4G/5G/Starlink uplinks, or a corporate/landlord network where the operator does not control port forwarding.

The current advice for these cases is to **use NetBird** (a WireGuard mesh overlay) for remote administrative access, and otherwise to "set up some kind of tunnel" so the WAN edge becomes reachable. Two problems follow:

1. **It only solves admin access, not public service publishing.** NetBird gives the *administrator* a path into the `mgmt` zone; it does nothing to make a tenant's Nextcloud or website reachable to an *unauthenticated public visitor* who is not a NetBird peer. [network/DESIGN.md](../../src/foundation/network/DESIGN.md) asserts TAPPaaS "can function with no public IPv4," but there is no implemented mechanism that makes public HTTPS ingress work in that case.
2. **It pushes the hard part onto the operator and onto third parties.** "Set up a tunnel" is undefined work, and the convenient off-the-shelf answers (Cloudflare Tunnel, Tailscale Funnel, ngrok, commercial relays) mean **handing public ingress — and often TLS termination — to a commercial SaaS**, which contradicts the TAPPaaS premise of a *Trusted, Private, self-owned* platform.

### Proposal (summary)

Introduce a **TAPPaaS satellite**: a small, operator-owned node placed where it *does* have a stable public IP — typically a low-cost **VPS at a public cloud/hosting provider, but equally any VM or physical machine with a public address** (a second site, a colo box, a relative's house). The satellite runs as a **reverse-proxy frontend** for the home/SMB cluster: it accepts public HTTPS, and forwards it over an operator-owned encrypted tunnel to the Caddy/services behind the (possibly CGNAT'd) firewall. The same node is a natural place for **off-site backup**. The satellite is provisioned and managed by TAPPaaS itself — no commercial tunnel SaaS, no manual per-deployment tunnel engineering.

### Goals

1. **Public ingress without a public IP at home** — publish TAPPaaS services to the open internet from a site behind CGNAT / dynamic IP / no-inbound, with no port forwarding on the local WAN.
2. **No commercial dependency** — the entire ingress path (tunnel, TLS, proxy) runs on operator-owned infrastructure and TAPPaaS-managed software; no Cloudflare/Tailscale/ngrok-class SaaS in the data path.
3. **Self-owned trust** — TLS private keys and request contents stay under operator control; the satellite is a trusted TAPPaaS node, not a third party terminating the operator's traffic on their behalf.
4. **Turnkey provisioning** — stand up, configure, update, and decommission a satellite through the normal TAPPaaS tooling (foundation/module flow), not bespoke admin scripting.
5. **Administrative access (management plane)** — give the operator public-reachable admin access to the *whole* management plane even with no public IP: web UIs on `tappaas1/2/3` (`:8006`), OPNsense, PBS (`:8007`), and SSH to any host — not just `tappaas-cicd`. Delivered via **WireGuard** terminating on OPNsense (the `admin-vpn` role, §6), with the satellite as a blind relay. Plain WireGuard, no control plane, no commercial overlay.
6. **Multi-purpose** — one satellite can carry any combination of three roles — public-service ingress, **off-site backup** (reusing the PBS multi-source model, #227), and **admin-vpn** management access — selected per deployment.
7. **Graceful** — when a site *does* have a public IP, the satellite is optional; adding/removing it does not require re-architecting the cluster.

### Non-goals (v1)

- **Replacing NetBird** for *peer-to-peer mesh* / multi-site fabric. The satellite's `admin-vpn` (§6) gives a single operator full management-plane reach into the cluster via a WireGuard endpoint terminating on OPNsense — covering the common single-admin case **without** NetBird's control plane. NetBird remains the choice for many-peer mesh, site-to-site fabric, or any-peer-to-any-zone topologies; the two compose. (*Admin access is now a goal — see Goals #5 — not a non-goal.*)
- High-availability / multi-satellite load balancing or anycast.
- Hosting application workloads on the satellite (it is a frontend/relay + backup target, not a compute node for services).
- Egress proxying / outbound traffic shaping.
- Moving TLS termination off the home cluster by default (whether the satellite terminates TLS or passes it through is an explicit design question — see Decision §2).

---

## Decision

### 1. Role of the VPS satellite

A **TAPPaaS satellite** is a small, operator-owned node placed where it has a **stable public IP** — typically a low-cost VPS (Hetzner is the reference, §5.3.1), but equally any VM or physical machine with a public address. It exists to give a home/SMB cluster behind **CGNAT / dynamic IP / no-inbound** the public reachability the current design assumes but cannot guarantee.

**What it is:** a **blind relay + blind vault**. Across all three roles it is a node the cluster *reaches out to*, never one that holds the cluster's plaintext or keys:

| Role | What the satellite does | What it never sees |
| ---- | ----------------------- | ------------------ |
| **reverse-proxy** (§2) | TCP passthrough of `:443`/`:80` to Caddy-on-OPNsense over the tunnel | TLS plaintext or certificate keys (Caddy at home terminates) |
| **admin-vpn** (§6) | Blind UDP relay of an admin WireGuard session terminating on OPNsense | admin keys or traffic (admin↔OPNsense is end-to-end) |
| **backup** (§3) | An off-site PBS datastore the home PBS is **pulled** into | backup plaintext or the decryption key (client-side encrypted at home) |

Roles are independent and selected per deployment (`roles` in `satellite.json`); one node may carry any combination, or a site may run several satellites.

**What it is not:** not a compute node for application workloads; not a TLS terminator; not a NetBird-style mesh fabric (§6.5); and — critically — **not a trusted, cluster-rooted member of the cluster**.

**Trust boundary.** The satellite sits *outside* the operator's premises, on someone else's hardware, and is treated as **semi-trusted and seizable**. Two invariants make that safe:

1. **It is blind.** Every role is structured so a compromise of the satellite yields only ciphertext and the ability to *disrupt* — never to read, impersonate, or decrypt (the §2 TLS-passthrough stance, applied uniformly).
2. **It is self-managing; the cluster holds no standing root over it** (§7.3, applied to every role). So the trust does not flow the other way either: a compromise of the *home cluster* cannot reach out and destroy the off-site vault.

In short: **traffic and management flow outward from the cluster to the satellite; trust does not flow either way.** Adding or removing a satellite is optional and non-invasive — a site with a real public IP needs none (Goal #7).

### 2. Reverse proxy responsibility — TLS passthrough (decided)

**Decision: the satellite is a TLS *passthrough* relay. It does not terminate TLS.** The satellite accepts the public TCP connection on :443 and forwards the encrypted stream — routed by **TLS SNI**, so multiple hostnames/services share the one public IP — down the WireGuard tunnel to **Caddy on OPNsense**, which remains the sole TLS terminator and certificate holder (unchanged from today's model, ADR-005). The satellite never sees plaintext and never holds a private key.

Rationale: this directly serves **goal #3 (self-owned trust)**. A satellite is, by definition, a node sitting on someone else's infrastructure (a VPS provider, a remote site). If it terminated TLS it would hold the operator's certificate private keys and see every request in cleartext; a compromised or subpoenaed VPS would then expose all traffic. As a passthrough relay it is a *dumb encrypted pipe* — compromising it yields ciphertext and the ability to disrupt, but not to read or impersonate.

Certificate strategy is therefore **unchanged**: Caddy on OPNsense obtains and renews certs (DNS-01 wildcard per ADR-005). ACME does not run on the satellite, so no inbound :80 HTTP-01 challenge is needed there for the passthrough path.

#### Parked alternative — terminate TLS at the satellite (NOT chosen)

> Terminating TLS at the satellite (satellite holds certs, decrypts, re-encrypts inward over the tunnel) would enable edge caching, a WAF, and HTTP-level routing at the public edge. **We deliberately do not do this in v1** because it places the operator's TLS private keys and plaintext request data on a node outside the operator's premises — weakening the self-owned trust boundary that is the whole point of the satellite (goal #3). Documented here so the option is on record; revisit only if a future use case (e.g. edge caching for a high-traffic public site) justifies the trust trade-off, and even then prefer per-service opt-in over a default.

### 3. Backup responsibility — off-site PBS, pull model (decided)

The satellite's optional second role is an **off-site backup target**. It reuses the existing PBS multi-source machinery (the [`backup`](../../src/foundation/backup/) module, #227) rather than inventing anything: the satellite is, in effect, the **Class A "remote pull" pattern inverted by location** — instead of the home PBS pulling a *buddy's* PBS, the **satellite PBS pulls the home PBS**.

#### 3.1 Direction — the satellite pulls (decided)

The satellite runs its own PBS datastore and a **sync job that pulls** from the home PBS (home = source, satellite = destination), over the WireGuard tunnel. Same hardening as Class A: **`--remove-vanished false`**, and prune/GC/verify owned by the *destination* (the satellite).

Why pull-by-the-satellite, not push-from-home — this is the whole DR property:

- The **home** cluster holds **no credential to the satellite** datastore. So a **compromise (or ransomware) at the home site cannot reach out and delete the off-site copy** — exactly the property Class A was designed for. Push-from-home would hand the home side delete rights on the off-site copy, defeating the point.
- The satellite holds only a **read-only** sync credential to the home PBS (PBS API token, `Datastore.Read`/`Audit` on the home datastore — no delete). A compromised satellite can *read* home backups (which are encrypted — §3.2) but cannot erase or tamper with the source.

So neither end can destroy the other's data: home can't wipe the off-site copy, satellite can't wipe the source.

#### 3.2 Encryption at rest — client-side, key stays home (decided)

The satellite sits on someone else's hardware and must be assumed seizable/compromisable. Therefore backups are **client-side encrypted at the home cluster** before any data crosses the tunnel; PBS sync preserves the encrypted chunks **end-to-end** (as Class A already does), so the **satellite stores only ciphertext and never holds the key**. This is the backup analogue of the §2 TLS-passthrough trust stance: the satellite is a blind store, exactly as it is a blind relay.

> **The encryption key is the DR linchpin.** It is held at home and **must be backed up independently of the satellite** (operator-guarded — e.g. in the identity/secrets store and an offline copy). Losing it makes the off-site copy unrecoverable. This is called out again in the restore path (§3.5) and Acceptance.

#### 3.3 Mechanism & connectivity

- **Reuse:** register the home PBS as a sync **remote** on the satellite's PBS; the satellite runs the same prune/GC/verify schedule the backup module already defines (#228 verify-job + verify-new guard integrity on the satellite datastore — S3 or local — too).
- **Backend:** the satellite's PBS datastore is **S3 object storage by default** (a dedicated volume is the alternative) — see §3.4.
- **Connectivity:** the pull reaches the home PBS (`:8007`) **over the established WireGuard tunnel**. This adds **one** least-privilege allowance to the `edge` zone for the backup role — `edge → home-PBS:8007` — beyond the Caddy ingress of §4.3. Nothing else in the cluster becomes reachable.
- **Namespace:** home backups land in a dedicated namespace on the satellite datastore (e.g. `remote/home`), keeping the layout consistent with #227.

#### 3.4 Storage backend — local PBS datastore on the Debian satellite (S3-Object-Lock plan superseded)

> **⚠ Superseded during implementation (impl-doc D16/Q8, 2026-07-03).** The original decision — **S3 object storage by default with S3 Object Lock** for WORM immutability — is **not usable**: PBS does not support S3 Object Lock, and enabling it *corrupts the datastore* ([Proxmox #6780](https://bugzilla.proxmox.com/show_bug.cgi?id=6780)). Because immutability must then come from the **pull model** (§3.1) rather than the backend, the satellite must run PBS itself — which is why it ships as **Debian with official `proxmox-backup-server`** (§5.1).

**As shipped:** the satellite runs **official PBS on Debian with a local datastore** (`provision-backup.sh` installs `proxmox-backup-server` from the Proxmox repo and creates the datastore). Immutability is provided by the **pull model** (§3.1, §7.3), not by the storage backend. **Client-side encryption (§3.2) still means the datastore holds only ciphertext** — it never sees plaintext or the key. A dedicated/attached block volume can size the datastore for a large backup set; S3 remains a possible future backend only if/when PBS gains real Object Lock.

<details><summary>Original (superseded) backend decision — S3 default + Object Lock</summary>

The datastore was to default to S3-compatible object storage (immutability via S3 Object Lock), with a dedicated block volume + local ZFS snapshots as the alternative. Retained only as a record of the investigated path — the S3 Object Lock leg is not viable (#6780), so this is not the shipped design.

</details>

**Cost framing:** the `reverse-proxy` and `admin-vpn` roles need almost no disk; the **`backup` role's cost is its datastore storage** (the satellite's disk, or a sized/attached volume for a large backup set). Backup is an **explicit opt-in role** in `satellite.json` (`roles: ["reverse-proxy", "admin-vpn", "backup"]`), so a pure ingress/admin satellite stays tiny and cheap. A site may also run *two* satellites (e.g. one relay+admin, one backup) — they are independent.

#### 3.5 Restore / disaster recovery

For a full-site loss, the operator rebuilds a cluster/PBS and **pulls the backups back from the satellite** (the satellite becomes the source for recovery), then restores VMs via the existing [`restore.sh`](../../src/foundation/backup/restore.sh) path. Recovery **requires the client-side encryption key** (§3.2) — without it the off-site ciphertext is useless, so verifying the key is independently recoverable is part of any DR drill.

### 4. Networking & connectivity

#### 4.1 Tunnel technology — WireGuard

The satellite ↔ cluster tunnel is **WireGuard**, point-to-point, operator-owned, with **no external control plane**.

Rationale:

- **Already in the stack.** WireGuard is a kernel/in-tree transport; OPNsense ships the `os-wireguard` plugin, and TAPPaaS already relies on WireGuard underneath NetBird — so it adds no new trust-critical dependency and the operator's mental model carries over.
- **No commercial / SaaS dependency (goal #2).** A plain WireGuard peering needs only the two endpoints' public keys and the satellite's public endpoint. Unlike NetBird, Tailscale, or Cloudflare Tunnel, there is **no management/coordination server** in the path (NetBird's default control plane is a hosted SaaS; self-hosting it is extra moving parts). This keeps the ingress path entirely self-owned (goal #3).
- **Cheap and fast.** Low overhead, high throughput, minimal CPU on a small VPS — appropriate for a relay node.
- **Self-owned keys.** WireGuard keypairs are generated on each node and never leave it; the tunnel's confidentiality does not depend on any third party.

**Why not reuse NetBird for this tunnel?** NetBird solves *admin mesh access* (many roaming peers, dynamic membership, ACLs) and benefits from a control plane. The satellite tunnel is the opposite shape: a *single, fixed, long-lived* point-to-point link carrying public service traffic. A dedicated plain-WireGuard tunnel is simpler, has fewer dependencies, and keeps public-ingress traffic isolated from the admin overlay. The two coexist (both are WireGuard under the hood) but are independent.

#### 4.2 Connection direction — home dials out, satellite listens

This is the crux of the CGNAT problem. The cluster has **no inbound reachability**; the satellite has a **stable public IP**. Therefore:

- The **satellite** is the WireGuard **listener** — fixed public endpoint `‹satellite-public-ip›:‹udp-port›`. It does **not** configure an `Endpoint` for the home peer (it learns the home peer's current source address from the incoming handshake — WireGuard roaming).
- The **home cluster** (OPNsense, via `os-wireguard`) is the **initiator** — it dials *outbound* to the satellite's public endpoint. Outbound UDP is virtually always permitted even under CGNAT, so no port forwarding or ISP cooperation is needed at home.
- The home peer sets **`PersistentKeepalive` (~25 s)** so the CGNAT/NAT mapping and the WireGuard session stay open continuously, allowing the satellite to push *inbound* public traffic back down an already-established tunnel.

```text
   public visitor                Internet              operator-owned
        │                                                   │
        ▼                                                   ▼
  HTTPS :443  ───────────────▶  [ SATELLITE ]  ◀═══ WireGuard ═══   [ HOME / OPNsense ]
                              public IP, wg listener   tunnel        no public IP (CGNAT)
                                     │                                      │
                                     │   forward over wg (passthrough       ▼
                                     └──  or terminate — see §2) ──▶   Caddy / services
                                                                      (mgmt + zones)

   ── outbound handshake + PersistentKeepalive originates at HOME ──▶ keeps the
      NAT pinhole open so the satellite can push inbound traffic back down the tunnel
```

#### 4.3 Zone placement — a dedicated `edge` overlay zone (decided)

The satellite peer lands in a **new dedicated `edge` zone** in `zones.json`, modeled on the existing **`netbird` overlay zone** — *not* a VLAN zone and *not* the existing `dmz` zone.

- **Overlay, not VLAN.** Like `netbird`, the `edge` zone is `type: "Overlay"`, `state: "Manual"`, `vlantag: 0` — `zone-manager` creates no VLAN interface or DHCP for it; it exists so the firewall can resolve the satellite's tunnel CIDR and write rules for it. Its `ip` is the WireGuard tunnel subnet (a `/31` point-to-point — see §4.4.1).
- **Why a dedicated zone, not `dmz`.** `dmz` (VLAN 610) is for *internet-exposed services running inside the cluster* and has internet egress + inbound pinholes. The satellite is the inverse: an *external* node reaching *in* over a private tunnel. Giving it its own zone makes the "semi-trusted external relay" boundary explicit and lets the firewall grant it **least privilege** rather than DMZ-class access.
- **Why a dedicated zone, not `netbird`.** `netbird` admits *admin* peers to management surfaces; the satellite carries *public service* traffic and must reach only the reverse-proxy ingress. Separate zones keep the two trust domains and rule-sets independent (consistent with §4.1).

##### Firewall posture (least-privilege)

The `edge` zone's `access-to` is **least-privilege and role-gated** — the satellite may reach **only** the specific cluster endpoints its active roles require, and nothing else (never broad `mgmt` reach):

| Role | `edge` may reach | Why |
| --- | --- | --- |
| reverse-proxy | Caddy ingress on OPNsense | deliver ciphertext to the TLS terminator |
| admin-vpn | OPNsense admin-WG listener only (§6) | relay the admin WireGuard session; OPNsense (not `edge`) then routes admins into the `admin` overlay zone |
| backup | home PBS `:8007` only (§3.3) | pull source for off-site sync |
| `sshPort` set (any role) | `tappaas-cicd:22` only, through a port forward on the tunnel (§8.4.10) | relay an SSH session that authenticates end to end on the mothership |
| mail-relay | the relayed modules' declared `natRules` ports only, through forwards on the tunnel's interface (§8.4.11) | deliver mail clients' connections, with their own source addresses, to the mail module |

A compromised VPS can therefore deliver ciphertext to Caddy, relay an opaque WireGuard session to OPNsense (which authenticates it independently), and read encrypted PBS chunks — but it is never a flat route into the cluster. Note the **two-layer** separation for admin access: the `edge` zone only reaches OPNsense's WG listener; the admin's reach into `mgmt` is granted by a **separate `admin` overlay zone** on OPNsense (modeled on `netbird`), so the satellite is never itself inside `mgmt`. Exact `access-to` / `pinhole-allowed-from` entries to be specified against the zones schema, and this should slot into the ADR-008 zone-orchestration model (the `opnsense` provider writes these rules; the WireGuard interface is the `edge` zone's bridge-equivalent).

#### 4.4 DNS, addressing, ports — decided

##### 4.4.1 Tunnel subnet & addressing — `/31` (decided)

The WireGuard link uses a **`/31` point-to-point** subnet (RFC 3021) — exactly two addresses, satellite + home, no waste. A second satellite, if ever wanted, gets its own tunnel and its own `edge`-style zone rather than sharing this one.

The range is a small **dedicated slice reserved for `edge`**, chosen to be provably clear of (a) the `10.{1..6}.x` TAPPaaS zone ranges, (b) the `netbird` overlay (`100.64.0.0/10`), and (c) typical VPS-provider internal addressing — candidate **`10.255.0.0/31`** (high block, far from the zone ranges). The satellite's `AllowedIPs` is scoped to the **cluster-side ingress address only**, not a broad route.

##### 4.4.2 Public listening ports — :443 passthrough + :80 redirect via Caddy (decided)

| Port | Role | Behavior |
| --- | --- | --- |
| **:443/tcp** | reverse-proxy | SNI-routed TLS passthrough → tunnel → Caddy (always on when this role is active; the core function). |
| **:80/tcp** | reverse-proxy | **Passthrough to Caddy** — the satellite forwards :80 down the tunnel and **Caddy issues the `301 → https://` redirect**. The satellite adds no HTTP logic of its own (stays a dumb relay). |
| **:`adminWgPort`/udp** | admin-vpn | **Blind UDP relay** of an admin WireGuard session that terminates on OPNsense (§6). Forwarded down the infra tunnel; the satellite holds no admin keys, so it relays only — admin↔OPNsense stays end-to-end encrypted. Only open when the admin-vpn role is active. |
| **the relayed modules' `natRules` ports** | mail-relay | Forwarded, routed and without source NAT, to the tunnel's home end; OPNsense forwards them on to the module (§8.4.11). Only the ports the relayed modules declare. |
| _(opt.)_ **:`sshPort`/tcp** | any (field `sshPort`) | Optional lighter sub-mode: pure TCP passthrough to `tappaas-cicd:22` (SSH auth + host-key check terminate on `tappaas-cicd`). For "just a shell on the mothership" without a WG client; the full management plane needs the WG path above. Admits only the sources in `sshAllow` (required) — §8.4.10. |

Forwarding :80 to Caddy also yields, for free, a working **HTTP-01 ACME fallback path** (a challenge to `satellite:80` reaches Caddy through the tunnel) for any site where DNS-01 is unavailable — though DNS-01 wildcard (ADR-005) remains the default.

##### 4.4.3 WireGuard UDP port — `51820` default, configurable; `443/udp` fallback (decided)

The port is the **satellite's listening (destination) port**, which the **home end dials outbound** — so the constraint is what the home site's *egress* permits, not its inbound.

- **Default `51820/udp`** (the WireGuard convention) — works on any normal residential/business line where all outbound UDP is allowed.
- **Configurable, not hardcoded** — both ends share one `wgPort` setting.
- **Documented fallback `443/udp`** — for *hostile egress* (hotel/captive WiFi, corporate guest nets, some mobile carriers) that block outbound UDP on unknown high ports but pass "web" ports. To a port-based egress filter, `443/udp` looks like ordinary QUIC/HTTP3 and traverses. It does **not** clash with the public `443/tcp` listener (different protocol/socket). A *high random* port is explicitly **not** offered — it gives cosmetic obscurity with none of the traversal benefit.

`PersistentKeepalive ~25s` from the home end keeps the chosen port's NAT mapping open regardless of which port is used.

##### 4.4.4 DNS & split-horizon — automated record, existing split-horizon kept, no IPv6 in v1 (decided)

- **Public record:** automated — reuse the **DNS-provider API credentials already present for DNS-01 ACME** so `dns-manager` sets/updates the public `A` / wildcard to point at the satellite's stable IP. (No manual record step; the creds already exist.) This is what eliminates the dynamic-IP problem at home.
- **Split-horizon unchanged:** internal on-LAN clients keep resolving published names to the **local OPNsense interface** (ADR-005) and must **never hairpin** out to the satellite and back. The satellite changes only the external/authoritative view; internal Unbound overrides are untouched. *Invariant to verify: the satellite IP never leaks into the internal view.*
- **IPv6: not supported in v1.** No `AAAA` is published for the satellite path. With no IPv6 and IPv4 behind CGNAT, the satellite is the **single** public ingress — which is simpler to secure (one path, one trust boundary). A future v6-direct-to-home optimization (IPv6 often routes globally even under v4 CGNAT) is left as a later enhancement, out of scope here.

### 5. Provisioning & lifecycle

The satellite breaks the usual TAPPaaS module mold in one important way: **it is not a Proxmox VM the cluster hosts — it is a machine the cluster *reaches out to and manages*** (`kind: machine`, ADR-022f; see §8 — and note it is not *external*, which now means only "outside this Site's Administrative Domain"). Everything else (declarative NixOS, managed from `tappaas-cicd`, config-as-data) stays the same.

#### 5.1 What the node is — Debian, minimal

> **⚠ Reversed during implementation (impl-doc D19/Q8, 2026-07-03).** The satellite ships **Debian 12/13 by default** (`satellite-manager install … --os debian`), **not** NixOS. Reasons: it runs the vault on official `proxmox-backup-server` (no unofficial Nix/OCI PBS port — see §3.4), bootstraps trivially (Hetzner boots Debian; no `nixos-anywhere`), and gives the vault **OS diversity** — a nixpkgs/`nixos-anywhere`/community-flake supply-chain compromise hits the (NixOS) cluster but **not** the off-site vault (strengthens §7.3). The declarative NixOS path was retained at the time as `--os nixos`, and **retired in #712 (2026-09-22)**: it tracked `nixos-25.05` with no `flake.lock`, no test in the module's suite exercised it, and the `backup` role refused it outright — so choosing it produced an unpinned, untested machine that could not be the vault, which is what most satellites exist for. `flake.nix`, `disk-config.nix`, `satellite.nix` and `satellite-settings.nix` are gone, and `os` now accepts only `debian`. **The diversity argument above is unaffected: it is satisfied by the default being Debian.** The NixOS-centric wording in §5.2–§5.5 below is historical, and describes a path that no longer ships.

The satellite is deliberately **minimal**: a WireGuard endpoint, an SNI-aware TCP forwarder (the passthrough relay, §2), and — when the backup role is enabled — an official PBS datastore target (§3). No application workloads (non-goal). The config is provisioned declaratively over SSH (`provision-debian.sh`); a managed satellite is patched by the sweep as a `debianhost` (`apt full-upgrade`), and a locked-down one keeps itself current with `unattended-upgrades` (security-only + reboot window). The node is rebuildable from scratch after a provider loss (it holds no app state).

#### 5.2 Where it is managed from — `tappaas-cicd`, via `satellite-manager`

The satellite is **provisioned** from the **`tappaas-cicd` mothership** through a new **`satellite-manager`** CLI plus a config pair that mirrors the module convention. Note a deliberate departure from the usual model: `tappaas-cicd` does **not** retain standing root over *any* satellite after provisioning — see the compromise-isolation rules in §7.3 (applied uniformly to all roles).

- `satellite.json` — declarative config: provider/label, public IP, SSH access, `wgPort` (infra tunnel), `adminWgPort` (admin-vpn relay), tunnel `/31`, the domain(s)/SNI names it fronts, and a `roles` list — any combination of `reverse-proxy`, `admin-vpn`, `backup`.
- `satellite.nix` — the NixOS configuration deployed onto the satellite machine.

#### 5.3 Bootstrap flow — bare VPS → satellite

The generic flow (any provider, or any machine with a public IPv4). The single unavoidable manual prerequisite is provider-side: obtain a host with a **public IPv4 + root SSH**. Minimal specs (1–2 vCPU / 1–2 GB is ample for a passthrough relay; add disk only for the backup role). `satellite-manager` does the rest:

1. **Register** — operator records the IP / SSH access / `wgPort` / domains in `satellite.json`.
2. **Deploy the OS** — *default (`--os debian`):* `provision-debian.sh` `apt`-installs the stack (WireGuard, nginx `stream`, nftables, `unattended-upgrades`, and — for the backup role — official `proxmox-backup-server`) over SSH onto the stock Debian image. *Optional (`--os nixos`):* bootstrap `satellite.nix` with **`nixos-anywhere`** (which `kexec`s the running image into a NixOS installer, partitions declaratively with **disko**, and installs). Either way the satellite comes up running: the WireGuard listener (`:wgPort/udp`, peer = home pubkey), the SNI passthrough forwarder (`:443/tcp` → tunnel → Caddy; `:80/tcp` → tunnel for Caddy's redirect, §4.4.2), and a host firewall exposing only those three ports.
3. **Keypairs** — the satellite generates its **own** WireGuard private key on first boot (it never leaves the host); `satellite-manager` SSHes in to read back only the **public** key. The home key is generated on OPNsense the same way. (See §5.4.)
4. **Wire the home end** — add the `edge` zone to `zones.json`, create the OPNsense `os-wireguard` peer (`Endpoint = satellite:wgPort`, `AllowedIPs` = the `/31` + the role-specific endpoints from §4.3, `PersistentKeepalive = 25`), and run **`zone-manager reconcile --apply`** (ADR-008) so the least-privilege, role-gated `edge` firewall rules land.
5. **DNS** — `dns-manager` points the public `A`/wildcard at the satellite IP (§4.4.4).
6. **Verify** — tunnel handshakes, then an end-to-end public HTTPS probe of a fronted name resolving through satellite → tunnel → Caddy.

##### 5.3.1 Hetzner Cloud — the most-automated path (reference)

For a Hetzner Cloud VPS there are two tiers of automation. **Tier A (operator allocates on the portal) is the default**; Tier B (fully API-driven) is an opt-in path for operators who accept storing a server-create/destroy API token as a TAPPaaS secret.

**Why no rescue mode / no custom image is needed:** `nixos-anywhere` boots the stock Hetzner image (Debian/Ubuntu) and `kexec`s straight into the NixOS installer — confirmed on Hetzner Cloud. So *any* default image works as the launch pad; we never maintain a NixOS snapshot.

**Tier A — operator allocates on the web portal (DEFAULT):**

1. In the Hetzner Cloud console, create a server: image **Debian 12** (or Ubuntu), attach the operator's **SSH public key**, smallest type (e.g. `cax11` ARM 2 vCPU/4 GB, cheapest; or `cx22`). Note the public IP. *(~5 clicks.)*
2. `satellite-manager install <name> --ip <pubip>` runs nixos-anywhere and steps 3–6 above:
   ```bash
   nix run github:nix-community/nixos-anywhere -- \
     --flake .#satellite-<name> --target-host root@<pubip> --build-on-remote
   ```

**Tier B — fully API-driven (opt-in; most automated, zero portal server-creation):**

Not the default: it requires storing a one-time Hetzner **API token** (Project → Security → API Tokens) as a TAPPaaS secret — a credential that can create *and destroy* servers and incur cost. Operators who accept that trade enable it by providing the token; `satellite-manager` then allocates and provisions in one command via the `hcloud` CLI/API:

```bash
# satellite-manager install <name>  internally does, roughly:
hcloud server create --name satellite-<name> \
  --type cax11 --image debian-12 --location <loc> \
  --ssh-key <tappaas-key>                    # (optional) --user-data-from-file cloud-init.yml
# → wait for IP / SSH ready, then:
nix run github:nix-community/nixos-anywhere -- \
  --flake .#satellite-<name> --target-host root@<new-ip> --build-on-remote
# → read back wg pubkey, wire the edge zone + os-wireguard peer, set DNS, verify (steps 3–6)
```

This collapses provisioning to: **one API token (once) + one `satellite-manager install` command**. Allocation, OS conversion, tunnel, zone wiring, DNS, and verification are all driven from `tappaas-cicd`; the operator never hand-configures the box. The same `hcloud` token also enables clean teardown (`hcloud server delete`) in §5.6 — making even VPS destruction automatable for Hetzner specifically (the generic case stays manual).

> _Note on `nixos-anywhere` host-key/secret planting:_ it supports `--extra-files` and `--copy-host-keys`, which is how a persistent SSH host key (no `known_hosts` churn across rebuilds) and any first-boot material are placed into the installed system. The WireGuard private key is **not** planted this way — it is generated on the node (step 3) to keep the private key on-host.

#### 5.4 Secrets — WireGuard keys

WireGuard confidentiality rests on the private keys never leaving their node. Each end generates its own keypair locally; the satellite's private key lives only on the satellite, OPNsense's only on OPNsense. The exchanged **public** keys and the satellite's connection metadata are stored as TAPPaaS secrets under the existing identity/secrets model (the [`identity`](../../src/foundation/identity/) module, ADR-006) — not committed in cleartext. Key **rotation** = regenerate on one end, re-exchange public keys, re-reconcile; the declarative model makes this a config change rather than hand-surgery.

#### 5.5 Update

Updates are declarative, same shape as `update.sh`/`update-os.sh` elsewhere: edit `satellite.nix`, then the satellite applies the new config. **This is pull-based for every satellite** (uniform isolation, §7.3) — the satellite `autoUpgrade`s from a pinned/signed ref rather than `tappaas-cicd` SSHing in, so a compromised cluster cannot push it malicious config. Because the satellite holds no app state, a botched rebuild is recoverable by redeploy.

#### 5.6 Decommission

`satellite-manager remove <name>` reverses provisioning: tear down the OPNsense `os-wireguard` peer, remove the `edge` zone and reconcile, revert the public DNS record, and forget the secrets. **Destroying the VPS itself is provider-side and stays manual** (out-of-band, the operator's cloud account) — TAPPaaS removes only what it created (tunnel, zone, DNS, config). Removing the satellite must cleanly fall back to the prior reachability model (direct public IP, or none).

#### 5.7 Foundation placement

Proposed as an **optional foundation module, `src/foundation/satellite/`** — foundation-grade networking/backup infrastructure, but unlike the always-installed foundation modules (`cluster`, `network`, `tappaas-cicd`, `identity`, `backup`, `logging`) it is **not mandatory**: a site with a real public IP needs no satellite. Dependencies: requires the `network` module (zones + `os-wireguard` + Caddy) and `tappaas-cicd` (orchestration); the optional backup role additionally requires `backup`. (Foundation modules are **named, not numbered** — the old `NN-name` numbering was retired in the ADR-007 refactor this builds on.)

> _Alternative placement:_ treat it as an `apps/` module since it is optional and externally hosted. Rejected for v1 because it provisions foundation-level network ingress and edits `zones.json`/firewall — squarely foundation concerns — not an application workload.

#### 5.8 The passthrough forwarder — nginx `stream` (decided)

The satellite's TCP relay is **nginx** using the `stream` module (`ssl_preread` available for SNI). **HAProxy** is the sanctioned alternative.

Framing that drives the choice:

- The satellite **never terminates TLS**. For a single home cluster it is a **plain L4 passthrough** — *all* `:443` traffic goes to the one backend (Caddy-on-OPNsense over the tunnel), and Caddy does the real per-host routing. **SNI inspection is not needed in v1**; it only becomes relevant if one satellite fronts **multiple** sites/tunnels (a future multi-tenant case), which `ssl_preread` + a `map` covers without a redesign.
- **Hard requirement (any tool): PROXY protocol v2.** The relay must prepend the real client IP (`proxy_protocol on;` in nginx `stream`; Caddy configured to trust it) — otherwise Caddy sees the satellite's tunnel IP and **ADR-005's per-zone ACLs and access logs break**.

Why nginx over the alternatives:

| Tool | Verdict |
| ---- | ------- |
| **nginx (`stream`+`ssl_preread`)** ✅ | First-class nixpkgs module; the *same* daemon relays both `:443` and `:80`; `proxy_protocol` for client-IP; `ssl_preread` in reserve for multi-site; tiny, mature, auditable static config. |
| **HAProxy** (alt) | Purpose-built L4 proxy, cleanest SNI switching + best stats; entirely acceptable. Loses on a tie-break: its own config DSL and a separate daemon for `:80`. |
| **Caddy layer4** ❌ | Third-party, pre-1.0 plugin → custom build (xcaddy); weak "consistency" benefit since we deliberately *don't* terminate TLS here. |
| **Traefik** ❌ | Built around dynamic service discovery (irrelevant for static config-as-data); heaviest surface; overkill for fixed passthrough. |

#### 5.9 Operator docs & install-flow integration (decided)

The `satellite` module ships two operator docs (authored during implementation):

- **`README.md`** — what the satellite is, the three roles, the trust model, and the `satellite.json` reference.
- **`INSTALL.md`** — the **detailed, step-by-step install runbook**: provider prerequisite (Hetzner Tier A portal allocation by default — VPS + SSH key + public IP; for the backup role, **size the satellite's disk/attach a volume for the local PBS datastore** — the earlier "S3 bucket with Object Lock" step is dropped, #6780), then the `satellite-manager install` flow, role selection, verification probes, and decommission.

**Hook into the TAPPaaS install.** Because the satellite is **optional**, the main install flow (`foundation/install.sh`) does **not** run it unconditionally. Instead the TAPPaaS install/runbook **references `satellite/INSTALL.md` at the decision point** — *"does this site need a satellite? (no public IP / want off-site backup) → follow `satellite/INSTALL.md`"* — and the satellite install runs **after** its prerequisites (`network`, `tappaas-cicd`, and `backup` for the backup role) are up. The exact call-out wording and where it sits in the install sequence are settled in implementation; the decision here is that the satellite step is **conditional and explicitly referenced**, never silently part of the mandatory chain.

### 6. Administrative access — WireGuard via the satellite (`admin-vpn` role)

The `admin-vpn` role gives the operator the **whole management plane** from anywhere — node Proxmox UIs (`tappaas1/2/3:8006`), OPNsense's UI, PBS (`:8007`), and SSH to any host — even with no public IP at home. Per-port TCP passthrough does not scale to that; **WireGuard** does. The design keeps the satellite a *blind relay*, consistent with §2/§3.

#### 6.1 Where the admin tunnel terminates — OPNsense, not the satellite (decided)

The admin's WireGuard session terminates on **OPNsense** (the cluster's router/firewall), which lands admins in a dedicated **`admin` overlay zone** — modeled on the existing `netbird` zone (`type: Overlay`, `state: Manual`, `vlantag: 0`) — whose `access-to` grants the management plane. The **satellite only relays UDP**; it never terminates the admin tunnel and holds none of its keys.

#### 6.2 How the relay works (Option B — blind UDP relay)

The admin laptop runs a normal WireGuard config with `Peer = OPNsense` but `Endpoint = satellite:adminWgPort`. The satellite statefully **UDP-forwards** `adminWgPort` down the infra tunnel to OPNsense's admin-WG listener (which is reachable only over that tunnel, since home has no public IP). Result: the admin↔OPNsense WireGuard session is **end-to-end encrypted**; the satellite forwards opaque UDP and cannot read or impersonate it — the same blind-relay property as TLS passthrough.

```text
 admin ──WG (admin↔OPNsense, e2e)──▶ satellite:adminWgPort/udp ──(blind fwd, rides infra tunnel)──▶ OPNsense WG
                                                                                                        │ terminates
                                                                                                        ▼
                                                                            `admin` overlay zone ──▶ mgmt plane
                                                                            (:8006 nodes, OPNsense UI, PBS, SSH)
```

- **MTU:** the relayed admin WG is double-encapsulated on the satellite→OPNsense hop (admin WG inside the infra WG). The admin-side WireGuard MTU must be lowered accordingly (~1340 or below — tune during implementation).
- **Reachability of OPNsense's WG listener from the satellite:** granted by the single `edge → OPNsense admin-WG` allowance in §4.3; nothing else in the cluster is exposed to `edge`.

#### 6.3 Rejected alternative — satellite as a WireGuard *hub*

Letting the admin peer **with the satellite**, which then decrypts and routes into the cluster, is simpler (no double-encap, no UDP-forward) but makes the satellite **terminate the admin tunnel** — it would see admin traffic in cleartext at the WG layer (only per-service TLS/SSH still protecting content). Rejected for the same reason as terminate-at-satellite TLS (§2): an off-premises node must not sit inside the cleartext/trust path. Recorded so the trade-off is on the record.

#### 6.4 Minimal sub-mode — SSH-only passthrough

For "just a shell on the mothership" without running a WireGuard client, the satellite can additionally expose an optional `:sshPort/tcp` **passthrough to `tappaas-cicd:22`** (SSH key auth + host-key check terminate on `tappaas-cicd`; satellite stays blind). This is a convenience sub-mode next to `admin-vpn`, not the primary path — it reaches only `tappaas-cicd`, not the full management plane. Built as the `sshPort` field with a required allow-list (§8.4.10).

#### 6.5 Relationship to NetBird

`admin-vpn` covers the **single-operator** admin case with **plain WireGuard and no control plane** — strictly better than NetBird on the no-commercial-dependency axis (goal #2). NetBird stays the answer for many-peer mesh, site-to-site fabric, or any-peer-to-any-zone topologies. They coexist (both WireGuard) and are independent; a site can run either, both, or neither.

### 7. Secrets inventory & compromise isolation

This section answers two questions: **what secrets exist, where, and for how long**; and **how a fully-compromised home cluster is prevented from destroying the off-site backup** — the property that gives the backup role its entire value.

#### 7.1 Secrets inventory

Following the existing TAPPaaS convention (no central vault; secrets live in `/etc/secrets/` mode-600 and are generated in place — cf. [identity.nix](../../src/foundation/identity/identity.nix), [tappaas-cicd install](../../src/foundation/tappaas-cicd/)). Public keys are config, not secrets, and are omitted.

| # | Secret | Generated | Stored at | Lifecycle / rotation | If leaked |
| - | ------ | --------- | --------- | -------------------- | --------- |
| 1 | Satellite **infra-tunnel** WG private key | on satellite, first boot | satellite only | per-satellite; rotate = regen + re-exchange pubkey | impersonate satellite to home (home still only exposes role endpoints) |
| 2 | OPNsense **infra-tunnel** WG private key | on OPNsense | OPNsense only | rotate with #1 | impersonate home end |
| 3 | Satellite **SSH host key** | on satellite (persisted via `--copy-host-keys`) | satellite only | stable across rebuilds; rotate = reprovision | MITM of satellite management SSH |
| 4 | **Operator management key** authorized on the satellite | operator workstation / hardware token | **operator only — NOT on the cluster** | operator-controlled | full satellite root (see §7.3 — kept off the cluster on purpose) |
| 5 | Home-PBS **read-only sync token** (`Datastore.Read`/`Audit`) | home PBS | satellite's PBS remote config | per-satellite; revocable at home | read **ciphertext** home backups; cannot delete/decrypt |
| 6 | Satellite PBS local admin credential | satellite PBS | satellite only | local | control satellite datastore (still bounded by §7.3) |
| 7 | **Client-side backup encryption key** (DR linchpin) | home | **home** `/etc/secrets` + independent offline copy | long-lived; rotation re-encrypts | read/forge backup *content*; **loss = unrecoverable DR** |
| 8 | OPNsense **admin-WG** server key + admin client keys | on each device | OPNsense / admin laptops | per-device; revoke at OPNsense | join the admin VPN (still authenticates to OPNsense) |
| 9 | _(opt-in, Tier B)_ **Hetzner API token** | Hetzner portal | tappaas-cicd secret | **provision/teardown only — see §7.3** | create **and destroy** the VPS, incur cost |
| 10 | DNS provider API credential | existing | tappaas-cicd (reused from DNS-01) | existing lifecycle | alter public DNS records |
| 11 | _(transient)_ Satellite **provisioning credential** | per-install | ephemeral — see §7.3 | **revoked after install** | root on satellite *during* install only |

Roughly **eleven** credentials, but only **four live on the satellite** (#1, #3, #5, #6) and none of those can decrypt or delete the home-held data. The DR linchpin (#7) and the destroy-capable token (#9) live at home — and §7.3 governs how they (and the management path) are kept away from an attacker.

#### 7.2 Trust directions — data plane is already safe

The backup *data* path is isolated **by direction**, independent of any host hardening:

- **Satellite pulls; home holds no write/delete credential to the satellite datastore** (§3.1). Via the PBS protocol, a compromised home **cannot** erase the off-site copy.
- The satellite holds only a **read-only** token to home (#5) and **no decryption key**. A compromised satellite can read ciphertext, nothing more.
- Backups are **client-side encrypted at home** (#7); the satellite stores ciphertext.

Net: neither end's credentials let it destroy the other's data **over the backup protocol**. The residual risk is therefore entirely the **management plane** — can a compromised cluster get *root* on the satellite by another path?

#### 7.3 Compromise isolation — keeping a hacked cluster out of the vault (decided direction)

The threat: `tappaas-cicd` is the cluster's highest-value target (it already holds a root SSH key distributed to every node). If the satellite were managed the same way — **standing root SSH from `tappaas-cicd`** — then *compromise of the mothership = root on the vault = backups wiped and VPS destroyed*. That must be impossible. Five rules enforce it:

1. **No standing inbound management credential from the cluster.** `tappaas-cicd` does **not** hold a persistent root key on the satellite. This is the single most important rule and the deliberate exception to the normal "cicd manages everything" model (goal #4 yields to security here, for every satellite — see §7.3 uniform-application note).
2. **Provisioning credential is ephemeral (#11).** Install-time root access is operator-initiated and **revoked once provisioning completes**; the only key left authorized is the operator's out-of-band key (#4), which lives on an operator workstation/hardware token, never on the cluster.
3. **Updates are pull-based, not pushed.** The satellite runs NixOS `autoUpgrade` pulling a **pinned, signed** config ref; the cluster cannot forge a config the satellite will accept (signing key off-cluster). The satellite reaches out; nothing reaches in to manage it. (Revises §5.5's "remote `nixos-rebuild` from cicd".)
4. **Management is one-directional over the tunnel.** The satellite's **host firewall** forbids the home/tunnel side from reaching the satellite's SSH or PBS-admin. The infra tunnel carries satellite→home pulls and relayed public ingress only — it is **not** a path for home to administer the satellite.
5. **Immutable history via the pull model — NOT S3 Object Lock (superseded).** Immutability comes from *direction of control*, not WORM storage: the **satellite owns prune/GC/verify** and the **home cluster holds no delete credential** over the vault (§3.1), so a compromised cluster cannot erase off-site history. (The original plan — S3 Object Lock on the backend — is **not usable**: PBS does not support S3 Object Lock and enabling it corrupts the datastore, [Proxmox #6780](https://bugzilla.proxmox.com/show_bug.cgi?id=6780); impl-doc D16/Q8.) Local ZFS snapshots on the satellite datastore add defence-in-depth against satellite-local tampering, but the **pull-model direction is the load-bearing guarantee**. An attacker who somehow obtained the read-only sync token (#5) still cannot rewrite history (it is read-only). Note this is *weaker against a full satellite compromise* than the promised WORM would have been — satellite-local root could delete the local datastore — but the pull model preserves the property that *actually* matters here: **a compromised home cluster cannot reach out and destroy the off-site copy**.

Plus, for the destroy-capable **Hetzner token (#9)**: it is **never standing on the mothership** — supplied only for an operator-initiated provision/teardown and not persisted (a compromised cluster therefore cannot `hcloud server delete` the vault). Hetzner tokens cannot be scoped to "no delete", so non-persistence is the only real control.

**Result:** a total home-cluster compromise can, at worst, **stop new backups flowing** and read its own (already-held) data. It **cannot** reach back to delete, encrypt, or destroy the existing off-site history or the VPS. The vault survives the thing it exists to survive.

> **Uniform application (decided).** These rules apply to **every satellite**, regardless of role — not just backup-role ones. Rationale: one mental model ("a satellite is always semi-trusted and self-managing; the cluster never holds standing root over it") is far easier to reason about and audit than per-role management trust, and it removes any risk of a relay satellite later gaining the backup role while still carrying relaxed, cluster-rootable management. This is a deliberate, accepted departure from goal #4's "managed from `tappaas-cicd`" convenience for **all** satellites.

> **Superseded 2026-09-19 by §8.4.** The five rules above now apply to a **locked-down**
> satellite — the one that holds a pull copy of the home backups — not to every satellite.
> A satellite starts `managed`, like any other machine; `--lockdown` is the step that puts
> these rules in force. The risk the uniform rule guarded against, a relay gaining the
> backup role while cicd can still root it, is closed differently: the pull role is only
> enabled *by* the lockdown (§8.4.4).

---

### 8. Becoming a proper module (ADR-022)

> Added 2026-09-17. §5.1 says the satellite "breaks the usual TAPPaaS module
> mold" and ships "a config pair that mirrors the module convention". The
> ADR-022 ontology removes the reason for the exception: there is now a `kind`
> for what a satellite *is*, so it can be an ordinary module rather than a
> near-module managed alongside the real ones.

#### 8.1 What it is, in the new vocabulary

**`kind: machine`** (ADR-022f D1, leaf 3: *owns a system with an OS that is not a
Proxmox guest*). Note the word: 022f D2 renames the old `host` value to
`machine`, keeping **Host** as the *role* a machine, vm or lxc fills. A satellite
is a machine that fills a Host role for the `backup` application it carries.

| Field | Today | Aligned | Why |
|---|---|---|---|
| `kind` | `external-host` | **`machine`** | 022f D1/D2. `external-host` is not in the vocabulary, and it welded a kind to a trust boundary |
| `tier` | `foundation` | **`scope: site`** | 022e D1. It serves the whole Site and installs in `mgmt` |
| `status` | `external` | **`management: managed`** | 022g D3: `external` was never a maturity. TAPPaaS provisions the satellite and runs its lifecycle, so it is *managed* |
| `os` | `debian` | **`os.family: linux`, `os.id: debian`** | 022f D7, two levels |
| `roles` | `[reverse-proxy, admin-vpn, backup]` | unchanged, as a **facet** | 022h. Roles are what this machine is *for*, not what it is |

**A satellite is not `external`.** Under 022g D2 *external* means only "outside
this Site's Administrative Domain", and the satellite is the Site's own off-site
outpost — provisioned by it, keyed by it, wired into its `edge` zone. Off-site is
a location (ADR-022b), not a domain boundary. This matters for backup: ADR-012
§1.3 lists the satellite beside third-party PBS instances, and only the latter
are external.

#### 8.2 What is missing, mechanically

The satellite already ships `install.sh`, `update.sh` and `test.sh`, so it meets
the module contract. Three things keep it outside the model:

1. **Its config is written by hand.** `install.sh` instructs the operator to
   "Copy `satellite.json` → `~/config/satellite-<name>.json` and edit it",
   bypassing `copy-update-json.sh` — which is why the deployed config records no
   `.location` and no repository catalog entry, and why `module-manager list
   --resolution` reports it as *unresolvable*. It should be created the way every
   other module's config is.
2. **Its name does not follow the convention.** Deployed configs are
   `<module>` or `<module>-<environment>`, and `mgmt` takes no suffix — so a
   satellite in `mgmt` should be `satellite.json`. It is
   `satellite-satellite1.json`, where `satellite1` is an *instance*, a dimension
   the convention does not have. **Open:** either the convention grows an
   instance dimension, or a Site's satellites are one module with several hosts.
   ADR-022e D4 says scope is not multiplicity and names `satellite` as the
   example of a site-scoped module with several instances, so the question is
   live and belongs with that rib. *Settled by ADR-026 D6 and §8.4.1: the
   convention did grow an instance dimension — `config/<instance>.json`.*
3. **It is skipped by the sweep.** Marked `status: external` on 2026-09-17 so the
   update path steps over it (the archived/external check precedes the 3-way
   merge). That was a stop-gap while #659 made an unreconciled update fatal; it
   is removed by this alignment, not by another exception.

#### 8.3 Order of work

The field renames are a change to the *shape* of `config/`, so under ADR-025 D7
they ship as a numbered migration with a before→after fixture — together with
ADR-012's `placementState: consumed`, since a site with a satellite carries both.
Registering the module (catalog entry or `.location`) and settling the instance
naming are prerequisites: a migration that rewrites a config the resolver cannot
find would leave the module exactly as stranded as it is now.

#### 8.4 The satellite without satellite-manager (decided 2026-09-19)

The satellite becomes a module that `module-manager` adds, updates, tests and deletes
through the ordinary contract, and `satellite-manager` is retired. Two earlier positions
change with it: a satellite is **managed by default**, and the §7.3 isolation rules apply
only once it is **locked down** as a backup vault.

##### 8.4.1 A module like any other

| `satellite-manager` today | Becomes |
|---|---|
| `install <name> --public-ip … --sshkey …` | `module-manager module add satellite [--instance <name>] --public-ip … --sshkey …` → the module's `install.sh` |
| `update <name>` (never implemented) | the module's `update.sh`, run by the nightly sweep like any module |
| `status <name>` | the module's `test.sh`: tunnel handshake, OPNsense peer present, each role answering |
| `validate <name>` | the schema check `module add` runs (`schemas/satellite-fields.json`) |
| `remove <name>` | the module's `delete.sh`, run only by `module delete --decommission` (§8.4.5) |
| `admin …` | `network-manager wgvpn …` (§8.4.6) — it was never the satellite's |
| `lib/provision.sh`, `tunnel.sh`, `opnsense-wg.sh` | moved to `src/foundation/satellite/lib/`, sourced by the module's own scripts |

- **Instance name.** `config/<instance>.json`, as for every module (ADR-026 D6). With no
  `--instance` it is `satellite` — the module name, and `mgmt` takes no environment suffix
  (D6.4). A second satellite needs `--instance`. The config's `name` is the instance name,
  which is also what names the OPNsense peer (`tappaas-<instance>`) and the tunnel server.
  For one release the module still reads a legacy `config/satellite-<name>.json`.
- **Install options become config fields** that `module add` records: `host.publicIp`,
  the operator key, `roles`, `physicalLocation`, the S3 or volume backend. No hand-copied
  JSON. Provisioning still needs the operator's key through an agent-forwarded session
  (`ssh -A`), as before.
- **Where it lives.** Environment `mgmt`, `scope: site` — it serves the whole Site, like the
  firewall and the backup module; "off-site" is its `physicalLocation`, not an environment.
  It is in no home VLAN zone: its one address on the home side is its end of the `edge`
  tunnel, `10.255.0.0` (OPNsense is `10.255.0.1`). A public IPv4 is required — it is what a
  satellite is for.

##### 8.4.2 Managed by default

A satellite that `module add` creates is **`management: managed`**: the cicd's key stays
authorized, the cicd reaches it over the tunnel at `10.255.0.0:22`, and its `update.sh`
patches it in the nightly sweep with the same routine as `debianhost` (ADR-026 D3; reboots
follow `rebootOk`). The `edge` zone gains that one home→satellite allowance, from the cicd
only.

This is safe for the relay roles because they are blind (§2, §6.2): the reverse proxy passes
TLS it cannot read, the admin-VPN relay passes WireGuard it cannot read. A cicd that can
reach the relay learns nothing it could not already see at home.

##### 8.4.3 A managed satellite can be the Site's PBS

A managed satellite is a machine the backup module can use as a PBS Host, exactly as
ADR-012 §1.3 describes — pointing at it is the whole step:

```
config/backup.json   placementState: node,  node: <instance>
```

The backup module installs PBS on it, the PBS name becomes an alias of the instance
(ADR-012 §2.7), and the nodes push to `10.255.0.0:8007` over the tunnel; the `edge` zone
gains that allowance from the nodes. It is **not** external (§8.1): it is the Site's own
machine, somewhere else.

Because home can reach this PBS — and so can delete from it — it is not a protected copy.
`backup-manager validate` therefore requires a **buddy elsewhere that pulls it** and is
locked down (a second satellite per §8.4.4, or an ADR-024 buddy), and warns until one exists.

*Prerequisite:* ADR-012 §1.3 today adopts a PBS already serving on a machine but refuses to
install one onto a bare machine. That install is needed here, and serves `debianhost`
machines too.

##### 8.4.4 Lockdown — the satellite as a vault

`module-manager module modify <instance> --lockdown` turns a managed satellite into the
off-site vault. It is the only way to enable the `backup` role's **pull** from home, and it:

1. requires `backup.pull` to be configured, and refuses when the satellite is the Site's
   placement `node` (§8.4.3) — the Site's only copy cannot also be its protected copy;
2. sets up the pull (read-only token on the home PBS, `--remove-vanished false`, prune and
   GC owned by the satellite);
3. turns on unattended security upgrades with a reboot window outside the pull schedule;
4. closes the tunnel to home-initiated SSH and PBS administration (§7.3 rule 4);
5. removes the cicd's key — only the operator's out-of-band key remains;
6. records `management: unmanaged` (ADR-022g D1: registered, no lifecycle applies).

From then on §7.3's five rules hold. The sweep skips it because it is `unmanaged`, not
because it is a satellite; `test.sh` still checks it from the home side (tunnel, last pull).
There is no `--unlock`: returning to managed needs the operator's key on the satellite
itself, deliberately outside TAPPaaS.

##### 8.4.5 Delete and decommission

`module-manager module delete <instance>` **unregisters** the satellite, as for every
machine (ADR-026): it never runs the module's `delete.sh`. `--decommission` is the explicit
step that does: it removes the OPNsense peer and tunnel server, the `edge` rules for its
roles, and reverts the DNS names that point at it. The VPS itself is never touched —
destroying it stays with the operator's cloud account (§5.6).

##### 8.4.6 The admin VPN moves to network-manager

The admin VPN ends on OPNsense and works with no satellite at all: a Site with a public IP
connects directly (§6, ADMIN-VPN.md topology B). It belongs to the `network` module, so the
`satellite-manager admin` verbs move, unchanged in behaviour, to `network-manager`:

| `network-manager wgvpn …` | Does |
|---|---|
| `setup` | ensures the `tappaas-admin` WireGuard server on OPNsense (`:51821`, `10.255.1.1/24`), the `admin → mgmt` rule and the WAN rule — idempotent; the cicd install calls it after `network` |
| `add-peer --name N --pubkey K [--ip A] [--endpoint H:P]` | registers an admin device, assigns it an address in `10.255.1.0/24`, prints its client config |
| `remove-peer <name>` | removes a device |
| `list` | server key, rule status, peers |
| `config <ip/32> <host:port> [privkey]` | prints a device's client config again |

`add-peer`'s endpoint default is unchanged: a satellite carrying the `admin-vpn` role, else
the Site's public IP. The satellite's `admin-vpn` role stays a satellite role — it opens the
UDP relay on the satellite; the VPN itself is network's.

##### 8.4.7 makerfloss (the one existing satellite)

makerfloss runs the only satellite in existence (`satellite-satellite1.json`: relay roles,
`status: external`). It is converted by hand, not by a migration:

1. migration 0008 records its `moduleSource` (already shipped);
2. rename the config to `config/satellite1.json` — keeping the name keeps the OPNsense peer
   and DNS names;
3. remove `"status": "external"` (the §8.2 stop-gap) and set `management: managed`;
4. add `physicalLocation`;
5. authorize the cicd key on the satellite, then check `module-manager module list
   --resolution` and the module's `test.sh`.

##### 8.4.8 What this changes elsewhere

- **§7.3** — the five rules apply from lockdown, not to every satellite (note there).
- **ADR-026 D5** — the satellite no longer *always* becomes `unmanaged`; only a locked-down
  one does.
- **ADR-012 §1.3** — a managed satellite is a PBS Host like any machine; a locked-down one is
  a pull buddy, never the Site's placement `node`.
- **The sweep** — it skips `management: unmanaged` instances, not satellites by name; the
  satellite exclusion added with migration 0008 goes.

##### 8.4.9 As built (2026-09-19, #670 — branch `wave1/g1.2-satellite`)

Built as decided, with these differences and gaps:

- **§8.4.2 — reached at its public address, not through the tunnel.** The mothership logs in
  at `address` (the public IPv4) with its key, as the sweep does any machine. That needs no
  new `edge` allowance, and it still works when the tunnel is the thing that is broken. sshd
  was already open with key-only login.
- **§8.4.1 — install options.** `--address`, `--roles` and `--physicalLocation` are general
  module fields (`roles` is new in `module-fields.json`, ADR-022h). The operator key is read
  from the forwarded agent (or `TAPPAAS_OPERATOR_KEY`), never taken to be the mothership's.
  The vault's settings moved from `backup` to `vault`: `module add` writes every module's
  backup *policy* into `backup`. Unattended-upgrades is off on a managed satellite, so no
  reboot bypasses `rebootOk`.
- **§8.4.4 — lockdown.** The read-only login is a `remote` peer of the satellite's name
  (non-propagating `DatastoreReader`), its password generated and handed to the satellite;
  the pull is root namespace only (`--max-depth 0`). The mothership's key is removed by the
  last on-host step (`set-management.sh`), and `unmanaged` is recorded only after a login
  with it is seen to fail. It needs a Site PBS (placement `node`) to pull.
- **§8.4.5 — DNS.** Nothing in TAPPaaS points at a satellite: its public DNS records are in
  the operator's DNS provider. `--decommission` also revokes a vault's `remote` grant.
- **§8.4.3 — the three open points, decided with the operator and built.** The datastore is
  a ZFS pool named `tankc*` on a volume attached to the VPS, so placement discovery treats it
  as it treats any machine. The satellite registers `<name>.mgmt.internal` at its tunnel end
  (`10.255.0.0`), so the PBS name aliases it unchanged and nodes push through the tunnel. The
  path is opened only while it is the PBS Host: an OPNsense rule `mgmt → 10.255.0.0:8007`,
  and the mgmt subnet admitted by the satellite's tunnel and host firewall to `:8007` only
  (`pbs-path.sh <instance> open|close`, called by the backup module and converged by the
  satellite's update). The backup module now installs PBS onto a bare machine (ADR-012 §1.3).
  The flow is for a Site without a local PBS: with the backup module a shim,
  `module-manager module modify backup --set node=<instance>` and its update install the PBS
  on the satellite. Moving an existing local PBS to a satellite is a relocation and not
  covered. Decommission is refused while the satellite is the PBS Host; `backup-manager
  validate` warns until something home cannot reach pulls it.
- The off-site check (`backup-manager validate`) finds a satellite by its module and counts
  it only when it holds a copy (the vault, or the PBS Host); a relay is not an off-site copy.

##### 8.4.10 `sshPort` — SSH to the mothership through the satellite (built 2026-10-20, #762)

For a Site whose firewall has no public inbound address (makerfloss: its WAN is behind an
upstream NAT it does not control), the satellite is the only public door, so a WAN port
forward to the mothership's SSH — what a Site with a public address does — cannot work.
`sshPort` gives that one door to `tappaas-cicd:22`.

- **Fields.** `sshPort` (absent or 0: off) and `sshAllow`, a list of IPv4 addresses or
  networks. `check-config.sh` (run by `module add` and `modify --set`, and by install,
  update and test on the deployed config) refuses `sshPort` without a non-empty `sshAllow`, a
  port the satellite uses itself (22, 80, 443, 51820, 51821, 8007), and `sshPort` on a
  locked-down satellite: a vault opens no path home (§7.3).
- **The source-address question, decided: an allow-list on the satellite.** Every relayed
  connection reaches the mothership from the tunnel end, `10.255.0.0`, so OpenSSH's
  PerSourcePenalties would count internet scanners and the operator as one source. The
  satellite admits only `sshAllow` — in its nftables and again in nginx `stream`, which sees
  the real client — and the mothership exempts `10.255.0.0/32` from the penalties
  (`PerSourcePenaltyExemptList`). A non-standard port alone was rejected: it hides from
  scanners, it does not keep them out.
- **Path.** Satellite: `tcp/<sshPort>` admitted from `sshAllow`, nginx passes it blind to
  `10.255.0.1:<sshPort>`. OPNsense: a port forward on the `wireguard` interfaces,
  `10.255.0.1:<sshPort>` from `10.255.0.0` → the mothership `:22`, and the edge rule
  `10.255.0.0/31 → mothership:22`. Both are named for the satellite instance, so they are its
  own, not the shared role rules: the update creates them while `sshPort` is set and removes
  them when it is not, and `--decommission` removes them. Turning it on opens home first;
  turning it off closes the satellite first.
- **Converging the satellite.** The update renders the satellite's nftables and nginx
  configuration and re-provisions only when it differs from the machine's (comments aside),
  which also brings files written by the retired `satellite-manager` under the module.
- **Exposure.** The mothership's sshd is reachable from the `sshAllow` sources over the
  internet, key-only (`PasswordAuthentication`, `KbdInteractiveAuthentication` and
  `PermitRootLogin` off) — what a Site with a public address already does directly, limited
  here to listed sources. The satellite stays blind: SSH authentication and the host-key
  check terminate on the mothership.

##### 8.4.11 `mail-relay` — a module's mail through the satellite (built 2026-11-21, #953)

A Site whose ISP blocks port 25 or gives its address no reverse DNS cannot run mail
directly. The module's ports are declared once (`network:nat` `natRules`); the Site decides
whether they arrive on the WAN or through a satellite.

- **A role, not a satellite kind.** `mail-relay` is one more role of the satellite module,
  chosen like the others and combinable with `reverse-proxy`, `admin-vpn` and the Site's PBS
  on a **managed** satellite. It is refused on a locked-down vault, as `sshPort` is: a vault
  opens no path home (§7.3), and this one forwards into a machine at home. A dedicated mail
  satellite is a second instance with only this role — worth it for real volume, since
  outbound mail is what gets an address blocklisted or reported, and on a shared satellite that
  would hit the websites too.
- **Fields.** The satellite names the modules it relays, `mailRelay.modules`; the ports come
  from those modules' own `natRules` (each entry's `externalPort`, TCP/UDP as both), never
  restated, and only those are forwarded. The module declares nothing new but an egress to the
  internet on TCP 25. Refused: a relayed port the satellite uses itself (22, 80, 443, 51820,
  51821, 8007, `sshPort`), a module named by two satellites.
- **Inbound: routed, no source NAT.** The satellite DNATs the declared ports arriving on its
  public address (not from the tunnel) to the tunnel's home end, `10.255.0.1`, and its forward
  chain passes only those. On OPNsense the module's `network:nat` forwards for a relayed module
  are made on the tunnel's own interface — the WireGuard instance assigned as `SAT_<NAME>` —
  instead of the WAN, and are not rdr-pass: each has a filter rule passing only the module's
  port, with reply-to the tunnel's gateway `SAT_<NAME>_GW` (the satellite's end), so replies go
  back through the satellite rather than out of the WAN. WireGuard admits only sources in a
  peer's AllowedIPs, so the satellite's peer carries `0.0.0.0/0`, with the instance's route
  installation off (the tunnel /31 stays a connected route). The module sees, logs and filters
  the sender's real address.
- **Outbound: TCP 25, IPv4 only.** `network:rules` writes the module's egress to the internet
  on TCP 25 with the tunnel's gateway (a policy route; module egress sorts before the zone
  rules); an outbound NAT on the tunnel interface makes it `10.255.0.1`; the satellite forwards
  it and masquerades it to its public address, which carries the reverse DNS and SPF. The
  satellite's AllowedIPs towards home stay the tunnel's home end, because of that NAT. Mail over
  IPv6 is not carried: the mail server sends over IPv4.
- **Ownership.** The satellite module owns the tunnel's half (the WireGuard settings, the
  interface assignment, its gateway, the outbound NAT, and the satellite's nftables and IP
  forwarding); the forwards and the policy route stay the module's, re-derived by its own
  services, which ask `config/` which satellite relays it. The satellite's update converges the
  paths: turned on, home first, then the modules' services, then the satellite; turned off, the
  satellite first, then the modules (held, see below), then the tunnel's objects.
  ~~`--decommission` sends the modules back to the WAN before it removes the tunnel.~~
  Superseded 2026-11-22: see *Amendment* below.
- **Trust.** The satellite stays a blind relay: it holds no mail, no TLS keys, no credentials.
  What changes is the tunnel's source check: a compromised satellite can inject packets with
  forged source addresses into the tunnel, where they meet the forwards' filter rules, which
  pass only the declared ports to the mail module's address — the same exposure a Site with a
  public address has on its WAN, plus the forged sources.
- **Alternative rejected: an nginx `stream` relay with PROXY protocol.** It would keep the
  tunnel's source check, but Postfix and Dovecot would then need different listeners (PROXY
  protocol) in the satellite and the direct scenario, so the module would no longer be the same
  in both. An SMTP relay MTA on the satellite (the August draft for the retired NixOS satellite)
  was dropped for the same reason and because the satellite would then hold mail.
- **Operator duties.** Reverse DNS for the satellite's address at the provider; Hetzner Cloud
  blocks outbound 25 and 465 on new accounts until a limit request is granted.
- **Reuse.** The forwarding is written as a relay of a module's declared ports, so
  `buddy-relay` (#795) can reuse it with its own outbound ports; only `mail-relay` is built.
- **Live test** (2026-11-21, on a netcup VPS, #953): the OPNsense API fields it relies on
  (filter rule `replyto`, the gateway's `fargw`/`monitor_disable`, outbound NAT
  `destination_port`, the WireGuard instance's `disableroutes`) are confirmed as written; mail
  works end to end with the workarounds the amendment below makes unnecessary.

**Amendment 2026-11-22 (#954–#960): never fall back to the WAN, and a hardened path.**

- **A relayed module never gets its forwards on the WAN** (operator decision). A
  `network:nat` field on the module, `natVia` (`wan` default, `satellite`), marks it relayed;
  a module named by a satellite's `mailRelay.modules` is relayed too. A relayed module whose
  satellite tunnel is not ready — no satellite names it, the tunnel is not assigned on
  OPNsense yet, or the satellite is being taken down (`TAPPAAS_RELAY_EXCLUDE`) — is **held**:
  `network:nat` makes no forward at all (an update sweeps any it had) and `network:rules`
  writes no TCP 25 egress (also held while the tunnel's gateway is missing on the firewall),
  with a warning; the module's install and update do not fail for it. Readiness of the tunnel
  is read from OPNsense (`nat-manager resolve-interface`, the gateway list), not assumed from
  config.
- **The satellite sets `natVia=satellite`** on the modules it names (through
  `set-module-field.sh`, so it is an operator field the module's updates keep), at install, at
  every update, and before decommission; it also marks modules still forwarded on its tunnel
  when the role goes. It never unsets it: putting a once-relayed module on the WAN is the
  operator's `--set natVia=wan`. *Set, not require*: requiring it would refuse a satellite
  naming a module not installed yet, and the documented order would then work one way only.
  An operator may still set it first, before the module declares ports.
- **Decommission and role off hold the modules** — forwards and outbound SMTP removed — instead
  of moving them to the WAN; a module that cannot be marked stops the decommission before
  anything is taken down. A satellite named before its modules declare ports (or are
  installed) is accepted with a warning and forwards nothing until they do.
- **MSS clamp (#960).** The tunnel's MTU is 1420 and the outside 1500; forwarded at L3, a
  full-size TCP segment (a TLS 1.3 ClientHello with a post-quantum key share) is lost in the
  tunnel. The satellite's `table ip relay` gets a forward chain at priority mangle that lowers
  the MSS of SYNs into and out of `wg-infra` to MTU − 40 = 1380 (only when larger). A fixed
  value rather than `rt mtu`: the SYN-ACK leaves by the 1500 uplink, so the route's MTU would
  not clamp the direction into the tunnel. Rendered into `/etc/nftables.conf`, so it survives
  reboots and is converged by every update. OPNsense's interface MSS is not set: every TCP
  flow through the tunnel is forwarded by the satellite, which clamps both directions, and
  OPNsense's own traffic to the satellite is not relayed. `reverse-proxy` is not affected:
  nginx terminates the TCP connection on the satellite.
- **Gateway before forwards (#959).** OPNsense offers a gateway created moments ago as a filter
  rule's `replyto` only after a while; the satellite's update waits for it (bounded, 180 s,
  reloading the interface and routing every 30 s) before any forward names it, and
  `nat-manager` removes an rdr whose filter rule is refused, so no half-made forward is left.
- **The InterfaceAssign patch is checked first (#958).** The tunnel is assigned through
  TAPPaaS's InterfaceAssign API patch, which `opnsense-ensure-patches` installs from the
  control plane's update only. Before it assigns anything, mail-relay compares the firewall's
  copy with the checkout's, runs `opnsense-ensure-patches` when they differ, and fails with that
  command when it stays stale.
- **Honest install, clean rollback (#955, #957, #956).** Everything that can refuse — the
  config checks, the patch, the logins, the rendering of the machine's config — runs before the
  first OPNsense object; from then on a failing install takes its OPNsense wiring away again
  (the same `sat_unwire` decommission uses). A mail-relay whose home side (interface, gateway,
  outbound NAT) cannot be set up fails the install instead of reporting success.
  `--decommission` removes the config unless `--archive` (an archived one blocked the next
  `module add`) and works with the config gone: the satellite's `delete.sh <instance> [name]`
  finds its objects by name (`tappaas-edge-<name>`) and takes nothing down when there are none;
  `module delete <instance> --decommission` reaches it for an instance named after its module.
  Adopting leftover objects at `module add` was rejected: a fresh key pair is generated anyway,
  so there is nothing to adopt but names.

---

## Consequences

### Positive

- **Public reachability without a public IP.** Sites behind CGNAT / dynamic IP / no-inbound can publish services, expose admin access, and hold off-site backups — closing the gap [network/DESIGN.md](../../src/foundation/network/DESIGN.md) only asserts ("can function with no public IPv4").
- **No commercial dependency in the data path** (goal #2). Ingress, admin VPN, and backup all run on operator-owned infra and TAPPaaS-managed software — no Cloudflare/Tailscale/ngrok, and no NetBird control plane required for the single-operator case.
- **Self-owned trust preserved.** The blind-relay/blind-vault stance means an off-premises node never holds plaintext or keys; a seized VPS yields ciphertext only.
- **Ransomware-resistant off-site backup.** Pull-only data flow + no standing cluster root mean a full home-cluster compromise cannot destroy the off-site copy (§7.3) — the property a 3-2-1 backup is supposed to provide. (The originally-planned S3 Object Lock WORM guarantee — which would have survived even a *satellite* compromise — is **not achievable**: PBS has no working S3 Object Lock, #6780; immutability rests on the pull model instead, §3.4/§7.3.)
- **Stable public DNS.** Records point at the satellite's fixed IP, eliminating dynamic-DNS churn at home.
- **Reuse over invention.** Leans on existing pieces — Caddy-on-OPNsense (ADR-005), `os-wireguard`, the `edge`/`netbird` overlay-zone pattern, the PBS multi-source model (#227), ADR-008 zone orchestration — rather than new mechanisms.

### Negative / costs

- **A new node to own and pay for.** Even a minimal relay is another host to provision, patch, monitor, and fund; the backup role adds storage cost (S3 usage by default, or a sized volume).
- **Bootstrap tooling.** The Debian default provisions over plain SSH (`provision-debian.sh`) — no novel dependency. The optional `--os nixos` path adds **`nixos-anywhere`** (the one genuinely novel tool for TAPPaaS, no in-tree precedent outside the Attic).
- **The satellite is a single point of failure for whatever flows through it.** If it dies, public ingress and admin-VPN (and backup sync) stop until it is rebuilt — though internal/on-LAN access and a real-public-IP path are unaffected. No HA in v1 (non-goal).
- **The first *optional* foundation module** (`src/foundation/satellite/`) — every other foundation module is always installed (§5.7).
- **Deliberately weaker `tappaas-cicd` control** over the satellite than over the rest of the cluster (§7.3) — a conscious trade of convenience (goal #4) for compromise isolation.
- **New operator-critical secret:** the client-side backup **encryption key** (#7) must be guarded and independently recoverable, or off-site DR is impossible.
- **Latency + bandwidth** for public traffic now take a detour through the satellite (and its provider's egress).

### Neutral / assumptions

- Assumes the operator can obtain a host with a stable public IPv4 and root SSH.
- Outbound UDP from the home site is available for the tunnel (with the `443/udp` fallback for hostile egress, §4.3).
- IPv6 is out of scope for v1 (§4.4.4); the satellite is the single IPv4 public path.
- The satellite trusts the VPS provider for *availability*, not for *confidentiality* (the blind-relay design is what makes that acceptable).

## Alternatives Considered

| Alternative | Why not |
| ----------- | ------- |
| **Commercial tunnel SaaS** (Cloudflare Tunnel, Tailscale Funnel, ngrok) | Hands public ingress — and often TLS termination — to a third party; contradicts the Trusted-Private-self-owned premise (goal #2/#3). |
| **NetBird for everything** | Solves *admin* mesh, not unauthenticated *public* ingress, and depends on a control plane. `admin-vpn` (§6) covers the single-operator case with plain WireGuard; NetBird remains for true mesh (§6.5). |
| **Terminate TLS at the satellite** | Edge caching/WAF, but puts cert keys + plaintext on off-premises hardware — rejected (§2 parked alternative). |
| **Satellite as a WireGuard hub** (decrypt + route admin traffic) | Simpler, but the satellite would see inner traffic in cleartext — rejected for the same trust reason (§6.3). |
| **Push backups to the satellite** | Hands the home side delete rights on the off-site copy, defeating ransomware resistance — rejected for pull (§3.1). |
| **`tappaas-cicd`-managed satellite (standing root)** | Matches the normal model, but makes mothership compromise = vault destruction — rejected for self-managing isolation (§7.3). |
| **Caddy-layer4 / Traefik as the relay** | Third-party/experimental build, or dynamic-discovery overkill — rejected for nginx `stream` (§5.8). |
| **Dynamic DNS only (no satellite)** | Tracks a changing IP but does nothing for CGNAT / no-inbound, and still requires port-forwarding the operator may not control. |

## Implementation Plan (phased)

1. **Foundation & schema** — create `src/foundation/satellite/` (`satellite.json`/`.nix`, `satellite-manager`, `install.sh`/`update.sh`/`test.sh`); add the `edge` overlay zone + the `admin` overlay zone to `zones.json` and the zones schema; define the role-gated firewall entries for the ADR-008 `opnsense` provider.
2. **Tunnel** — `os-wireguard` peer on OPNsense (home dials out, keepalive); satellite WireGuard listener; `/31` addressing; verify handshake + least-privilege `edge` rules.
3. **Provisioning** — `satellite-manager install` via `nixos-anywhere` (Tier A portal default; Tier B `hcloud` opt-in); on-node WG key generation + pubkey read-back; ephemeral provisioning credential + operator out-of-band key; pull-based `autoUpgrade`.
4. **reverse-proxy role** — nginx `stream` passthrough (`:443`/`:80`) with PROXY-protocol v2; Caddy-on-OPNsense configured to trust it; `dns-manager` points records at the satellite; end-to-end public HTTPS probe.
5. **admin-vpn role** — OPNsense admin-WG road-warrior + `admin` overlay zone → mgmt; satellite blind UDP relay of `adminWgPort`; MTU tuning; verify full management-plane reach.
6. **backup role** — **official PBS on the Debian satellite with a local datastore** (`provision-backup.sh`); register home PBS as a pull remote (`--remove-vanished false`, read-only token); client-side encryption at home; **immutability via the pull model** (satellite owns prune/GC; home holds no delete credential) — S3 Object Lock is not viable (#6780); reuse #228 verify/prune schedule.
7. **Hardening & docs** — host firewall (one-directional management), compromise-isolation review (§7.3), **`README.md` + `INSTALL.md`** for the module and the **conditional install-flow reference** (§5.9), operator runbook + DR drill, decommission path.

## Testing Strategy

- **Tunnel:** handshake comes up; survives a home-WAN IP change (roaming + keepalive); `443/udp` fallback works on a UDP-restricted egress.
- **Ingress (`test.sh`):** public HTTPS to a fronted name resolves satellite → tunnel → Caddy; Caddy logs show the **real client IP** (PROXY-protocol working) so ADR-005 zone ACLs still apply; HTTP→HTTPS redirect works.
- **admin-vpn:** an admin peer reaches node `:8006`, OPNsense UI, PBS `:8007`, and SSH to a host; confirm the satellite cannot decrypt the session (blind relay).
- **backup:** a pull sync replicates home → satellite (**local PBS datastore on Debian**); data lands **encrypted**; a **restore from the satellite** to a clean PBS succeeds *with* the key and fails *without* it (proves encryption + key-criticality).
- **Compromise isolation (the headline tests):**
  - With the satellite's read-only token, attempts to delete/prune the home datastore are denied.
  - **Pull-model immutability holds:** the home cluster has **no credential** that can delete or prune the satellite datastore (prune/GC is satellite-owned) — so a compromised home cannot erase the off-site copy. (S3 Object Lock is *not* tested — it is not viable, #6780.)
  - Simulated `tappaas-cicd` compromise has **no standing credential** that deletes satellite backups or `hcloud`-destroys the VPS.
  - The home/tunnel side **cannot** open an SSH/PBS-admin session to the satellite (one-directional management).
- **Lifecycle:** `install` → `update` (pull-based) → `decommission` is clean; removal reverts tunnel/zone/DNS and falls back to the prior reachability model.
- **Negative:** satellite offline degrades gracefully (internal access unaffected); a malformed/poisoned config ref is rejected by signature check.

## Acceptance

> **Live status (2026-09-02, Debian satellite `37.27.5.237`).** Module scaffolding, `edge`/`admin` zones, WireGuard tunnel (home-dials-out), Tier-A provisioning, `reverse-proxy` (`:80` 308 through the tunnel), and `admin-vpn` (blind UDP relay → OPNsense) are **live-validated**. `backup` role is implemented (official PBS on Debian) but the full pull round-trip and the reverse-proxy **HTTPS** path (needs a wildcard cert on the rebuilt cluster) are **not yet exercised live**. The per-item boxes below are tracked in detail in the [implementation doc](../design/ADR-010-implementation.md) stage tracker.

- [x] `satellite` module scaffolding (`src/foundation/satellite/`: `satellite.json`/`.nix`, `satellite-manager`, install/update/test) created and documented.
- [x] `edge` + `admin` overlay zones and role-gated firewall rules added to `zones.json`/schema and reconciled by the ADR-008 `opnsense` provider.
- [x] WireGuard tunnel: home-dials-out + keepalive verified; `/31` addressing; least-privilege `edge` rules confirmed.
- [x] Provisioning works (Tier A default, **`--os debian`**), with the ephemeral provisioning credential **revoked** post-install and the operator out-of-band key the only standing access (Debian uses `unattended-upgrades`; the `--os nixos` path uses `autoUpgrade`).
- [ ] reverse-proxy: `:80` passthrough live (HTTP 308 through the tunnel ✓); **public HTTPS passthrough + Caddy-sees-real-client-IP (PROXY-protocol v2) still to exercise live** (needs a wildcard cert on the rebuilt cluster).
- [x] admin-vpn: full management-plane reach via WireGuard verified; satellite confirmed blind (nftables DNAT relay → OPNsense admin-WG).
- [ ] backup: official PBS on Debian + local datastore implemented; **pull sync + client-side encryption + restore-with-key round-trip still to prove live** (needs a home PBS + read-only token). Immutability via the **pull model**, not Object Lock (#6780).
- [ ] Compromise-isolation tests pass: a simulated cluster compromise cannot delete or destroy the off-site vault or VPS (home holds **no delete credential** over the satellite datastore — pull model).
- [x] `README.md` + `INSTALL.md` (+ `DESIGN.md`) authored; the **conditional install-flow reference** (§5.9) still to be wired into the main install runbook.
- [ ] Operator runbook + DR drill (incl. **encryption-key recovery**) and decommission path documented.
- [x] Status advanced from **draft** → **Accepted (implemented, Debian variant)** — reconciled to the shipped design (this 2026-09-02 pass).
