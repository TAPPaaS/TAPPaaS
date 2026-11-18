# Hosting tappaas.org: hrossen and three Hetzner servers

**Status:** DRAFT 0.1 (2026-11-18). For the operator's review. Related: #930 (artifact
repository), #931 (self-hosting TAPPaaS), `docs/design/915-hetzner-single-node.md` (TAPPaaS on
Hetzner), `src/foundation/backup/BUDDY.md` and `RESTORE.md` §2.

## 1. The question

tappaas.org will be served by TAPPaaS itself: Forgejo, Woodpecker, Artifact Keeper, the Nix
cache, the documentation, and Authentik in front of them. It is tested first as the `tappaas`
environment on hrossen (`tappaas.hrossen.dk`). Later three Hetzner servers run a TAPPaaS system
that is primary or backup for tappaas.org. Which arrangement gives the most availability for
the least complexity: hot standby, hot-hot, or something in between?

## 2. Two kinds of service, two answers

What tappaas.org serves falls into two planes with very different properties:

| | **Distribution plane** | **Collaboration plane** |
|---|---|---|
| What | release images (template, firewall), Proxmox install media, the Nix cache of TAPPaaS builds, mirrored container images, read-only git clones, the documentation | Forgejo issues, pull requests and pushes; Woodpecker pipelines; Artifact Keeper and Attic writes; Authentik accounts |
| Traffic | almost all reads, by every TAPPaaS site, large (GBs per install) | writes by a handful of developers |
| Integrity | **signed** (release tags, `SHA256SUMS.sig`, Nix signatures, image digests) | the application's own database |
| Can two sites serve it at once? | **yes**: content-addressed and signed, so any copy is as good as the original | **no**: Forgejo, Woodpecker, Authentik and Artifact Keeper are single-writer (one database, one repository store); there is no multi-master for any of them |

So the answer is not one mode for everything:

- **Distribution: hot-hot.** Every site that holds a copy serves it, all the time. A consumer
  picks from an ordered list of upstreams (#931's upstream list) and falls back on failure;
  signatures make a stale or hostile copy harmless (it can only withhold).
- **Collaboration: one primary, one warm standby.** One site is the writer at any time.
  Failover is a deliberate, one-command promotion, not automatic: two writers (split brain)
  would be far worse than an hour of read-only.

## 3. Inside the Hetzner system: one cluster of three, Proxmox HA

The three Hetzner servers are **one TAPPaaS site, one Proxmox cluster** (915 §4, alternative B):

- **Three nodes give quorum** without a QDevice: one node may fail and the cluster keeps
  deciding.
- **Every guest under Proxmox HA with ZFS replication** (`pvesr`, every 5–15 minutes, the same
  pool name `tanka1` on all three). A node that dies has its guests started on another node from
  the last replica: automatic, RPO = the replication interval, RTO about 2–3 minutes. This is
  "hot standby" at the VM level, given by Proxmox, with no application changes. Ceph would give
  RPO 0 but wants 10 GbE, more disks and more memory; ZFS replication is enough for this
  workload.
- **The firewall moves with HA** only if its WAN address follows it: a **public subnet on the
  vSwitch** (915 §4.2, recommended) or a Robot failover IP switched by a hook.
- **Corosync wants low latency**: keep the three servers in one location, or in FSN1 and NBG1
  (a few ms apart); not HEL1 (~25 ms). The vSwitch reaches across those locations.
- **Backups**: the site's PBS on one node's second disk set, plus Hetzner Storage Box or a backup
  buddy for the off-site copy (BUDDY.md: always pulled).

This handles the common failure (a server or its disk) on its own. What it does not handle is
losing the whole Hetzner system: a provider incident, a network-zone outage, a mistake that
breaks the site. That is what the second site is for.

## 4. Across sites: Hetzner primary, hrossen warm standby

| Role | Hetzner (3 nodes) | hrossen |
|---|---|---|
| tappaas.org collaboration plane | **primary** (writer) | **warm standby** |
| tappaas.org distribution plane | serves (hot) | serves (hot) |
| development, staging, rehearsal | — | the `tappaas` environment, other test environments |

Why Hetzner as primary: datacentre power and network, routed public addresses, bandwidth for
every site's installs. hrossen stays the development and test site and becomes the standby.
(Before Hetzner exists, hrossen's `tappaas` environment is the primary.)

### 4.1 Keeping the standby warm

The standby has the **same modules declared** (the `tappaas` environment with Forgejo,
Woodpecker, Artifact Keeper, nix-cache), installed but idle or stopped, with its own network
identity, names and certificates. Its data comes from the primary:

1. **Backup buddy**: hrossen's PBS pulls the primary's backups of those guests over the buddy
   tunnel, hourly (or after each nightly backup plus an extra midday run). RPO ≤ 1 hour.
2. **Distribution content** is synced continuously and independently (§5), so the read side
   never depends on the standby being promoted.
3. **Identity**: each site has its own Authentik. The `tappaas` organisation, its developers
   group and its users are declared in `config/identities` on both sites (the same JSON files,
   kept in a small git repository). Passwords and passkeys are per site: a developer enrols once
   at each, or both Authentiks federate to one upstream identity provider later.

### 4.2 Failover (primary lost) and failback

1. Decide, and stop writes at the old primary if it is reachable (avoid two writers).
2. On hrossen, for each collaboration module:
   `backup-manager restore restore <module> --from <primary's guest> --yes --start`
   (RESTORE.md §2: the primary's disks into the standby's guest, keeping the standby's network
   identity), then `module-manager module update <module>`, which rewrites the OIDC client from
   the standby's Authentik and the module's own addresses.
3. Point tappaas.org's collaboration names at hrossen (DNS, TTL 300 s, by the DNS provider's
   API).
4. Failback is the same in the other direction, after the primary is rebuilt: pull hrossen's
   backups, restore, switch DNS.

RTO: about 30–60 minutes, mostly restore time for Forgejo's repositories and Artifact Keeper's
store. Measured on the spike: a 128 GiB-referenced Artifact Keeper guest restored in 171 s.

### 4.3 Why not hot-hot for the collaboration plane

- None of the applications has multi-master replication. Forgejo would need PostgreSQL
  streaming replication (#284 first) *and* a synchronised repository store *and* a single
  writer for both; a hot read-only Forgejo replica gives little that the git mirrors of §5 do
  not already give.
- Automatic failover between two sites needs a third party to decide (a witness), or it
  produces split brain on a network partition. With a handful of developers, an hour of
  read-only plus a one-command promotion is the better trade.
- Revisit when Forgejo federation or a managed PostgreSQL with a replicated object store makes
  a real active-active Forgejo possible.

## 5. The distribution plane in detail

Both sites, and any community mirror, serve the same content:

| Content | Primary produces | Every serving site holds | Consumers verify by |
|---|---|---|---|
| git (TAPPaaS, Community) | Forgejo | a Forgejo pull mirror | signed release tags |
| template and firewall images | Woodpecker builds (KVM runners, #415) | Artifact Keeper generic repo or Forgejo release, synced | `imageSha256`, `SHA256SUMS.sig` |
| Proxmox ISO, auto-install assistant | mirrored from Proxmox | generic repo | Proxmox's checksums |
| TAPPaaS Nix closures | the builder pushes to Attic | Attic, synced with `attic push` from the primary (or ncps with the primary's Attic as upstream) | the Attic cache key |
| container images in `image-pins.json` | — | an OCI remote in Artifact Keeper (cache on demand) | digest |

DNS for the distribution names can point at **both** sites (two A records, or the upstream list
in `site.json` names both explicitly). A consumer's fallback order is its own; nothing has to be
switched when one site is down.

## 6. A paid daily-patched channel

The same split holds (#931): its git branch, closures and images are distribution content,
served only to token holders from **entitled** repositories (Artifact Keeper tokens, revocable
one by one; Attic private caches, tokens expire). Both sites hold them, so subscribers have the
same hot-hot reads. Entitlement data (who holds which token) is collaboration-plane state and
follows the primary/standby rule.

## 7. What it needs that does not exist yet

1. **A DNS provider with an API for tappaas.org** (Hetzner DNS or deSEC): wildcard certificates
   by DNS-01 on both sites before any failover, and scripted DNS switching. one.com (hrossen.dk)
   has none in TAPPaaS today.
2. **Cluster features on Hetzner**: VXLAN `lan` over the vSwitch, the vSwitch public subnet, HA
   and replication setup (915 §7).
3. **The upstream list in `site.json`** and the consumers that read it (#931).
4. **Sync jobs** for the distribution plane (pull mirrors are built in; release assets, Attic
   and the generic repositories need a job, ideally a Woodpecker pipeline on the primary).
5. **A failover runbook and command**: the restore-and-update sequence of §4.2 as one verb per
   environment, rehearsed between hrossen and the Hetzner system.
6. **Identity declared in git** for the `tappaas` organisation, applied on both sites.

## 8. Recommendation

- Hetzner: one three-node cluster, Proxmox HA with ZFS replication, firewall WAN on a vSwitch
  public subnet. Automatic recovery from a server failure.
- tappaas.org collaboration plane: Hetzner primary, hrossen warm standby fed by hourly backup
  buddy pulls, manual one-command promotion, RPO ≤ 1 h, RTO under an hour.
- tappaas.org distribution plane: hot-hot on both sites (and any mirror), signed content,
  consumers with an upstream list.
- Until Hetzner exists: hrossen's `tappaas` environment is primary for both planes; the design
  is tested there first.
