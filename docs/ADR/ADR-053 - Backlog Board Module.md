# ADR-053 — Backlog Board Module

| | |
|---|---|
| **Status** | **Proposed** (draft for review) |
| **Version** | 0.1 |
| **Date** | 2026-11-18 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Adds a kanban and backlog tool to the devops stack. Uses identity:identity as ADR-006 defines it; sizes per ADR-044; pins move at the boundary as every other pin does. |
| **Changelog** | v0.1 (2026-11-18): first draft. Vikunja over Tenzu, Taiga, Planka, Plane, OpenProject, WeKan, Kanboard and Leantime; a NixOS VM from the nixpkgs module; sign-in with Authentik only; no team sync in the first version. |

The devops stack has a forge (Forgejo) and CI (Woodpecker) but nothing to plan work in.
Forgejo's project boards are basic (no swimlanes, WIP limits, estimates or due-date views),
and Nextcloud's Deck is a personal board with no link to code. This ADR decides which board
TAPPaaS ships, how it is built, and how people sign in to it.

## Context

- **What a TAPPaaS module needs.** An OSI licence; sign-in with the site's Authentik over
  OIDC **in the free edition**, since every consumer depends on `identity:identity` and there
  is no fallback without SSO; and preferably a NixOS module in nixpkgs, so the VM is built
  the way forgejo, immich and jellyfin are, with no container images to pin and scan.
- **The candidates (November 2026).**

  | Tool | Licence | Free SSO | NixOS module | State |
  |---|---|---|---|---|
  | **Vikunja** | AGPL-3.0+ | OIDC + LDAP | `services.vikunja` | 2.8.0 (2026-11-05), a release every 2–5 weeks |
  | **Tenzu** (Taiga's successor) | AGPL-3.0 | allauth: OIDC, SAML, LDAP | none | 3.2.1 (2026-11-13); kanban and stories only |
  | Taiga | MPL/AGPL | plugin | none | handed over to Tenzu; maintenance only |
  | WeKan | MIT | OIDC | none | active; Meteor + MongoDB |
  | Kanboard | MIT | plugin | yes | maintenance mode |
  | Leantime | AGPL | not verified | none | active |
  | OpenProject | GPL | **Enterprise only** | none | — |
  | Plane | AGPL | **Pro/Business only** | none | — |
  | Planka | Fair Use (not OSI) | **Pro only** since 2.2 | — | — |

  Plane, OpenProject and Planka fail the SSO or licence rule. Kanboard is not developed further,
  and WeKan's stack is one more thing to run for less. That leaves Vikunja and Tenzu.
- **Vikunja.** A single Go binary with its frontend built in, on Postgres, SQLite or MySQL.
  List, Kanban, Gantt and Table views over the same tasks; labels, relations, subtasks,
  filters, saved filters, CalDAV, webhooks, a v1 and a v2 REST API, bot users, an MCP server.
  OIDC with several providers, accounts created at first sign-in, local login can be turned off,
  and since 2.8.0 teams can be made from the standard `groups` claim. A paid *Pro* (in private
  beta, billing not started) adds an admin panel, time tracking and audit logs; the code is in the
  same AGPL repository, behind a license key that is checked against `console.vikunja.io` only
  when a key is set. One main maintainer with a steady stream of outside contributors. About 130
  security advisories in 2026, most from AI-assisted audits, all fixed in releases.
  No sprints, story points or epics, and none on its roadmap.
- **Tenzu.** BIRU's rewrite of Taiga (Django, Angular): workspaces, projects, several kanban boards
  with custom statuses, stories with collaborative editing, roles, a REST API, import from Taiga.
  Everything is free; there is no paid edition. Six long-running containers (back end, worker,
  Postgres, Redis, front end, Caddy), Docker Compose or Helm, no NixOS module. Backlog, sprints
  ("development cycles"), issues and subtasks are "in specification" with no date; forge
  integrations are "not started". Two maintainers visible, NLnet NGI0 funding from February 2026,
  and outside code contributions are not accepted yet.
- **The pinned release.** `nixos-26.05` carries Vikunja **2.7.1**. 2.8.0 brings nineteen security
  fixes and the `groups`-claim teams. `nixos-unstable` carries 2.8.0.

## Decision

### D1. Vikunja is the board

TAPPaaS ships Vikunja as the module `vikunja` in the devops stack. It is the only candidate that
meets all three rules, and it runs as one process. Tenzu is the better model for Scrum teams, but
it does not yet have the backlog it would be chosen for. We look at it again when its development
cycles and issues modules ship (see *Revisit*).

What Vikunja is for on a TAPPaaS site: the team's backlog and boards, personal and shared task
lists, due dates and reminders (in the app and over CalDAV), and a Gantt view for simple plans.
Code-linked work (issues, pull requests, milestones) stays in Forgejo.

### D2. A NixOS VM from the nixpkgs module

- `kind: vm`, `templates:nixos`, zone `srvWork`, VMID **352** (the devops block 350–359:
  forgejo 350, woodpecker 351).
- `services.vikunja` from the pinned release's NixOS module; the **package** from a pinned
  `nixos-unstable` revision until the pinned release carries 2.8.0 or later (the jellyfin
  idiom). The revision and its hash are bumped like any other pin.
- Port 3456, published by `network:proxy` as `vikunja.<domain>`, to the home, work, mgmt and
  netbird zones and the internet (the mobile apps and CalDAV clients need the public name).
- Caddy is a trusted proxy: Vikunja takes the client address from `X-Forwarded-For` only from
  `10.0.0.0/8` and the firewall's IPv6 address in the zone, so login throttling and logs see the
  real client.

### D3. Postgres on the VM

Postgres on the VM, over its Unix socket with peer authentication: no database password exists.
Vikunja's search runs in the database since Typesense was removed in 2.0, and Postgres handles
concurrent writers from a team better than SQLite. A daily `pg_dump` goes to
`/var/backup/vikunja` and is kept 14 days, beside the attachments in `/var/lib/private/vikunja`;
`backup:vm` takes the whole VM.

### D4. Sign-in with Authentik only

- `identity:identity` registers the OIDC application and writes `/etc/secrets/vikunja.env`.
  Vikunja's provider key is `authentik`, so the callback is `/auth/openid/authentik`. The issuer
  Vikunja wants (`authurl`) is the discovery URI without `.well-known/openid-configuration`.
- With a client, local login is **off**: the login page offers only *Sign in with Authentik*,
  and an account is created at the first sign-in. Without one (the name unpublished, or identity
  removed), local login stays on but registration is closed, so nobody can sign in or sign up.
  Registration through Vikunja's own form is always off.
- The application is bound to the `users` group, as every OIDC app is. No module admin group:
  free Vikunja has no admin role an IdP could grant (`providesAdminRole: false`).
- The signing secret (`service.secret`) is made once on the VM and kept, so a restart does not
  sign everyone out.

### D5. No team sync in the first version

Teams are made by people in Vikunja. The `groups` scope is **not** requested: Authentik's
default `groups` claim carries every group a user is in (`users`, `admin`, `forgejo-admins`, …),
and Vikunja would make each one a read-only team on every sign-in. Team sync comes with a filtered
claim (O2).

### D6. Pro is the operator's choice

TAPPaaS installs Vikunja without a license key: no Pro features, and no license check leaves the
site. An operator who buys Pro puts the key in `/var/lib/vikunja-secrets/local.env`
(`VIKUNJA_LICENSE_KEY`). That file holds the operator's own settings, is never written by
TAPPaaS, and is read last. Instance admins for Pro's admin panel are made on the VM with
`vikunja user set-admin`.

### D7. What is left off, for now

- **Mail.** Off, as in forgejo, until the site has a mail relay a module can use. Reminders
  reach people through CalDAV and in the app.
- **Webhooks to private addresses.** Vikunja blocks outgoing requests to non-routable addresses
  (SSRF protection). That stays on until the Forgejo link (P4) names the targets.
- **Metrics.** Vikunja's `/api/v1/metrics` stays off; health comes from `test.sh` and the
  journal through `logging:logs`.

### D8. The pin moves with every release

With a security release every few weeks, Vikunja is on every boundary's pin list: the unstable
revision moves to one that carries the newest Vikunja, and `test.sh` checks that the running
version is the pinned one. When the pinned release carries a current Vikunja, the unstable
import is dropped.

### D9. Sizes

| | small | medium | large |
|---|---|---|---|
| cores | 1 | 2 | 4 |
| memory (MB) | 1024 | 2048 | 4096 |
| disk | 8G | 16G | 64G |

Vikunja itself stays under 200 MB; the rest is Postgres and the page cache. Attachments are
limited to 20 MB each by default.

## Consequences

- A team gets boards and a backlog behind the site's sign-in with one more small VM.
- One more release-train item: a Vikunja bump at most boundaries, given how often fixes arrive.
- Depending on one main maintainer is a risk. The data is in Postgres and Vikunja exports to
  JSON, so moving away later is possible.
- No Scrum. A site that needs sprints and story points uses Forgejo milestones, or waits for
  Tenzu.

## Alternatives considered

- **Tenzu now.** Rejected for now: no backlog or sprints yet, six containers, no NixOS module,
  and no outside contributions accepted. Revisited per *Revisit*.
- **Forgejo projects only.** Kept for code-linked work, but too thin as the team's board.
- **Nextcloud Deck.** Kept for Nextcloud users; no link to development work.
- **Plane, OpenProject.** SSO only in the paid edition.
- **Planka.** Not under an OSI licence, and SSO is in Pro.
- **WeKan, Kanboard, Leantime.** WeKan's Meteor and MongoDB stack is more to run for less;
  Kanboard is in maintenance mode; Leantime's free SSO was not confirmed.
- **SQLite.** Simpler, as in forgejo, but a team writes concurrently and search runs in the
  database. Postgres over a socket adds no secret to manage.

## Phases

- **P0** — this ADR reviewed and accepted.
- **P1** — the module (`src/devops/vikunja`): VM, NixOS configuration, Authentik sign-in,
  backup, tests. Installed on lab2 as a scratch run.
- **P2** — live test on hrossen, ending with an executed teardown and a check for leftovers.
- **P3** — team sync from a filtered `groups` claim (O2), as an `identity` contract field.
- **P4** — the Forgejo link: Forgejo issues and Vikunja tasks connected through webhooks (n8n or
  a small relay), with outgoing requests allowed to `srvWork` only.

## Revisit

Tenzu is looked at again when it ships development cycles and issues, accepts contributions,
and has more than two maintainers; or when Vikunja's single maintainer stops releasing. Moving
then means Vikunja's JSON export and Tenzu's importer, which takes Trello and Jira only on its
roadmap.

## Open questions

- **O1. The package source.** Take Vikunja 2.8.0 from a pinned `nixos-unstable` revision (as
  drafted), or stay on the pinned release's 2.7.1 until 26.05 gets the backport? Recommended:
  unstable, because of 2.8.0's nineteen fixes.
- **O2. Team sync.** Which Authentik groups become Vikunja teams: groups with a prefix
  (`team-…`), the TAPPaaS team groups from `config/identities/`, or a list in the module's
  config? Each needs a small `identity` contract field that writes a filtered `groups` claim, as
  `adminGroupClaim` does today.
- **O3. Internet exposure.** Publish to the internet by default (the mobile apps and CalDAV away
  from home need it), or to the LAN zones and netbird only?
- **O4. Status in the catalog.** Ship as `Development` in the next release, or keep it on the
  branch until P2 is done?
