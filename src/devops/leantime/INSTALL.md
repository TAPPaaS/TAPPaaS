# Leantime — Installation

Primary audience: TAPPaaS admin. The module is `Development`: the ADR-053 D12 trial, removed again if Vikunja stays.

## Prerequisites

The foundation: `cluster:vm`, `templates:nixos`, `backup:vm`, `network:proxy`, `network:rules`
and the `identity` module (Authentik). For the copy from Vikunja: the `vikunja` module, updated
to a version that provides `vikunja:tasks` (0.3.0), in the same environment.

## Install

```bash
cd "${TAPPAAS_REPO:-/home/tappaas/TAPPaaS}"/src/devops/leantime
install-module.sh leantime
```

In an environment that limits who may sign in, name the gate's group and the team whose Vikunja
projects are copied, as for the environment's other modules:

```bash
module-manager module modify leantime-<env> --set 'gateGroups=["<group>"]' --set tasksTeam=<group> --set 'leantimeAdmins=["<you>"]'
module-manager module update leantime-<env>
```

This creates the VM, applies its NixOS configuration (MariaDB, the pinned Leantime image under
Podman, nginx), installs Leantime's database, publishes `leantime.<domain>`, registers it with
Authentik, and wires the copy from Vikunja.

## Post-install

1. Open `https://leantime.<domain>`, or the Leantime tile in Authentik, and sign in with
   Authentik. An account (role editor) is made at the first sign-in.
2. The usernames in `leantimeAdmins` become owners within ten minutes of their first sign-in.
3. The first copy from Vikunja runs five minutes after boot and then every ten minutes. Run it at
   once with `sudo systemctl start vikunja-to-leantime` on the VM; `journalctl -u
   vikunja-to-leantime` shows what it made and changed.

## The break-glass owner

The install makes a local owner, `leantime-admin@tappaas.invalid`, whose password is in
`/var/lib/leantime-secrets/admin` on the VM. The login form is off while Authentik is configured;
to use the account, add `LEAN_DISABLE_LOGIN_FORM=false` to `/var/lib/leantime-secrets/local.env`
(Leantime restarts by itself), and remove it again afterwards.

## Settings of your own

Put settings in `/var/lib/leantime-secrets/local.env` on the VM, one `LEAN_…=value` per line (the
names are in Leantime's `config/sample.env`). They are read last, so they win, and TAPPaaS never
writes the file. Examples: `LEAN_EMAIL_USE_SMTP=true` and the `LEAN_EMAIL_SMTP_…` settings for
mail, `LEAN_OIDC_DEFAULT_ROLE=30` for new accounts as managers.

Leantime's CLI: `sudo leantime-cli <command>` on the VM (`sudo leantime-cli list`).

## Verification

```bash
./test.sh leantime
```

| Check | Expect |
|---|---|
| `mysql`, `leantime-env`, `podman-leantime`, `leantime-setup`, `nginx`, the dump timer | active |
| the image | the pinned digest |
| session secret, MariaDB, schema | kept, loopback only, installed |
| the way in | the login page answers; `/api/jsonrpc` in every spelling and `/mcp` answer 404; port 8080 closed |
| `https://leantime.<domain>` | answers through the proxy; `/api/jsonrpc` there answers 404 |
| sign-in | Authentik only, login form off, issuer matches |
| the copy (when wired) | scheduled, the last run succeeded, its API key works on the VM |

## Troubleshooting

**Sign in with Authentik says the user may not use the application.** The application admits
the module's `gateGroups` (or `users`); add the person there.

**A copied item does not change.** `journalctl -u vikunja-to-leantime` shows the last run and
any error. The copy reads only the projects shared with the team in `tasksTeam`.

**Restore a database dump.** On the VM: `sudo systemctl stop podman-leantime`, then
`zcat /var/backup/leantime/leantime-<date>.sql.gz | sudo mysql leantime` into an empty database
(`sudo mysql -e 'drop database leantime; create database leantime character set utf8mb4 collate utf8mb4_unicode_ci'`
first), then `sudo systemctl start leantime-env podman-leantime`.

**Removing the trial.** `delete-module.sh leantime-<env>` removes the VM; the `vikunja:tasks`
service stays in Vikunja for the roadmap generator.
