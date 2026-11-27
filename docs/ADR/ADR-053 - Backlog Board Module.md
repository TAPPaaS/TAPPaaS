# ADR-053 — Backlog Board Module

| | |
|---|---|
| **Status** | **Proposed** (P1 and P4 verified on hrossen; P5 in test on hrossen's `tappaas` environment, production unchanged; Vikunja chosen for now (O9), Leantime may stay beside it; no question open) |
| **Version** | 0.14 |
| **Date** | 2026-11-24 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Adds a kanban and backlog tool to the devops stack. Uses identity:identity as ADR-006 defines it; sizes per ADR-044; pins move at the boundary as every other pin does. |
| **Changelog** | v0.14 (2026-11-27): **Cut-over decisions** (operator): 2.6 cuts in Vikunja with a rehearsal on 12-04 and `roadmap-cut.py` as fallback; `TAPPaaS/Roadmap` public at the cut-over; business tasks as `TAPPaaSAdm` issues mirrored into Vikunja, Leantime the portfolio view; no separate restore test. · v0.13 (2026-11-24): **Converted before the 2.6 boundary** (operator): the cut-over is done by 2026-12-05 and 2.6 (2026-12-07) is the first boundary cut in Vikunja; the freeze commits `release/ROADMAP.frozen.md`, which the tests then read. **Go-live items 1–6 and 8 built** offline (D11, *Go-live*): the roadmap writer `roadmap-writer` (vikunja 0.4.0) with its token on the mothership, the seed sharing `Roadmap` and keeping short titles, `roadmap-generate.py --public`, `roadmap-public-seed.py`, `roadmap-edit.py`, `tappaas-train roadmap-source`, and the Documentation page built from `roadmap/ROADMAP.public.md`; the live run and items 7 and 9 remain. · v0.12 (2026-11-24): **The public list decided** (D11, *After the cut-over*): `TAPPaaS/Roadmap` on the forge, one public item per publishable open row (security rows private), released rows keep their Codeberg numbers; `ROADMAP.md` is sunset at the cut-over. What go-live still needs, listed. · v0.11 (2026-11-24): **O9 decided: Vikunja for now** (operator); the Leantime trial may stay beside it. After the self-hosting cut-over Codeberg's issues are a public intake, not locked; the forge holds the private work issues and a public reference list for the roadmap (D11, *After the cut-over*). The relay and the roadmap scripts match organisations without regard to case, as Forgejo does, so the rename `tappaas` → `TAPPaaS` keeps every task. · v0.10 (2026-11-23): **Leantime re-evaluated** (*Re-evaluation: Leantime*, D12, O9): the need grew from a development backlog to a backlog mixed with customer projects and portfolio tracking, which Vikunja does not cover. Leantime runs as a trial beside Vikunja in hrossen's `tappaas` environment, filled one way from Vikunja, which stays the master for the TAPPaaS roadmap and tasks. Plane stays out (SSO paid). · v0.9 (2026-11-18): **P5 is a test, not a switch** (D11): production keeps Codeberg's issues, the hand-written `ROADMAP.md` and `roadmap-cut.py` at the boundary until go-live; on hrossen's `tappaas` environment the roadmap lives in Vikunja and is to be published to the test docs site. Live seed done (407 rows, 44 planning tasks); the round trip kept every score and note. · v0.8 (2026-11-18): **P5's scripts built** (D11): `release/roadmap-seed.py` writes today's `ROADMAP.md` into Vikunja, `release/roadmap-generate.py` writes it back and does the boundary's cut in Vikunja; a round trip against a fake Vikunja gives the same file but for counts the file had stale. A row's place in its group is its position in the Table view; a release keeps its section's frame in its label. · v0.7 (2026-11-18): **the roadmap from Vikunja** (D11, O8): TAPPaaS's issues migrated from Codeberg into the site's Forgejo (once for the test, once at go-live, then Codeberg locked), Vikunja holding waves, groups, scores, notes, planning items and releases, seeded once from today's file; a generator writes `ROADMAP.md`. · v0.6 (2026-11-18): **P4 built and live-tested** on hrossen's `tappaas` environment (D10, *Learnt in the live test*). · v0.5 (2026-11-18): **operator's answers on P4.** Forgejo issues mirrored one way into Vikunja, which keeps tasks of its own; `task 123` references; organisations named in the config; wired through `integratesWith` and a new service `forgejo:issues`. The roadmap may come from Vikunja (O8, P5). · v0.4 (2026-11-18): **P4 drafted** (D10): three ways to link Forgejo and Vikunja, B recommended (code that names a task comments on it and closes it); a relay on the Vikunja VM and a new `forgejo:events` service; O5–O7 open. · v0.3 (2026-11-18): **P1 verified.** Installed in hrossen's `tappaas` environment; the operator signed in and the team *TAPPaaS developers* appeared. The gate uses the module's `gateGroups` (one field for both identity services); the team mapping is named per instance; VMID 354 (352 and 353 went to artifact-keeper and nix-cache). · v0.2 (2026-11-18): **operator's answers.** The package is the pinned release's (O1). Members of an Authentik group `devops` form the Vikunja team *devops*, through a new `identity.teamClaim` field (O2, D5). Published to the internet (O3). Ships as `Development` (O4). P1 runs on hrossen instead of lab2. · v0.1 (2026-11-18): first draft. Vikunja over Tenzu, Taiga, Planka, Plane, OpenProject, WeKan, Kanboard and Leantime; a NixOS VM from the nixpkgs module; sign-in with Authentik only; no team sync in the first version. |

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

### D10. The Forgejo link (P4)

**What people get.** Every issue in the linked Forgejo organisations shows up as a task in Vikunja
and follows the issue: title, text, open or closed, labels, milestone, assignees. Vikunja keeps
its own tasks besides (a chore, an idea, a step no issue names); they are never pushed to
Forgejo. A commit or pull request that says `task 123` adds a comment with its link to task 123
(the number in the task's URL); a merged pull request that says `closes task 123` marks it done.
Forgejo stays the place to discuss an issue; the task links back to it.

**One way, Forgejo to Vikunja.** The issue is the source. A change made to a mirrored task's
mirrored fields in Vikunja is overwritten by the next change to the issue; the task's position on a
board, its bucket, due date, priority and Vikunja-only labels are Vikunja's and are kept. Two-way
sync, and its loops and conflicts, are not built.

**Where things go.**
- One Vikunja project per linked repository, `<org>/<repo>`, under a parent project per
  organisation. The projects are made at the first issue and shared, with write access, with the
  Vikunja team the module's config names (on hrossen's `tappaas` environment: *TAPPaaS
  developers*).
- A Forgejo milestone becomes the label `milestone: <name>` on the task, so a Vikunja-only task
  can be put on the same milestone by giving it that label.
- Assignees: a Forgejo user and a Vikunja user are the same person when their user names match
  (both come from Authentik); others are left out.
- A deleted issue marks its task done and labels it `deleted in Forgejo`; nothing is deleted.
- The link between an issue and its task is kept in the relay's state, and also as the issue
  URL at the top of the task text, so the state can be rebuilt.

**How it is built.**
- **`forgejo:issues`**, a new service of the forgejo module. Vikunja lists it in
  `integratesWith`, so the link is wired only where the site has Forgejo, and removed with
  either module. For the consumer it:
  - ensures each organisation named in the consumer's config (`config["forgejo:issues"].orgs`).
    A missing organisation is created by `tappaas-sites` and owned by it. One a person created
    needs `tappaas-sites` in its Owners team; the service says so and skips it until then;
  - adds an organisation webhook (issues, issue comments, pushes, pull requests) to the
    consumer's relay, signed with a secret made for it;
  - writes `/etc/secrets/forgejo-issues.env` on the consumer: `FORGEJO_URL`, `FORGEJO_TOKEN`
    (reading issues, for the first import and to catch up), `FORGEJO_WEBHOOK_SECRET` and
    `FORGEJO_ORGS`;
  - on delete, removes the webhooks and the consumer's file.
  The read token is a separate token of `tappaas-sites` that can only read issues,
  repositories and organisations. The relay reads Forgejo's own address (port 3000), not its
  published name: an environment's Forgejo may be published to the internet only. Across zones,
  that direction gets an automatic pinhole (`pinhole.json`); the webhook direction needs the two in
  one zone or an ingress rule.
- **The relay**, in the Vikunja module: a small service on the Vikunja VM (Python, standard library
  only, its own dynamic user) on port 3457, open to the Forgejo VM only (`ingress` from the
  `forgejo` module). It checks each event's signature, updates Vikunja on `localhost:3456`, and
  imports the open issues of the linked organisations when it first starts and when the
  organisations change.
- **Vikunja's side of the token** is the module's own job, not a person's: a local user
  `forgejo-link`, made with Vikunja's CLI, with an API token the module writes into Vikunja's token
  table (Vikunja keeps only a token's SHA-256). `test.sh` checks the token on every update, so a
  Vikunja upgrade that changes the table is caught at once.
- `test.sh` also sends a signed test event for a scratch issue and checks that its task appears,
  changes and is marked done.

**Learnt in the live test (2026-11-18).**
- Vikunja shares a project only with a team the sharer can read, so `forgejo-link` is made a
  member of the `issueTeam` team (a row in `team_members`, beside the token row). OIDC sync
  touches only the person signing in, so the membership stays.
- `/user` is closed to Vikunja API tokens; the relay's signed check lists projects instead.
- Forgejo sends label, milestone and assignee changes as events of their own (`issue_label`,
  `issue_milestone`, `issue_assign`); the relay treats them as issue events.
- The relay always runs: unlinked, it answers `/health` and refuses events with 503, so the
  update's wait for every declared port does not stall a Vikunja without a link.
- `modify --set` writes `issueOrgs`/`issueTeam` at the top of the config; the service reads them
  in either layout.
- The read token needs `read:user` to check itself; when one is made, the consumer's earlier ones
  are deleted from Forgejo's database (its API deletes tokens only with a password).
- An environment instance must name its VM after the instance (`networking.hostName` from
  `vmname`): it registers that name with DHCP, and with the module's name instead it loses
  `<vmname>.<zone>.internal` at its first reboot. Fixed for vikunja and forgejo.
- A mirrored task closed by `closes task 123` reopens at the issue's next change, because the issue
  is the source; mirrored tasks are closed by closing the issue.

**The roadmap** is D11.


### D11. The roadmap comes from Vikunja (P5)

At go-live `ROADMAP.md` stops being written by hand. Vikunja holds everything it says, and a
generator writes the roadmap, in today's layout, from Vikunja's API.

**Test first, production unchanged.** Until go-live this runs only on hrossen's `tappaas`
environment (`tappaas.hrossen.dk`), beside Forgejo and Woodpecker there. Production goes on as
before: issues on Codeberg, the documentation pipeline on Codeberg's Woodpecker, `ROADMAP.md` edited
by hand on `main`, and `roadmap-cut.py` at the boundary. In the test the generated roadmap goes to
the Documentation repository on `forgejo.tappaas.hrossen.dk`, published by lazysite at
`docs.tappaas.hrossen.dk`; where in that repository, and in what form, is decided with the docs
pipeline. The test copy of the issues falls behind Codeberg; a new pull and a seed rerun bring it
level.

**Where the issues come from.** TAPPaaS's issues are on Codeberg (99 open, 761 closed on
2026-11-18). They move to the site's Forgejo by Forgejo's own repository migration (code, issues,
labels, milestones; issue numbers kept): once now, for the test, into `tappaas/TAPPaaS` on hrossen's
`tappaas` environment, and once more at the self-hosting cut-over (#935), after which Codeberg's
issues are a public intake only (*After the cut-over*). The Forgejo link (D10) then carries every issue into Vikunja. The relay
imports closed issues too, since the roadmap's ✅ rows and its releases are closed issues.

**What carries what, in Vikunja.**

| Roadmap part | In Vikunja |
|---|---|
| An issue row: title, done tick | The mirrored task (D10) |
| Its Ease and Risk | Labels `ease: H/M/L`, `risk: H/M/L` (Vikunja-only) |
| Its two-line note | A paragraph starting `Roadmap note:` in the task text; the mirror keeps it (D10 rewrites only the part above it) |
| A group (G7.1 …) | A label `group: G7.1 DevOps stack`; its description is the group's intro, its Ease and Risk |
| A wave | A label `wave: 7 Enhance the stacks`; its description is the wave's intro. Waves are ordered by number, groups by their code |
| Decisions, gates, ADRs still to write, housekeeping, parked | Tasks in a Vikunja-only project `Roadmap`, one label per section (`roadmap: decision` …); the task text holds the row's other columns |
| Next release | The description of the label `release: next` |
| A release section | A label `release: 2.4 — staging 2026-11-09 …` on the tasks it carried; its description is the release's summary |
| How to read it, the scores | Fixed text in the generator |

**Seeding.** A one-time script reads today's `ROADMAP.md` and writes all of the above into Vikunja:
labels with their descriptions, each row's labels and note, the `Roadmap` project's tasks, and each
release's label on its tasks. It runs again after the go-live pull. From go-live the roadmap is
edited in Vikunja.

**Generating.** `release/roadmap-generate.py` reads Vikunja with a read-only token and writes
the roadmap. After go-live it runs on request and at the boundary, where the cut becomes a Vikunja step: every
done task in a wave that has no `release:` label gets the new release's label, `release: next`'s
description becomes the release label's, and the file is generated. `roadmap-cut.py`'s rules
(counts, a finished group leaving the waves) move into the generator. The first check is a round
trip: seed from today's file, generate, and compare.

**After the cut-over** (operator, 2026-11-24). Three
layers: Codeberg's issues are a public intake — anyone reports there, triage answers with a link
to a forge item and closes it; the forge's `TAPPaaS/TAPPaaS` issues are the private work tracker,
migrated with today's numbers so `#N` and `close #N` keep their meaning; a public repository on the
forge, `TAPPaaS/Roadmap` (issues only), is the public reference list the published roadmap
cites. `ROADMAP.md` is sunset: from go-live, together with the cut-over, the roadmap lives in
Vikunja and is published from it. How this design fits it:

- The relay mirrors every repository of a linked organisation, so a public `TAPPaaS/Roadmap` in
  the same organisation becomes its own Vikunja project (`TAPPaaS/Roadmap`) without new code.
- The roadmap scripts already read rows written `<Repo>#N` from the project `<org>/<Repo>`, so
  a roadmap that cites public items as `Roadmap#N` seeds and generates as it is; `#N` rows stay
  the private tracker's.
- Organisation names are compared without regard to case (the forge's `tappaas` becomes
  `TAPPaaS` by a display rename): tasks, projects and seeded labels survive the rename.
- The fresh migration at the cut-over replaces the test pull; the relay keys tasks by
  organisation, repository and number, so the seeded labels and notes stay on their tasks. Run
  it while the relay is stopped, or the relay's start-up check may mark issues missing during the
  gap as deleted.
- **Decided (operator, 2026-11-24):** one public item in `TAPPaaS/Roadmap` per open row that may
  be published, made by a seed like D11's — security rows stay private and have no public item;
  released (✅) rows keep their old Codeberg numbers as links, with no public items made for them.
  The published roadmap cites `Roadmap#N`; the private work issue links to its public item.

**Go-live: what D11 still needs, from the P5 test to production.** Built offline on 2026-11-24
(branch `feat/adr053-golive`, tested against fakes; not yet live): items 1–6 and 8. Items 7 and 9
stay operator steps.

1. **Where the roadmap is published — built.** `roadmap-generate.py --public` writes the published
   copy: a row labelled `roadmap: private` is left out of the waves (a group whose every row is
   private too), a planning item with that label as well; a row cites its public item `Roadmap#N`
   (from its task's `Public:` line), else its own `#N`; with `--codeberg-last N` a main-repo row
   above N with neither is left out with a warning (a new private issue never on Codeberg).
   Released rows keep their `#N`. The copy is committed to the Documentation repository as
   `roadmap/ROADMAP.public.md`; its `sync-source.py` builds the Roadmap page from it when it is
   there (else from `ROADMAP.md`, as before), and `roadmap_page.py` links `Roadmap#N` to the
   forge's `TAPPaaS/Roadmap` issues and `#N`/`<Repo>#N` to Codeberg's, both bases set at build time
   (`TAPPAAS_ROADMAP_PUBLIC_REPO`, default `https://forgejo.tappaas.org/TAPPaaS/Roadmap`;
   `TAPPAAS_ROADMAP_ARCHIVE_ORG`, default `https://codeberg.org/TAPPaaS`).
2. **The public list's seed — built.** `release/roadmap-public-seed.py` marks private rows by rule
   (`--private`, default `group:G1.6` and `label:security`; the label is only added), makes one
   issue in `TAPPaaS/Roadmap` per open publishable row (title, note and group as its text, labels
   `Wave N` and `Gx.y` — not the roadmap's own `wave:`/`group:` labels, since the relay mirrors the
   public repository back into Vikunja — closed when done) and writes `Public: Roadmap#N` into the private
   task's roadmap block. Idempotent: an item is found by that line, or by the `roadmap-key` marker
   in its text. Its Forgejo token is a restricted user's `write:issue` token, write collaborator on
   that repository only; making the repository and the token is the operator's
   (`release/README.md`, *The public list*).
3. **Tokens — built (vikunja 0.4.0).** A third module-made user, `roadmap-writer`, whose token may
   read projects, views, tasks and labels; make and change labels; make, change, place
   (`tasks.position`) and delete tasks (the seed's kept rows); put labels on tasks and take them
   off; make a project and share it with a team — not delete a project or a label (route groups of
   Vikunja 2.8.0's `pkg/models/api_routes.go`). It joins the Forgejo link's team and takes over the
   roadmap's labels (Vikunja lets only a label's owner change one; the test seed's labels belong
   to its temporary user). Handed to cicd as a file, not a service: `update.sh`, which runs on the
   mothership, writes `~/secrets/vikunja-roadmap.<vmname>.token` (and `.url`), the way
   `forgejo:repo` keeps its push token there — a `vikunja:roadmap` service would have tappaas-cicd
   as its consumer, which has no environment, so the provider would resolve to `vikunja`, never to
   `vikunja-tappaas`. `test.sh` checks the writer changes a label and may not delete a project. A
   `Roadmap` project made by another user is adopted once with `sudo vikunja-roadmap-adopt Roadmap`.
4. **The seed shares `Roadmap` — built.** With the teams the main repo's project is shared with
   (the relay's team), read and write; `--no-share` leaves it.
5. **Editing in Vikunja — built.** `release/roadmap-edit.py` on the writer's token: `show`, `set`
   (scores, note, group and its wave, place, title, private), `item add/set/move/close/show`,
   `next`; `--dry-run` throughout. The guide is `release/README.md`, *Editing the roadmap*. At the
   freeze `ROADMAP.md` becomes a pointer to the published page and the file as it stood is
   committed as `release/ROADMAP.frozen.md` in the same commit: `test-roadmap-cut.sh` and
   `test-roadmap-generate.sh` read the frozen copy once `ROADMAP.md` has no waves, and fail if it is
   missing.
6. **The boundary — built.** `tappaas-train roadmap-source vikunja <url> <token-file> [<file>]`
   records the Vikunja cut (default stays `roadmap-cut.py`; `TAPPAAS_ROADMAP_SOURCE` overrides);
   a boundary then runs `roadmap-generate.py --cut` and commits the generated file.
   `roadmap-source check` rehearses the next cut with `--check`; the dry run shows it. A failed
   Vikunja cut commits nothing; the fallback is `roadmap-source roadmap-cut` and `boundary --resume`.
7. **The cut-over itself — operator.** The fresh migration with the relay stopped, then the relay,
   then the seed rerun from `ROADMAP.md` as it stands at the freeze (idempotent), then the freeze
   commit (`ROADMAP.md` a pointer, `release/ROADMAP.frozen.md` beside it), then the public seed,
   then a generate compared with the frozen file, then the published copy into the Documentation
   repository, then `tappaas-train roadmap-source vikunja …` and `roadmap-source check`.
8. **Titles — built.** The seed writes `Roadmap title:` when Forgejo's title differs from the row's
   short one (and drops it when they agree again); the generator prefers it, so the round trip
   keeps today's titles.
9. **Backup — operator.** Vikunja becomes the roadmap's only copy: its daily dump and the VM's PBS
   backup. No separate restore test (operator, 2026-11-27): VM restore is tested in general.

**Decided for the cut-over (operator, 2026-11-27).** The 2.6 boundary (2026-12-07) cuts the roadmap
in Vikunja (`roadmap-source vikunja`), rehearsed with `roadmap-source check` on 2026-12-04;
`roadmap-cut.py` on the frozen copy is the fallback. `TAPPaaS/Roadmap` becomes public at the
cut-over, in the same step as the first public page build. Business tasks live as issues in the
forge's `TAPPaaSAdm` repositories, mirrored into Vikunja like any other; Leantime is the portfolio
view beside it.

**Live on hrossen (2026-11-25, `tappaas` environment).** vikunja 0.4.0 updated in place, `test.sh`
30/30: `roadmap-writer` made, in *TAPPaaS developers*, 71 roadmap labels taken over, its token on
the mothership. The seed rerun with the writer's token, then a second run with nothing to do; the
generated file differs from `ROADMAP.md` only in six ticks the stale test pull explains (the fresh
migration at the cut-over removes them). `roadmap-edit.py` changed and placed a row and added a
planning item; a seed rerun put them back. `tappaas-train roadmap-source check` rehearsed 2.6: 9
rows move, G2.2 leaves the waves, 2.5 reaches production. The public list: 71 items in the forge's
`tappaas/Roadmap` (made at 10:14 by its user `roadmap`), every G1.6 row private (three of them
kept rows), a second run with nothing to do; `--public` has no G1.6 row and cites `Roadmap#N` 69
times, and the Documentation site builds from it. The published copy is committed to Documentation
only at the cut-over (its `main` deploys tappaas.org). Learnt and fixed the same day: Vikunja renumbers a whole
Table view when a task is placed on a taken position, so the seed keeps planning items (1e9 on)
apart from kept rows, parks tasks that left the roadmap (2e9 on) and moves a shifting block aside
first; a rerun deletes planning items and unlabels rows that left the file; a release's heading
renamed at production renames its label; the relay shares the organisation's project, so the seed
looks up the parent for the team; `--promoted 2.5.1` (an urgent fix, no section of its own) dates
release 2.5, in `roadmap-cut.py` too; the public seed marks kept rows private too, and treats a
title Forgejo cut at 255 bytes (ending `…`) as unchanged.

**Deadline (operator, 2026-11-24): converted before the 2.6 boundary (2026-12-07).** Much else
waits on the move to the site's own forge, so the cut-over (#935) is planned for 2026-12-01/02 and
must be done by 2026-12-05, leaving a day to rehearse: 2.6 is then the first boundary on the own
forge and the first cut in Vikunja, with `roadmap-cut.py` as its fallback (the frozen copy put back as `ROADMAP.md` first; edits
made in Vikunja since the freeze are then not in it). In
order: the live run of 3–6 on hrossen (vikunja update, the writer's check, the seed rerun with the
writer's token, the public repository and its token, the public seed, a generate into the
Documentation repository), item 9's restore, then 7.

### Re-evaluation: Leantime (2026-11-23)

**Why again.** Erik asked for Leantime to be weighed again, and the need is wider than D1
assumed: the operator and Erik both work on the TAPPaaS development backlog *mixed with customer
projects*, and want *portfolio tracking* across them. Vikunja is a good backlog and board, but it
has no portfolio layer: no goals, milestones only as labels (D10), no cross-project dashboards
beyond saved filters, and time tracking is in Pro (since 2.4, with the admin panel and audit
logs; Vikunja is open-core too). Erik's own note compared Leantime with Plane; Plane stays out,
its SSO is in the paid edition.

**What was found (2026-11-23).**

| | Vikunja 2.7.1 | Leantime 3.17 |
|---|---|---|
| Fit | Backlog and boards; list, Kanban, Gantt, table; nested projects, saved filters | Projects and portfolios: goals, milestones with Gantt, timesheets, retrospectives, idea and canvas boards, a "My Work" dashboard across projects |
| Paid on top | Pro: admin panel, time tracking, audit logs | Plugins: strategy management, program management ("Plan"), whiteboards, custom fields, the AI; bundles from about $499 a year for 25 users. A free risk register was not found |
| Sign-in | Authentik OIDC, groups become teams (D5, live) | Authentik OIDC in the free edition (`LEAN_OIDC_*`); new users get one default role, groups to teams not documented |
| Packaging | nixpkgs module, pinned with the release (D2) | No nixpkgs package: PHP, or the official container; MySQL 8 / MariaDB 10.6+, new to TAPPaaS |
| Footprint | Under 200 MB plus Postgres | About 600 MB with MySQL |
| API | REST, scoped tokens (D10) | JSON-RPC with API keys |
| API security | A heavy flow of security releases (2.0 rebuilt sessions; 10 fixes in 2.2, 18 in 2.6, 19 in 2.8.0) | A class of flaw: the JSON-RPC dispatcher ran methods without a central authorization check until 3.10.0 — any signed-in user could make an admin account (CVE-2026-85990), reset others' passwords (CVE-2026-76647), read password hashes, TOTP secrets and session tokens (CVE-2026-59712), read other projects' milestones (CVE-2026-66412), install plugins (CVE-2026-92772). The MCP server, any sync and the roadmap generator would use this API |
| MCP and AI | No official MCP; four community servers on the API token | Official MCP server (plugin, beta, 3.10.3+, `/mcp`, the token acts as its user); the built-in AI is paid and runs on Anthropic's hosted model, not on the site |
| "Designed for ADHD" | Not a claim; fast, clean web UI, several views, saved filters as a daily view | The founders' stated aim: low clutter, a cross-project "My Work" view, time-blocking against the calendar, a Pomodoro timer, tasks rated by motivation (emoji) to steer AI prioritising. Evidence is the vendor's own; the AI part is paid |
| Maintainers | One main maintainer | More concentrated still: about 6,900 commits from the founder, 208 from the next |
| User sentiment | Thin: praise for speed and design; features thin, Kanban awkward on mobile, apps not final | Thinner: three positive G2 reviews, one self-hoster calling the setup a waste of effort; little independent discussion |

**Conclusion.** Nothing written settles it: Leantime fits the wider need better on paper, Vikunja
fits TAPPaaS better (NixOS, Postgres, team sync, a cleaner API record, the Forgejo link and the
roadmap already built). It is decided by use, in a trial (D12).

### D12. A Leantime trial beside Vikunja (P6)

Leantime runs for a trial in hrossen's `tappaas` environment, next to `vikunja-tappaas`, holding
the same TAPPaaS data, so the operator and Erik can work in both for about a week and decide (O9).

- **Vikunja stays the master** for the TAPPaaS roadmap and tasks (D10, D11). Leantime gets a copy,
  one way, from Vikunja's API — not from Forgejo — so it sees exactly what Vikunja holds: the
  mirrored issues, Vikunja-only tasks, the roadmap's labels and notes, and the `Roadmap` project.
  A change made to a copied item in Leantime is overwritten by the next sync. Customer projects
  and portfolio items are made in Leantime by hand; the sync never touches what it did not make.
- **The mapping.** A Vikunja project becomes a Leantime project under the client *TAPPaaS*; a task
  a ticket (title, text with the `Roadmap note:`, done or open, assignees by user name); every
  label a tag; a group (`group: G7.1 …`) a milestone, so the plan shows in Leantime's Gantt; a wave
  a goal where the API allows it, else a tag; the `Roadmap` project's tasks tickets in a project
  *TAPPaaS roadmap*.
- **The sync** runs on the Leantime VM every ten minutes and on request, stdlib Python like the
  relay (D10), with a state file of what it made. Its Vikunja side is a read-only token with the
  rights the generator also lacks (views, positions): the vikunja module makes a second local
  user for read-only consumers and hands its token over through a new service `vikunja:tasks`
  (`integratesWith`), which closes the gap D11's scripts have.
- **The module** `src/devops/leantime`, `Development` (the catalog has no experimental status), removed again if the trial ends for Vikunja: a NixOS VM running the
  official Leantime image (3.17 or later, pinned by digest) under Podman, MariaDB from nixpkgs on
  the VM, sign-in through Authentik (`LEAN_OIDC_*`), behind the gate for *TAPPaaS developers*
  only, as the other `tappaas` services. Because of the API's record, the proxy does not publish
  `/api/jsonrpc`; the sync reaches it on the VM. No marketplace plugins, except the MCP server
  if it can be tried without a paid plugin.
- **What the trial answers** (O9): portfolio tracking across customer projects and the backlog in
  daily use; which of risk register, strategy and program management are free; whether Authentik
  groups can become Leantime teams or roles; the "My Work" view and the ADHD-minded features
  against Vikunja's saved filters; MCP against the site's own AI stack; how each feels to use.
- **After it.** Decided 2026-11-24: Vikunja, for now (O9). The Leantime module may stay beside it
  for customer projects and portfolio work (whether business tasks live there or as issues in the
  forge's `TAPPaaSAdm` repositories is open); if it goes, the `vikunja:tasks` service stays for the
  generator. If Leantime wins: a new revision of this ADR moves the master — the Forgejo
  link and the roadmap generator are rebuilt on Leantime's API, with its record in mind — before
  the cut-over (#935) carries the tracker to `forgejo.tappaas.org`.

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
- **WeKan, Kanboard.** WeKan's Meteor and MongoDB stack is more to run for less; Kanboard is in
  maintenance mode.
- **Leantime.** Its free edition does have Authentik OIDC; re-evaluated 2026-11-23 for the wider
  need and on trial beside Vikunja (*Re-evaluation: Leantime*, D12).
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
- **P4** — the Forgejo link (D10): Forgejo issues mirrored one way into Vikunja, `task 123`
  references from commits and pull requests, the `forgejo:issues` service and the relay. Live on
  hrossen's `tappaas` environment (organisation `tappaas`, team *TAPPaaS developers*): open,
  rename, close, reopen, labels, milestone, push and merged pull request tested end to end;
  `test.sh` 22/22 (2026-11-18).
- **P5** — the roadmap from Vikunja (D11): the test pull of TAPPaaS into `tappaas/TAPPaaS`, the
  relay importing closed issues and keeping `Roadmap note:`, the seed script, the generator, and
  the boundary's cut as a Vikunja step. **Scripts built** (2026-11-18): `release/roadmap-seed.py`
  (idempotent, `--dry-run`), `release/roadmap-generate.py` (`--cut <version> --date`), and
  `release/test-roadmap-roundtrip.py`, which seeds a fake Vikunja from today's file and generates it
  back: identical but for the counts the file had stale (G6.1, G6.2) and G3.2's empty table; its
  `--cut` writes what `roadmap-cut.py` writes. A row's order is its task's position in the repo
  project's Table view; a release label holds the summary and the section's frame (`{{5:#N}}` per
  row). **Live seed in the test** (2026-11-18, `vikunja-tappaas`): 407 rows on the 860 mirrored
  issues, 44 tasks in `Roadmap` (shared with *TAPPaaS developers*), a second run changes nothing;
  generated back, every score and note is kept, titles come from Forgejo. Built offline on 2026-11-24, to run
  live in the test: the writer's token (vikunja 0.4.0), the seed sharing `Roadmap`, the published
  copy for the Documentation repository, the public list (D11, *Go-live*). At go-live only: the boundary calling the
  generator instead of `roadmap-cut.py`.
- **P6** — the Leantime trial (D12): the `vikunja:tasks` service and read-only user in the vikunja
  module, the `leantime` module (`Development`), the one-way sync from Vikunja, installed in
  hrossen's `tappaas` environment, a week's use by the operator and Erik, then O9 decided and the
  loser removed. **Installed 2026-11-24** in hrossen's `tappaas` environment as
  `leantime-tappaas` (`https://leantime.tappaas.hrossen.dk`, sign-in through Authentik only,
  `/api/jsonrpc` 404 from outside): the first copy made 838 items in about three minutes, a repeat
  run changes nothing; both modules' tests pass. Learnt live: Leantime 3.17.0's first `db:migrate`
  exits 1 after making the schema (run twice); its API allows 120 calls a minute by default (raised
  on the VM, the sync waits on HTTP 429); a goal links only to milestones of its own project (a
  waves board per project). Built first offline against fakes (2026-11-23): vikunja 0.3.0
  makes `tasks-reader` (read-only token: projects, views, view tasks, tasks, task labels and
  comments, labels, users) and provides `vikunja:tasks` (the consumer names the team it joins,
  `tasksTeam`); `src/devops/leantime` (VMID 355) runs `leantime/leantime:3.17.0` pinned by digest
  under Podman, MariaDB on loopback, nginx in front that answers 404 to `/api/jsonrpc` in every
  spelling and to `/mcp` (the proxy cannot refuse a path, a `none` rule is rejected); the sync
  `vikunja-to-leantime` runs on the VM every ten minutes as an API user (role admin, used on
  127.0.0.1 only). `test-vikunja-to-leantime.py` 47/47: first import, rename, close and reopen,
  labels, a new group as a milestone, hand-made items left alone, drift written back, a deleted task,
  quiet second runs. Learnt from Leantime's source (v3.17.0): goals *are* in the API
  (`Goalcanvas.createGoal`, `addMilestoneToGoal`), so waves are goals on a board *TAPPaaS waves*
  that track their groups' milestones — one board in each project with milestones, since Leantime
  links a goal only to milestones of its own project (found live: it answers false otherwise); a milestone is per project, so a group is one milestone in
  each project with its tasks; a milestone's `tags` field is its colour, so a group's labels are not
  tags on it; dates go in the API user's format (en-US `m/d/Y`, UTC set on the VM); an open task
  leaves its ticket in any open status (New, In progress …), only done is enforced; no API maps
  Authentik groups to Leantime teams or roles, so the copied projects are open to every Leantime
  user (`psettings: all`) and `leantimeAdmins` raises named users to owner; the MCP server is a
  marketplace plugin, not in the free core, so it is not installed.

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
- **The link (D10).** Forgejo issues mirrored one way into Vikunja, which also keeps tasks of its
  own (not B, the references-only link, which comes along).
- **O5. Which repositories?** The organisations named in the config.
- **O6. Wiring.** Through `integratesWith` and a forgejo service, `forgejo:issues`; the Vikunja
  token is the module's own job.
- **O7. The reference syntax.** `task 123`.
- **O8. The roadmap.** Generated from Vikunja, everything in it (D11), tested on hrossen's `tappaas` environment first. TAPPaaS's issues come by a
  Forgejo migration from Codeberg: once now for the test, once at the cut-over, then Codeberg's
  issues are a public intake (D11, *After the cut-over*).
- **O9. Vikunja or Leantime.** Vikunja, for now (operator, 2026-11-24), after a day of the trial
  (D12); Leantime may stay beside it.

## Open questions

None. The public reference list after the cut-over (D11) is designed with #935.
