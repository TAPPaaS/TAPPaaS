## Spike, round 2 (hrossen, environment `test`, 2026-11-17)

spike-ak (Artifact Keeper, now with `backup:vm`) and spike-nix (Attic + ncps, analytics off) reinstalled; torn down afterwards, the PBS restore point purged.

| | Result |
|---|---|
| **Upgrade** AK 1.11.12 → 1.11.14 with `module-manager update` (database migrations in between) | updated and healthy; repositories, grants, a 50 MB file (sha identical), cached images and an uploaded PyPI package all kept. The upgrade's OCI reindex warns that a cached Docker Hub tag is "hollow" and unpullable, yet it pulls: a multi-platform index whose other platforms were never fetched. Noise, but alarming wording |
| **Pipeline pushes** with a CI user's scoped token, each step in a container | Python package built and uploaded with `twine` (its base image pulled *through* AK's Docker Hub remote); image pushed with skopeo; build output to a generic repo; the same token refused on a repository without a grant. The REST API takes the token as `Bearer` or `X-API-Key`, the registry protocols as a basic-auth password |
| Attic CI token (push on `builds` only) | push to builds ok; push to `releases` refused; creating a cache refused |
| **WAN cut** on the ncps VM (IPv4 + IPv6 egress blocked) | cached paths served (~1 ms), a Nix client copied a cached closure; an uncached path 404 after 3 s (no hang); `nix-cache-info` stays 200, so `update-os`'s reachability probe passes and a config-only update can go on; back to normal when egress returns |
| **Backup and restore** through `backup-manager` (PBS, snapshot mode, VM running) | backup 100 s; marker file and a repository deleted; restore in place 171 s (VM left stopped); after start AK and PostgreSQL healthy, the deleted repository and file back, sha identical |

Points for the module:

- A module must take its **hostname from `vmname`**: the spike hard-coded `spike-ak`, an install into `test` is named `spike-ak-test`, and after the restore the VM registered the wrong DHCP/DNS name.
- ncps: `services.ncps.analytics.reporting.enable = false` (on by default).
- Artifact Keeper's storage needs `chown 1001:0`; its restore leaves the VM stopped (`--start` in an automated restore).

**Still open: Authentik sign-in.** It cannot be tested in `test`: the environment publishes no domain, so `identity:identity` skips OIDC registration by design (no redirect URI can exist). It needs a published name (a domain for `test`, or a spike install in the site's main environment, reachable from the home zones only) and a person signing in.

Results table: `spike/930/RESULTS.md` on the local branch `spike/930-artifacts`.
