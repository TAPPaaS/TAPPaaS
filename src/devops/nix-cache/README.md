# nix-cache — Nix binary caches

Primary audience: TAPPaaS admin.

Two Nix binary caches on one VM, both from nixpkgs:

- **[Attic](https://github.com/zhaofengli/attic)** (Apache-2.0) keeps what the site builds with
  Nix. A cache is public (anyone may pull) or private (pulling needs a token); pushing always
  needs a token. Attic signs each cache with its own key, stores each file once across all
  caches, and skips paths cache.nixos.org already has.
- **[ncps](https://github.com/kalbasit/ncps)** (MIT) is a cache of cache.nixos.org for the
  site's builders. It keeps cache.nixos.org's signatures, so a client that trusts only
  cache.nixos.org needs no new key, and it keeps serving what it has when the internet is
  gone: an uncached path is a quick 404, not a hang.

## What you get

| Capability | Access from | How |
|------------|-------------|-----|
| Push a build to a cache | the site's zones | `attic push <server>:<cache> <path>` with a push token |
| Pull from a public cache | the site's zones | substituter `https://nix-cache.<domain>/<cache>` and the cache's public key |
| Pull from a private cache | the same | the same, with a pull token in Nix's netrc file |
| A cache of cache.nixos.org | the site's builders (mgmt zone) | substituter `http://nix-cache.<zone>.internal:8501`, with cache.nixos.org kept as fallback |

## How it is built

- A NixOS VM with `services.atticd` (port 8080, published as `nix-cache.<domain>` to the site's
  zones) and `services.ncps` (port 8501, inside the site only).
- **Tokens** are signed by a key made once on the VM and are valid until they expire; Attic
  cannot revoke a single token. Give machines short-lived tokens and issue new ones.
- **Retention:** Attic collects paths not pulled for 90 days (per cache:
  `attic cache configure --retention-period`). ncps keeps at most 100 GB and trims the least
  used every night.
- **ncps reports no usage statistics** (upstream's default is on).
- Data: Attic's SQLite database and chunks, ncps's store, all on the VM's disk and in its
  backup.

## What is not included

- Pointing the mothership's substituters at ncps: a later step, in the mothership's own
  configuration.
- Sign-in with Authentik: Attic has no user interface; access is by token.

## Requirements

- 2 cores, 2 GB RAM, 256G thin disk.

## Dependencies

| Service | Why |
|---|---|
| `cluster:vm`, `templates:nixos` | the VM and its NixOS configuration |
| `backup:vm` | the VM and both caches, backed up |
| `network:proxy` | `nix-cache.<domain>` (Attic) through Caddy, for the site's zones |
| `network:rules` | the firewall rules for ports 8080 and 8501 |
| `logging:logs` (optional) | the VM's logs in Loki |
