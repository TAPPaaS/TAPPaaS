# Forgejo — Installation

## Prerequisites

1. **NixOS template VM** — verify template VMID 8080 exists on the target node:
   ```bash
   ssh root@tappaas1.mgmt.internal "qm list | grep 8080"
   ```

2. **Storage pool** — verify `tanka1` is available:
   ```bash
   ssh root@tappaas1.mgmt.internal "pvesm status | grep tanka1"
   ```

3. **DNS** — `forgejo.srvWork.internal` resolves after install (handled by `network:rules`).
   Verify after install: `dig forgejo.srvWork.internal @<unbound-ip>`

## Install

```bash
cd "${TAPPAAS_REPO:-/home/tappaas/TAPPaaS}"/src/devops/forgejo
install-module.sh forgejo
```

`install-module.sh` handles:
- VM creation (clone from NixOS template 8080, VMID 350)
- NixOS configuration deployment via `templates:nixos` (`update-os.sh`, the release's pinned nixpkgs); `update.sh` only checks Forgejo answers
- Firewall rule registration (`network:rules`)
- Caddy reverse proxy entry (`network:proxy`) — HTTPS from the internet and the `home`, `work` and `mgmt` zones (`proxyAllowedZones`; narrow it with `module-manager modify forgejo --set proxyAllowedZones=...`)

## Post-install

1. **Make yourself a Forgejo admin** — add your Authentik user to the `forgejo-admins`
   group (`authentik-controller user-add-to-groups <user> forgejo-admins` on tappaas-cicd),
   then sign in with Authentik (the Forgejo tile, or *Sign in with authentik* on the login
   page). The first login creates your Forgejo account. No local admin exists — see
   [Local admin](#local-admin) for when you need one.

2. **Configure SMTP** (optional) — SSH into the VM and edit `/var/lib/forgejo/custom/conf/app.ini`:
   ```ini
   [mailer]
   ENABLED = true
   SMTP_ADDR = <your-smtp-host>
   SMTP_PORT = 587
   FROM = forgejo@<your-domain>
   USER = <smtp-user>
   PASSWD = <smtp-password>
   ```
   Restart: `sudo systemctl restart forgejo`

3. **SSH git access** — The VM listens on port 22. Users on the `work` VLAN can clone with:
   ```bash
   git clone git@forgejo.srvWork.internal:org/repo.git
   ```
   External SSH access requires an NAT port-forward rule — see §Customisation.

## Local admin

Forgejo has no standing local account: everyone signs in with Authentik. You need a local
admin only when that cannot work — Authentik is down, `forgejo.<domain>` is not published
(no SSO, #778), or nobody is in `forgejo-admins` yet. Create one over SSH from tappaas-cicd;
`forgejo-admin` on the VM is the Forgejo CLI run as the service's own user:

```bash
FJ="tappaas@forgejo.$(jq -r .zone0 ~/config/forgejo.json).internal"
ssh "$FJ" sudo forgejo-admin admin user create --admin \
    --username tappaas-admin --email tappaas-admin@forgejo.internal --random-password
```

The command prints the generated password; sign in on the local form (it is there only while
`forgejoPasswordSignin` is on, see [Forge-wide settings](#forge-wide-settings)) at
`https://forgejo.<domain>/user/login` (Forgejo asks for a new password at the first login).
Other things the same CLI does from tappaas-cicd:

```bash
ssh "$FJ" sudo forgejo-admin admin user list                       # who exists, who is admin
ssh "$FJ" sudo forgejo-admin admin user change-password \
    --username tappaas-admin --password '<new>'                     # reset a local password
ssh "$FJ" sudo forgejo-admin admin user delete --username tappaas-admin   # done with it
```

Remove the local admin when the reason for it is gone: it signs in with a password only, without
Authentik's MFA and rate limiting. Forgejo refuses to delete its **last** admin, so delete it
once an Authentik admin (a `forgejo-admins` member) has signed in; until then lock it instead —
reset its password to one nobody keeps:

```bash
ssh "$FJ" sudo forgejo-admin admin user change-password \
    --username tappaas-admin --password "$(head -c 32 /dev/urandom | base64)"
```

## Forge-wide settings

Three fields, all off by default (Forgejo's own behaviour). Set one on tappaas-cicd. The update
that follows rebuilds the VM with the new `app.ini` and restarts Forgejo. Use the instance's name,
e.g. `forgejo-tappaas` for the forge of the `tappaas` environment:

```bash
module-manager module modify forgejo --set forgejoExploreRequireSignin=true
```

```bash
module-manager module modify forgejo --set forgejoDefaultUserVisibility=limited
```

```bash
module-manager module modify forgejo --set forgejoPasswordSignin=false
```

Set a field back to its default to undo it. The fields are declared in this
module's `fields.json`. The mothership adds them to its field schema (`compose-fields.sh`) when it
updates itself. Until then `modify` refuses them as unknown, so run `update-tappaas` first if it
does.

**`forgejoExploreRequireSignin`** (`[service.explore] REQUIRE_SIGNIN_VIEW`). With the field on, a
visitor who is not signed in gets a sign-in page from `/explore/users`, `/explore/organizations`
and `/explore/repos`, and 401 from `GET /api/v1/users/search`: the list of accounts is no longer
public. Forgejo's site-wide `[service] REQUIRE_SIGNIN_VIEW` is not used, because it also refuses
anonymous clones of public repositories. Still open to anyone:
- a public repository: browsing, cloning, its issues;
- a public account's profile by its exact name (`/<name>`, `/api/v1/users/<name>`).

To hide those profiles as well, make the accounts `limited`.

**`forgejoDefaultUserVisibility`** (`[service] DEFAULT_USER_VISIBILITY`). This is the visibility
every account made from then on gets: by an Authentik sign-in, and by TAPPaaS (subscriber accounts,
`tappaas-sites`, `push-<vmname>`, `stack-<manager>`). An account that already exists keeps its
visibility. Change it on the account's settings page, or as an admin in *Site administration →
User accounts → Edit*.

A `limited` account, and every repository it owns, public ones included, is shown to signed-in
users only. Visitors cannot clone those repositories anonymously: keep any repository that must be
clonable without signing in under a `public` account or organisation.

**`forgejoPasswordSignin`** (`[service] ENABLE_INTERNAL_SIGNIN` and `ENABLE_BASIC_AUTHENTICATION`).
With the field off, the login page shows only *Sign in with authentik*, a password sent to
`/user/login` is refused, and HTTP basic auth on git and the API accepts tokens only, not a
username and password. These keep working:
- an access token or OAuth token as the basic-auth password (how git over HTTPS sends one), as
  `Authorization: token …`, or as a bearer token;
- SSH keys;
- sign-in through Authentik.

The services' accounts all use tokens. Before turning the field off, check:
- **Local admin.** The [local admin](#local-admin) signs in with a password, so it cannot sign in on
  the web. Set the field back to `true` for as long as one is needed.
- **Unpublished name.** While `forgejo.<domain>` is not published there is no Authentik sign-in,
  so nobody can sign in on the web.
- **Git credentials.** A person who pushes over HTTPS with their Forgejo password must switch to an
  access token (*Settings → Applications*) or SSH. An account made by an Authentik sign-in has no
  usable password anyway.

## Verification

```bash
bash test.sh forgejo
```

Passing output:
```
PASS: VM is running and SSH is reachable
PASS: Disk usage X% (< 85%)
PASS: Memory available: X MB
PASS: Forgejo systemd service is active
PASS: Web UI reachable on TCP 3000
PASS: Forgejo HTTP response: 200
PASS: Forgejo API /healthz: pass
PASS: SSH git port 22 reachable
PASS: Repository data directory exists
PASS: Backup timer (forgejo-backup.timer) is active
```

Manual check:

| Check | Expected |
|---|---|
| `nc -zv -w 5 forgejo.srvWork.internal 3000` | `Connection to … 3000 … succeeded` |
| Browser: `https://forgejo.<domain>` | Forgejo login page loads |
| `curl -s https://forgejo.<domain>/api/healthz` | `{"status":"pass"}` |

## Customisation (optional)

Override any JSON field at install time:

```bash
install-module.sh forgejo --node tappaas2 --zone0 srvWork --vmid 351
```

| Flag | Default | Controls |
|---|---|---|
| `--zone0` | `srvWork` | Network zone (VLAN 220) |
| `--vmid` | `350` | Proxmox VM ID |
| `--node` | `tappaas1` | Proxmox node |
| `--memory` | `2048` | RAM in MB |

### External SSH access (git over SSH from outside `work`)

Not shipped by default. The VM listens on port 22, but reaching it from outside the
`work` VLAN requires one of two decisions, and the module makes neither:

- declare an ingress pinhole from `dmz` to port 22, or
- add a host-level SSH-forwarding rule on an alternative external port (e.g. 2222).

Decide the external port first — both the rule and the clone URL depend on it.

## Troubleshooting

**"Forgejo service is inactive after install"**
The first NixOS rebuild downloads the Forgejo package from the internet (via `srvWork`
internet egress). This can take 3–5 minutes on first boot. Check progress:
```bash
ssh tappaas@forgejo.srvWork.internal "journalctl -u forgejo -f"
```

**"Web UI returns 502 from Caddy"**
Caddy can reach the VM but Forgejo is not yet listening on port 3000. Wait for the service
to start: `systemctl status forgejo`. If it fails, check: `journalctl -u forgejo --no-pager`.

**"SSH git: connection refused"**
The system OpenSSH listens on port 22. Verify it is running:
```bash
ssh tappaas@forgejo.srvWork.internal "systemctl status sshd"
```
If users are outside the `work` VLAN, add an NAT port-forward rule (see §Customisation).

**"No Sign in with Authentik button" / SSO login fails**
`journalctl -u forgejo-configure-oidc` on the VM says what it did. No button: there is no
OIDC client (`/etc/secrets/forgejo.env`) — the name is not published (no public DNS
record, #778), or identity:identity has not run; re-run `update-module.sh forgejo`. A
callback error: `ROOT_URL` in `/var/lib/forgejo/custom/conf/app.ini` must be
`https://forgejo.<domain>/` — it comes from `/etc/nixos/forgejo.json` at the rebuild.

For operational issues after a successful install, see [ADMIN.md](./ADMIN.md) if present.
