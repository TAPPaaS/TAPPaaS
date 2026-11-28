# Public download paths on the site's artifact repository

Primary audience: TAPPaaS developers and admins.

TAPPaaS's binary images (the NixOS template and the OPNsense firewall image) are
served from the site's own Artifact Keeper instance at `artifacts.tappaas.org`.
One instance serves the public and the site: the internet reaches only the
download paths, and everything else on that name stays with the site's zones.

## What the internet reaches

| Path | From the internet | From the site's zones |
|---|---|---|
| `GET`/`HEAD /general/tappaas-images/…` | yes, anonymous (a `public` repository) | yes |
| `GET`/`HEAD /general/tappaas-private/…` | yes, with a token; anonymous is refused | yes |
| any write (`PUT`, `POST`, `PATCH`, `DELETE`), on any path | **403** | yes, with a token that may write |
| the web UI, sign-in, the API (`/api/…`), the admin pages | **403** | yes |
| the built-in `admin` account's password, on any path | **403** | at the sign-in page only |
| every other package protocol (`/v2`, `/pypi`, `/npm` …) | **403** | yes |

## Two layers

**The site's proxy (network:proxy).** The route keeps the default allowed zones
(the site's own), and `proxyAccess` opens the two download prefixes to
`internet`. This is the existing per-path rule of network:proxy: one Caddy
`handle` per path before the catch-all, each with its own access list (none for
`internet`). network:proxy's contract does not change.

```json
"network:proxy": {
  "proxyDomain": "artifacts.tappaas.org",
  "proxyAliases": ["artifact-keeper.tappaas.hrossen.dk"],
  "proxyAccess": [
    { "paths": ["/general/tappaas-images/*", "/general/tappaas-private/*"],
      "zones": ["internet"],
      "description": "Image downloads: anonymous for the public repository, a token for the private one" }
  ]
}
```

No `identityGate` is involved: Artifact Keeper signs people in itself, the route
has no forward-auth gate to switch off.

**The VM's own Caddy (the artifact-keeper module).** A path rule matches paths,
not methods or credentials. Artifact Keeper's `/general/<repo>/<file>` is
download-only today (uploads are `PUT /api/v1/repositories/<repo>/artifacts/<file>`,
under the site-only `/api`), but nothing should depend on that staying so, nor
on the proxy never being opened wider by mistake. So the VM's Caddy, which sees
the caller's address in `X-Forwarded-For` (set by the site's proxy, which
discards any value the caller sent), refuses:

1. **Anything from outside the site that is not a read of an internet path.**
   "The site" is the module's own access list on the proxy, the networks of its
   allowed zones (IPv4 and IPv6), which the module's update reads with
   `caddy-manager list --json` and writes to the VM. "Internet paths" are the
   `proxyAccess` rules whose zones include `internet`, read from the module's
   configuration when the VM is built. The proxy's hop is believed only from
   the VM's own zone (where the proxy's interface is), and the rightmost
   address that is not such a hop is the caller, so a forged address in front
   never counts, and a private address of a zone that is not the site's (a
   guest network) is outside.
2. **HTTP Basic credentials for the built-in `admin` account, from anywhere but
   the VM itself.** Artifact Keeper accepts `username:password` Basic credentials
   on every package path, and its built-in admin keeps a password login as the
   break-glass when single sign-on is broken. Through a public download path that
   would be a password guess, and a way to lock the account by failed attempts,
   from the internet. The break-glass stays at the sign-in page, which is
   site-only.

Without a published name (no proxy) the module's update writes "every network",
and both rules reduce to the admin one: the VM's own firewall decides who reaches
it. The same holds for a route opened to the internet in full (`proxyAllowedZones`
with `internet`, so the proxy holds no list of the site's networks): the update
warns, and the VM serves everyone, as the route says.

## The repositories

| Key | Visibility | Who reads | Who writes |
|---|---|---|---|
| `tappaas-images` | `public` | anyone | the release maintainer's token, from the site |
| `tappaas-private` | `private` | Authentik groups granted `read`, and scoped tokens | an administrator or a granted group, from the site |

`public` needs Artifact Keeper's guest access on. The module pins it
(`AK_GUEST_ACCESS_ENABLED=true`), and the repositories' visibility decides what
an anonymous caller may read; Artifact Keeper creates a repository `private`
unless it is asked otherwise. Every repository marked `public` is anonymously readable from
the site's zones; the update lists them so none is public by accident. The
internet still reaches only the paths above.

The module's `artifactKeeperRepositories` field declares the repositories, their
visibility and their group grants; the update creates what is missing and brings
the visibility to what is declared. It never deletes a repository or a grant.

Tokens are made in the web UI (or the API) by their owner: scoped to the
repository, read-only for downloads, with an expiry, revocable one by one. A
token is sent as `Authorization: Bearer <token>`.

## Uploads of several gigabytes

Uploads come from inside the site only, with
`PUT /api/v1/repositories/<repo>/artifacts/<file>` and a token that may write.
Neither Caddy limits the request body
or times out a slow one (the proxy's Caddyfile sets no server timeouts, and the
VM's sets none), and both stream the body. Artifact Keeper's own limit is
`MAX_UPLOAD_SIZE`, 10 GiB. A larger file, or one over a slow line, goes through
Artifact Keeper's resumable upload (`/api/v1/uploads`: create a session, send
chunks with `Content-Range`, complete), which also checks a declared SHA-256.

## Images: a pinned hash, two locations

Every image pointer carries `imageSha256` next to `imageLocation`, and every
download is checked against it, whatever host served it; a mismatch is removed
and never imported. `imageLocationFallback` names a second location with the
same file. It is tried when the primary does not answer, answers an error, or
serves a file whose hash does not match. Only when both fail does the
installation stop.

The images are built on the forge, by the image pipelines on the image builder (a VM with KVM
that takes only this repository's image pipelines), from a tag only release managers may push.
`release/publish-image-release.sh` puts each release in `tappaas-images` and in a GitHub release
in the unmirrored `TAPPaaS/images` (the backup), and reads both back. A release manager signs
`SHA256SUMS`; `release/bump-version.sh` then writes the repository as `imageLocation` and the
GitHub release as `imageLocationFallback`. `release/mirror-image-release.sh` repairs a release
the repository lacks.

| Pointer | `imageLocation` | `imageLocationFallback` |
|---|---|---|
| NixOS template | `https://artifacts.tappaas.org/general/tappaas-images/nixos-template-v<v>/` | `https://github.com/TAPPaaS/images/releases/download/nixos-template-v<v>/` |
| OPNsense image | `https://artifacts.tappaas.org/general/tappaas-images/opnsense-firewall-v<v>/` | `https://github.com/TAPPaaS/images/releases/download/opnsense-firewall-v<v>/` |
