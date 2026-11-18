## Implementation, first cut (2026-11-18)

Two modules in `src/devops`, on the local branch `spike/930-artifacts`, installed on hrossen in the default environment:

**`artifact-keeper`** (VMID 352): Artifact Keeper 1.11.14 / web 1.11.2 as pinned containers on the VM's loopback; PostgreSQL 17 and Caddy from nixpkgs (Caddy on :80 splits the API and package protocols from the UI, upstream's route list). No OpenSearch, no scanners. Sign-in with Authentik (`identity:identity`, groups reflected as Artifact Keeper groups; local passwords off except the built-in admin's break-glass). `artifactKeeperAdmins` makes Authentik users administrators after their first sign-in. Published to the site's zones only (the proxy's default), not the internet. Backend HTTP and gRPC, UI and PostgreSQL on 127.0.0.1 only. `test.sh`: 14 passed.

**`nix-cache`** (VMID 353): Attic (`services.atticd`, :8080, published) for the site's own builds, and ncps (`services.ncps`, :8501, inside the site) as the cache of cache.nixos.org, usage reporting off, 100 GB LRU. `test.sh`: 8 passed (ncps signature passthrough; a throwaway private Attic cache: push with a token, anonymous 401, token 200, removed again).

Both pass `module-manager validate --blueprint`; catalog entries, image pins and the stack README/INSTALL are updated.

**Not yet published, so no Authentik sign-in yet.** Under `dnsMode=per-service` a name is published only when it has a public DNS A record; `artifact-keeper.hrossen.dk` and `nix-cache.hrossen.dk` have none, so they are reachable at `*.rossen.internal` only and `identity:identity` registered nothing. With the records in place, `module-manager module update artifact-keeper` (and `nix-cache`) publishes them and registers the sign-in.

Found on the way: PostgreSQL's `ensureUsers` runs in `postgresql-setup.service` (order after it); Artifact Keeper listens on all interfaces unless `BIND_ADDRESS` and `GRPC_BIND_IP` say otherwise.

Next: the sign-in test once published; an `artifact-keeper:repo` service (a repository and a scoped token for a consumer such as Woodpecker); the mothership's substituters on ncps.
