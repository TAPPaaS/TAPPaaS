# Vikunja — Installation

Primary audience: TAPPaaS admin.

## Prerequisites

The foundation: `cluster:vm`, `templates:nixos`, `backup:vm`, `network:proxy`, `network:rules`
and the `identity` module (Authentik).

## Install

```bash
cd "${TAPPAAS_REPO:-/home/tappaas/TAPPaaS}"/src/devops/vikunja
install-module.sh vikunja
```

This creates the VM, applies its NixOS configuration (Postgres and Vikunja), publishes
`vikunja.<domain>`, and registers it with Authentik.

## Post-install

1. Open `https://vikunja.<domain>`, or the Vikunja tile in Authentik, and sign in with Authentik.
   An account is made at the first sign-in. Only members of the Authentik group `users` are let in.
2. Put the people of the development team in the Authentik group `devops` (made by the install).
   At their next sign-in they are in the Vikunja team *devops*, and leave it when they leave the
   group. Share the team's projects with *devops*. Other teams are made in Vikunja.
3. For **CalDAV**: Settings → CalDAV, make a token, and use `https://vikunja.<domain>/dav/` with
   your user name and that token.

## The Forgejo link

With Forgejo on the site, name the organisations whose issues Vikunja shows, and the Authentik
group whose team sees them:

```bash
module-manager module modify vikunja --set 'issueOrgs=["devops"]' --set issueTeam=devops
module-manager module update vikunja
```

- A missing organisation is made in Forgejo, owned by the forgejo services' user `tappaas-sites`.
  For an organisation a person made, add `tappaas-sites` to its *Owners* team first; the update
  says which organisations it had to leave out.
- The open issues are imported at once; from then on each change to an issue reaches its task
  within seconds. Each repository has its project under one project per organisation, shared with
  the team.
- The relay acts in Vikunja as the user `forgejo-link`, made by the module.
- Forgejo calls the relay on port 3457 of this VM; with Forgejo in the same zone that needs no
  firewall rule.

To stop the link, set `issueOrgs=[]` and update: the webhooks go, and the tasks stay.

## Read-only consumers

The module also makes a local user `tasks-reader` with a token that can only read. A module that
lists `vikunja:tasks` in `integratesWith` (the Leantime trial) gets that token, and
`tasks-reader` joins the team the consumer names (`tasksTeam`), so it sees that team's shared
projects. Nothing to do by hand; `./test.sh` checks that the token reads and may not write.

## The roadmap writer

The module makes a third local user, `roadmap-writer`, for the roadmap scripts in `release/`
(ADR-053 D11): its token may read projects, views, tasks and labels, make and change labels, make,
change, place and delete tasks, put labels on tasks and take them off, and make a project and share
it with a team. It may not delete a project or a label. It joins the Forgejo link's team, so it may
change the mirrored tasks, and it owns the roadmap's labels (`ease:`, `risk:`, `group:`, `wave:`,
`release:`, `roadmap:`, `from: future work`): Vikunja lets only a label's owner change it, so the
setup takes over such labels made by others (each update; the labels keep their names, texts and
tasks, and people change them through `release/roadmap-edit.py`).

Every update copies its token to the mothership, where the scripts run:
`/home/tappaas/secrets/vikunja-roadmap.<vmname>.token` (and Vikunja's address in `….url`).
A `Roadmap` project made by another user (the P5 test's) becomes the writer's once, on the VM:

```bash
sudo vikunja-roadmap-adopt Roadmap
```

## Settings of your own

Put settings in `/var/lib/vikunja-secrets/local.env` on the VM, one `VIKUNJA_…=value` per line
(the names are in Vikunja's configuration reference). They are read last, so they win, and
TAPPaaS never writes the file. Vikunja restarts by itself when it changes. Examples:

| Setting | Line |
|---|---|
| Vikunja Pro | `VIKUNJA_LICENSE_KEY=<key>` |
| Larger attachments | `VIKUNJA_FILES_MAXSIZE=100MB` |
| Mail through a relay | `VIKUNJA_MAILER_ENABLED=true`, `VIKUNJA_MAILER_HOST=…`, `VIKUNJA_MAILER_FROMEMAIL=…` |

With a Pro key, Vikunja checks its license with `console.vikunja.io` once a day; without one,
nothing leaves the site.

## Local account

People normally sign in with Authentik only. When Authentik cannot be used, an operator makes a
local account on the VM:

```bash
ssh tappaas@vikunja.srvWork.internal
sudo vikunja-admin user create --username <name> --email <email>
```

Local login is off while the Authentik sign-in is configured. To use the account, add
`VIKUNJA_AUTH_LOCAL_ENABLED=true` to `local.env`, and remove it again afterwards. For Pro's admin
panel, make a user an instance admin with `sudo vikunja-admin user set-admin <name>`.

## Verification

```bash
./test.sh vikunja
```

| Check | Expect |
|---|---|
| `postgresql`, `vikunja-env`, `vikunja`, the dump timer | active |
| `/api/v1/info` | answers, on the version the release ships |
| signing secret | kept on the VM |
| registration form | closed |
| Postgres | loopback only |
| sign-in | Authentik only, local login off; the team scope asked for and offered |
| `https://vikunja.<domain>` | answers through the proxy, links built from that name |
| the Forgejo link (when wired) | relay running, organisations linked, team found, signed check accepted, unsigned refused |
| `tasks-reader` (vikunja:tasks) | setup active, its token reads and may not write, consumers listed |
| `roadmap-writer` | setup active, its token changes its own check label and may not delete a project, the token is on the mothership |

## Troubleshooting

**Sign in with Authentik says the user may not use the application.** Vikunja's Authentik
application admits the group `users`; add the person there.

**Someone in `devops` is not in the Vikunja team.** The team is filled at sign-in: sign out and in
again. `journalctl -u vikunja | grep -i oidc` on the VM shows a claim Vikunja could not read.

**The login page shows a user name and password form, no Authentik button.** The Authentik client
is missing: `sudo test -s /etc/secrets/vikunja.env && echo present` on the VM. Run the module's
update to register it again.

**Everyone is signed out after a restart.** The kept secret is missing:
`sudo cat /var/lib/vikunja-secrets/secret.env` should hold `VIKUNJA_SERVICE_SECRET`.

**An issue has no task.** `journalctl -u forgejo-link` on the VM shows each event and what
failed. `curl -s localhost:3457/health` shows the organisations followed. An organisation left
out at install is missing from that list (see the update's warning).

**Restore a database dump.** On the VM: `sudo systemctl stop vikunja`, then
`zcat /var/backup/vikunja/vikunja-<date>.sql.gz | sudo -u postgres psql vikunja` into an empty
database (`sudo -u postgres dropdb vikunja && sudo -u postgres createdb -O vikunja vikunja`
first), then `sudo systemctl start vikunja`.
