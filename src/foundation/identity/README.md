# identity

Primary audience: TAPPaaS admin.

Authentik SSO identity provider for TAPPaaS — one login per person, roles via groups,
single sign-on across all modules.

## What you get

| Capability | Access from | How |
|------------|-------------|-----|
| Authentik SSO web UI (login + admin) | internet (via reverse proxy) | `https://identity.<domain>` |
| Forward-auth gating for apps without native SSO | consumer modules | module declares `dependsOn: ["identity:accessControl"]` — wired automatically at its install; machine callers get through with a service account (below) |
| OIDC provider for native-OIDC apps (e.g. Nextcloud) | consumer modules | module declares `dependsOn: ["identity:identity"]` — OAuth2/OpenID provider, app, group bindings and VM secrets wired automatically |
| Role-based access (people reconciled by `identity-manager`) | admin (tappaas-cicd) | `identity-manager reconcile --apply`; also manageable in the Authentik admin UI |
| The console's group `installer`: its members, and only they, get the console | the console (`console.<domain>`) | created by the bootstrap; an existing site gets it on update — see [USERS.md](./USERS.md#what-a-fresh-install-has) |
| Authentik API access for tooling | tappaas-cicd | `authentik-controller` with auto-bootstrapped `~/.authentik-credentials.txt` |

Reference docs in this directory:

- [USERS.md](./USERS.md) — users, groups & roles operator guide (the people model,
  `identity-manager` verbs, password reset).
- [TEST.md](./TEST.md) — what the module tests cover (fast and deep tiers).

## The sign-in page

The sign-in page shows the site, not Authentik: the site's `displayName` with "powered by
TAPPaaS" beneath, in a light and a dark variant, and the name as the page title. To use your own
logo instead, put the image in the config directory and point `site.json` at it:

```bash
mkdir -p ~/config/branding
cp my-logo.svg ~/config/branding/
site-manager site modify --brandingLogo branding/my-logo.svg
# optional, a variant for the dark theme (same file type):
site-manager site modify --brandingLogoDark branding/my-logo-dark.svg
module-manager update identity
```

SVG, PNG, JPG or WebP, at most 2 MB. One file serves both themes, so pick colours that read on a
white and on a dark card, or give a dark variant. The logo is shown about 300 px wide; text in
an SVG should not depend on a particular font being installed. To go back to the generated
logo, remove `branding` from `site.json` and update identity again.

## The start page

After signing in, people see the applications they may use (*My applications*). Each tile shows
the module's `displayName` ("Forgejo", "Open WebUI") and its icon: the project's own logo,
shipped as `icon.svg` in the module's directory. A module without one gets a generated tile, its
initial on a colour taken from its name.

To use your own icon or name for an application, put the image in the config directory and set
it on the module:

```bash
cp forgejo.svg ~/config/branding/
module-manager module modify forgejo --set icon=branding/forgejo.svg
module-manager module modify forgejo --set "displayName=Code"
module-manager update forgejo
```

SVG or PNG, at most 2 MB; tiles are small, so a square image works best. A changed icon is
uploaded under a new name, so browsers show it at once. Remove `icon` to go back to the
module's own.

## Architecture

```mermaid
flowchart TB
    subgraph Capabilities
        Auth[Authentication Capability]
        Access[Access Control Capability]
    end

    subgraph IdentityModule["identity module"]
        Authentik[Authentik]
        IdentityService([identity service])
        AccessService([accessControl service])
        IdentityService -.->|provided by| Authentik
        AccessService -.->|provided by| Authentik
    end

    subgraph Dependencies
        VMService(["cluster: vm service"])
        HAService(["cluster: ha service"])
        NixOSService(["templates: nixos service"])
        BackupService(["backup: vm service"])
        ProxyService(["network: proxy service"])
    end

    Auth -.->|realized by| Authentik
    Access -.->|realized by| Authentik
    Authentik -->|depends on| VMService
    Authentik -->|depends on| HAService
    Authentik -->|depends on| NixOSService
    Authentik -->|depends on| BackupService
    Authentik -->|depends on| ProxyService
```

The Authentication and Access Control capabilities are realized by Authentik, which
provides the `identity` (OIDC) and `accessControl` (forward-auth) services (the
`provides` in `identity.json`) consumed by other modules; the VM itself is
provisioned, backed up and published by the foundation services it depends on.

## Machine callers of a gated app

A script, a monitoring check or another system cannot sign in through a browser.
In front of an app gated by `identity:accessControl` it authenticates with a
**service account**:

```bash
authentik-controller service-account-ensure <caller> --app <app-slug>
```

This creates the Authentik service account `<caller>` (or reuses it), binds it to
the app — so the gate admits it, and no other app — and writes its credentials to
`~/.tappaas-service-accounts/<caller>.json` (0600) on the mothership: `username`,
`password` (an app password), `client_id` (the gate's), `token_url`. Hand that
file's values to the caller, not to a log. `<app-slug>` is the gated application:
`<module>`, or `<module>-gate` when the module also has an OIDC application.

The caller fetches a token with the client-credentials grant and sends it with
every request:

```bash
TOKEN=$(curl -s -d grant_type=client_credentials -d client_id=<client_id> \
             -d username=<username> -d password=<password> \
             -d scope="openid profile email ak_proxy" <token_url> | jq -r .access_token)
curl -H "Authorization: Bearer ${TOKEN}" https://<app>.<domain>/api/...
```

- The token opens **only the app it was issued for**. The app password itself, sent
  as `Authorization: Basic`, also passes — but it opens every gate its account is
  bound to, so keep a service account to one app.
- Caddy **removes the `Authorization` header** before the app: the app never sees
  the caller's Authentik credential. An app that needs its own `Authorization`
  header (its own API key) cannot sit behind the gate.
- A wrong or expired credential gets a **302** to the login page, not a 401; fetch a
  new token when it expires. A deleted account stops working within a minute.
- Remove a caller with `authentik-controller user-delete <caller>`.

A path whose callers cannot hold a credential at all — a webhook that signs its
payload — is served without the gate by a `proxyAccess` rule with
`identityGate: false`, which must say why in its `description` (network:proxy).

## App passwords for mail, CalDAV and WebDAV clients

A mail app, a calendar or a file-sync client cannot do the browser sign-in. It logs
in with a person's **app password**: a separate secret for one client, which can be
revoked without touching the person's own password. Issue one on the mothership:

```bash
authentik-controller app-password-issue jane --label mail-phone
```

It prints the password **once** — hand it to the person over a channel you trust —
and the date it will be revoked. `--json` gives the same as JSON, for a module that
issues them itself. Then:

```bash
authentik-controller app-password-list [jane]          # each one's age and days left
authentik-controller app-password-revoke <identifier>  # a lost phone: revoke now
authentik-controller app-password-prune --dry-run      # what the daily prune would revoke
```

**An app password lasts `appPasswordMaxAge` (default 180 days).** Once a day the
mothership revokes every person's app password older than that, and the journal
of `identity-app-password-prune.service` names each one. The person then needs a
new one. Change the age with:

```bash
module-manager module modify identity --set appPasswordMaxAge=90d
```

Whole days, 1d to 3650d. The next prune uses the new age, also for app passwords
issued before the change. Service accounts' app passwords (see the section above)
are never revoked by the prune.

An app password a person makes themselves in Authentik's own UI expires within
30 minutes, unless they turn expiry off. A non-expiring one is pruned too: Authentik
does not record when a token was made, so the first prune that finds it notes the
day, and it is revoked once it is older than the max age from then.

**Why not a longer token duration?** Authentik's `default_token_duration` (30
minutes) is also the longest any *expiring* token may live, so a 180-day app
password cannot be an expiring token. Raising it would lengthen every token on the
site, including the ones people create in the UI. TAPPaaS keeps it at 30 minutes,
issues app passwords as non-expiring tokens, and revokes them itself at the max age.

## Ending app sessions when someone loses access

Removing a person in Authentik — deleting them, disabling them, or taking them out
of a group — stops their next sign-in. An app that issued its own session tokens
(Jellyfin's apps and TVs) would keep honouring those. So after a reconcile that
takes access from someone, `identity-manager` runs `revoke-sessions.sh <username>`
in every deployed module that ships one, and says so:

```
Ended app sessions: jellyfin: jane
```

It ends the person's sessions in those apps whichever group they lost; if they
still may use an app, they sign in again. A hook that fails is a warning, not a
failed reconcile — Authentik has already changed — so run that module's script by
hand. A change made directly in the Authentik admin UI, or with
`authentik-controller user-delete`, does not run the hooks.

## What is not included

- Emailed one-time enrollment links — deferred until SMTP is set up; the fallback is a
  printed temporary password (see [USERS.md](./USERS.md)).
- Role/user lifecycle — owned by `identity-manager` (ADR-007), not by this module's
  scripts.
- Per-app authorization beyond group bindings — each app is gated per-app via its
  Authentik application (ADR-006).
- Never stack forward-auth and OIDC on the same app (double login — ADR-006 §4).

## Requirements

- TAPPaaS foundation base installed: cluster, network (OPNsense + Caddy), templates,
  tappaas-cicd, backup.
- A resolved domain (from `config/environments/` or legacy
  `configuration.json .tappaas.domain`).
- Sizing defaults: 2 cores, 4096 MB RAM, 32G disk on `tanka1` (VMID 140, zone `mgmt`,
  NixOS template 8080).

## Alternatives considered

- Keycloak — the most widely adopted open-source IdP (OIDC, SAML, OAuth2, LDAP), but
  heavier and more complex to operate than a self-hosted platform needs.
- Authelia — lightweight MFA/access-policy portal; too narrow to be the platform IdP.
- Gluu, Zitadel, IdentityServer, Apereo CAS — enterprise-, cloud-native- or .NET-focused;
  a poorer fit for TAPPaaS. Authentik was chosen for its modern UI, protocol coverage
  (OIDC, forward-auth proxy, SAML, LDAP) and light footprint.

Source: the documentation site's single-signon solution-design page (analysis now in
[DESIGN.md](./DESIGN.md)). Depth: see [DESIGN.md](./DESIGN.md).

## Dependencies

| Depends on | Purpose |
|------------|---------|
| `cluster:vm` | Creates the identity VM (clone of template 8080) |
| `cluster:ha` | HA registration for the VM |
| `templates:nixos` | NixOS VM template |
| `backup:vm` | Registers the VM in the managed PBS backup job |
| `network:proxy` | Public HTTPS via Caddy (proxy port 9000, allowed from `internet`) |

Provides the `identity` and `accessControl` services consumed by other modules.

For installation steps see [INSTALL.md](./INSTALL.md).
