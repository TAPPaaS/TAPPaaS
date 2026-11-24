# Leantime — projects and portfolios (trial)

Leantime is a project and portfolio tool: projects grouped under clients, milestones on a Gantt
chart, goals that track milestones, timesheets, retrospectives, idea boards, and a "My Work"
view across all projects. People sign in with the site's Authentik account.

**This module is a trial** (ADR-053 D12). It runs beside Vikunja, which stays the master for the
TAPPaaS roadmap and tasks, so the operator and the team can work in both for a week and decide
(ADR-053 O9). It is `Development`, a trial: removed again if Vikunja stays.

## What you get

| Capability | Access from | How |
|---|---|---|
| Projects under clients, tickets on boards, lists and tables, milestones on a Gantt | the internet and the `home`, `work`, `mgmt` and `netbird` networks, behind the site's sign-in | `https://leantime.<domain>` |
| Goals tracking milestones, the "My Work" view, timesheets, retrospectives, idea boards | Same as above | Leantime's menus |
| A copy of Vikunja | Same as above | When the site has Vikunja (`vikunja:tasks`): every ten minutes, each Vikunja project the team sees is a project under the client *TAPPaaS*; each task a ticket (title, text, done or open, assignees by user name); every label a tag; each `group: …` label a milestone; each `wave: …` label a goal on a board *TAPPaaS waves* in each project that holds group milestones, tracking those milestones (Leantime links a goal only to milestones of its own project); Vikunja's `Roadmap` project is *TAPPaaS roadmap* |
| Customer projects and portfolio items | Same as above | Made by hand in Leantime; the copy never touches them |

## What is not included

- **Changes from Leantime back to Vikunja.** The copy runs one way. A change made in Leantime to a
  copied item (title, text, tags, milestone, assignee, done or open) is overwritten at the next
  run; a copied ticket may move between Leantime's open statuses (New, In progress, …) while its
  task is open. A task deleted in Vikunja leaves its ticket done and tagged `deleted in Vikunja`.
- **Leantime's JSON-RPC API and MCP server from the network.** The API had a run of
  authorization flaws until 3.10.0; the VM's nginx refuses `/api/jsonrpc` and `/mcp`, and the
  copy uses the API on the VM only. The official MCP server is a marketplace plugin and is not
  installed.
- **Authentik groups as Leantime teams or roles.** Leantime's free edition gives every new
  account one role (editor); the copied projects are open to every Leantime user, and the
  sign-in gate decides who that is. Owners are named in `leantimeAdmins`.
- **Paid plugins** (strategy and program management, whiteboards, custom fields, the AI).
- **E-mail.** Mail is off; notifications show in the app.

## Requirements

- Zone: `srvWork`
- Dependencies: `cluster:vm`, `templates:nixos`, `backup:vm`, `network:proxy`, `network:rules`,
  `identity:identity`
- Integrates with: `vikunja:tasks` (the copy), `logging:logs`

## Services offered (`provides`)

None.

## Data and backup

Projects, tickets and goals are in MariaDB on the VM, dumped every night to
`/var/backup/leantime` and kept 14 days. Uploaded files are in `/var/lib/leantime`. Both are on
the VM's disk, which the site's VM backup takes whole. The copy's record of what it made is in
`/var/lib/vikunja-to-leantime/state.db`.
