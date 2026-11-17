# Spike #930 results (hrossen, environment test, 2026-11-17)

| # | Test | Result |
|---|---|---|
| N1 | spike-nix-test (VMID 950): atticd + ncps from nixpkgs 26.05 modules | installed, both answer |
| N2 | ncps pull-through of cache.nixos.org (hello) | narinfo + nar 200 cold and warm |
| N3 | ncps signatures | keeps cache.nixos.org's Sig and adds its own: clients need not trust ncps |
| N4 | ncps defaults | reports anonymous metrics to otlp.ncps.dev unless analytics are disabled — a module must turn it off |
| N5 | Attic push of paths in cache.nixos.org | skipped by design ("5 in upstream") |
| N6 | Attic push of a locally built 20 MB path | public 72 MiB/s; private deduplicated |
| N7 | Attic read policies | anonymous public 200, anonymous private 401, subscriber token 200, expired token 401 |
| N8 | Nix client from the private cache (netrc token, cache key) | nix copy rc 0 |
| N9 | Attic token revocation | none: JWT with expiry only; revoking one means rotating the server secret (all tokens) — short validity + reissue |
| Z0 | spike-zot-test (VMID 951): the full zot 2.1.23 release binary | **dynamically linked** (glibc), not static: needs autoPatchelfHook to run on NixOS; then up |
| Z1 | docker.io on demand (alpine 3.20) | ok; digest via zot == upstream digest |
| Z2 | ghcr.io on demand (karakeep 0.34.1, 487 MB) | cold 109 s (site WAN), warm 1.1 s |
| Z3 | quay.io on demand (prometheus/busybox) | ok |
| Z5/Z6 | pull by digest; `docker pull` through zot | ok |
| Z7 | push: anonymous refused; pusher to public/ and private/ | as designed |
| Z8 | read: anonymous public ok, anonymous private refused, subscriber private ok, subscriber push refused | as designed |
| Z9 | skopeo on NixOS without /etc/containers/policy.json | needs `--insecure-policy` or virtualisation.containers (client-side note) |
| O1/O3 | template `tappaas-nixos.qcow2.zst` (545 MiB) via `oras push`/`pull` | ok, sha matches `imageSha256` |
| O2/O4 | 4 GiB random file via oras | push 8 s, pull 4 s, sha identical |
| O5 | the layer's digest **is** the file's sha256 = `imageSha256` | `curl /v2/<repo>/blobs/sha256:<imageSha256>` fetches the template without oras |
| Z10 | footprint | zot RSS 60 MB; VM 467 MB used of 2 GB; 5.1 GB data after the tests |
| A0 | spike-ak-test (VMID 952): AK 1.11.14 / web 1.11.2, compose trimmed (PostgreSQL 18, backend, web, Caddy) | up after one fix: the backend runs as uid 1001, its storage dirs must be chowned (upstream does it in an init container) |
| A1 | docker.io remote (alpine 3.20) | cold 1.7 s, warm 0.1 s, digest == upstream |
| A2 | ghcr.io remote (karakeep 487 MB) | cold 150 s (site WAN), warm 1.4 s |
| A3 | `docker pull` through AK | ok |
| A4/A5 | local OCI repos: anonymous push refused, admin push ok; anonymous read public ok, private refused | as designed |
| B1/B2 | subscriber user with a read grant on oci-private (`POST /api/v1/permissions`) | reads, cannot push |
| B3/B4 | subscriber API token (scopes read:artifacts, read:repositories, 30 days) | reads private; cannot push; **revoked individually, refused 2 s later** |
| P1 | PyPI remote (`pip download requests`) | cold 2.0 s, warm 0.4 s |
| N1 | npm remote (express + left-pad) | cold 2.0 s, warm 0.7 s |
| G1 | `github` remote: the template from GitHub Releases at the same path | cold 4.6 s, warm 1.6 s, sha == `imageSha256` |
| G2/G3 | 4 GiB generic file | streamed PUT 14 s (201, checksum recorded), anonymous GET 4 s, sha identical. `curl --data-binary` OOM-killed (client-side: use `-T`) |
| G4 | private generic repo | anonymous 401; signed-in user without a grant 404 |
| G5 | re-upload to an existing path | 409 (write-once) |
| A6 | footprint, trimmed | containers ~230 MB (PostgreSQL 138, backend 49, Caddy 30, web 12); VM 704 MB used of 8 GB; PostgreSQL 75 MB |
| N10 | a Nix client (spike-zot) copying ffmpeg's closure through ncps, trusting only cache.nixos.org's key | 278 paths, 1.1 GB unpacked: cold 6 s, warm 2 s, rc 0 |
| T1 | teardown: `module-manager delete --remove` of the three | rc 0 each; no VM 950–952 or zvol on any node; no config, CMDB or backup entry |
| T2 | mothership known_hosts, /tmp scratch, ~/spike-930 | removed |
| T3 | DHCP leases of the three names on the firewall (dnsmasq) | left to expire 2026-11-18 ~19:45 (normal for any deleted VM) |

## Not tested in this round

- Sign-in through Authentik (OIDC, groups → roles) for AK and Zot: needs `identity:identity` wiring and a browser sign-in.
- A Woodpecker pipeline pushing with a scoped token.
- Backup and restore through `backup:vm`, and AK's PostgreSQL consistency across a restore.
- Forgejo packages (stack B's hosted language packages): not touched, the site's Forgejo is in the rossen environment.
- A real WAN outage with the mothership on ncps.

## Round 2 (2026-11-17, evening)

| # | Test | Result |
|---|---|---|
| R2-N0 | spike-nix-test reinstalled with `analytics.reporting.enable = false` | no calls to otlp.ncps.dev in its journal |
| R2-W1 | ncps with the VM's internet egress blocked (IPv4 + IPv6): a cached path | 200 in ~1 ms |
| R2-W2 | the same: an uncached path | 404 after 3.0 s (no hang) |
| R2-W3 | `nix-cache-info` during the outage | 200: `update-os`'s `binary_cache_reachable()` probe passes, so a config-only update can go on |
| R2-W4 | a Nix client copying a cached closure during the outage, ncps its only substituter | rc 0 |
| R2-W5 | egress restored: the uncached path | 200 in 0.12 s |
| R2-S0 | spike-ak-test reinstalled at AK **1.11.12**, with `backup:vm`; seeded: 4 repositories, user `ci` with read+write grants, a 50 MB marker file, cached alpine | healthy at first start (the uid-1001 chown now in the nix) |
| R2-P1 | pipeline step in a container (python:3.13-slim pulled **through AK's Docker Hub remote**), `twine upload` to a private PyPI repo with the ci token | uploaded; readable with the token |
| R2-P2 | skopeo container copying an image into oci-private with the ci token | rc 0 |
| R2-P3 | the same token to a repository without a grant | refused |
| R2-P4 | generic upload with the token | `Authorization: Bearer <token>` or `X-API-Key` → 201; as a basic-auth password → 401 (the registry protocols take basic auth, the REST API does not) |
| R2-P5 | Attic: a CI token with push on `builds` only | push to builds ok; push to `releases` refused; creating a cache refused |
| R2-U1 | upgrade AK 1.11.12 → 1.11.14 with `module-manager update` (the nix pin bumped; database migrations in between) | updated; "Database migrations complete"; healthy |
| R2-U2 | data across the upgrade | repositories, grants, 50 MB marker (sha same), cached alpine, the uploaded PyPI package, the pushed image: all there and readable |
| R2-U3 | upgrade warnings | the OCI reindex flags 1 "hollow" tag in the Docker Hub remote as unpullable, yet every cached image pulls: a multi-platform index whose other platforms were never fetched. Noise, but the wording would alarm an operator |
| R2-B1 | `backup-manager backup spike-ak-test` (PBS, snapshot mode, VM running) | rc 0, 100 s |
| R2-B2 | damage: the 50 MB marker deleted, repository oci-other deleted | marker 404 |
| R2-B3 | `backup-manager restore restore spike-ak-test --yes` (in place, same VMID) | rc 0, 171 s; the VM is left stopped (start it, or `--start`) |
| R2-B4 | after `qm start`: AK and PostgreSQL from the live snapshot | healthy 1.11.14; oci-other back; marker back, sha256 identical; grants, cached image, PyPI package all there |
| R2-B5 | the restored VM's name | it booted as `spike-ak`, the hostname in the spike's nix, while an install into `test` names the VM `spike-ak-test`: its DHCP lease and DNS name changed. A module must take its hostname from `vmname`, not hard-code the module name (spike/authoring point) |
| R2-O1 | Authentik sign-in (OIDC) | **not testable in `test`**: the environment publishes no domain, so `identity:identity` skips OIDC registration by design ("no OIDC redirect URI can exist"). Needs a published name |
| R2-T1 | teardown: both modules deleted (`--remove`), restore point of VMID 952 purged on PBS (GC started) | no VM 950–952 or zvol, no config, no backup entry, no CMDB row; known_hosts, ~/spike-930 and the spike's update-os logs removed |
| R2-T2 | DHCP leases (spike-ak, spike-nix-test, spike-zot-test) | expire by themselves within 24 h |
