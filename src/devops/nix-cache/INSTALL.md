# Nix cache — Installation

Primary audience: TAPPaaS admin.

## Prerequisites

The foundation (`cluster:vm`, `templates:nixos`, `backup:vm`, `network:proxy`, `network:rules`).

## Install

```bash
module-manager add nix-cache
```

## Post-install

1. Make a token on the VM, for example one that may create caches and push to them:

   ```bash
   ssh tappaas@nix-cache.<zone>.internal sudo atticd-atticadm make-token \
     --sub ci --validity 30d --pull 'builds' --push 'builds' --create-cache 'builds'
   ```

2. On the machine that pushes:

   ```bash
   attic login site https://nix-cache.<domain>/ <token>
   attic cache create site:builds            # add --public for a public cache
   attic push site:builds ./result
   ```

3. `attic cache info site:builds` shows the cache's substituter URL and public key for the
   machines that pull.

## Verification

```bash
cd src/devops/nix-cache && ./test.sh nix-cache
```

| Check | Expect |
|---|---|
| atticd, ncps | active |
| ncps from the mothership | answers; a path comes through with cache.nixos.org's signature; no usage reporting |
| Attic | a throwaway private cache: push with a token; anonymous pull 401, token 200; removed again |
| `https://nix-cache.<domain>/` | reaches Attic through the site's proxy |

## Troubleshooting

**`attic push` says "0 already cached, N in upstream".** Those paths are on cache.nixos.org;
Attic does not store them again. That is intended.

**A token stopped working.** Tokens expire; make a new one. Revoking one before it expires
means changing the signing key (`/var/lib/atticd-secrets/env`), which ends every token.
