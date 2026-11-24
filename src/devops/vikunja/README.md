# Vikunja — boards, backlogs and task lists

Vikunja is where a team plans its work: a backlog of tasks, shown as a kanban board, a list, a
table or a Gantt chart. Tasks have due dates, labels, assignees, attachments, comments, subtasks
and links to other tasks. People sign in with the site's Authentik account.

## What you get

| Capability | Access from | How |
|---|---|---|
| Kanban boards, lists, tables and Gantt charts over the same tasks | the internet and the `home`, `work`, `mgmt` and `netbird` networks, behind the site's sign-in | `https://vikunja.<domain>` |
| Shared projects and teams | Same as above | Share a project with a person or a team. Members of the site's Authentik group `devops` are the team *devops* on their own; other teams are made in Vikunja |
| Saved filters (for example "everything due this week, across projects") | Same as above | Filters in the web app |
| Tasks in a calendar or reminder app | CalDAV clients (Thunderbird, DAVx⁵, Apple Reminders) | `https://vikunja.<domain>/dav/`, with a CalDAV token made in Settings |
| Mobile and desktop apps | The Vikunja apps | Enter `https://vikunja.<domain>` and sign in |
| REST API and webhooks | Scripts and other services | `https://vikunja.<domain>/api/v1/docs`, with an API token made in Settings |
| Import | The web app | From Trello, Todoist, Microsoft To Do, Planka, or a Vikunja export |
| Forgejo issues as tasks | The board of each linked repository | When the site has Forgejo: every issue in the linked organisations is a task in that repository's project, kept in step with the issue (title, text, open or closed, labels, milestone as the label `milestone: <name>`, assignees) |
| Task references from code | Commits and pull requests in Forgejo | `task 123` adds a comment with the link to task 123; a merged pull request saying `closes task 123` marks it done |

## What is not included

- **Sprints, story points and epics.** Vikunja is a board and task tool, not a Scrum tool. Use
  Forgejo milestones for release planning.
- **Changes from Vikunja back to Forgejo.** The link runs one way: an issue is changed in Forgejo,
  and its task follows. A task's board position, bucket, due date, priority and Vikunja-only labels
  are Vikunja's own and stay; other changes to a mirrored task are overwritten by the next change to
  the issue. Tasks made in Vikunja stay in Vikunja. To close a mirrored task, close its issue
  (`closes #12` in a pull request does that in Forgejo); `closes task 123` is for Vikunja's own
  tasks, since a still-open issue reopens its task at its next change.
- **E-mail reminders.** Mail is off; reminders show in the app and in CalDAV clients.
- **Vikunja Pro** (admin panel, time tracking, audit logs). It needs a license bought from Vikunja;
  INSTALL.md says where the key goes.

## Requirements

- Zone: `srvWork`
- Dependencies: `cluster:vm`, `templates:nixos`, `backup:vm`, `network:proxy`, `network:rules`,
  `identity:identity`

## Services offered (`provides`)

| Service | What a consumer gets |
|---|---|
| [`vikunja:tasks`](services/tasks/README.md) | A token that can only read projects, views, tasks, labels and comments, of the local user `tasks-reader`, which joins the team the consumer names. Used by the Leantime trial's sync |

The roadmap writer (`roadmap-writer`, ADR-053 D11) is the module's own: a local user whose token
the release scripts on the mothership use to seed, cut, edit and publish the TAPPaaS roadmap.
INSTALL.md, *The roadmap writer*, says what it may do and where its token goes.

## Data and backup

Tasks, projects and comments are in Postgres on the VM, dumped every night to
`/var/backup/vikunja` and kept 14 days. Attachments are in `/var/lib/vikunja/files`. Both are on
the VM's disk, which the site's VM backup takes whole.
