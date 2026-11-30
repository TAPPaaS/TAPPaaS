# ADR-057 — Teams and Roles in an Environment

| | |
|---|---|
| **Status** | **Proposed** — the operator's decisions of 2026-11-30 are in; open questions at the end |
| **Version** | 0.3 |
| **Date** | 2026-11-30 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Where a person's detailed roles in an Environment are kept, so that every Stack in that Environment can use them and no other Environment sees them. Amends ADR-054 D14 (the foundation-manager's model and verbs: teams and roles) and D13 (a manager's model file may name the roles its Stack uses), and ADR-007a (a Role may belong to an Environment). Builds on ADR-007a (Organization, Group, User and the cross-cutting Role; a Group's `roles` are inherited by its members), ADR-054 D14 (a group belongs to an Environment by its `environment` field; the peer shows an Environment only its own groups), ADR-056 (wizards set teams up). |
| **Changelog** | v0.3 (2026-11-30): the operator's answer: two Stacks that name the same role mean the same role. · v0.2 (2026-11-30): the operator's answers. **Teams and roles are orthogonal**: a team is who works together, a role is what a person does, and a team is typically a mixture of roles; so a role is held in the Environment, not inside a team (v0.1 had a group per role in each team). **Roles come with the Stacks**: the devops Stack brings its own, other Stacks will bring others; the foundation ships none. **An Environment's administrators may add roles of their own.** A role may be held for a part of the work (`for`). · v0.1 (2026-11-30): first draft, from the operator's decision: detailed roles are within an Environment and across the Stacks in it; they may be seen at the site; a person who is in two Environments shows, inside each, only the roles they hold there. |

A Stack's manager needs to know more about a person than "is in this Environment": who writes, who
reviews, who releases, who installs. If each Stack kept that itself, the same person would have a
role in the forge, another in the tracker and a third in the shared folders, set in three places and
agreeing by luck. Decided (operator, 2026-11-30): **the detailed roles are the Environment's, kept in
the foundation, used by every Stack in that Environment, and seen in no other.**

## Context

What the site's people model already has (ADR-007a, as built):

| Part | What it is | Kept in |
|---|---|---|
| **Role** | a cross-cutting label (`root`, `admin`, `user`), standalone; in Authentik a group marked as a role | `config/people/roles/` |
| **Group** | a collection of users in one organisation; its kinds include `team`; it carries **`roles` its members inherit**; it may belong to **one Environment** (`environment`) | `config/people/groups/` |
| **User** | a person; their effective roles are their own and those of every group they are in | `config/people/users/` |

What an Environment sees of it (ADR-054 D14, as built): the foundation-manager reports
`foundation.user`, `foundation.role` (each of the Environment's groups, "and the roles it carries") and
`member-of`. The peer shows an Environment **its own groups only**; a user who is also in another
Environment's groups is marked shared and is never changed from here beyond their membership of this
Environment's groups. An Environment's administrators make groups of their own, named
`<environment>-<name>`.

What is missing:

- **A role a person holds directly is the site's.** `User.roles` has no Environment: a release manager
  there would be one everywhere.
- **A role cannot belong to an Environment**, and an Environment cannot make one or give one. The
  peer's `group add` takes a name and nothing else, and it must never hand out `admin` or `root`.
- **A Stack has no way to say which roles it uses.**

## Decision

### D1 — Two things, kept apart: teams and roles

Decided (operator, 2026-11-30): **teams and roles are orthogonal.**

| | **Team** | **Role** |
|---|---|---|
| Says | who works together | what a person does |
| Is | a group of the Environment, of kind `team`: `<environment>-<team>` | a role of the Environment (D3), held through its group: `<environment>-<role>` |
| A person | is in any number of teams | holds any number of roles |
| Typical | a team is a mixture: some developers, a reviewer or two, a release manager, an operator | a role is held by people in several teams |

- **A role is held in the Environment**, not inside a team. Lars is a developer in Environment A
  because he is in A's group for that role; which teams he is in is a separate fact.
- **A Stack puts the two together**: what a person may do on a team's things is their roles, on the
  teams they are in. A developer who is in the web team may write the web team's repositories; a
  developer who is not in it may not.
- **A role may be held for a part of the work** (decided, operator, 2026-11-30): `for` names what it is
  for, a team or something a Stack understands such as one project. Lars is a release manager *for the
  web team*, or *for billing*, and a plain developer everywhere. It is one more group,
  `<environment>-<role>-<for>`, made when first needed. A Stack that does not know the name treats it
  as no role.

So a team of six people with five roles among them is one team group and five role groups, and a
second team adds one group, not six.

### D2 — How that gives what was asked

Nothing new is invented underneath: a role in an Environment is membership of a group of that
Environment that carries the role.

| Asked | How |
|---|---|
| Within an Environment | the role and its group belong to the Environment (`environment`); the group's name carries the Environment's prefix |
| Across the Stacks in it | every Stack's manager reads `foundation.role` and `member-of` from the Environment CMDB; none keeps a copy |
| Seen in no other Environment | the peer gives an Environment only its own groups and roles, so inside A nothing of B's is shown, and the other way round |
| May be seen at the site | they are records in the site's people records and groups in Authentik, like every group |
| A web developer in one Environment and a release manager in another | two memberships, of two Environments' groups; neither Environment sees the other's |

### D3 — Roles come with the Stacks, and an Environment may add its own

Decided (operator, 2026-11-30): the foundation ships no detailed roles. **A Stack brings the roles it
uses** (the devops Stack its own; other Stacks will have others), and **an Environment's
administrators may add roles of their own.**

- **A Role may belong to an Environment**: a new field, `environment`, beside the group's. Such a role
  exists in that Environment only, is made and removed by its administrators, and is the only kind an
  Environment may give. A role without it (`root`, `admin`, `user`, a module's administrator) is the
  site's and is never made or given from an Environment.
- **A Stack's manager names the roles its Stack uses** in its model file, beside `lists` and
  `wizards`:

  ```json
  "roles": [
    { "name": "release-manager", "label": "Release manager", "about": "Moves the release lines and makes releases." }
  ]
  ```

  They are not made by installing the manager. The Roles list shows them as "used by this Stack, not
  made yet", with one button to make them, and the Stack's wizards make the ones they need as a step
  (ADR-056 D4: a step of the foundation's manager, done when the role is there).
- **A role's name is the Environment's.** Two Stacks that name the same role mean the same role
  (decided, operator, 2026-11-30), on purpose: that is what "across the Stacks" is for. A role says which Stacks use it, so removing it
  says what it would take away.
- **What a role may do in an application is each Stack's manager's to say**, as its own data. The
  foundation knows a role's name, what it is about, who holds it and for what; nothing more.
- **A role an Environment makes itself** means something only where a Stack's manager has been told
  what it may do (its own setting). Until then it is a label, and the Roles list says so.

### D4 — What the foundation-manager gains

| Verb | Does |
|---|---|
| `team add <name> --display-name N`, `team remove <name>` | a team of the Environment; removed once nobody is in it |
| `team member <team> <person>`, `team member <team> <person> --remove` | in or out of a team |
| `role add <name> --display-name N --about S`, `role remove <name>` | a role of the Environment and its group; removed once nobody holds it and after saying which Stacks use it |
| `role give <role> <person> [--for <name>]`, `role take <role> <person> [--for <name>]` | gives or takes a role, for everything or for one part |
| `team list`, `role list` | the teams and who is in them; the roles, who holds each and for what, which Stacks use it |

Each is a call to the peer, which applies it the foundation's way (identity-manager, with its
validation), as a site job recorded as `env:<environment>` with the administrator who asked, like the
peer's other changes. The peer refuses a role that is not this Environment's, a team of another
Environment, and a person it could not otherwise change.

**The model** the foundation-manager reports:

| Class or relation | Gains |
|---|---|
| `foundation.role` (label: Group) | `kind`: team, role, or one of the Environment's own two; for a role: `role` (its name), `about`, `for` (what it is held for, if anything), `stacks` (which use it) |
| `member-of` | as today: a person is a member of their teams and of the group of each role they hold |

The Environment's two own groups stay what they are: `<environment>-admins` and `<environment>-users`.
The Users page gains two lists, **Teams** and **Roles**, and a person's page shows both: the teams
they are in, the roles they hold and for what.

### D5 — What other Stacks do with it

- **They read, never copy.** A Stack's manager takes its teams, their people and their roles from
  `foundation.role` and `member-of` in the Environment CMDB. A change in the foundation reaches the
  Stack's applications at the manager's next reconcile, and a difference in between is that manager's
  drift, with cause `elsewhere` (ADR-055 D6).
- **They say what a role means for them**, as data of their own.
- **A person who gives up a role** loses what it gave in every Stack, by one change in one place.
  Taken out of a team, they lose what the team gave; removed from the Environment, everything.
- **Rules across Stacks can read them.** "One person holds every duty" is a rule over the foundation's
  groups that a Stack's manager declares (ADR-055 D4), and it is evaluated right after the
  foundation's change (ADR-055 D7), so it is said when the role is given.

### D6 — A person in two Environments

- Inside Environment A the Users page, the teams, every Stack's pages and every finding name Lars with
  his teams and roles in A. That he is in B's groups too is one mark ("also elsewhere"), as today;
  which groups and which roles there is not shown.
- At the site, the people records and the site console show all of it: a site administrator sees that
  Lars is a web developer in A and a release manager in B.
- Nothing a person holds in A is carried into B by any Stack, because no Stack in B can read A's
  groups.

## Consequences

- One place to give and take a role, for every Stack in the Environment.
- Few groups: one per team and one per role in use (and one per role-for-a-part), not teams times
  roles.
- A role is the same for all a person's teams unless it is given for one. Someone who should release
  for the web team only is given the role for that team.
- New in the platform: `environment` on a role (one schema field); `roles` in a manager's model file;
  six foundation-manager verbs and their peer routes; the model's attributes; the Teams and Roles
  lists.
- The devops Stack's development group (its own document) is a team in this sense, and the roles it
  uses are ones it brings.

## Alternatives considered

| Alternative | Why not |
|---|---|
| **Roles kept by each Stack's manager** | set in several places, invisible to the other Stacks. Decided against (operator, 2026-11-30) |
| **A role directly on the user** | it has no Environment: a release manager everywhere |
| **A group per role inside each team** (v0.1) | ties a role to a team; the operator: they are orthogonal. And teams times roles groups |
| **Roles shipped by the foundation** (v0.1) | the operator: roles come with the Stacks, and other Stacks will have other roles |
| **The role as a mark on a team membership** | Authentik has no mark on a membership; applications get groups in the sign-in token, so a role that is a group reaches them with no extra work |

## Phases

| Phase | What | Done when |
|---|---|---|
| **T1** | `environment` on a role; `team` and `role` verbs and their peer routes; the model's attributes; `roles` read from a manager's model file | a team, two roles and three people are set up from the Environment Console and show in Authentik as their groups; giving `admin` is refused; a second Environment shows none of it |
| **T2** | the Teams and Roles lists; `for`; the first Stack reads them | a role taken away in the foundation is gone in that Stack's application after its next reconcile |

## Open questions

Decided on 2026-11-30 (operator): roles are a group each in the Environment; teams and roles are
orthogonal; roles come with the Stacks; an Environment's administrators may add their own; a role may
be held for a part of the work. Left:

| # | Question | Proposal |
|---|---|---|
| 1 | **A role is held in the Environment, for all a person's teams, unless given `for` one** (D1). This is how "orthogonal" is read here. The other reading: a role is always held in one team | **As drafted.** It keeps the two apart, and `for` covers the person who releases for one team only |
| 2 | **A Stack's roles are made when first needed** (D3): by a button on the Roles list or by a wizard's step; or by installing the Stack's manager? | **When first needed.** Installing happens at the site; making a role is the Environment's act and is recorded as one |
| 3 | ~~**Two Stacks naming the same role mean the same role**~~ | **Decided (operator, 2026-11-30): yes** (D3) |
