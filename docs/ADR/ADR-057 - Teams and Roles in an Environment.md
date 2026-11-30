# ADR-057 — Teams and Roles in an Environment

| | |
|---|---|
| **Status** | **Accepted** (operator, 2026-11-30; no question open). Not implemented |
| **Version** | 1.0 |
| **Date** | 2026-11-30 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Where a person's detailed roles in an Environment are kept, so that every Stack in that Environment can use them and no other Environment sees them. Amends ADR-007a (a User's record says which roles they hold in each team; a Role may belong to an Environment), ADR-054 D14 (the foundation-manager's model and verbs: teams, roles, and the roles on a membership) and D13 (a manager's model file may name the roles its Stack uses), ADR-055 D4 (a rule may match on a relation's attributes). Builds on ADR-007a (Organization, Group, User, Role), ADR-054 D14 (a group belongs to an Environment; the peer shows an Environment only its own groups), ADR-040 (a relation carries attributes, with history), ADR-056 (wizards set teams up). |
| **Changelog** | v1.0 (2026-11-30): **Accepted** by the operator as v0.5. Implementation starts with T1. · v0.5 (2026-11-30): the operator's answers: a Stack's roles are made when first needed, typically by the wizard that sets a project up; the assignments are also written to the user's attributes in Authentik. No question is open. · v0.4 (2026-11-30): **a role is held on a team membership** (operator, after a worked example of two teams and nine people and a class diagram). The role assignment is the fact "this person, in this team, has this role"; it is kept on the membership, not as a group. One group per team, none per role. v0.2's default (a role for the whole Environment) gave a person in two teams every role in both; a group per role per team was right and made the group model large. · v0.3 (2026-11-30): two Stacks that name the same role mean the same role. · v0.2 (2026-11-30): teams and roles are orthogonal; roles come with the Stacks; an Environment's administrators may add their own; a role may be held for a part of the work. · v0.1 (2026-11-30): first draft: detailed roles are within an Environment and across the Stacks in it, may be seen at the site, and a person in two Environments shows in each only the roles held there. |

A Stack's manager needs to know more about a person than "is in this Environment": who writes, who
reviews, who releases, who installs. If each Stack kept that itself, the same person would have a
role in the forge, another in the tracker and a third in the shared folders, set in three places and
agreeing by luck. Decided (operator, 2026-11-30): **the detailed roles are the Environment's, kept in
the foundation, used by every Stack in that Environment, and seen in no other.**

## Context

What the site's people model has (ADR-007a, as built, read in the schemas on 2026-11-30):

| Part | What it is | Kept in |
|---|---|---|
| **Role** | a cross-cutting label (`root`, `admin`, `user`), standalone | `config/people/roles/` |
| **Group** | a collection of users in one organisation; its kinds include `team`; it may belong to **one Environment** (`environment`); it carries `roles` all its members inherit | `config/people/groups/` |
| **User** | a person; `memberOf` is a list of group names; `roles` are held directly, site-wide | `config/people/users/` |

What an Environment sees of it (ADR-054 D14, as built): the foundation-manager reports
`foundation.user`, `foundation.role` (each of the Environment's groups) and `member-of`. The peer
shows an Environment **its own groups only**; a user who is also in another Environment's groups is
marked shared, and nothing more of the other Environment is shown.

What the CMDB engine has (ADR-040, as built): a relation carries **attributes**, kept with their
history like everything else. Another Stack's manager already uses it (read or write on a grant).

**The worked example** that settled this: two teams in one Environment, nine people, two of them in
both teams; one of the two reviews in the first team and develops in the second.

| Way of keeping it | Groups in the example | The person with two different roles | |
|---|---|---|---|
| A group per role, for the whole Environment | 7 (teams + roles) | gets both roles in both teams: wrong | v0.2's default |
| A group per role per team | 11 (up to teams + teams × roles) | right | v0.1; the group model grows with every team |
| **The roles on the team membership** | **2 (one per team)** | **right** | **decided** |

## Decision

### D1 — The fact is the assignment: a person, in a team, with a role

Decided (operator, 2026-11-30). What people say is "Carla reviews in the web team and develops in the
shop team". That sentence is the unit: **a role is held on a membership of a team.**

| | **Team** | **Role** | **Assignment** |
|---|---|---|---|
| Says | who works together | what a duty is called | who does what, where |
| Is | a group of the Environment, of kind `team`: `<environment>-<team>` | a role of the Environment (D3): a name and what it is about | on a person's membership of a team: the roles they hold there |
| How many | one group per team | one record per role; **no group** | none of its own: it is part of the membership |

- **Teams and roles stay orthogonal**: any team can use any role, a team is a mixture of them, and a
  role says nothing about a team. They meet only in an assignment, which always names both.
- **A person may hold several roles in a team**, and different ones in each team they are in.
- **A role may be held for a part of the team's work** (`for`: a name a Stack understands, such as one
  project): a release manager of the web team *for billing* only.
- **There is no role outside a team.** Someone who should hold a role everywhere is given it in each
  team; that is on purpose, and the consoles offer it as one action.

### D2 — How that gives what was asked

| Asked | How |
|---|---|
| Within an Environment | a team belongs to the Environment; an assignment is on a membership of that team |
| Across the Stacks in it | every Stack's manager reads the teams, the roles and the memberships with their roles from the Environment CMDB; none keeps a copy |
| Seen in no other Environment | the peer gives an Environment only its own groups and what hangs on them |
| May be seen at the site | they are in the site's people records, and the site console shows them |
| A web developer in one Environment and a release manager in another | two memberships, of two Environments' teams |
| A small group model | one group per team, whatever the number of roles |

### D3 — Roles come with the Stacks, and an Environment may add its own

Decided (operator, 2026-11-30): the foundation ships no detailed roles. **A Stack brings the roles it
uses** (the devops Stack its own; other Stacks will have others), and **an Environment's
administrators may add roles of their own.**

- **A Role may belong to an Environment**: a new field, `environment`. Such a role exists in that
  Environment only, is made and removed by its administrators, and is the only kind that can be put on
  a membership from an Environment. A role without it (`root`, `admin`, `user`, a module's
  administrator) is the site's and is never given from an Environment.
- **A Stack's manager names the roles its Stack uses** in its model file, beside `lists` and
  `wizards`:

  ```json
  "roles": [
    { "name": "release-manager", "label": "Release manager", "about": "Moves the release lines and makes releases." }
  ]
  ```

  They are not made by installing the manager. The Roles list shows them as "used by this Stack, not
  made yet", with one button to make them, and the Stack's wizards make the ones they need as a step.
- **Two Stacks that name the same role mean the same role** (decided, operator, 2026-11-30). A role
  says which Stacks use it, so removing it says what it would take away.
- **What a role may do in an application is each Stack's manager's to say**, as its own data. The
  foundation knows a role's name, what it is about, and who holds it where.
- **A role an Environment makes itself** means something only where a Stack's manager has been told
  what it may do. Until then it is a label, and the Roles list says so.

### D4 — Where an assignment is kept

- **In the site's people records**, on the User, beside `memberOf`: a new field **`rolesIn`**, which
  says for a group the person is in which roles they hold there:

  ```json
  { "name": "carla",
    "memberOf": ["acme-web", "acme-shop"],
    "rolesIn": { "acme-web":  ["reviewer"],
                 "acme-shop": ["developer", { "role": "release-manager", "for": "billing" }] } }
  ```

  It is checked like the rest of the record: the group must be one the person is in, of kind `team`
  and of an Environment; each role must be a role of that same Environment. Leaving a team removes its
  entry.
- **In the Environment CMDB**, as attributes of the `member-of` relation from the person to the team:
  `roles`, a list of role names, each with what it is held `for` where it is. The foundation-manager
  reports it with every membership; its history is the relation's history, so "who was a release
  manager of the web team in October" is a query.
- **In Authentik**, the team is a group, as today. The assignments are written to the user's own
  attributes there, for the record and for an application that one day needs a role in its sign-in
  token (a claim can be built from them). Nothing depends on that today.

### D5 — What the foundation-manager gains

| Verb | Does |
|---|---|
| `team add <name> --display-name N`, `team remove <name>` | a team of the Environment; removed once nobody is in it |
| `team member <team> <person> --roles R[,R] [--for <name>]` | puts the person in the team with exactly those roles (with `--for`, those roles for that part only); `--roles none` leaves them in the team with no role |
| `team member <team> <person> --remove` | takes them out of the team, and their roles there with it |
| `role add <name> --display-name N --about S`, `role remove <name>` | a role of the Environment; removed once nobody holds it, after saying which Stacks use it |
| `team list`, `role list` | the teams with who is in them and as what; the roles, who holds each and where, which Stacks use it |

Each is a call to the peer, which applies it the foundation's way (identity-manager, with its
validation), as a site job recorded as `env:<environment>` with the administrator who asked. The peer
refuses a role that is not this Environment's, a team of another Environment, and a person it could
not otherwise change.

**The model** the foundation-manager reports:

| Class or relation | Gains |
|---|---|
| `foundation.role` (label: Group) | `kind`: team, or one of the Environment's own two |
| `foundation.duty` (label: Role), new | a role of the Environment: `name`, `about`, `stacks` (which use it) |
| `member-of` | attributes: `roles`, the roles the person holds in that team, each with its `for` where it has one |

(The class the foundation-manager calls `foundation.role` holds groups and keeps its name, because
other Stacks' models already refer to it. The new class for a role is named apart from it.)

The Environment's two own groups stay what they are. The Users page gains **Teams** and **Roles**; a
team's page is a table of its people with their roles; a person's page shows their teams and what they
are in each. The console's graph shows a relation's attributes, which it does not today.

### D6 — What other Stacks do with it

- **They read, never copy.** A Stack's manager takes its teams, their people and their roles from the
  Environment CMDB. A change in the foundation reaches the Stack's applications at the manager's next
  reconcile, and a difference in between is that manager's drift, with cause `elsewhere` (ADR-055 D6).
- **They say what a role means for them**, as data of their own, and turn an assignment into what
  their application has. The devops Stack's manager makes a forge team per role in a team's
  organisation and keeps its members to the people who hold that role there. That is the manager's
  work through the application's API; it does not come from sign-in groups.
- **An application that reads groups at sign-in** gets the team, which is what the artifact store and
  the tracker need.
- **A person who gives up a role in a team** loses what it gave there in every Stack, by one change in
  one place. Taken out of the team, they lose everything the team gave; removed from the Environment,
  everything.
- **Rules can read them.** ADR-055's match language gains a relation's attributes
  (`related[].edge.attr`, as ADR-049 has), so "one person holds every duty in this team" is a rule over
  the memberships of a team that a Stack's manager declares, evaluated right after the foundation's
  change (ADR-055 D7).

### D7 — A person in two Environments

- Inside Environment A the Users page, the teams, every Stack's pages and every finding name Lars with
  his teams in A and his roles in each. That he is in B's groups too is one mark ("also elsewhere"), as
  today; which teams and which roles there is not shown.
- At the site, the people records and the site console show all of it.
- Nothing a person holds in A is carried into B by any Stack, because no Stack in B can read A's
  teams.

## Consequences

- One place to give and take a role, for every Stack in the Environment.
- The group model stays small: one group per team. Roles and assignments add none.
- A person in several teams is right in each, with no special case.
- Authentik's own administration shows the teams and, on a user, their assignments as attributes; it
  does not show a role as a group. The consoles show teams, roles and assignments as such.
- An application cannot gate on a role at sign-in without a claim being built for it. None does today.
- New in the platform: `rolesIn` on a user and `environment` on a role (two schema fields) and their
  validation; `roles` in a manager's model file; five foundation-manager verbs and their peer routes; a
  class and the relation's attributes in the model; a relation's attributes in the console's graph and
  in ADR-055's match language; the Teams and Roles lists.
- The devops Stack's development group (its own document) is a team in this sense, and the roles it
  uses are ones it brings.

## Alternatives considered

| Alternative | Why not |
|---|---|
| **Roles kept by each Stack's manager** | set in several places, invisible to the other Stacks. Decided against (operator, 2026-11-30) |
| **A role directly on the user** | it has no Environment and no team: a release manager everywhere |
| **A group per role for the whole Environment** (v0.2) | a person in two teams gets every role in both; the example showed it |
| **A group per role per team** (v0.1) | right, and the group model grows with teams times roles; the operator's worry |
| **A separate record per assignment** | a second place for what a membership already is |

## Phases

| Phase | What | Done when |
|---|---|---|
| **T1** | `rolesIn` and `environment` in the schemas, with validation; `team` and `role` verbs and their peer routes; `member-of` reported with its roles; `roles` read from a manager's model file | two teams, three roles and a person in both teams with a different role in each are set up from the Environment Console; giving `admin` is refused; a second Environment shows none of it |
| **T2** | the Teams and Roles lists; a relation's attributes in the graph; `for`; the match on a relation's attributes; the first Stack reads them | a role taken away in the foundation is gone in that Stack's application after its next reconcile |

## Open questions

Decided on 2026-11-30 (operator): a role is held on a team membership, with one group per team and
none per role; teams and roles are orthogonal; roles come with the Stacks; an Environment's
administrators may add their own; two Stacks naming the same role mean the same role; a role may be
held for a part of the work. None is left:

| # | Question | Proposal |
|---|---|---|
| 1 | ~~**A Stack's roles are made when first needed**~~ | **Decided (operator, 2026-11-30): yes**, typically as part of running the wizard that sets a project up (D3) |
| 2 | ~~**The assignments also written to the user's attributes in Authentik**~~ | **Decided (operator, 2026-11-30): yes** (D4) |
| 3 | ~~**No role outside a team**~~ | **Follows from the decision** that a role is held on a team membership (D1): someone who should hold a role in every team is given it in each |
