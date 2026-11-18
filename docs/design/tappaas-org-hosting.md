# Hosting tappaas.org: hrossen and three Hetzner servers

**Status:** DRAFT 0.2 (2026-11-18). For the operator's review. 0.2 adds the failure scenarios,
the roles of the two sites (Hetzner on the production channel, hrossen on development and
staging), how git, releases, Nix closures and images move between them, the delivery pipeline
from a commit to a site, fencing of the single writer, and the version-skew question of a
standby that runs a newer channel than the primary. Related: #930 (artifact repository), #931
(self-hosting TAPPaaS), ADR-028 (channels), ADR-033 (signed releases),
`docs/design/915-hetzner-single-node.md` (TAPPaaS on Hetzner), `src/foundation/backup/BUDDY.md`
and `RESTORE.md` §2.

## 1. The question

tappaas.org will be served by TAPPaaS itself: Forgejo, Woodpecker, Artifact Keeper, the Nix
cache, the documentation, and Authentik in front of them. It is tested first as the `tappaas`
environment on hrossen (`tappaas.hrossen.dk`). Later three Hetzner servers run a TAPPaaS system
**on the production channel**, next to hrossen, and both host TAPPaaS. How do the two stay in
sync, who pulls from whom, and what happens in each failure, so that development and delivery
keep going when one piece is lost (as with Codeberg's outage of 2026-11-18)?

## 2. Principles

1. **Two planes, two answers.** What can be verified by a signature is served by every site at
   once (hot-hot). What is a database with one writer has exactly one writer at a time
   (primary and warm standby). §3.
2. **Trust the signature, not the server** (ADR-033). Release tags, `SHA256SUMS.sig`, Nix
   signatures and image digests are checked by the consumer, so any copy is as good as the
   original. A lost or hostile site can only withhold, and withholding is caught by the
   staleness check (#931).
3. **No site is its own only upstream.** A site never updates solely from itself: the Hetzner
   system updates from hrossen and the public forges, hrossen from the Hetzner system and the
   public forges. A release that breaks one site can still be fixed from the other.
4. **Release keys live with people, not with sites.** CI builds; a release manager signs on a
   hardware key (ADR-033). Losing or compromising a site never lets anyone mint a release.
5. **Push on events, reconcile on recovery, no idle polling.** A publisher pushes to every
   serving site when something is published; each site reconciles against a peer's signed
   index when it comes back from an outage. Nothing polls Codeberg on a timer.
6. **Promotion is a decision.** Moving the writer from one site to another is one command run
   by a person, fenced by DNS (§7). Two writers are worse than an hour of read-only.
7. **The channel order is the canary.** Changes reach hrossen (unstable, then staging) weeks
   before they reach the Hetzner system (production). The site that serves the world runs
   only what has soaked.

## 3. Two kinds of service

| | **Distribution plane** | **Collaboration plane** |
|---|---|---|
| What | release images (template, firewall), Proxmox install media, the Nix cache of TAPPaaS builds, mirrored container images, read-only git, the documentation | Forgejo issues, pull requests and pushes; Woodpecker pipelines; Artifact Keeper and Attic writes; Authentik accounts |
| Traffic | almost all reads, by every TAPPaaS site, large (GBs per install) | writes by a handful of developers |
| Integrity | signed | the application's own database |
| Two sites at once? | **yes**, hot-hot | **no**: every application is single-writer, none has multi-master |

## 4. The two sites and their roles

| | **Hetzner** (3 nodes, one cluster) | **hrossen** |
|---|---|---|
| Its own channel (site.json) | **production** (`stable`) | **unstable** (`main`), with the `test` environment and the staging train |
| tappaas.org collaboration plane (the forge) | **primary**: the writable Forgejo, Woodpecker's server, Authentik for developers | **warm standby** (§7), plus the development work itself |
| tappaas.org distribution plane | serves, hot (most of the bandwidth: datacentre line) | serves, hot (a home line: second choice for bulk) |
| CI runners | Woodpecker agents for release builds | Woodpecker agents with KVM (#415) for PRs, main and the template/firewall images |
| Daily paid-channel train | no: a production site is not a test site | yes, on a dedicated environment (§9) |
| Its upstream list | hrossen, then Codeberg + GitHub | Hetzner, then Codeberg + GitHub |

Before Hetzner exists, hrossen's `tappaas` environment holds both planes, as it does today.

### 4.1 Inside the Hetzner system

The three servers are **one TAPPaaS site, one Proxmox cluster** (915 §4, alternative B):

- **Three nodes give quorum** without a QDevice.
- **Every guest under Proxmox HA with ZFS replication** (`pvesr` every 5–15 minutes, pool
  `tanka1` on all three). A dead node's guests start on another node from the last replica:
  automatic, RPO = the replication interval, RTO 2–3 minutes. Ceph would give RPO 0 but wants
  10 GbE, more disks and more memory.
- **The firewall moves with HA** only if its WAN address follows it: a public subnet on the
  vSwitch (915 §4.2, recommended) or a Robot failover IP switched by a hook.
- **Corosync wants low latency**: one location, or FSN1 + NBG1; not HEL1.
- **Backups**: PBS on a second disk set, plus a Storage Box or hrossen as backup buddy.

## 5. How each kind of content moves

| Content | Produced where | How it reaches the other site | How a consumer verifies | After an outage |
|---|---|---|---|---|
| **git** (TAPPaaS, Community) | the primary forge | Forgejo **push mirror, on every push**, to the standby forge and to Codeberg/GitHub as public mirrors | signed release tags | the next push catches up; a developer's clone holds any commit the standby missed |
| **issues, PRs, CI history, Authentik accounts** | the primary | PBS backup, pulled by the standby's PBS (backup buddy) hourly | — | — |
| **release images** + `SHA256SUMS(.sig)` | Woodpecker builds on hrossen's KVM runners from the signed tag; the release manager signs | the publish pipeline **pushes to every serving site's Artifact Keeper** (and to GitHub Releases while consumers still read there) | `imageSha256`, signature | the site's reconcile job reads a peer's signed release index and fetches what it lacks |
| **Nix closures** | the build pipeline | `attic push` to **each** site's Attic | each Attic's cache key; consumers list both keys in their upstream list | reconcile: copy missing paths of the current releases' closures from the peer |
| **container images** in `image-pins.json` | upstream registries | each site's OCI proxy in Artifact Keeper, **pre-warmed** at each boundary from `image-pins.json` | digest | pre-warm runs again on recovery |
| **the website** (tappaas.org, later tappaas.biz) | the Documentation pipeline (MkDocs) | pushed to a lazysite instance in each site's DMZ, two A records: `docs/design/tappaas-org-website.md` | TLS | the next push |
| **Proxmox ISO** | download.proxmox.com | each site mirrors the stock ISO and the assistant | Proxmox's checksums | the same |

Push at publish time keeps both sites current without either polling; the reconcile on
recovery covers whatever a site missed while it was down. The **signed release index**
(`release/releases.json` with its signature) is the manifest both use: it names every artifact
of every release with its digest, so "what should I have" is answered by signed data, not by
trusting the peer's listing.

**Codeberg while it is still the canonical forge (now):** our forges hold **mirrors fed by
Codeberg's own push mirror** (or a Codeberg webhook that calls our `mirror-sync` API), so
nothing here polls Codeberg. When the forge moves to tappaas.org (the ADR of #931 decides), the
direction flips: our primary pushes to Codeberg, which stays the public face and a third copy.

### 5.1 Names in DNS

- **Collaboration**: one name per service (`forge.tappaas.org`, `ci.…`), **one A record**, TTL
  300 s, pointing at the primary. Moving it is the promotion (§7).
- **Distribution**: a **name per site** (`dl-hz.tappaas.org`, `dl-hr.tappaas.org`, the same for
  `cache-` and `registry-`) listed in order in each consumer's upstream list, plus a
  convenience name (`dl.tappaas.org`) with both A records for humans. Round-robin alone is not
  failover: a client that hits the dead address fails unless it tries the next, so the TAPPaaS
  consumers use the explicit list.
- tappaas.org needs a DNS provider with an API (Hetzner DNS or deSEC): DNS-01 certificates on
  both sites in advance, and a scripted switch.

## 6. From a commit to a site: the delivery pipeline

```
developer ──push/PR──▶ forge (primary) ──push mirror──▶ standby forge, Codeberg, GitHub
                          │
                    Woodpecker: lint, unit tests, guest builds  ──attic push──▶ Attic (unstable cache)
                          │ merge to main
                          ▼
   hrossen test env: continuous deployment of main, nightly --deep (exists today)
                          │ boundary (ADR-028, every two weeks): tappaas-train
                          ▼
   staging tag, signed by the release manager ──▶ images built from the tag on KVM runners
                          │                        SHA256SUMS signed ─▶ publish to both sites
                          ▼
   staging sites update (hrossen envs, lab2, makerfloss)          ──▶ two weeks of soak
                          │ next boundary
                          ▼
   production tag ──▶ the Hetzner system updates itself, then every production site
```

- **Continuous deployment stops at test.** `main` deploys continuously only to hrossen's
  `test` environment. Staging and production move at boundaries, or by an urgent fix
  (ADR-028 D12/D15), as today.
- **The Hetzner system updates from hrossen first** (principle 3) and updates itself one
  **guest at a time with HA**: a guest that fails its module test rolls back from its
  pre-update snapshot before the next one starts. The forge is updated last, after
  distribution, so a bad release never takes the tool that fixes it down first.
- **The paid daily channel** branches off production: a daily train run on hrossen (§9)
  produces a signed daily tag, its closures and images, and publishes them to the entitled
  repositories on both sites.

## 7. One writer: promotion and fencing

**Which site is the writer is decided by DNS.** At start and every few minutes, the forge
modules ask whether `forge.tappaas.org` resolves to their own site. If it does not, Forgejo runs
in read-only (mirror) mode and Woodpecker's server does not accept pipelines. The DNS provider
is the third party that settles the question: a primary that comes back after a partition sees
that the name has moved and does not start writing. This is the fence; it costs one lookup.

**Failover** (primary lost):

1. Decide. If the old primary is reachable, put it read-only.
2. On the standby: for each collaboration module,
   `backup-manager restore restore <module> --from <primary's guest> --yes --start`, then
   `module-manager module update <module>` (new OIDC client from the standby's Authentik, its
   own addresses).
3. Move the collaboration names (one API call per name).
4. Developers re-push anything newer than the last backup from their clones (git loses
   nothing that exists in a clone; issue and PR comments since the last backup are lost).

RPO: git close to zero (push mirrors on every push and developers' clones), the rest ≤ 1 hour.
RTO 30–60 minutes, mostly restore time (the spike restored a 128 GiB-referenced Artifact Keeper
guest in 171 s).

**One command.** Steps 2–3 become one verb per environment (`environment-manager promote
tappaas --from <site>`), rehearsed in both directions before tappaas.org depends on it.

## 8. Version skew: a standby on a newer channel

hrossen runs `main`; the Hetzner system runs `stable`. The standby copies of the forge modules
on hrossen therefore run code up to four weeks newer than the primary's. Consequences:

- **Failover is an upgrade** (stable → main): the module update after the restore migrates the
  data forward. Supported, as every update is.
- **Failback is a downgrade** (main → stable), which no module supports: Forgejo and Artifact
  Keeper refuse a database a newer version migrated.

Three ways to deal with it. **Decided 2026-11-18 (operator): A, fail back forward.**

| | How | Cost |
|---|---|---|
| **A. Fail back forward** (decided) | After a failover, the rebuilt primary takes the forge back only once production has reached the version the standby ran, at the next boundary or two | the standby serves as primary for up to four weeks; acceptable for a rare event |
| B. A production-pinned environment on hrossen | The standby environment follows `stable` while the rest of hrossen follows `main`: a **channel per environment**, which TAPPaaS does not have (the channel is per site today, ADR-028 D11) | a new feature; worth it only if A turns out too slow |
| C. A small third site on production as the standby | e.g. a single Hetzner server, or makerfloss, on `stable` | another site to run |

## 9. Failure scenarios

| # | Failure | Effect without this design | With this design |
|---|---|---|---|
| 1 | **Codeberg down** (as now) | no pushes, issues or PRs; sites cannot clone or update; bootstrap fails | developers work on the forge (once primary) or push to the self-hosted mirror; sites fall through their upstream list to a TAPPaaS site |
| 2 | **GitHub down** (Releases, Actions) | no images: new installs and template updates fail; no image builds | images come from either site's Artifact Keeper; builds run on our KVM runners |
| 3 | **cache.nixos.org, Docker Hub or ghcr.io down, or an image removed** | mothership builds and app pulls fail | each site's ncps and OCI proxy serve what was cached; the pre-warm at each boundary means every pinned image and current closure is held |
| 4 | **A Hetzner node or disk fails** | — | Proxmox HA restarts its guests on another node in 2–3 minutes (§4.1); nobody acts |
| 5 | **The whole Hetzner system lost** (provider incident, account, a mistake) | tappaas.org down | distribution: consumers fall through to hrossen at once. Collaboration: promotion to hrossen (§7), RTO under an hour |
| 6 | **hrossen down** (power, ISP, the failing tankc1, the home line) | development and the train stop | tappaas.org unaffected. Development continues against the forge; the train waits, or runs on a Hetzner test environment for an urgent fix |
| 7 | **Partition between the sites**, both alive | risk of two writers | DNS fencing: only the site the name points at writes; mirrors and backups catch up when the link returns |
| 8 | **A bad release reaches production** | every production site, the Hetzner system included, breaks | soaked two weeks on staging first; the Hetzner system updates guest by guest with snapshot rollback, the forge last; the fix comes from hrossen (principle 3) as an urgent fix (D12) |
| 9 | **A site is compromised** | it could serve tampered code | it cannot sign: consumers reject anything unsigned; withholding is caught by the staleness check; its tokens are revoked, the other site carries on |
| 10 | **A developer account is compromised** | arbitrary pushes | branch protection on the forge, merges by review, release tags only by the release manager's hardware key; a malicious commit never becomes a release on its own |
| 11 | **Data loss by mistake** (a repository or issues deleted) | — | git: any mirror or clone; issues: PBS on both sites, plus the off-site copy |
| 12 | **DNS provider down or the domain lapses** | names stop resolving | consumers keep the last resolved addresses briefly; the upstream list also names Codeberg/GitHub; domain on auto-renew with two contacts; an alternative domain listed in the upstream list as a last entry |
| 13 | **Let's Encrypt unavailable or rate-limited** | new certificates fail | wildcard certificates by DNS-01, renewed 30 days ahead on both sites; nothing depends on issuing at failover time |
| 14 | **The release manager unavailable** | no new releases | a second release manager with their own hardware key in site.json's signer list (ADR-033 allows several) |

## 10. What it needs that does not exist yet

1. **A DNS provider with an API for tappaas.org**, and a DNS-01 module for both sites.
2. **The forge's role check** (§7): read-only unless the collaboration name points here.
3. **The publish pipeline** that pushes images, `SHA256SUMS` and closures to every serving site,
   and the **reconcile job** against a peer's signed release index.
4. **The pre-warm** of each site's OCI proxy from `image-pins.json` at each boundary.
5. **The upstream list in `site.json`** and the consumers that read it (#931), with per-site
   names and keys.
6. **`environment-manager promote`**: restore, update and DNS move as one verb, rehearsed both
   ways.
7. **Cluster features on Hetzner**: VXLAN `lan` over the vSwitch, the public subnet, HA and
   replication (915 §7).
8. **Identity declared in git** for the `tappaas` organisation, applied on both sites.
9. A decision on **Codeberg's role** after the forge moves.

## 11. Order of work

1. **Now, while Codeberg is the forge:** Codeberg push mirror into the `tappaas` Forgejo on
   hrossen (no polling); hrossen's sites get the hrossen mirror as their second upstream once
   the upstream list exists.
2. **The release index and publish pipeline** on hrossen: images built by Woodpecker,
   published to hrossen's Artifact Keeper and still to GitHub Releases.
3. **Hetzner up on `stable`**, installed from hrossen's mirror (the first proof of #931), with
   its own distribution copies kept by the publish pipeline.
4. **DNS for tappaas.org, the role check and `promote`**; rehearse failover and failback.
5. **Move the forge**: the Hetzner system becomes primary, hrossen the standby, Codeberg a push
   mirror.

## 12. Recommendation

- Hetzner: one three-node cluster on the **production channel**, Proxmox HA with ZFS
  replication, primary for the forge and main server of the distribution plane.
- hrossen: development, CI with KVM runners, the train and the daily paid-channel run; warm
  standby for the forge; second distribution site.
- Distribution hot-hot on both sites, pushed at publish time and reconciled on recovery from a
  signed index; consumers pick from an ordered list of per-site names.
- Collaboration single-writer, fenced by DNS, promoted by one command; fail back forward at the
  next boundaries (§8 A, decided) until a channel per environment is worth building.
