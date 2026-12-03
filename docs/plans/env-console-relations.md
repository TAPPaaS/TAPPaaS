# The Environment Console, by relations

Status: v0.2, built 2026-11-26 (offline and in fixture mode; section 6 says where it differs). Follows ADR-054 (D7 the console, D13 the Environment CMDB).

The Environment Console today lists each Stack manager's verbs and, apart from that, shows the
Environment CMDB. An administrator does not think in verbs. They think in people, applications and
what joins them: who is in which group, who has which account, who can open which folder or library.
This design makes those relations the console, and puts each operation on the object it changes.

## 1. What changes

| Today | After |
|---|---|
| **Stack managers**: a list of verbs per manager | **Stacks**: the model as a graph. The classes each installed manager manages and the relations between them. |
| **CMDB**: classes, objects, a browser | **Users** and **Modules**: two ways into the same graph. Every operation is grounded in a person or in a module. |
| A verb is run from the manager's list | A verb is run from the object it acts on, in a small view beside the graph |
| No module page | **Details** on a module: a full page, as the site console has for a module |
| **Activity** | Unchanged |

Operations run exactly as on the site console: the shared operate components, a preview first, then
apply, each a job in Activity.

## 2. The model an administrator needs

The classes and relations below are the target. *New* marks what the managers do not report today.

### Foundation (foundation-manager)

| Class | Label | What it is |
|---|---|---|
| `foundation.user` | User | A person in one of the Environment's groups |
| `foundation.role` | Group | One of the Environment's groups |
| `foundation.module` | Module | A module installed in the Environment |

| Relation | From → to | Answers |
|---|---|---|
| `member-of` | User → Group | Who is in this group? Which groups is this person in? |
| `may-use` *new* | Group → Module | Who may open this module? (the groups its sign-in gate admits) |
| `depends-on` *new* | Module → Module | What stops working if this module is down? (only modules of this Environment) |

New attributes on `foundation.module`: `module` (the module's catalogue name, so a manager can say
"on a Nextcloud"), `access` (`everyone` when its sign-in admits every user of the site, `groups` when
it is gated, `none` when it has no sign-in).

### Collaboration (productivity-manager)

| Class | Label | What it is |
|---|---|---|
| `collaboration.space` | Shared space | A team folder in Nextcloud |
| `collaboration.storage` | Personal storage | A person's own files in Nextcloud |

| Relation | From → to | Answers |
|---|---|---|
| `part-of` | Space → Module, Storage → Module *new end* | Which Nextcloud holds it? |
| `granted-to` | Space → Group, Space → User | Who has this space? What can this person or group open? The relation carries `access` (`read` or `write`). |
| `owned-by` | Storage → User | Whose storage is it? |

New attribute on `collaboration.storage`: `user`. A space open to everyone says so in its attribute
`everyone` (`read`, `write` or absent): "everyone" is not an object.

### Home (household-manager)

| Class | Label | What it is |
|---|---|---|
| `home.account` | Account | A person's account in Jellyfin, Immich or Home Assistant |
| `home.library` | Library | A media library in Jellyfin |
| `home.profile` *new* | Profile | adult, child, guest, or one of the household's own |

| Relation | From → to | Answers |
|---|---|---|
| `part-of` | Account → Module, Library → Module | Which application is it in? |
| `held-by` | Account → User | Whose account is it? An account nobody holds stands out. |
| `open-to` *new* | Library → Account | Who may watch this library? What may this account watch? |
| `applies-to` *new* | Profile → User | Which profile does this person have? Who has this profile? |

`home.account` already carries `application`; it also carries `person` (the name the manager's verbs
take).

### What one object then shows

- **A person**: their groups; through them, the modules they may use and the spaces they have; their
  accounts, each in its application; their storage; their profile.
- **A module**: its accounts, libraries, spaces and storage; the groups that may use it; the modules
  it needs.

### Left for later

- Immich's sharing between people (albums, partners): open in the managers' design, decision 10.
- Public links out of a space or a person's storage.
- Opening or closing one library for one person: `open-to` shows it, no verb changes it yet.

## 3. Operations on objects

A manager says which of its verbs act on which class, in its `cmdb-model.json`, beside `classes` and
`relations` (the CMDB reads only those two; the console reads this one):

```json
"operations": [
  { "on": "foundation.user", "verb": "user groups", "label": "Groups", "args": ["{name}"] },
  { "on": "foundation.user", "verb": "user add", "label": "Add a user", "new": true },
  { "on": "foundation.role", "verb": "space add", "label": "New shared space", "values": { "--for": "group:{name}" } },
  { "on": "foundation.module", "where": { "module": "jellyfin" }, "verb": "library add", "label": "New library" }
]
```

| Field | Meaning |
|---|---|
| `on` | The class the operation is offered on. It may be another Stack's class (a household verb on a User). |
| `verb` | The manager's verb, as its manifest names it |
| `label` | The button's words |
| `args` | The verb's leading positionals, fixed from the object. `{name}` is the object's name, `{attributes.<field>}` one of its attributes. |
| `values` | Other values filled in from the object, by flag or by `@<positional>`; the administrator can still change them |
| `where` | Offered only on objects whose attributes match |
| `new` | The operation makes a new object of the class: offered on the list, not on an object |

A verb no operation names belongs to the manager as a whole (status, drift, reconcile, adopt, report,
the lists): the Stacks page offers it on the manager.

### The operations

**foundation-manager**

| On | Verb | Label | Filled in |
|---|---|---|---|
| User (new) | `user add` | Add a user | |
| User | `user groups` | Groups | args `{name}` |
| User | `user modify` | Change | args `{name}` |
| User | `user remove` | Remove | args `{name}` |
| Group (new) | `group add` | Add a group | |
| Group | `user groups` | Add a member | values `--join {name}` |
| Group | `user groups` | Remove a member | values `--leave {name}` |
| Group | `group remove` | Remove | args `{name}` |

**productivity-manager**

| On | Verb | Label | Filled in |
|---|---|---|---|
| Space | `space grant` | Give access | args `{name}` |
| Space | `space revoke` | Take access away | args `{name}` |
| Space | `space quota` | Size limit | args `{name}` |
| Space | `space release` | Stop managing | args `{name}` |
| Storage | `storage quota` | Size limit | args `{attributes.user}` |
| User | `storage quota` | Storage limit | args `{name}` |
| User | `space add` | New shared space | values `--for user:{name}` |
| Group | `space add` | New shared space | values `--for group:{name}` |
| Module, `module` = nextcloud | `space add` | New shared space | |
| Module, `module` = nextcloud | `sharing set` | Sharing policy | |
| Module, `module` = nextcloud | `storage default` | Default storage limit | |
| Module, `module` = nextcloud | `usage` | What is used | |

**household-manager**

| On | Verb | Label | Filled in |
|---|---|---|---|
| User | `profile set` | Profile | args `{name}` |
| User | `films limit` | Film limits | args `{name}` |
| User | `pictures quota` | Picture storage | args `{name}` |
| User | `home access` | Home Assistant access | args `{name}` |
| User | `home password` | Home Assistant password | args `{name}` |
| Account, `application` = jellyfin | `films limit` | Film limits | args `{attributes.person}` |
| Account, `application` = immich | `pictures quota` | Picture storage | args `{attributes.person}` |
| Account, `application` = hass | `home access` | Access | args `{attributes.person}` |
| Account, `application` = hass | `home password` | Password | args `{attributes.person}` |
| Profile | `profile set` | Give to someone | values `@profile {name}` |
| Profile | `profile default` | Make it the default | args `{name}` |
| Module, `module` = jellyfin | `library add` | New library | |

Every change verb reports to the Environment CMDB once it has applied, as the foundation-manager
does, so the graph shows the change without waiting for the sweep.

## 4. The pages

### Model (`/`, `/model/cmdb`)

The menu entry is **Model** (it was Stacks), with two tabs. **Functional CMDB** (`/model/cmdb`,
added 2026-12-03) draws the objects themselves, a bubble each, on the site console's Device view
canvas: a large CMDB opens folded, a bubble's `+` and `−` show and hide what it is joined to, and
a click opens the object's own view (`ui/README.md` has the rules). **Installed Stacks** (`/`) is
the page described here.

The model as a graph: one box per installed manager holding its classes, a line per declared
relation with its name, between boxes where a relation crosses Stacks. A class card shows its label
and how many objects it has. Selecting a class or a manager opens the view on the left:

- **A class**: what it is, whose it is, its objects (each opens its graph), the `new` operations.
- **A manager**: its version and repository, its last sweep (report and drift), and the verbs no
  operation names.

Under the graph: the models left out and why, as today.

### Users (`/users`, `/users/<object id>`)

On the left the list: users, then groups, with a search box, and **Add a user** and **Add a group**.
Picking one shows the graph with it in the middle, and the left turns into that object's view, with
a link back to the list.

### Modules (`/modules`, `/modules/<object id>`)

The same, with the Environment's modules in the list, each with its health.

### The graph

The browser built on 2026-11-26 (`envcmdbgraph.ts`): the object in the middle, its neighbours by
relation, groups folded into pills, `+` and `−` for one more hop, dashed cards for a relation the
model declares and nobody records. Clicking a card puts it in the middle and opens its view; the
browser's back button returns.

### An object's view (left, small)

- its name and class;
- its data: the attributes that matter, drift if it has any;
- **Operations**: one button per operation the managers offer on it, grouped by manager, each run
  with the shared operate components. A sign-in that may only read sees the buttons disabled, with
  the reason;
- **Record**: the full CMDB record and history, in the CI panel;
- on a module: **Details**.

### A module's page (`/modules/<name>/details`)

As the site console's module page, with what an Environment can know today:

| Tab | Holds |
|---|---|
| Overview | State, health, backup and what the checks found; what it holds, by class, each a link into the graph; who may use it |
| Operate | Every operation offered on it, by manager |
| Drift | What the managers' last sweep found different from what is wanted, for this module |
| Activity | The Environment's jobs that name it |

Performance, Config and Backup need more from the site through the foundation peer: a later step.

### Routes that go

`/cmdb`, `/cmdb/<stack>/<class>` and `/cmdb/browse` are replaced; `/cmdb/browse/<id>` redirects to
the object's graph.

## 5. Building it

Two pieces that meet at the model files (sections 2 and 3):

1. **The managers**: the three `cmdb-model.json` files, the reports that fill the new relations and
   attributes, the foundation peer's part (`may-use`, `depends-on`, `module`, `access`), a report
   after each change.
2. **The console**: the model read, the three pages, the object's view, the module's page, fixtures
   that follow section 2.

Then one merge, one web dist, a deploy to `rossen` and a live check.

## 6. As built (2026-11-26)

Built as sections 2 to 4 describe, with these differences:

- **A profile is named `profile/<name>`.** Object names share one key space, so a profile `guest`
  would collide with a user `guest`. It carries `displayName` and the attribute `profile` (its plain
  name), and its two operations fill from `{attributes.profile}`.
- **`home.account.application` is the application** (`jellyfin`, `immich`, `hass`), not the instance
  name, so an operation's `where` holds whatever the instance is called. `part-of` names the instance.
- **A space open to everyone has no `granted-to`**: only its attribute `everyone` says so.
- **`member-of` is now closed when someone leaves a group** but stays in another.

What the Environment cannot see:

- `access: everyone` means every user of the site, not only this Environment's.
- A module gated only on groups outside the Environment reports `access: groups` and no `may-use`.
  Its page says only groups outside this environment may sign in.
- Jellyfin counts a user with no library list as allowed in every library, and so does `open-to`.

Known gaps, for a next step:

- A form's fields show the verb's own names (`<profile>`, `group:G|user:U|everyone`). An operation
  cannot yet offer the Environment's objects to choose from, or name a field in plain words.
- `home password` reads a password the console cannot pass on yet: shown disabled, with the reason.
- The lines of the graph do not show read or write on a grant.
- The module page has no Performance, Config or Backup.

The console reads `GET /api/v1/cmdb/model` (classes, relations, operations per manager) and
`GET /api/v1/cmdb/graph` (objects with their attributes, relations). `GET /api/v1/cmdb` and
`/cmdb/objects` are gone, so the server and the web app deploy together.

## 7. Forms that pick (design, 2026-11-26)

Section 6 left the forms raw: a field shows the verb's own name and the administrator types the
value. An administrator should pick a person, a group or a profile from what the Environment has,
and read each field in plain words.

An operation gains `fields`, by flag or by `@<positional>` as the manager's manifest names it:

```json
{ "on": "foundation.user", "verb": "profile set", "label": "Profile", "args": ["{name}"],
  "fields": {
    "@profile": { "label": "Profile", "choose": [ { "class": "home.profile", "value": "{attributes.profile}" } ] }
  } }
```

| Key | Meaning |
|---|---|
| `label` | The field's name in plain words, in place of the verb's own |
| `hint` | A short example or explanation under the field ("for example 50G, or none") |
| `choose` | Where the values to pick come from: one or more sources, each a `class` of the Environment CMDB |
| `choose[].value` | What an object puts in the field. Default `{name}`; `{attributes.<field>}` and fixed text around them (`group:{name}`) as in `args` |
| `choose[].related` | Only objects joined to the object the operation was opened on by this relation (the groups a person is in, for "take out of") |
| `choose[].where` | Only objects whose attributes match |
| `also` | Fixed values offered beside the objects, each with its words (`"everyone": "Everyone"`) |
| `multiple` | Several may be picked; they are joined with commas |
| `free` | The administrator may also type a value that is not offered (someone the Environment does not know yet) |

A choice shows the object's label and, where sources are mixed, its kind ("Family · Group"). A field
with nothing to choose from says so and why ("No groups yet"). A malformed `fields` entry is left out
and listed with the other model problems; the field then shows as before.

Every operation of section 3 gets a `label` on each field it shows, and `choose` wherever the value
names an object of the Environment:

| Operation | Field | Picks from |
|---|---|---|
| Add a user | groups | Groups, several |
| Groups (on a user) | add to | Groups, several |
| Groups (on a user) | take out of | the Groups the person is in, several |
| Add a member (on a group) | person | Users, or typed |
| Remove a member (on a group) | person | the Users in the group |
| New shared space | for | Groups and Users, or Everyone |
| Give access (on a space) | who | Groups and Users, or Everyone |
| Take access away (on a space) | who | the Groups and Users the space is granted to, or Everyone |
| Profile (on a user) | profile | Profiles |
| Give to someone (on a profile) | person | Users |
| Storage limit, Film limits, Picture storage, Home Assistant access | their values | fixed values from the verb, with labels and hints |

Also in this step: a sign-in that may only read is told so once, at the top of an object's
operations, not under every button.

### As built (2026-11-26)

Built as above, checked offline and in fixture mode. Where it differs:

- **A labelled field shows only its own words.** A field with a `label` and no `hint` hides the
  verb's own help, which mostly repeated the new label; where that help said more ("They may read,
  not change."), it became the field's `hint`.
- **Fields keep the verb's order**, not the order of `fields`. Every field named in `fields` loses
  the verb's `<arg>` placeholder.
- **Add a member and Remove a member still show the verb's other list** (take out of, add to), with
  every group: an operation cannot hide a field of its verb yet.
- **`related` starts from the object the operation is opened on**, either way; on a `new` operation
  it is refused as malformed. A malformed field is left out and listed with the model's problems;
  the operation stays, the field shows as before.
- **Take access away always offers Everyone**: `also` is fixed, so a space not open to everyone
  offers it too, and the manager answers that nothing changes.
- **Several values** are a checkbox each (`stepform.tsx`, `Step.multiple`), joined with commas; the
  site console's forms do not use it. A positional shows its `descriptions["@name"]` under it.
- **One reason, said once**: a reason every operation of an object shares (a sign-in that may only
  read) stands once above them, one a manager's operations share under its name, the rest beside
  the button. The Environment Console admits only its administrators, so fixture mode cannot show a
  read-only sign-in: the unit tests cover it.

## 8. A module's page as the site console has it (design, 2026-11-28)

The module's Details page of section 4 showed what the Environment CMDB holds. An administrator
wants what the site console shows for a module: how it is doing, what it uses, whether it is backed
up, what it is, and how well it runs over time.

| Tab | Holds |
|---|---|
| Overview | The site console's module Overview: **Health**, the module's own sections (**Resources** and whatever its kind and the module itself bring), **Backup**, **About**. No Operate pane: the site's operations are not the Environment's. |
| Performance | The site console's module Performance tab: the charts of its VM or container over 24 hours to 90 days, then the web traffic of each name it publishes |
| Operate, Drift, Activity | As built in section 4: the Stack managers' operations on it, the sweep's differences, the Environment's jobs |

What an Environment may see is still decided on the mothership. The foundation peer answers only for
a module of the Environment that asks:

| Peer route | Answers |
|---|---|
| `GET modules/<name>` | The module as the site console's page reads it: its summary and badges, what the checks found, its record, its backup policy and coverage. Not its resolved config, not the site's jobs. |
| `GET modules/<name>/sections` | Its Overview sections, without their operations |
| `GET modules/<name>/performance` | What is measured of it: the object its charts are of, and the web names it publishes |
| `GET modules/<name>/performance/<id>?range=` | One of those objects' numbers over a range. An id that is not one of that module's is refused. |

The foundation-manager offers them as reads (`module show`, `module sections`, `module performance`),
and the Environment Console serves them at the same paths the site console uses, so the page is drawn
by the same components: one module page, two consoles. Where the site's page links into a view an
Environment has not (Health, Performance's Browse, the assistant), the link is left out.

### As built (2026-11-28)

Built as above, checked offline and in fixture mode. Where it differs:

- **The Overview's Backup is the site's Backups section**, as on the site's Overview. The site's
  Backup tab (the policy and the PBS jobs) is not drawn, though `GET modules/<name>` carries the
  policy and coverage.
- **The peer leaves out more than the table says.** Of the module's record only what About shows
  (description, version, release, maturity, maintainer, dates, kind, stack): no config, source,
  dependencies or tags. Of its sections: no Operate, no operations, no manager named as their
  source, and a module named in a value is a link only when it is the Environment's own (a node
  is plain text). Of its numbers: no Grafana or traces link, a root cause only when it is one of
  the module's own objects, and not who raised its level. The summary keeps its node and VM id:
  the head shows them, as on the site.
- **The performance path names the module.** The Environment's page reads
  `performance/levels?module=<name>` (that module's row); `performance/ci/<id>` is asked of the
  module whose row measures the id. `performance/levels` without it reads a row per module.
- **`/modules/<name>` opens the module's page** in the Environment Console too, so a section's
  link to one of the Environment's modules leads somewhere.
- **Also left out on the Environment's page**: Investigate, Extend and Stop in Performance (an
  Environment cannot raise a level), the module's source in About, the manager's name beside
  Health. The CVE badge's tooltip still names the site's Security page.
- **When the site cannot be asked**, the Overview says so and shows the module's record in the
  Environment CMDB (section 4's State) in place of the site's panes; What it holds, Who may use it
  and What it needs follow either way. A failed read is asked again after 30 seconds, not at
  every poll.

## 9. What is set now, beside the button that changes it (design, 2026-11-28)

An object's view lists, per Stack manager, buttons: Groups, Profile, Film limits, Storage limit. An
administrator first wants to see what is set, and only then change it. Each manager's part of the
view becomes a short list: what it is, its value now, and the button that changes it.

| | Now | |
|---|---|---|
| **foundation-manager** | | |
| Groups | Rossen administrators, Rossen users | Change |
| Name and email | Anna Holm, anna@holm.example | Change |
| **household-manager** | | |
| Profile | child | Change |
| Film limits | rated up to 11, from home only, 1 at once, no downloads | Change |
| Picture storage | 20 GB, 6.1 GB used | Change |
| **productivity-manager** | | |
| Storage limit | none, 36 KB used | Change |

Operations that have no value of their own (Remove, New shared space) stay plain buttons under the
list.

An operation says where its value is read, in its manager's model, as `now`:

```json
{ "on": "foundation.user", "verb": "profile set", "label": "Profile", "args": ["{name}"],
  "now": { "from": { "relation": "applies-to", "class": "home.profile" }, "show": "{label}", "none": "none of their own" } }
```

| Key | Meaning |
|---|---|
| `from` | The objects the value is read from: those joined to the opened object by `relation` (either way), of `class`, matching `where`. Left out: the opened object itself. |
| `show` | What each such object says: text with `{name}`, `{label}` (its name as people read it) and `{attributes.<field>}`. Several objects are joined with commas. |
| `fields` | In place of `show`: attributes to list, each with its field's label and its value as the view formats it |
| `none` | The words when there is nothing ("none of their own", "no Jellyfin account") |
| `title` | The row's name where it is not the operation's label. Operations with the same title share one row, each with its own button (Members: Add a member, Remove a member). |

A field of a class may say its `unit` (`bytes`), so a size reads as 20 GB, not 21474836480.

A value shown in a manager's row is not repeated among the object's own rows above it. A row whose
value cannot be read yet (the object it comes from is not recorded) says so and keeps its button.
This holds for every kind of object, not only a user: a group's members, a space's access and size
limit, an account's limits.

### As built (2026-11-28)

Built as above, checked offline and in fixture mode. Where it differs:

- **An attribute the value lacks reads "none"**, in `show` and in `fields` alike: "none, 36 KB used",
  "Age rating limit: none" (no limit). `fields` lists every field it names, one line each; an object
  lacking all of them says the `none` words.
- **`from` needs its `class`.** A `now` with only a `title` joins the row of an operation that reads
  the value (Remove a member joins Members). A `now` on a `new` operation, or with a key it does not
  know, is left out and listed with the model's problems.
- **A row that cannot be read** says "not reported yet": the object is a placeholder, or every object
  it reads is. One reported and one not: the one, and "1 more not reported yet".
- **`unit: "bytes"` also holds for the object's own rows** (a profile's picture quota reads 10 GB).
- **A space's access reads its own `grants`** ("group demo-family (write)", "everyone (read)"): who
  and how, everyone included. The graph does not carry `granted-to`'s read or write. Its `everyone`
  field is hidden, since `grants` says it.
- **"Change" says which** to a screen reader: "Change picture storage" (`OperateButton` takes an
  `ariaLabel`).
- **Field labels in the models** ("Full name", "Age rating limit", "Limit on streams at once") also
  name the object's own rows.
- **Plain buttons**, no value of their own: Remove, Home Assistant password, New shared space, Stop
  managing, New library, What is used. Not reported today, so plain too: a Nextcloud's **Sharing
  policy** and **Default storage limit** (the productivity-manager keeps them in its desired state,
  not in the Environment CMDB).

## 10. Health: every module of the Environment at a glance (design, 2026-11-28)

A module's page says how that module is doing. An administrator starts a step earlier: is anything
wrong, anywhere in my Environment? A fifth menu item, **Health**, between Modules and Activity.

- **At the top**: how many modules need a look, in words ("2 of 21 modules need a look: 1 failing,
  1 with a warning"), and when it was read.
- **Then the modules, worst first**: its state (running or stopped), its health, its backup, and under
  it what is open on it: each condition with what it is about, what it says and since when, marked
  when someone has acknowledged it; or, where the site has no conditions for it, what its checks
  found. Its name opens the module's page.
- **Then the modules with nothing open**, in one short list.

The site says it, live: the foundation peer's `GET modules` gains, per module, the open conditions
the site console's own module summary carries; the foundation-manager's `module list --json` passes
them on, and the Environment Console serves them at `GET /api/v1/health`, read at most every half
minute. When the site cannot be reached the page says so and shows the health the Environment CMDB
last recorded for each module, with when.

Left for later: acknowledging a condition from here (it is the site's operation), and the health of
what is not a module (an account, a space).

### As built (2026-11-28)

Built as above, checked offline and in fixture mode. Where it differs:

- **The field is the site's `condition`**, per module in `GET modules` and `module list --json`: its
  colour, acknowledged, maintenance, flapping, the objects judged and each issue with what it is about
  (`label`), its type, status, message, reason, since and acknowledged or in maintenance. Left out:
  the site's object ids, root causes, the health rule that quieted it, who held it, its hits. `null`
  when the site's CMDB has no conditions for the module.
- **The peer's `health` follows the conditions**, as on the site's Modules page (an acknowledged
  condition reads pass), where it read only the gates before. So does what the foundation-manager
  reports to `foundation.module`.
- **A module's page is told its conditions the same way**: `GET modules/<name>`'s summary no longer
  carries the site's object ids or root causes either.
- **Worst first** is: failing, stopped, with a warning, then those whose only open conditions are
  acknowledged or in maintenance (listed under What is open, marked). "Need a look" counts the first
  three; the acknowledged are said after ("what is open on 1 other module is acknowledged"). A module
  whose health is not known and has nothing open is in the short list, said so.
- **What its checks found** shows only the findings that do not pass, and not the CVE scan's (the
  health badge does not count them either).
- **When the site cannot be reached**, "when" is the CMDB's `lastSeen` of each `foundation.module`
  (the foundation-manager's last report). A read that fails after a good one keeps the last answer
  and says when it was read and why the refresh failed; the recorded health is shown only when the
  site has not answered since the console started.
- **`module list`'s table** has an OPEN column ("2", "1 (1 acknowledged)", "-").
- **Fixture mode** shows the fallback with `env-fixture-server.sh --site-unreachable`, or by touching
  `site-unreachable` in the copied foundation-manager directory while it runs.

The peer's part is in the site console (`peer.ts`, `main.ts`): the site console, the foundation Stack
and env-control are updated together; against an older peer the page shows the checks' findings only.

### By kind of condition (2026-11-28)

On the live Environment the page read "21 of 21 modules need a look", nearly all of it vulnerability
scores, which are the site operator's to triage. The page now sets them apart (console only; the
peer, the foundation-manager and `GET /api/v1/health` are unchanged):

- **The sentence** counts what needs a look without the vulnerability scores, then says them apart:
  "2 of 21 modules need a look: 2 with a warning. 17 have known vulnerabilities, 4 of them critical."
  Acknowledged conditions are in neither count. It keeps "of 21", and speaks of every kind whatever
  the filter.
- **Sections**: What is open (an open condition that is not a vulnerability score, or stopped, or the
  checks' findings where the site has no conditions; worst first; one short line where the module
  also has scores), Known vulnerabilities (critical first, acknowledged last; a module with both is
  in each section), Nothing open. A module's health word and dot follow the conditions its section
  shows; with conditions the site's health badge is no longer used, since it counts the scores.
- **The filter** is a list above the sections: every kind, then each kind open on some module in the
  site's order (`CONDITION_TYPES`; one it does not know after), "upkeep, on 2 modules". Acknowledged
  conditions count there, so picking the kind shows them. One kind shows only its modules and their
  conditions, in its one section. The address carries it (`/health?kind=upkeep`).
- **The fallback** is as before: the recorded health has no conditions, so it offers no filter.

## 11. Lists a Stack manager declares (design, 2026-11-28)

Users and Modules are the two lists the console has of its own. A Stack manager with many kinds of
object an administrator opens directly (the devops Stack's repositories, accounts and tokens,
pipelines) declares further lists, each a menu entry of its own, in its `cmdb-model.json` beside
`classes`, `relations` and `operations` (the CMDB reads none of it):

```json
"lists": [
  { "title": "Repositories", "path": "repositories", "classes": ["devops.organisation", "devops.repository"] },
  { "title": "Accounts and tokens", "path": "accounts", "classes": ["devops.account", "devops.token"] }
]
```

| Key | Meaning |
|---|---|
| `title` | The menu entry and the page's heading |
| `path` | Its address segment: `/lists/<path>`, `/lists/<path>/<object id>` (lower case letters, digits, hyphens) |
| `classes` | The kinds listed, in that order, each under its plural label |
| `about` | Optional: one sentence under the heading |

- **The menu**: the lists after Modules, in the managers' order; where several managers declare
  lists, each manager's under its Stack's name, a small heading.
- **The page** is the page Users and Modules are: the list on the left with the search box and the
  `new` operations of its classes, the graph of the object picked, its view with its operations and
  what they have set now.
- **Where an object belongs**: put in the middle, an object is shown on the page that lists its
  class, wherever it was reached from; the heading, the menu's mark and the address follow. A class
  no page lists stays on the page it was reached from.
- **Stacks**: a class's view says which list holds it, a link, and its objects open there.
- A malformed entry, a path that is one of the console's own pages or another list's, or a class no
  installed model has, is left out and listed with the model's problems.

### As built (2026-11-28)

Built as above, checked offline and in fixture mode (`forge-manager`, a fixture manager of the
console's own with Repositories and Access keys). Where it differs or says more:

- **One page, three kinds**: Users and Modules are two `ListPage`s (`envmodel.ts`), a declared
  list another; `envobjects.tsx` draws them all. Their addresses and words are as before. The
  search box and the graph's hint name a declared list's kinds from their labels ("Find a
  repository or an organisation").
- **A class no installed model has is left out of its list**, not the whole list; a list left with
  no class is left out. A class of another installed manager's model, its own or a stub, may be
  listed.
- **The console's own pages** a path may not take: stacks, users, modules, health, activity,
  lists, cmdb. Of two lists with one path the first is kept, in the managers' order (their
  directory names), its own lists first.
- **Users and Modules come first**: a user, a group or a module stays on its page even when a
  declared list names its class; otherwise the first list that holds a class is its page.
- **Health is set apart** in the menu when the lists have headings, so it does not read as the last
  Stack's. At phone width the menu wraps onto more rows, the Stack's name in the row.
- **A module's page** links an object to the page `pageOf` gives without the lists (the module page
  is unchanged); the page it opens moves the object to its list, the address replaced.
- **A list no installed manager declares** (`/lists/<path>` after the manager is removed) says so.

## 12. Layouts that read (2026-12-02)

With a real manager's data (devops: 5 projects, 13 repositories, 15 teams) the Stacks graph and a
list's object graph stopped being readable: a fan-out of ten cards is one row, shrunk to fit and
still cut off, with a line from every team to every repository. Two changes, both read from the
models' cardinality, nothing of one Stack in the console:

- **Stacks**: inside a manager's box a class stands under the class it belongs to (a relation
  declared `n:1` or `1:1` puts its from-end under its to-end, `1:n` the other way round), so a box
  reads top down: Project; Repository and Team under it; Pipeline and Mirror under Repository.
  The foundation's classes are drawn once, in a band on top (Module, Group, User, Role side by
  side), and every other Stack's box stands under it: a relation to one of them is a line up to the
  band's own card, its name set along the line where no other name stands. Only a class of another
  Stack that is not the foundation is still a dashed reference card inside the box. One line
  between two classes names every relation between them; a belonging said directly and through
  another draws the nearer line only (the class's view lists them all under **Joined to**). The picture is as tall as it needs at
  the size the text is read at, and the page scrolls. The view on the left is the same as an
  outline (`envmodel.ts` `modelGraph`).
- **A manager's list** is drawn as boards, in the page's own text, not on a canvas
  (`envboardmodel.ts`, `envboard.tsx`). Nothing picked: the list as a map, each object that
  belongs to nothing in the list holding those that belong to it (a project, its repositories with
  their mirrors, its teams), and what else hangs off it. One picked: what it belongs to above it,
  then a column per class joined to it; a card says what hangs off it (a team's accounts with the
  roles held on the membership, a repository's pipeline and mirror). A relation between two cards
  of the board is said once, on the card it starts from ("may-write every repository here"), and
  pointing at a card lights the cards it is joined to. The columns wrap; on a phone they stand
  under each other.
- **Users and Modules** are drawn the same way (the object graph of §2 is gone: line names piled
  up on the middle card, and on a phone it was a window onto a shrunk drawing). A card of a map
  reads on its own: a user's card names its groups with the roles held, a group's its people. On
  the board of one of a group's members the group's card counts the others ("6 other users")
  until asked. A user has a role (the foundation's `has` relation): a user's board shows the
  roles they have and a role's board who has it, each with the team it is held in, which the
  console reads from the membership. At tablet width and below
  the board stands under the object's view, with a link to it at the top; the plain list of names
  is left out there, as the map names them all and follows the search box.
