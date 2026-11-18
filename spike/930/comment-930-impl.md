## Implementation (2026-11-18, on `main`)

Two modules in `src/devops` (`92f8b44bc`…`205722efe`):

**`artifact-keeper`**: Artifact Keeper 1.11.14 / web 1.11.2 as pinned containers on the VM's loopback; PostgreSQL 17 and Caddy from nixpkgs (Caddy splits the API and package protocols from the UI, upstream's route list). No OpenSearch, no scanners. Backend HTTP and gRPC, UI and PostgreSQL on 127.0.0.1 only. Sign-in with Authentik (`identity:identity`, groups reflected as Artifact Keeper groups; local passwords off except the built-in admin's break-glass); `artifactKeeperAdmins` makes Authentik users administrators after their first sign-in.

**`nix-cache`**: Attic (`services.atticd`, published) for the site's own builds, and ncps (`services.ncps`, inside the site) as the cache of cache.nixos.org, usage reporting off, 100 GB LRU. `test.sh` 8/8 (ncps signature passthrough; a private Attic cache: push with a token, anonymous 401, token 200).

Both pass `module-manager validate --blueprint`; catalog entries, image pins and the stack README/INSTALL are updated. Installed, tested and torn down in the default environment first.

**Running for good** since 2026-11-18 as `artifact-keeper-tappaas` in the new `tappaas` environment on hrossen (TAPPaaS's own development: Forgejo, Woodpecker, Artifact Keeper), at `artifact-keeper.tappaas.hrossen.dk`: internet-facing, sign-in limited to the Authentik group `tappaas-developers` (`identity:identity` now honours `gateGroups`). `test.sh` 18/18, the Authentik sign-in included.

Found on the way:
- PostgreSQL's `ensureUsers` runs in `postgresql-setup.service` (order after it).
- Artifact Keeper listens on all interfaces unless `BIND_ADDRESS` and `GRPC_BIND_IP` say otherwise.
- Its sign-in refuses an issuer on a private address (an SSRF guard); inside the site the identity name resolves to the DMZ gateway, so the module sets `SSO_ALLOW_PRIVATE_IPS` (sign-in only; repository remotes and webhooks keep the guard).

Next: an `artifact-keeper:repo` service (a repository and a scoped token for a consumer such as Woodpecker); `nix-cache` in the `tappaas` environment; the mothership's substituters on ncps.
