# ADR-057 — Teams and Roles in an Environment

| | |
|---|---|
| **Status** | **Proposed** — from the operator's decision of 2026-11-30; open questions at the end |
| **Version** | 0.1 |
| **Date** | 2026-11-30 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Where a person's detailed roles in an Environment are kept, so that every Stack in that Environment can use them and no other Environment sees them. Amends ADR-054 D14 (the foundation-manager's model and verbs: teams, and the roles a member holds in one) and ADR-007a (a Role may be one an Environment gives; a Group may be a part of a team). Builds on ADR-007a (Organization, Group, User and the cross-cutting Role; a Group's `roles` are inherited by its members), ADR-054 D14 (a group belongs to an Environment by its `environment` field; the peer shows an Environment only its own groups), ADR-056 (wizards set teams up). |
| **Changelog** | v0.1 (2026-11-30): first draft, from the operator's decision: detailed roles are **within an Environment and across the Stacks in it**; they may be seen at the site; a person who is in two Environments shows, inside each, only the roles they hold there (a web developer in one, a release manager in the other). |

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
- **An Environment cannot give a group a role.** The peer's `group add` takes a name and nothing else,
  and it must not hand out `admin` or `root`.
- **A team and its parts are not told apart.** A group for the team and a group for its release
  managers are two groups with nothing between them.

## Decision

### D1 — A person holds a role in an Environment through one of its groups

Nothing new is invented: **a role in an Environment is membership of a group of that Environment that
carries the role.** Lars is a release manager of the web team in Environment A because he is in A's
group `a-web-release`, which carries the role `release-manager`. In Environment B he is in
`b-shop-developers`. No role is put on the person directly for this.

That gives the three things asked for, with what is built:

| Asked | How |
|---|---|
| Within an Environment | the group belongs to the Environment (`environment`); its name carries the Environment's prefix |
| Across the Stacks in it | every Stack's manager reads `foundation.role` and `member-of` from the Environment CMDB; none keeps a copy |
| Seen in no other Environment | the peer gives an Environment only its own groups, so inside A nothing of `b-…` is shown, and the other way round |
| May be seen at the site | they are groups in the site's people records and in Authentik, like every group |

### D2 — A team, and the roles in it

- **A team** is a group of kind `team` that belongs to an Environment: `<environment>-<team>`. Everyone
  in the team is a member of it.
- **A role in a team** is a group that is **part of** that team (`team: <the team's name>`, a new
  field of a group) and carries exactly one role: `<environment>-<team>-<role>`. Whoever is in it is
  in the team too; the foundation-manager keeps the two in step.
- **A person may hold several roles in a team**, and different ones in different teams and
  Environments.
- **A role may be held for a part of a team's work.** A role group may say what it is for (`for`: a
  name the Stack that uses it understands, such as one project): `<environment>-<team>-<role>-<for>`.
  The team's release managers release everything of the team; the release managers *for billing*
  release that project only. A Stack that does not know the name treats it as no role.
- The Environment's own two groups stay what they are: `<environment>-admins` and
  `<environment>-users`.

### D3 — The roles an Environment may give

A Role gains one field: **`scope: "environment"`** marks a role an Environment's administrators may
give within their Environment. A role without it (`root`, `admin`, `user`, a module's administrator)
is the site's and is never given from an Environment.

The foundation ships five, by duty, because the first Stack to use them needs these and the next ones
will meet the same people:

| Role | The duty |
|---|---|
| `reader` | follow the work |
| `developer` | write |
| `reviewer` | test and approve |
| `release-manager` | release |
| `operator` | install and run |

- The foundation says **what the role is called and what duty it is**. What a role may do in an
  application is each Stack's manager's to say, as its own data: the devops Stack's manager turns a
  team's roles into forge teams and rights, another Stack's into its own.
- A site adds roles of this kind in its people records, as it adds any role. Whether an Environment
  may add its own is open question 2.

### D4 — What the foundation-manager gains

| Verb | Does |
|---|---|
| `team add <name> --display-name N [--roles R,…]` | a team of the Environment, with a group per role named (all five without `--roles`) |
| `team member <team> <person> --roles R[,R] [--for <name>]` | puts the person in the team and in exactly those roles of it (with `--for`, those roles for that part only); `--roles none` leaves them in the team with no role |
| `team member <team> <person> --remove` | takes them out of the team and every role of it |
| `team remove <name>` | removes the team and its roles, once nobody is in it |
| `team list`, `role list` | the teams with who holds what; the roles an Environment may give |

Each is a call to the peer, which applies it the foundation's way (identity-manager, with its
validation), as a site job recorded as `env:<environment>` with the administrator who asked, like the
peer's other changes. The peer refuses a role that is not `scope: environment`, a team of another
Environment, and a person it could not otherwise change.

**The model** the foundation-manager reports:

| Class or relation | Gains |
|---|---|
| `foundation.role` (label: Group) | `kind` (team, role, or the Environment's own), `team` (for a role group: its team), `role` (the one role it carries) |
| `part-of` | a role group → its team |
| `member-of` | as today; a person is a member of the team and of each role group they hold |

Operations on a team (add a member, change someone's roles, remove) and on a user (their teams and
roles here) come with it, so the Users page shows a team as one thing with its roles as columns, not
as six groups.

### D5 — What other Stacks do with it

- **They read, never copy.** A Stack's manager takes its members and their roles from
  `foundation.role` and `member-of` in the Environment CMDB. A change in the foundation reaches the
  Stack's applications at the manager's next reconcile, and a difference in between is that manager's
  drift, with cause `elsewhere` (ADR-055 D6).
- **They say what a role means for them**, as data of their own.
- **A person who leaves a role** leaves what that role gave in every Stack, by one change in one place.
  Taken out of the team, they leave all of it; removed from the Environment, everything.
- **Rules across Stacks can read them.** "One person holds every duty in this team" is a rule over the
  foundation's groups that any Stack's manager can declare (ADR-055 D4), and it is evaluated right
  after the foundation's change (ADR-055 D7), so it is said when the role is given.

### D6 — A person in two Environments

- Inside Environment A the Users page, the teams, every Stack's pages and every finding name Lars with
  his roles in A. That he is in B's groups too is one mark ("also elsewhere"), as today; which groups
  and which roles there is not shown.
- At the site, the people records and the site console show all of it: a site administrator sees that
  Lars is a web developer in A and a release manager in B.
- Nothing a person holds in A is carried into B by any Stack, because no Stack in B can read A's
  groups.

## Consequences

- One place to give and take a role, for every Stack in the Environment.
- A team is six groups in Authentik (the team and five roles). The consoles show them as one team; the
  site's Authentik admin shows six.
- New in the platform: `team` on a group and `scope` on a role (two schema fields); five shipped
  roles; four foundation-manager verbs and their peer routes; the model's three attributes and
  `part-of`; the Users page showing a team with its roles.
- The devops Stack's development group (its own document) is a team in this sense, and its roles are
  these.

## Alternatives considered

| Alternative | Why not |
|---|---|
| **Roles kept by each Stack's manager** | the first draft for the devops Stack; set in several places, invisible to the other Stacks. Decided against (operator, 2026-11-30) |
| **A role directly on the user** | it has no Environment: a release manager everywhere |
| **One group per team, the role as a mark on the membership** | Authentik has no mark on a membership; applications get groups in the sign-in token, so a role that is a group reaches them with no extra work |
| **A role per Environment as a new kind of record** | a second model beside groups for the same thing |

## Phases

| Phase | What | Done when |
|---|---|---|
| **T1** | `team` and `scope` in the schemas; the five roles; `team add / member / remove / list` and their peer routes; the model's attributes | a team with two people and three roles is made from the Environment Console and shows in Authentik as its groups; `admin` is refused |
| **T2** | the Users page shows teams with roles; the first Stack reads them | a role taken away in the foundation is gone in that Stack's application after its next reconcile |

## Open questions

| # | Question | Proposal |
|---|---|---|
| 1 | **A group per role in a team** (D2), six groups per team in Authentik, shown as one team in the consoles? | **Yes.** It is the only form the applications already understand, and it needs no new record |
| 2 | **May an Environment's administrators add roles of their own** (D3), beyond the ones the site has? | **Not at first**: the five, and what the site adds. An Environment-made role means something only to a Stack manager that knows it |
| 3 | **Are the five duties the foundation's to ship** (D3), or the devops Stack's? | **The foundation's**: decided for the devops Stack on 2026-11-30, and the operator wants them across Stacks |
| 4 | **Everyone in a role group is in the team group too** (D2), kept in step by the foundation-manager; or only the role groups exist and the team is their sum? | **Both exist**: a Stack that only needs "who is in the team" reads one group |
| 5 | **A role for a part of a team's work** (D2, `for`): release managers and operators per project, as more role groups of the team; or a project that needs its own is its own team? | **`for`**: the developers stay one team across its projects, and only who releases and installs differs |
