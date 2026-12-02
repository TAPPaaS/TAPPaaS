# foundation-manager

The foundation of an Environment as one more Stack: its modules, its users and its roles, seen and
managed from the Environment's own console. It is a Stack manager on the Environment's
`env-control`, like any other, and its only way to the foundation is the **foundation peer** on the
mothership.

- **What it shows.** The Environment's modules (state, health, backup, what the checks found, as the
  site console shows them), one module's page as the site console has it (its resources, backup,
  what it is, and its performance over 24 hours to 90 days), the members of the Environment's own groups (`<environment>-admins`,
  `<environment>-users`), and those groups with the roles they carry.
- **What it changes.** It adds a user to the Environment's groups, puts someone in or takes them out
  of those groups, and changes or removes a user who is only the Environment's. Someone who is also in
  another group (another Environment's, or the site's) is shown by name only and is never changed
  from here, except for their membership of this Environment's groups.
- **Its own groups.** Beyond `<environment>-admins` and `<environment>-users`, which the Environment
  has from the start, its administrators make groups of their own (`<environment>-<name>`: a team
  to share a space with, the children to share films with), owned by the Environment's
  organization. One can be removed once no one is in it; the first two go only with the
  Environment.
- **How a change happens.** Each change is a plan first (it says what it would do, exit 2) and is
  made with `--apply`: the peer checks it again for this Environment and runs it on the mothership
  as a job of the foundation's own manager (identity-manager), recorded in the site's Activity as
  `env:<environment>`. After each change it reports to the Environment CMDB at once, so the other
  Stack managers can grant to a new person or group without waiting for the night.
- **Its CMDB model.** `foundation.module`, `foundation.user` and `foundation.role`, with a user
  `member-of` the groups it is in here. Other Stacks refer to these objects and never copy them.

## Verbs

```
foundation-manager status [--json]
foundation-manager report [--discover] [--json]
foundation-manager drift [--json]
foundation-manager module list [--json]
foundation-manager module show <name> [--json]
foundation-manager module sections <name> --json
foundation-manager module performance <name> [--id <id>] [--range 24h|7d|30d|90d] --json
foundation-manager user list [--json]
foundation-manager group list [--json]
foundation-manager team list [--json]
foundation-manager role list [--json]
foundation-manager user add <name> --display-name <name> --email <address> --groups <group>[,<group>] [--apply]
foundation-manager user groups <name> [--join <group>[,<group>]] [--leave <group>[,<group>]] [--apply]
foundation-manager user modify <name> [--display-name <name>] [--email <address>] [--apply]
foundation-manager user remove <name> [--apply]
foundation-manager group add <environment>-<name> --display-name <name> [--apply]
foundation-manager group remove <environment>-<name> [--apply]
foundation-manager team add <environment>-<name> --display-name <name> [--apply]
foundation-manager team remove <environment>-<name> [--apply]
foundation-manager team member <team> <person> --roles <role>[,<role>]|none [--for <name>] [--apply]
foundation-manager team member <team> <person> --remove [--apply]
foundation-manager role add <name> --display-name <name> --about <sentence> [--apply]
foundation-manager role remove <name> [--apply]
foundation-manager role make --stack <stack> [--apply]
```

**Teams and roles** (ADR-057). A team is a group of this Environment of kind `team`; a role is
the Environment's (reviewer, release manager …) and is **held on a team membership**: "carla
reviews in the web team and develops in the shop team". `team member` puts a person in a team
with exactly the roles given (`--for` holds them for one part of the team's work only); a role of
the site (`admin`, `user`) is never given from here. The site keeps a role as a Role record named
`<environment>-<role>` with its `environment`, and the assignments on the user (`rolesIn`); the
Environment names a role by its short name. The report gives each group its `kind`, each role a
`foundation.duty` (with the Stacks whose models name it in their `roles`), and each `member-of`
of a team its `roles`. `role list` also names a role a Stack uses that is not made yet; `role make --stack devops` makes
every such role of that Stack in one step, with the name and words its model gives. `group
list` is what `role list` was before: the groups and the site roles they carry.

`module list --json` carries, per module, the conditions open on its objects as the site console's
module summary has them (what each is about, its type, what it says, since when, whether it is
acknowledged), without the site's object ids, root causes or health rules; the Environment
Console's Health page draws from it.

`module show`, `module sections` and `module performance` are what the Environment Console draws a
module's Overview and Performance from. The peer answers them only for a module of this Environment
(404 otherwise) and only for the objects measured for that module (403 otherwise); it leaves out the
module's config, the site's jobs and activity, every operation and every link into the site's views.

`drift` is always empty: the foundation keeps its desired state on the mothership and checks it there.

## The peer

The peer listens on the mothership's mgmt address, port 9443, and takes only client certificates of
the site's internal CA. Its own certificate is `foundation-peer` (ca-manager, issued by the
mothership's update). This manager holds `env-control-<environment>`'s 30-day certificate in
`/var/lib/tappaas/stack/foundation-manager/peer/`, readable by its own group only: `env-control:stackHost`
issues and delivers it when the manager is installed, ca-manager's renewal puts a new one there with
the mothership's updates, and the manager's removal removes it. The peer knows the Environment from
the certificate's name and the site's own record of that `env-control` instance, never from the
request.

No credential for the mothership is on `env-control`: a compromised `env-control` can do what the
Environment's administrators may, and no more.

## Not yet

The Environment Console's pages for the modules' status and performance (the peer serves the
status; performance follows), and the name of the administrator who asked, passed through from the
Environment Console to the site's Activity.
