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
