## Spike, round 1 (hrossen, environment `test`, 2026-11-17)

Three throwaway VMs, installed with `module-manager add … --environment test` and torn down afterwards: **spike-ak** (Artifact Keeper 1.11.14, compose trimmed to PostgreSQL, backend, web and Caddy), **spike-zot** (Zot 2.1.23) and **spike-nix** (Attic + ncps from the nixpkgs 26.05 modules).

### Results

| | Artifact Keeper (trimmed) | Zot |
|---|---|---|
| Docker Hub / ghcr.io / quay.io on demand | ok; digests = upstream; 487 MB image cold 150 s (site WAN), warm 1.4 s | ok; digests = upstream; same image cold 109 s, warm 1.1 s |
| Push / read policies | anonymous push refused; public read anonymous; private read refused | the same |
| Subscriber access | user + read grant per repository; **API token, revoked on its own, refused 2 s later** | htpasswd user with read on `private/**` (the access list is in the config file) |
| 4 GiB file | generic repo: PUT 14 s, GET 4 s, sha identical; write-once (409 on re-upload) | `oras`: push 8 s, pull 4 s, sha identical |
| The NixOS template (545 MiB) | `github` remote serves it **at the GitHub path**: cold 4.6 s, warm 1.6 s, sha = `imageSha256` | pushed as an OCI artefact; **its blob digest is `imageSha256`**, so a plain `curl …/blobs/sha256:<imageSha256>` fetches it |
| PyPI / npm proxies | `pip` cold 2.0 s / warm 0.4 s; `npm` cold 2.0 s / warm 0.7 s | — (OCI only) |
| Memory | ~230 MB for all containers (PostgreSQL 138 MB); the 4–8 GB figure is OpenSearch and the scanners | 60 MB |
| Snags | the backend runs as uid 1001: storage must be chowned; no OpenAPI served, the API found from its error messages | the full release binary is **dynamically linked**: needs `autoPatchelfHook` on NixOS (not in nixpkgs) |

**Nix**

- **ncps**: pull-through of cache.nixos.org works. It **keeps cache.nixos.org's signature** next to its own, so a client trusting only cache.nixos.org's key copied ffmpeg's closure (278 paths, 1.1 GB) through it: cold 6 s, warm 2 s. It **reports anonymous metrics to otlp.ncps.dev by default**: a module must turn that off.
- **Attic**: public and private caches. Anonymous read of public 200, of private 401; subscriber token 200; expired token 401; deduplicated across caches; a Nix client reads the private cache with the token in a netrc file. Paths already in cache.nixos.org are skipped on push, by design. **No revocation of a single token**: JWTs with expiry only, so short validity and reissue.

### What it changes

- Artifact Keeper's weight was the main argument against it, and trimmed it is light: 230 MB. Functionally it had the most to offer for both uses: per-subscriber tokens that can be revoked, grants per repository, language proxies, and the GitHub Release path served as-is. Its risk is still the project: young, one main maintainer, frequent releases with migrations, docs that lag the code.
- Zot did everything asked of it and is the smallest, but it is OCI only, and its access list lives in a config file: fine for a few fixed users, awkward for many subscribers coming and going.
- Nix is **Attic (hosted, private caches) + ncps (proxy)** either way; both fit on one small VM.

Leaning now: **stack A (Artifact Keeper + Attic + ncps)**, with the module's contract (`artifacts:repo`, the three read policies, tokens) written so that Zot + Forgejo packages can replace it if Artifact Keeper does not hold up.

### Round 2, not tested yet

- Sign-in through Authentik (OIDC, groups → roles) for Artifact Keeper (and Zot's OIDC/API keys).
- A Woodpecker pipeline pushing an image, a package and a Nix closure with scoped tokens.
- Backup and restore through `backup:vm`; Artifact Keeper's PostgreSQL across a restore; an upgrade across an Artifact Keeper release with a migration.
- Forgejo packages (stack B's hosted language packages).
- The mothership with ncps as a substituter during a WAN outage.

Spike modules and the full results table: branch `spike/930-artifacts` (local), `spike/930/`.
