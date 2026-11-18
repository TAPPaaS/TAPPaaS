# forgejo:issues service

Follow the issues of Forgejo organisations from another module. Vikunja uses it to show every
issue as a task, kept in step with the issue.

## What a consumer gets

- **The organisations it names** (`issueOrgs`) exist in Forgejo. A missing one is made by the
  local Forgejo user the forgejo services act as (`tappaas-sites`), which then owns it. One that a
  person made needs `tappaas-sites` in its *Owners* team: until then the install says so and
  leaves that organisation out.
- **A webhook on each organisation** to the consumer's relay, `http://<consumer>:3457/forgejo`,
  for issues (opened, changed, closed, labels, milestones, assignees), pushes and pull requests,
  signed with a secret made for the consumer.
- **`/etc/secrets/forgejo-issues.env`** on the consumer's VM: `FORGEJO_URL` (Forgejo's own
  address, `http://<forgejo>:3000`), `FORGEJO_TOKEN` (a token that can only read issues,
  repositories and organisations), `FORGEJO_WEBHOOK_SECRET`, `FORGEJO_ORGS` (the organisations
  linked) and `LINK_TEAM` (the consumer's `issueTeam`).
- The secret and the read token are kept on tappaas-cicd
  (`/home/tappaas/secrets/forgejo-issues-<vmname>.env`). An organisation taken out of
  `issueOrgs` loses its webhook at the next update.
- **Delete** removes the webhooks, the read token, the kept secret and the consumer's file. The
  organisations stay, and so does whatever the consumer made from the issues.

## How to use it

```json
"integratesWith": ["forgejo:issues"],
"config": { "forgejo:issues": { "issueOrgs": ["devops"], "issueTeam": "devops" } }
```

The webhook goes from Forgejo's VM to the consumer's port 3457, and the consumer reads from
Forgejo's port 3000. With both in one zone (the default zone, or one environment's zone) that
needs no firewall rule. Across zones, the read direction gets a pinhole automatically
(`pinhole.json`); the webhook direction needs an ingress rule on the consumer.

<!-- BEGIN GENERATED FIELDS -- edit the manifest, not this block -->

## Fields

`forgejo:issues` owns **2** declared field(s). Each table below carries the field's full definition and, where the service applies it, what a change to it does (in place, a restart, a rebuild).

### `issueOrgs`

The Forgejo organisations whose issues the consumer follows (Vikunja mirrors them as tasks). Each gets a webhook to the consumer's relay. A missing organisation is made by tappaas-sites, which then owns it; one a person made needs tappaas-sites in its Owners team before it can be linked.

| Attribute | Value |
|---|---|
| Type | `array` |
| Default | *(none)* |
| Example | `tappaas` |
| Required by | *(none)* |
| Used by | `forgejo:issues` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**About the field.** Empty: nothing is linked, and a link made before is removed (the tasks already mirrored stay).

**Why this change class.** Adds or removes the organisations' webhooks; the relay imports the open issues of a newly named organisation when it restarts with the new file.

### `issueTeam`

The Authentik group whose team in the consumer sees the linked organisations: Vikunja shares each organisation's project with the team made from this group.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `devops` |
| Example | `tappaas-developers` |
| Required by | *(none)* |
| Used by | `forgejo:issues` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**About the field.** The team exists in Vikunja once a member of the group has signed in; until then the projects are made but not shared, and are shared within ten minutes after.

**Why this change class.** Projects made from then on are shared with the new team; ones already shared keep their old team as well.

<!-- END GENERATED FIELDS -->
