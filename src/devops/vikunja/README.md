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

## What is not included

- **Sprints, story points and epics.** Vikunja is a board and task tool, not a Scrum tool. Use
  Forgejo milestones for release planning.
- **Links to Forgejo issues and pull requests.** Code-linked work stays in Forgejo.
- **E-mail reminders.** Mail is off; reminders show in the app and in CalDAV clients.
- **Vikunja Pro** (admin panel, time tracking, audit logs). It needs a license bought from Vikunja;
  INSTALL.md says where the key goes.

## Requirements

- Zone: `srvWork`
- Dependencies: `cluster:vm`, `templates:nixos`, `backup:vm`, `network:proxy`, `network:rules`,
  `identity:identity`

## Services offered (`provides`)

None.

## Data and backup

Tasks, projects and comments are in Postgres on the VM, dumped every night to
`/var/backup/vikunja` and kept 14 days. Attachments are in `/var/lib/vikunja/files`. Both are on
the VM's disk, which the site's VM backup takes whole.
