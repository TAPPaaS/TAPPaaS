# Two Stack managers: productivity and home — design note

| | |
|---|---|
| **Status** | Draft v0.2: decisions 1, 3, 4 and 5 answered by the operator (2026-11-26); 2, 6, 7 and 8 stand on their recommendation until answered |
| **Date** | 2026-11-26 |
| **Builds on** | ADR-054 (Stack Control Planes in Environments) v0.29, since moved to `TAPPaaSBiz/TAPPaaSBiz` as its ADR-001: env-control, Stack managers, the Environment CMDB, the foundation-manager and its peer, all on main and live-tested; the home stack manager design note v0.2 (`docs/plans/home-stack-manager.md`, branch `docs/home-stack-manager`), which this note extends |
| **Code** | productivity-manager v0.1 and household-manager v0.1 built and installed on hrossen (§9, §10) |

Two Stacks get their managers. **Productivity**: shares in Nextcloud, for a person, a group or the
whole Environment, with quotas and what they use. **Home**: sharing pictures (Immich) and films
(Jellyfin), and who may use Home Assistant. Each application gets a **controller** that presents it
in TAPPaaS's terms; each Stack gets a **manager** that holds the household's or the team's intent.
Both stand on the foundation's people: a share is given to a foundation user or group, never to a
name the application made up.

## 1. The people: what both stand on

Every Stack manager meets the same question first: who are this Environment's people? ADR-054
D14 answers it, and this note adds what the two managers need on top.

| What | Whose | How a Stack manager reaches it |
|---|---|---|
| A user (name, display name, e-mail, state) | the foundation (identity) | `foundation.user` in the Environment CMDB, reported by the foundation-manager |
| A group of the Environment (`<env>-admins`, `<env>-users`, …) and who is in it | the foundation | `foundation.role` and `member-of` in the Environment CMDB |
| Creating a user, putting someone in a group | the foundation | the foundation-manager's verbs, through the peer; never a Stack manager |

So a Stack manager **reads** people from the Environment CMDB and **refers** to them (a space is
granted to `foundation.role ectest-finance`); it never copies or creates them. Three things are
needed for that to work well:

1. **More groups than two.** A team share needs a team. The foundation-manager gains
   `group add|remove <env>-<name>` (and the peer its route): a group the Environment owns, named
   with its prefix, `environment` set, owned by its organization. Its administrators make
   `ectest-finance`, put people in it with `user groups`, and grant it a space. (Decision 1.)
2. **Fresh after a change.** The foundation-manager reports right after each change it applies, not
   only in the nightly sweep, so a new person is in the CMDB before anyone grants them a share.
3. **Read access for every Stack manager.** A manager's CMDB token may read every class, and write
   only its own (as built: the token decides the writer). Stated in D13, not new code.

**The whole Environment** is its `<env>-users` group: everyone the Environment has. Not the owning
organization, which may span Environments (D14: two Environments of one organization stay apart).
(Decision 2.)

**Inside the applications.** The people sign in to the applications through Authentik (OIDC). An
application knows a person only after their first sign-in, and knows groups only as far as the
groups claim carries them. The controllers bridge that, each in the way its application allows
(§3, §5): they create the account ahead of the first sign-in where the application lets them, and
keep the application's groups in step with the foundation's.

## 2. Controller and manager: one component per Stack

Decided (operator, 2026-11-26): **one component per Stack**. Each application's controller is a
library, compiled into its Stack's manager; the manager is the one component on env-control for
that Stack.

| | Controller (a library per application) | Manager (the Stack's component) |
|---|---|---|
| Knows | one application's API, in TAPPaaS's terms (§3, §5) | the Stack's intent across its applications |
| Is | TypeScript modules in the manager's tree (`src/nextcloud/`, `src/immich/` …), with their own tests against recorded API answers | the module on env-control: its user, its folder, its verbs |
| Holds | nothing: it is called with a credential | every application credential of its Stack (`stackManager.manages` lists the applications; each issues it a credential, D5) |
| State | none | desired state, JSON in `~tappaas/config/<stack>/` (D12); actual state in the Environment CMDB |

A manager's `--apply` writes desired state and applies it through the controller in the same run;
`report --discover` asks each controller what its application holds; `drift` compares. It is the
foundation's split (desired state, then convergence) inside one program.

**What it costs, said plainly.** The manager holds admin-equivalent credentials for each of its
Stack's applications, so a fault in any of its verbs could reach all of them. It runs as its own
user, its credentials are its alone (D5), and the Stack's applications are its job anyway; the
boundary that matters, the foundation, stays behind the peer.

**Keeping the controllers reusable.** A controller depends on nothing of its manager: it takes a
credential and answers in its own types. A later Stack that needs Nextcloud (say an AI Stack's
document store) compiles the same controller into its own manager, from a shared source (decision
7: a library repository, or a vendored copy pinned by version).

The **Environment Console** shows the managers' verbs, the Environment CMDB's views of what each
application holds, and the usage figures over time from the CMDB's history.

## 3. Productivity: `nextcloud-controller`

Nextcloud in TAPPaaS terms: **spaces, personal storage, shares, and what they use**.

| Abstraction | In Nextcloud | API |
|---|---|---|
| **Space**: a shared folder with members, permissions and a quota | a team folder (`groupfolders`, already enabled): its groups, their permissions, its quota, its advanced permissions (ACL) | `/apps/groupfolders/folders` |
| **Personal storage**: a person's own files and their quota | the user's home and `quota` | OCS provisioning `/cloud/users/{id}` |
| **Share**: what a person shared themself, inside or as a public link | file shares | OCS `files_sharing/api/v1/shares` |
| **Group** in Nextcloud, mirroring an Environment group | a Nextcloud group (database backend), its members | OCS `/cloud/groups` |
| **Usage** | a space's size and file count, a person's used and free bytes, last activity | groupfolders `size`, provisioning `quota.used`, `serverinfo`, `activity` |
| **Sharing policy** | link shares allowed, password required, longest expiry, re-sharing, sharing with groups only | app config `core` `shareapi_*` |

It brings `productivity.space`, `productivity.storage`, `productivity.share` and
`productivity.group` to the Environment CMDB, with relations to `foundation.user` and
`foundation.role` (granted-to, member-of, owned-by) and to `foundation.module` (the Nextcloud
instance it lives in). Usage figures are attributes, so their history is in the CMDB: growth over
time without a second store.

**Groups.** The groups claim gives Nextcloud only `admin` today, so the controller keeps a Nextcloud
group per Environment group a space is granted to, and its members in step with `member-of` in the
CMDB. It pre-creates a person's account (`user_oidc`'s provisioning endpoint) when a space is
granted to someone who has not signed in yet, so the space is there at their first sign-in.

**Credential.** `stackCredential: api-key`: nextcloud's `stack-credential.sh issue` makes a
dedicated user `stack-productivity-manager` in Nextcloud's `admin` group with an app password, and
`revoke` removes it. Admin-equivalent, dedicated and revocable, as D5 accepts. It is the
productivity-manager's, which calls this controller.

## 4. Productivity: `productivity-manager`

What a team or a household's administrator asks for:

| Verb | What it does |
|---|---|
| `space list [--json]` | every space: who has it, its quota, what it uses |
| `space add <name> --for <group or user or everyone> [--quota 50G] [--read-only]` | a new space (a team folder) |
| `space grant <name> <group or user> [--read-only]` / `space revoke …` | who has it |
| `space quota <name> <size>` | its quota |
| `space remove <name>` | removes it: its files go to the trash of the person or space named by `--keep-in`, never silently (destructive, name typed) |
| `storage list` / `storage quota <user> <size>` / `storage default <size>` | personal quotas, a default for new people |
| `usage [--by space|person] [--since 30d]` | what is used and how it grew, from the CMDB's history; who is near their quota |
| `shares list [--public] [--expired]` | what people shared, public links first |
| `shares policy set …` | link shares on or off, password required, longest expiry, sharing outside the Environment's groups |
| `shares revoke <id>` | takes back a share (a public link that should not exist) |
| `offboard <user> --to <space or user>` | someone leaves: their files to a space or a person (`files:transfer-ownership`), their shares ended, their storage freed; the person themself is removed with the foundation-manager |
| `status`, `report`, `drift`, `adopt` | the Stack manager contract |

**What more is needed**, beyond spaces and quotas:

- **Alerts.** A space or a person at 90 % of quota, a public link without expiry, a space nobody
  used in 90 days: in `status` and the Environment Console, and sent through the site's alerting
  once ADR-039 reaches Environments.
- **Leaving people.** `offboard`, above: the commonest real-world gap in a shared Nextcloud.
- **Policy, not only objects.** The sharing policy is desired state like a space is; drift shows a
  changed setting.
- **Spaces with structure.** A space's sub-folders with their own permissions (groupfolders' ACL):
  step two.
- **Versions and trash count against quota** in Nextcloud; `usage` says how much is versions and
  trash, and `space trim <name>` empties them on request.
- **Guests** (the `guests` app): someone outside the Environment given one space, expiring. Step
  two, and a foundation question first: a guest is a user of no group.
- **Not here**: Nextcloud's own administration (apps, upgrades, its storage), which is the nextcloud
  module's; and backup, which is the VM's (a single file comes back from versions or the trash).

## 5. Home: controllers

### `immich-controller`: pictures

| Abstraction | In Immich | API |
|---|---|---|
| **Album shared** with people: who may see, who may add | shared album, its users and roles (viewer, editor) | `/api/albums/{id}/users` |
| **Partner sharing**: one person's whole library visible to another | partner | `/api/partners` |
| **Link share**: an album or pictures for someone without an account, with expiry and password | shared link | `/api/shared-links` |
| **Library** from the household's media share (read-only, scanned) | external library, its import paths, its owner | `/api/libraries` |
| **Storage** per person: quota and use | the user's quota and usage | `/api/admin/users/{id}`, `/api/server/statistics` |

Account ahead of the first sign-in: Immich creates the user at sign-in (OAuth auto-register); the
controller can create it beforehand by e-mail through the admin API, which OAuth then links.

### `jellyfin-controller`: films and series

| Abstraction | In Jellyfin | API |
|---|---|---|
| **Library**: name, type, folders on the media share | virtual folder | `/Library/VirtualFolders` |
| **Who sees a library**: by group | the SSO plugin's folder role mappings: a group in the groups claim → libraries | SSO-Auth plugin config |
| **A person's limits**: parental rating, remote streaming, bitrate, sessions, downloads | user policy | `/Users/{id}/Policy` |
| **Watching now**, and what was watched | sessions, playback activity | `/Sessions`, activity log |

**Sharing a film with a group** is the important one and has a catch (v0.2 §1): with authorization
on, the SSO plugin rewrites a person's library access at every sign-in from the groups claim. So
library access must ride on the claim: the Environment's groups must reach Jellyfin in the groups
claim, and the plugin's folder role mappings come from the controller. Today the claim carries only
the admin group. (Decision 4: a groups claim for a Stack's applications that carries the
Environment's groups.)

### `homeassistant-controller`: the home

Home Assistant runs as a sealed HAOS appliance without Authentik: its people have accounts of its
own.

| Abstraction | In Home Assistant | API |
|---|---|---|
| **Access**: who may use it, as administrator or user, from home only or also from outside | user (`group_ids`: admin or user; `local_only`) | WebSocket `config/auth/*` |
| **Person**: the user as a household member (presence, tracked devices) | person | WebSocket `person/*` |
| **What they see**: their dashboard | a dashboard per person or role | WebSocket `lovelace/*` |

The person's password is the one thing a controller cannot give: the household administrator sets
a first one in the Environment Console, as a secret job (`--password-stdin`, never on a command
line, never stored), and the person changes it in Home Assistant. (Decision 5, against putting an
authenticating proxy in front of HAOS, which the appliance makes awkward.) Home Assistant's
permissions are coarse: administrator or not. Finer control (which areas and devices) is in its
dashboards, which the controller can make per person but not enforce.

Credential: the hass module's long-lived access token for a dedicated `stack-household-manager`
user, made by its `stack-credential.sh` through the HAOS supervisor; the household-manager holds it
with Immich's and Jellyfin's.

## 6. Home: `household-manager`

The v0.2 note's manager (libraries, limits, Immich quotas) grows into the home Stack's sharing:

| Verb | What it does |
|---|---|
| `person list` | the Environment's people, and what each may do in each application |
| `profile set <person> <adult|child|guest>` | limits in Jellyfin, quota in Immich, access in Home Assistant, from one profile (v0.2's profiles, now across three applications) |
| `films share <library> <group or person>` / `films unshare …` | who sees a library (decision 4) |
| `library add|remove <name> --type films|series|music --path <folder>` | libraries (v0.2) |
| `pictures share <album> <group or person> [--can-add]` / `pictures unshare …` | a shared album |
| `pictures partner <person> <person>` | partner sharing between two people (both asked: it shows everything) |
| `pictures link <album> --expires 7d [--password]` / `pictures links` / `pictures unlink <id>` | a link for someone outside, and the list of those that exist |
| `pictures quota <person> <size>` | storage |
| `home access <person> none|user|admin [--outside]` | Home Assistant access |
| `home password <person>` | a first password (a secret job) |
| `usage` | storage per person, what is shared and with whom, links still open |
| `status`, `report`, `drift`, `adopt` | the contract |

The profiles make it a household tool: a child is `child` everywhere at once (films rated for
them, no remote streaming, a small picture quota, Home Assistant as user from home only).

## 7. Decisions for the operator

| # | Question | Recommendation | Changes if not |
|---|---|---|---|
| 1 | An Environment's administrators may make groups of their own (`<env>-<name>`) through the foundation-manager | **decided: yes** | — |
| 2 | "The entire org" in a share is the Environment's `<env>-users` | yes, the Environment, not the organization | org shares span Environments, against D14 |
| 3 | Controller and manager: separate components, or one per Stack | **decided: one component per Stack**, controllers as libraries (§2) | — |
| 4 | A groups claim for a Stack's applications that carries the Environment's groups (needed for Jellyfin, useful for Nextcloud) | **decided: yes**, a scope mapping per Environment, owned by identity | — |
| 5 | Home Assistant: accounts in HA made by the controller, first password set by the administrator as a secret job | **decided: yes** | — |
| 6 | Order | productivity first (one application, the controller pattern proven on it), then home | — |
| 7 | Repositories | `TAPPaaS/productivity-manager` and `TAPPaaS/household-manager`, each with its controllers inside; a controller moves to a shared library repository once a second Stack needs it | names only |
| 8 | This note becomes an ADR (the controller/manager split and the people model are decisions for every Stack) | yes, an ADR once §7 is answered | stays a plan |

## 9. As built: productivity-manager v0.1 (2026-11-26, offline)

- **Repository** `~/src/productivity-manager` (to become `TAPPaaS/productivity-manager` on the
  forge): `src/module-catalog.json`, `src/collaboration/productivity-manager/`. Stack
  `collaboration` (Nextcloud's), so its classes are `collaboration.*` and its config is
  `~tappaas/config/collaboration/`.
- **One component**: `src/nextcloud.ts` (the controller: team folders, groups, storage, app config
  over Nextcloud's APIs, behind a `Nextcloud` interface), `src/model.ts` (desired state, the people
  from the Environment CMDB, a pure planner scoped to what a verb touches, adopt, the report),
  `src/main.ts` (the verbs).
- **Verbs**: `status`, `report`, `drift`, `adopt`, `reconcile`; `space list|add|grant|revoke|quota|release`;
  `storage list|quota|default`; `usage`; `sharing show|set`. A space is given through Nextcloud
  groups: the Environment's groups mirrored with the foundation's members, a person through
  `space-<name>`; a group that is not the foundation's is never changed. A space is released, not
  deleted: its files are never removed by the manager.
- **The report** names each space's grants in full (`complete`), so a revoked grant is closed; a
  person's storage is `<instance>/<user>` (object names share one key space with the people).
- **In TAPPaaS** (branch `feat/stack-productivity`): the foundation-manager's `group add|remove`
  through the peer (decision 1) and its report after every change; nextcloud's `stackCredential` and
  `stack-credential.sh` (a `stack-<manager>` admin account with one app password).
- **Tested offline**: `test/offline.sh`, 23 checks, against a real Environment CMDB holding the
  foundation's people and a fake Nextcloud (`test/fake-nextcloud.js`); the peer's unit test (40) and
  the foundation-manager's offline test (19).
- **Not yet**: §4's shares list and revoke, `offboard`, alerts, usage over time; the groups claim
  (decision 4), so the manager keeps the groups in Nextcloud for now; the live test.

### Live test on hrossen's own Nextcloud (2026-11-26, main 2a402c889)

In the Environment `rossen` (Nextcloud 35, groupfolders 23.0.1, user_oidc 8.13.0). The operator
chose to keep the managers installed afterwards.

| Step | Result |
|---|---|
| `tappaas-cicd`'s OS rebuild opens 9443 (837acd4d1) | passed |
| `environment-manager reconcile rossen --apply --skip-network` makes `rossen-admins` and `rossen-users`, and nothing else | passed |
| The foundation-manager in `rossen` (its `env-control` made with it) answers through the peer with rossen's 20 modules | passed |
| The productivity-manager installs; nextcloud's hook issues `stack-productivity-manager` (once `stackCredential` is in the deployed `config/nextcloud.json`) | passed |
| The reads: team folders, groups, users, app config | passed |
| A change with the app password | failed: Nextcloud answers 403 "Password confirmation is required" to an admin's change, even through the OCS user and group API; fixed: the hook hands over the account's login password, which Nextcloud takes as a confirmation (proven by hand, then in the hook, 309b6f085) |
| With the login password: the foundation-manager's `group add rossen-pmtest` and `user groups lars --join`; a space for that group, its quota, `everyone` granted read and revoked, `usage`, `report`, the CMDB viewer | passed |
| Matching people | **open**: Nextcloud's user ids are user_oidc's hashes of the provider's subject, so `lars` matches no account by name, and the manager reports him as "gets it at the first sign-in" (decision 9) |
| Teardown: the test folder, its Nextcloud groups and the test group removed; Nextcloud's folders, groups and users and identity's users as before | passed |

Stays installed: `env-control` (rossen) with its firewall rules and certificate, the
foundation-manager, the productivity-manager, `rossen-admins` and `rossen-users`, and the Nextcloud
account `stack-productivity-manager`. `config/nextcloud.json` on hrossen carries `stackCredential`
(the next nextcloud update brings the same). Fixed in the manager after the run: a refused apply
says what was done and exits 1; `space release` names only a group that exists.

**Decision 9 (operator, 2026-11-26): through the OIDC subject.** As built: TAPPaaS's Nextcloud maps
the uid from Authentik's `preferred_username` (`nextcloud.nix`), and user_oidc makes the id from it:
with the provider's `uniqueUid` (sites made before it was set to 0, hrossen among them) the id is
sha256 of `"<provider id>_0_<user name>"`, otherwise the user name itself (checked against hrossen:
`lars` is sha256 of `1_0_lars`). So no subject has to travel through the peer: nextcloud's
`stack-credential.sh` adds the provider id and `uniqueUid` to the credential (`oidc`), and the
manager turns a foundation user's name into the Nextcloud id when it writes, and an id back into
the name when it reads; an account that is no one's (a local `admin`) keeps its id. The credential
on hrossen predates this: a reissue after the next deploy gives it `oidc`.

## 10. As built: household-manager v0.1 (2026-11-26, offline)

- **Repository** `~/src/household-manager` (to become `TAPPaaS/household-manager`):
  `src/module-catalog.json`, `src/home/household-manager/`. One component: `src/apps.ts` (the
  Jellyfin, Immich and Home Assistant controllers; Home Assistant over its WebSocket with Node's own
  client), `src/model.ts` (profiles, people, a pure planner, adopt, the report), `src/main.ts`.
- **Profiles** `adult`, `child`, `guest` set film limits (rating, from outside, bitrate, sessions,
  downloads), picture storage and Home Assistant access (user or admin, from home only or also
  outside) at once; a person's own limits sit over their profile's; the default profile starts
  unset, so no one is changed until the household says so.
- **Verbs**: `person list`, `profile list|set|default`, `films limit`, `pictures quota`,
  `home access|password` (the password from stdin), `library list|add`, and the contract.
- **People** are matched by their Authentik user name in all three: Jellyfin's SSO names the
  account so, Immich's OAuth fills the storage label from `preferred_username`, Home Assistant's
  accounts are made by the manager. Jellyfin's administrators (identity's) and Home Assistant's
  owner and system users are never changed.
- **The report** ends an account or library that is gone (a person taken out of Home Assistant).
- **Hooks** in TAPPaaS (`feat/household-hooks`): Jellyfin a key `stack:<manager>` through
  `/Auth/Keys` with the module's TAPPaaS key; Immich a scoped key written as Immich writes one
  (sha256 of the secret in `api_key`, owned by the administrator); Home Assistant a dedicated
  administrator who signs in once to mint its own long-lived token.
- **Tested offline**: `test/offline.sh`, 24 checks, against a real Environment CMDB and fake
  applications (`test/fake-apps.js`, a hand-written WebSocket server for Home Assistant).
- **Changed from §6**: picture sharing is not in v0.1. Immich keeps albums, partners and links per
  user, and an administrator's key can neither see nor share another person's; it needs a
  credential per person (decision 10, open). Film sharing by group waits for the groups claim
  (decision 4, identity's).
- **Live test on hrossen** (2026-11-26, main a44aa0c12, Environment `rossen`): the Jellyfin and
  Immich hooks issue on the real applications; the reads (Jellyfin's library and accounts, Immich's
  accounts matched by storage label: `admin`, `jonna`, `lars`); `adopt` as a plan; Lars's Immich
  quota set to 500G and back with the scoped key; Lars is an administrator in Jellyfin, so the
  manager planned nothing for him there; `drift` empty; `report`. Teardown: Jellyfin's users and
  policies, Immich's users and quotas and Lars's groups as before. Stays installed (no default
  profile, no desired state: it changes nobody), with its keys `stack:household-manager` in
  Jellyfin and Immich; its source in `~/stack-modules/household-manager` until its forge
  repository exists. Not tested: Home Assistant, which hrossen does not run.
- **Found by it, fixed**: the foundation-manager's report left a person who had left the
  Environment's groups live in the Environment CMDB; its report, and the productivity-manager's,
  now end what is gone, as the household-manager's does.

## 8. To confirm before code

From the applications' pinned versions, not from memory:

- Confirmed on hrossen (Nextcloud 35): groupfolders under `/index.php/apps/groupfolders/…`; an app
  password cannot confirm a password, the login password can; `nextcloud-occ` passes `NC_PASS`.
- `user_oidc`: its provisioning endpoint, and what happens to a pre-created account at first sign-in.
- Immich: creating a user by e-mail that OAuth then links (v0.2 read its `auth.service.ts`).
- SSO-Auth for Jellyfin: folder role mappings with the pinned plugin, and a groups claim of
  several groups.
- Home Assistant: creating users and persons over the WebSocket API on the pinned HAOS, and a
  long-lived token for a non-owner user.
