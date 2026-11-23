# vikunja:tasks service

Read Vikunja's projects, views, tasks, labels and comments from another module, with a token
that cannot write. The Leantime trial (ADR-053 D12) uses it to copy Vikunja into Leantime; the
roadmap generator (D11) can use it too.

## What a consumer gets

- **A read-only token** of the local Vikunja user `tasks-reader`, which the vikunja module makes
  (`vikunja-reader-setup` on the Vikunja VM). The token may read projects, project views, the
  tasks of a view, tasks, task labels, task comments, labels and users, nothing else. Vikunja
  keeps only its SHA-256; the token itself is on the Vikunja VM
  (`/var/lib/vikunja-reader-secrets/token`). One token serves every consumer.
- **The team's projects.** `tasks-reader` joins the Vikunja team made from the consumer's
  `tasksTeam`, so it sees what is shared with that team (the Forgejo link's projects, the
  `Roadmap` project once shared). The team exists once a member has signed in; the Vikunja VM
  looks again every ten minutes.
- **`/etc/secrets/vikunja-tasks.env`** on the consumer's VM: `VIKUNJA_URL` (Vikunja's own
  address, `http://<vikunja>:3456`), `VIKUNJA_TOKEN` and `VIKUNJA_TEAM`.
- **Delete** removes the consumer's file and its team file on the Vikunja VM. `tasks-reader`, its
  token and its memberships stay, since other consumers share them.

## How to use it

```json
"integratesWith": ["vikunja:tasks"],
"config": { "vikunja:tasks": { "tasksTeam": "devops" } }
```

The consumer reads Vikunja's port 3456. With both in one zone (the default zone, or one
environment's zone) that needs no firewall rule; across zones the pinhole is automatic
(`pinhole.json`).

<!-- BEGIN GENERATED FIELDS -- edit the manifest, not this block -->

## Fields

`vikunja:tasks` owns **1** declared field(s). Each table below carries the field's full definition and, where the service applies it, what a change to it does (in place, a restart, a rebuild).

### `tasksTeam`

The Authentik group whose Vikunja team the read-only user tasks-reader joins, so the consumer sees the projects shared with that team (the Forgejo link's projects, the Roadmap project).

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `devops` |
| Example | `tappaas-developers` |
| Required by | *(none)* |
| Used by | `vikunja:tasks` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**About the field.** The team exists in Vikunja once a member of the group has signed in; until then the reader sees nothing shared, and joins within ten minutes after.

**Why this change class.** The reader joins the new team; it stays in the old one until removed in Vikunja.

<!-- END GENERATED FIELDS -->
