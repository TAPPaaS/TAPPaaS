# artifact-keeper — Artifact Keeper

Primary audience: TAPPaaS admin.

[Artifact Keeper](https://github.com/artifact-keeper/artifact-keeper) (MIT) is an artifact
repository. It keeps what the site builds (container images, packages, files) and caches the
public registries those builds and the site's machines pull from, so they keep working when an
upstream is slow, rate-limited or down.

## What you get

| Capability | Access from | How |
|------------|-------------|-----|
| The web UI: repositories, artifacts, access, tokens | the site's zones (people in home, work and mgmt; every service zone) | `https://artifact-keeper.<domain>` — Sign in with Authentik |
| A cache of a public registry (Docker Hub, ghcr.io, quay.io, PyPI, npm, Go, Maven, GitHub Releases …) | the same | a **remote** repository: clients use `https://artifact-keeper.<domain>/<format path>/<repo>/…` instead of the upstream |
| Your own images, packages and files | the same | a **local** repository; push with a token |
| One address for several repositories | the same | a **virtual** repository grouping local and remote ones |
| Machine access (CI pipelines, other sites) | the same | an API token per user or service account, scoped (`read:artifacts`, `write:artifacts` …), with an expiry, revocable on its own |

Package paths: OCI images `artifact-keeper.<domain>/<repo>/<image>:<tag>`, PyPI
`/pypi/<repo>/simple/`, npm `/npm/<repo>/`, files `/general/<repo>/<path>`. A `github` remote
serves release assets at their GitHub path
(`/general/<repo>/<owner>/<project>/releases/download/<tag>/<file>`).

## How it is built

- A NixOS VM. The Artifact Keeper backend and its web UI run as pinned containers on the VM's
  loopback; PostgreSQL 17 and Caddy come from nixpkgs. Caddy on port 80 sends the API and
  every package protocol to the backend and the rest to the UI. The site's proxy publishes
  that port.
- **Sign in with Authentik** (`identity:identity`). Artifact Keeper gets an OAuth2 application
  in Authentik; a person's Authentik groups appear as groups in Artifact Keeper, so a
  repository can be granted to a group. With sign-in configured, local passwords are refused,
  except the built-in `admin` account's break-glass login (its password is on the VM,
  `/var/lib/artifact-keeper/secrets/admin`).
- **Not on the internet by default.** The site's proxy lets in the site's own zones only. To
  offer downloads to the public, open just their paths (below); never set the route's
  `proxyAllowedZones` to `internet`, which would publish the web UI, the API and sign-in too.
- **Guest access is on**, so a repository marked `public` is readable without signing in.
  Artifact Keeper creates repositories `private`; the update lists every public repository that
  is not declared public.
- **The built-in `admin`'s password** (the break-glass when sign-in with Authentik is broken)
  works at the sign-in page only, from inside the site. Artifact Keeper would also take it as
  HTTP Basic credentials on every package path; the VM's Caddy refuses that from anywhere but
  the VM itself, so a wrong guess never counts towards locking the account.
- **Left out on purpose:** OpenSearch (search uses PostgreSQL's full text instead), and the
  Trivy, Grype-adapter, OpenSCAP and Dependency-Track scanners: the site's own CVE work stays
  the one that counts.
- Data: artifacts in `/var/lib/artifact-keeper/storage`, metadata in PostgreSQL, both on the
  VM's disk and in its backup. Artifact Keeper's own export (`ak` backups) is not used.

### Public downloads: the paths only

One instance can serve the public and the site. The internet reaches only the download paths
you name; the web UI, sign-in, the API (uploads included) and the admin pages stay with the
site's zones. Two layers enforce it: the site's proxy opens the named paths to `internet`
(`proxyAccess`), and the VM's own Caddy serves outside callers nothing but reads (`GET`,
`HEAD`) of those same paths, whatever the proxy lets through.

```bash
module-manager module modify artifact-keeper --set 'proxyAccess=[{"paths":["/general/tappaas-images/*","/general/tappaas-private/*"],"zones":["internet"],"description":"Image downloads: anonymous for the public repository, a token for the private one"}]'
module-manager module modify artifact-keeper --set 'artifactKeeperRepositories=[{"key":"tappaas-images","visibility":"public","description":"TAPPaaS images, public downloads"},{"key":"tappaas-private","visibility":"private","readGroups":["tappaas-customers"],"description":"Closed-source assets"}]'
```

| Repository | Visibility | Download from the internet | Upload |
|---|---|---|---|
| `tappaas-images` | public | `https://<name>/general/tappaas-images/<path>`, anonymous | from the site, a token that may write |
| `tappaas-private` | private | the same path, with `Authorization: Bearer <token>`; anonymous is refused | from the site, an administrator or a group with write |

`artifactKeeperRepositories` creates a missing repository, brings its visibility to what is
declared and grants each group in `readGroups` (read) and `writeGroups` (read and write). It
never deletes a repository or a grant. An Authentik group appears in Artifact Keeper when one of
its members first signs in; its grant follows at the next update.

**Tokens.** Each person makes their own under their profile in the web UI: scoped to
one repository (read-only for downloads), with an expiry, revocable one by one. A machine that
downloads closed-source assets gets a token of its own, never a person's password.

**Uploads** go through the API, so from inside the site only:
`curl -T <file> -H "Authorization: Bearer <token>" https://<name>/api/v1/repositories/<repo>/artifacts/<path>`.
Neither the site's proxy nor the VM's Caddy limits the size of an upload or times a slow one
out; Artifact Keeper's own limit is 10 GiB (see Troubleshooting in INSTALL.md).

From outside the site, `test-public.sh` checks what the internet reaches (anonymous public
download, a refused anonymous private one, a token download, 403 for everything else); the
module's `test.sh` runs it on another host when `TAPPAAS_OUTSIDE_PROBE=<ssh destination>` is set.

### Making someone an administrator

```bash
module-manager module modify artifact-keeper --set 'artifactKeeperAdmins=["lars"]'
```

The name is their Authentik username. They become an administrator at the next update after
their first sign-in.

### A Stack manager's credential

A Stack manager that manages Artifact Keeper (devops-manager: repositories, service accounts, their
grants and tokens) gets a credential of its own from `stack-credential.sh`, handed straight to the
manager's `credentials/` on `env-control` and kept nowhere else: a **service account**
`svc-stack-<manager>`, made an **administrator**, with one token `stack-<manager>` of scope `admin`,
no repository limit, 90 days. Artifact Keeper lets only an administrator make service accounts,
tokens and grants, and a token acts as one only when its account is one and it carries `admin`. A
service account rather than the built-in admin's own token: the admin keeps its tokens, the store's
audit names the manager, and revoking deletes the account with every token it holds.

The hook signs in with the built-in admin (`/var/lib/artifact-keeper/secrets/admin`) **once per
run**: Artifact Keeper locks an account after a burst of sign-ins. Issuing again keeps the account,
makes a new token, checks that it acts as an administrator, and only then revokes the older ones
(`stackCredential.replaces`, so `stack-credentials.sh reissue` does not revoke first); a token the
store refuses is revoked again and the old one stays. Renew within the 90 days with
`stack-credentials.sh reissue <env-control instance>`. Removing the manager, or Artifact Keeper,
deletes the account. Tested offline by `test-stack-credential.sh`.

## What is not included

- **A Nix binary cache.** Artifact Keeper has no Nix format; that is the `nix-cache` module.
- **Vulnerability scanning and quarantine** (see above).
- **A service for other modules** to get a repository and a push token: a later step.

## Requirements

- 4 cores, 4 GB RAM, 256G thin disk (grows with what is cached and kept).

## Dependencies

| Service | Why |
|---|---|
| `cluster:vm`, `templates:nixos` | the VM and its NixOS configuration |
| `backup:vm` | the VM, the artifacts and the database, backed up |
| `network:proxy` | `artifact-keeper.<domain>` through Caddy, for the site's zones, and the download paths opened to the internet |
| `network:rules` | the firewall rules for port 80 |
| `identity:identity` | Sign in with Authentik |
| `logging:logs` (optional) | the VM's logs in Loki |
