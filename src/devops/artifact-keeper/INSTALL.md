# Artifact Keeper — Installation

Primary audience: TAPPaaS admin.

## Prerequisites

1. The foundation, with identity (Authentik).
2. A DNS name under the environment's domain (`artifact-keeper.<domain>` by default): sign-in
   needs an address a browser can be sent back to.

## Install

```bash
module-manager add artifact-keeper
```

This creates the VM, applies its NixOS configuration (PostgreSQL, Caddy, the two containers),
registers Artifact Keeper with Authentik and publishes `artifact-keeper.<domain>` to the site's
zones.

## Post-install

1. Open `https://artifact-keeper.<domain>` and sign in with Authentik once.
2. Make yourself an administrator, then update once:

   ```bash
   module-manager module modify artifact-keeper --set 'artifactKeeperAdmins=["<authentik username>"]'
   ```

3. Create the repositories you want, for example a cache of Docker Hub: **Repositories → New**,
   format Docker, type Remote, upstream `https://registry-1.docker.io`. Then
   `docker pull artifact-keeper.<domain>/<repo>/library/alpine:3.22`.

## Verification

```bash
cd src/devops/artifact-keeper && ./test.sh artifact-keeper
```

| Check | Expect |
|---|---|
| PostgreSQL, the environment unit, both containers, Caddy | active |
| `/health` | healthy (database, storage), the pinned version |
| ports 8080, 3000, 5432 | loopback only |
| the UI and `/v2/` through the VM's Caddy | answer |
| sign-in | Authentik configured |
| an anonymous repository create | refused |
| `https://artifact-keeper.<domain>/health` and `/v2/` | answer through the site's proxy |
| the VM knows the proxy's hop and the site's networks; guest access on | yes |
| from outside: the UI, the API, sign-in, a write on a download path | 403 |
| the built-in admin's password on a package path | 403 |
| each declared repository | exists, with its visibility |
| with a public and a private repository: a canary anonymously, refused without a token, with a scoped token | 200, refused (the code is shown), 200; token revoked, canaries removed |
| from outside (`TAPPAAS_OUTSIDE_PROBE=<ssh destination>`) | `test-public.sh` passes there |

## Troubleshooting

**Sign-in fails with "redirect URI mismatch".** The address changed since install:
`module-manager module update artifact-keeper` re-registers the application.

**A large upload is cut off.** Artifact Keeper refuses uploads over 10 GiB
(`MAX_UPLOAD_SIZE`); set a larger one in `/var/lib/artifact-keeper/local.env` and restart
`artifact-keeper.service`. Upload with a streaming client (`curl -T`), not `--data-binary`,
which reads the whole file into memory.

**Uploads or the API answer 403 "Only the public download paths are reachable from outside the
site" from inside.** The VM does not know the site's networks yet, or they changed:
`module-manager module update artifact-keeper` reads them from the proxy and writes
`/var/lib/artifact-keeper/caddy.env`.

**The log says a tag is "hollow".** After an upgrade the reindex flags multi-platform images
whose other platforms were never fetched. The image still pulls; nothing to do.
