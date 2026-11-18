# ADR-053 — Backlog Board Module

| | |
|---|---|
| **Status** | **Proposed** (P1 verified on hrossen; P4 drafted, three questions open) |
| **Version** | 0.4 |
| **Date** | 2026-11-18 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Adds a kanban and backlog tool to the devops stack. Uses identity:identity as ADR-006 defines it; sizes per ADR-044; pins move at the boundary as every other pin does. |
| **Changelog** | v0.4 (2026-11-18): **P4 drafted** (D10): three ways to link Forgejo and Vikunja, B recommended (code that names a task comments on it and closes it); a relay on the Vikunja VM and a new `forgejo:events` service; O5–O7 open. · v0.3 (2026-11-18): **P1 verified.** Installed in hrossen's `tappaas` environment; the operator signed in and the team *TAPPaaS developers* appeared. The gate uses the module's `gateGroups` (one field for both identity services); the team mapping is named per instance; VMID 354 (352 and 353 went to artifact-keeper and nix-cache). · v0.2 (2026-11-18): **operator's answers.** The package is the pinned release's (O1). Members of an Authentik group `devops` form the Vikunja team *devops*, through a new `identity.teamClaim` field (O2, D5). Published to the internet (O3). Ships as `Development` (O4). P1 runs on hrossen instead of lab2. · v0.1 (2026-11-18): first draft. Vikunja over Tenzu, Taiga, Planka, Plane, OpenProject, WeKan, Kanboard and Leantime; a NixOS VM from the nixpkgs module; sign-in with Authentik only; no team sync in the first version. |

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

- `kind: vm`, `templates:nixos`, zone `srvWork`, VMID **354** (the devops block 350–359:
  forgejo 350, woodpecker 351, artifact-keeper 352, nix-cache 353).
- `services.vikunja` and its package from the pinned release (2.7.1 on `nixos-26.05`), like
  every other NixOS module: no second nixpkgs. Vikunja moves when the release's nixpkgs moves.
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

### D5. The Authentik group `devops` is the Vikunja team *devops*

Authentik's `groups` claim carries every group a user is in (`users`, `admin`,
`forgejo-admins`, …); passing it through would make each one a Vikunja team. Instead the module
names the groups that become teams:

```json
"identity": { "teamClaim": { "scope": "vikunja_scope", "claim": "vikunja_groups", "groups": ["devops"] } }
```

`identity:identity` makes sure each named group exists in Authentik and adds a scope mapping
that, under the scope `vikunja_scope`, puts `{"name": "<group>", "oidcID": "<group>"}` into the
claim `vikunja_groups` for each named group the user is in, and nothing else. Vikunja asks for that
scope and creates the team *devops* (read-only in Vikunja, marked "(OIDC)"), adds people to it at
sign-in, and removes them when they leave the group. The access gate stays `users`: everyone in
the organisation may use Vikunja; the `devops` group decides who is in the team. Members are added
to `devops` in `config/identities/`, as for any group. Other teams are made in Vikunja.

The mapping is named per instance (`TAPPaaS OAuth Mapping: <instance> teams`), so each
environment's Vikunja may name its own groups. An environment owned by another organisation also
sets the module's `gateGroups` (the field identity:accessControl already has), which binds exactly the named groups instead of `users`. hrossen's
`tappaas` environment uses both with the group `tappaas-developers`: its members, and only they,
may sign in, and they form the team *TAPPaaS developers*.

The field is generic (any module that reads team objects from a claim can use it); its shape,
objects with `name` and `oidcID`, is the one Vikunja reads. Vikunja 2.8.0 can also read the plain
`groups` claim; when the release carries 2.8.0 this stays, since the claim is filtered.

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

### D8. The version follows the release's nixpkgs

Vikunja ships a security release every few weeks; nixpkgs carries them to the release branch.
Each boundary's nixpkgs move brings the newest Vikunja the release has, and `test.sh` checks that
the running version is the module's `appVersion`. A security fix that is not yet on the release
branch is a CVE decision like any other, not a reason for a second nixpkgs.

### D9. Sizes

| | small | medium | large |
|---|---|---|---|
| cores | 1 | 2 | 4 |
| memory (MB) | 1024 | 2048 | 4096 |
| disk | 8G | 16G | 64G |

Vikunja itself stays under 200 MB; the rest is Postgres and the page cache. Attachments are
limited to 20 MB each by default.

### D10. The Forgejo link (P4) — draft, three questions open

**What exists to build on.**
- Forgejo sends webhooks for pushes, pull requests and issues. It can also use an *external
  issue tracker* per repository, an API setting: `#123` in a commit or pull request then links to
  a URL pattern such as `https://vikunja.<domain>/tasks/{index}`, and the repository's own issues
  are switched off.
- The forgejo services already act through one local user, `tappaas-sites` (no admin rights),
  with a token kept on tappaas-cicd (`service-lib.sh`). That user can add webhooks only to
  repositories and organisations it administers.
- Vikunja has an API with tokens scoped per route group (for example `tasks: read_all, update`),
  comments on tasks, and its own webhooks (task created, updated, done, commented). It has no CLI
  verb for tokens. A token is stored only as its SHA-256, so a service account can be made without
  a person: a local user from `vikunja user create`, and a token row written to Postgres. That ties
  the module to Vikunja's token table, so `test.sh` would check the token on every update.
  Otherwise a person makes the token once in the UI.
- A Forgejo consumer reaches Forgejo through Caddy on its published name, with no pinhole
  (`forgejo:oauth`). Forgejo calling a relay on the Vikunja VM is a pinhole from Forgejo's VM
  (`ingress` from the `forgejo` module), or none in an environment where both share one zone.

**Three ways to link.**

| | A. Vikunja is the tracker | B. Code points at tasks | C. Issues mirrored as tasks |
|---|---|---|---|
| What people do | Plan in Vikunja; write `#123` in commits and pull requests | Plan in Vikunja; write `task 123` (or the task URL) in commits and PRs; Forgejo issues stay for bug reports | Keep using Forgejo issues; see them as tasks on Vikunja boards |
| What happens | `#123` links to task 123. A merged PR saying `closes #123` marks it done and adds a comment with the link | The task gets a comment with the commit or PR link; a merged PR saying `closes task 123` marks it done | Each issue in a linked repository becomes a task in that repository's project; title, state and labels follow the issue. Optionally, done in Vikunja closes the issue |
| Forgejo issues | Off in linked repositories | Unchanged | Unchanged; they are the source |
| Code | The tracker setting, plus the relay for comments and done | The relay | The relay, a repository-to-project map, and a sync state to stop loops |
| Breaks when | Someone expects Forgejo issues in that repository | A reference is mistyped (the relay comments nothing) | Both sides are edited at once; deletes and moves between repositories |

**Recommendation: B**, with A as an option per repository later. B keeps both tools as they are,
needs no sync state, and fails quietly: a missed reference loses a comment, never data. C is the
most work and the most ways to break; a team that wants it can still build it in n8n.

**How B is built.**
- **A relay on the Vikunja VM**: a small service (Python, standard library only, DynamicUser) on
  port 3457, behind `X-Forgejo-Signature` (HMAC with a shared secret). It reads push and
  pull-request events, finds task references, and calls Vikunja's API on `localhost:3456`.
  Nothing on the Vikunja VM calls out, so Vikunja's block on private addresses stays on.
- **A new forgejo service `forgejo:events`**, which Vikunja lists in `integratesWith` (only wired
  when the site has Forgejo). Its install adds the webhook to the repositories or organisations
  it is told to (see O5), pointing at the relay, with a fresh secret, and writes
  `/etc/secrets/forgejo-events.env` (`FORGEJO_URL`, `FORGEJO_WEBHOOK_SECRET`) on the consumer.
  Its delete removes the hooks.
- **A Vikunja service account `forgejo-link`**, made by the module (O6). It is shared into the
  projects whose tasks it may comment on and close. A task it cannot see stays untouched.
- `test.sh` sends a signed test event and checks that it lands as a comment on a scratch task.

**Open questions.**
- **O5. Which repositories?** The hooks need admin rights there. Choices: the organisations
  named in the module's config, with `tappaas-sites` made an owner of each; the repositories named
  in the config; or every repository (a system webhook, which needs Forgejo's admin API).
- **O6. The Vikunja token.** Made by the module (CLI user plus a token row in Postgres, checked
  by `test.sh`), or made once by an operator in the UI and put in `local.env`?
- **O7. The reference syntax.** `task 123` (the task's global number, as in its URL), the URL
  itself, or Vikunja's project identifier (`TAP-12`, set per project)?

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
- **P1** — the module (`src/devops/vikunja`): VM, NixOS configuration, Authentik sign-in, the
  `devops` team, backup, tests. Installed on hrossen as `vikunja-tappaas` in the `tappaas`
  environment (`https://vikunja.tappaas.hrossen.dk`), `test.sh` 16/16; the operator signed in and
  found the team *TAPPaaS developers* (2026-11-18).
- **P2** — shipped as `Development`; the next boundary carries it.
- **P3** — (folded into P1: the `identity.teamClaim` field.)
- **P4** — the Forgejo link (D10): commits and pull requests that name a task comment on it and,
  when merged with `closes`, mark it done. A relay on the Vikunja VM and a new `forgejo:events`
  service. Waiting on O5–O7.

## Revisit

Tenzu is looked at again when it ships development cycles and issues, accepts contributions,
and has more than two maintainers; or when Vikunja's single maintainer stops releasing. Moving
then means Vikunja's JSON export and Tenzu's importer, which takes Trello and Jira only on its
roadmap.

## Settled in review

- **O1. The package source.** The pinned release's package (2.7.1), not a second nixpkgs (D2, D8).
- **O2. Team sync.** An Authentik group `devops` becomes the Vikunja team *devops* (D5).
- **O3. Internet exposure.** Published to the internet (D2).
- **O4. Status in the catalog.** `Development`, shipped with the next release.

## Open questions

O5, O6 and O7 in D10 (the Forgejo link).
