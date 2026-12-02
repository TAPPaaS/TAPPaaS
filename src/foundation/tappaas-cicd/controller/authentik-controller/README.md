# authentik-controller

The **Authentik identity controller** for TAPPaaS. It drives the Authentik
identity server over its admin REST API to converge users, groups/roles,
application bindings, proxy/OIDC applications, and the embedded forward-auth
outpost onto a desired state. It talks to the Authentik API directly over
`httpx` and has no firewall/OPNsense dependency.

It ships two identical entry points (the same CLI under two names):

- `authentik-controller`
- `authentik-controller`

## Credentials

The CLI reads `~/.authentik-credentials.txt` (key=value), overridable with
flags or environment variables:

```
url=https://identity.<domain>
token=<api-token>
```

Global flags (apply to every command):

| Flag | Meaning |
|------|---------|
| `--credential-file <path>` | Credentials file (default `~/.authentik-credentials.txt`). |
| `--url <url>` | Authentik base URL (or `AUTHENTIK_URL`). |
| `--token <token>` | API token (or `AUTHENTIK_TOKEN`). |
| `--no-tls-verify` | Skip TLS certificate verification. |

## Commands

All write commands are **idempotent** (create-if-missing, no-op if already in
the desired state).

### Connectivity

| Command | Purpose |
|---------|---------|
| `test` | Verify the token and connectivity. |

### Users

| Command | Purpose |
|---------|---------|
| `user-ensure <username> [--email <e>] [--name <display>] [--group <g> ...] [--attr k=v ...]` | Create/update a user; group membership is additive; `--group`/`--attr` repeatable. |
| `ensure-user --name <n> --email <e> --display <d> [--inactive]` | Create user if missing; reconciles only the active flag. |
| `get-user --name <n>` | Print one user object as JSON (or `null`). |
| `list-users` | JSON array of users (name/uuid/active/email/displayName/groups/roles). |
| `user-add-to-groups <username> --group <g> ...` | Add an existing user to groups (additive; `--group` required, repeatable). |
| `user-remove-from-groups <username> --group <g> ...` | Remove a user from groups. |
| `disable-user --name <n>` | Set `is_active=false`. |
| `user-delete <username>` / `delete-user --name <n>` | Delete a user. |
| `user-set-password <username> [--password <p> \| --password-stdin]` | Set a password (generates and prints one if neither is given; `--password-stdin` reads the first line of stdin and prints nothing — `identity-manager user reset-password --password-stdin`). |
| `user-recovery-link <username> [--valid-for 3d] [--json]` | Print a one-time password-reset link, valid for `--valid-for` (3d, 12h, 90m, 1w or Authentik's `days=3;hours=2`; default 3 days, 1 minute to 30 days; sent as `token_duration`). `--json` prints `{"link", "expires"}`. Needs the recovery flow below; exits 2 without it. |

### App passwords

A person's app password for one client (mail, CalDAV, WebDAV): a non-expiring
token that TAPPaaS revokes once older than `--max-age`, by default the identity
module's `appPasswordMaxAge` (`/home/tappaas/config/identity.json`, else `180d`).
Authentik's own token duration stays at 30 minutes. Not for service accounts.

| Command | Purpose |
|---------|---------|
| `app-password-issue <username> --label <client> [--json]` | Issue one; prints the password once and the revoke date. The issue time is written into the token's description (`[tappaas issued=…]`), since Authentik records none. |
| `app-password-list [<username>] [--json]` | App passwords with their age and days left; service accounts' are shown as kept. |
| `app-password-revoke <identifier>` | Revoke one now; refuses a token that is not an app password. |
| `app-password-prune [--max-age <n>d] [--dry-run] [--json]` | Revoke every internal/external user's non-expiring app password older than the max age. One with no issue date (made in Authentik's UI) gets a `[tappaas seen=…]` marker and ages from then. Run daily by `identity-app-password-prune.timer` on the mothership. |

### Password recovery

| Command | Purpose |
|---------|---------|
| `recovery-flow-ensure [--slug <s>] [--title <t>] [--authentication none\|require_unauthenticated] [--no-brand]` | Create/reconcile the minimal password-recovery flow (refuse an expired or used link with a message of its own → prompt for a new password → write it) and point the default brand's `flow_recovery` at it, which is what makes `user-recovery-link` work. Idempotent; run by `identity/update.sh`. No SMTP involved — the link's `flow_token` carries the account. `--no-brand` builds the flow without touching the brand. |
| `brand-ensure --site-name <name> [--logo <file> [--logo-dark <file>]] [--flow-title <t>]` | Brand the login page for the site: the site's own logo (`--logo`, one file for both themes, or with `--logo-dark` a variant per theme), else a generated one with the site's name and "powered by TAPPaaS" (light and dark variants, picked by Authentik's `%(theme)s` file name); the name as page title, a site-initial favicon, and the login flow's heading. Files are uploaded under content-hashed names, so a re-run uploads nothing. Run by `identity/update.sh` from `site.json` `displayName` and `branding`. |

### Groups & roles

In Authentik a *role* is a group marked as a role; the CLI offers both spellings.

| Command | Purpose |
|---------|---------|
| `group-ensure <name> [--parent <p>] [--superuser] [--attr k=v ...]` | Create/update a group; `--superuser` marks `is_superuser`. |
| `ensure-group --name <n> --display <d>` | Create a group if missing. |
| `ensure-role --name <n> --display <d>` | Create a role-marked group if missing. |
| `delete-group --name <n>` | Delete a group (idempotent; no-op if absent). Refuses a role-marked group. |
| `delete-role --name <n>` | Delete a role-marked group (idempotent). Refuses an ordinary group. |
| `list-groups` | JSON array of `{name, uuid, displayName}` (excludes roles). |
| `list-roles` | JSON array of role-marked groups, `{name, uuid, displayName}`. |
| `discover` | JSON of the flows, providers (with their flows), applications and outposts (ADR-040 D15). Named fields only: a client secret never leaves. |
| `add-member --user <u> --group <g>` | Add a user to a group. |
| `remove-member --user <u> --group <g>` | Remove a user from a group. |
| `assign-role --user <u> --role <r>` | Assign a role to a user directly. |
| `unassign-role --user <u> --role <r>` | Remove a role from a user. |

### Applications & outpost

| Command | Purpose |
|---------|---------|
| `proxy-app-ensure <slug> [--name <n>] --external-host <url> [--description <d>] [--group <g>] [--attach-outpost]` | Create/update a proxy application (+ provider); optionally attach the embedded outpost. `--group` is the heading the tile is listed under on the start page (the module's environment). |
| `oidc-app-ensure <slug> [--name <n>] --redirect-uri <u> ... [--scope <s> ...] [--description <d>] [--group <g>] [--show-secret]` | Create/update an OIDC application (+ provider); `--redirect-uri` required, repeatable; `--group` as for `proxy-app-ensure`; `--show-secret` prints the client secret. |
| `app-bind-groups <slug> --group <g> ...` | Bind groups to an application (restrict who may access it). |
| `app-delete <slug>` | Remove an application and its provider. |
| `outpost-attach <slug>` | Attach a proxy application to the embedded outpost. |
| `outpost-set-authentik-host <host>` | Set the outpost's `authentik_host` (full URL, e.g. `https://identity.example.org`). |

## Examples

```bash
# Sanity check the connection:
authentik-controller test

# Ensure a role and a user in it:
authentik-controller ensure-role --name editors --display "Editors"
authentik-controller user-ensure alice --email alice@example.org --group editors

# Publish an app behind forward-auth and gate it to the editors role:
authentik-controller proxy-app-ensure wiki --external-host https://wiki.example.org --attach-outpost
authentik-controller app-bind-groups wiki --group editors
```

## The CMDB

`list-users`, `list-groups` and `list-roles` carry Authentik's `uuid`: the key
identity-manager reports a user or group by (ADR-040 D5). `discover` is the rest
of the sweep's depth (D15), for `identity-manager report --discover`.


## Who calls it

The TAPPaaS people/identity manager invokes `authentik-controller` to reconcile
Authentik against the declared people/role configuration.
