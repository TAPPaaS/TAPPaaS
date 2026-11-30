# ADR-056 — Stack Manager Wizards

| | |
|---|---|
| **Status** | **Accepted** (operator, 2026-11-30), with one small question left open: how many wizards the menu shows (question 7). Not implemented |
| **Version** | 1.0 |
| **Date** | 2026-11-30 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | How a Stack manager (ADR-054) offers a guided set-up of several steps in the Environment Console. Amends ADR-054 D7 (the console's menu and what it reads of a manager's model) and D14 (the foundation-manager may ask the site for a module, D7 here). Builds on ADR-034 D10 (the Setup wizard: an ordered checklist over jobs, its state derived from the records), the console plan's sections 3, 7 and 11 (operations, forms that pick, lists a manager declares), ADR-055 (the match language; findings as a wizard's last check; a wizard as a rule's fix). |
| **Changelog** | v1.0 (2026-11-30): **Accepted** by the operator as v0.6. Question 7 stays open and is settled when the menu is built. · v0.6 (2026-11-30): the operator's answer to question 1c: `itsm-manager`, at the first size drafted (one kind of request, four verbs, a Requests page). · v0.5 (2026-11-30): the operator's answer to question 1b: the request queue is on the mothership (`tappaas-cicd`), kept by a new manager, proposed as `itsm-manager` (D7). · v0.4 (2026-11-30): the operator's answer to question 1a: that the person asking is a site administrator is proven by the gate's signed token, passed on by the Environment Console and verified by the peer. · v0.3 (2026-11-30): the operator's answers: the console orders steps across managers; answers are read back from what was made; secrets on standard input and never kept; Run all is offered; the check at the end does not block (questions 2 to 6). · v0.2 (2026-11-29): **the operator's answer on asking the site** (D7): a request goes to a **request queue** at the site, small at first, the start of change management; it is approved by itself when the person asking is also a site administrator and the site has room. That the person is one is proven by the gate's signed token, not by a name `env-control` gives. · v0.1 (2026-11-29): first draft, from the operator's direction of 2026-11-29: a manager registers wizards in the Environment Console's menu, under its own heading, beside its lists. The first user is the devops Stack's manager ("set up a development group"), designed in its own document, outside this repository. |

A Stack manager's verbs each do one thing to one object, and the Environment Console offers each as a
button on that object. Setting something up for real takes several of them, often from more than one
manager: a group of people in the foundation, then what they work in, then a machine to build on. The
site console has had the answer since ADR-034 D10: a wizard, which is an ordered checklist over the
same jobs, resumable because its state is read from the records. This ADR gives the Stack managers the
same, as data: **a manager declares wizards in its model file, and the Environment Console shows them
in its menu under that manager's heading, beside its lists.**

## Context

**The menu today.** Stacks, Health and Activity are the console's own. Then each Stack has a heading
with its entries: Foundation (Users, Modules), and for a manager that declares lists (the console
plan's section 11) its own, for example DevOps (Repositories, Accounts and tokens, Pipelines).

**What a manager can declare today**, in `cmdb-model.json`, read by the console and not by the CMDB:

| Declared | What it gives |
|---|---|
| `operations[]` | a verb as a button on an object of a class, its form filled from the object (`args`, `values`), offered where `where` matches, or as "new" on a list |
| `operations[].fields` | a field in plain words that picks from the Environment's objects (`choose`, `related`, `where`, `also`, `multiple`, `free`) |
| `operations[].now` | what is set now, beside the button that changes it |
| `lists[]` | menu entries of its own: a title, a path, the classes listed |

**What is missing.**

- **Several verbs in order.** An operation is one verb. There is no way to say "first this, then that,
  with what the first one made".
- **Several managers.** A verb of the foundation-manager and a verb of another Stack's manager cannot be
  put in one flow; the administrator has to know the order.
- **Asking once.** A name typed for the first step has to be typed again for the third.
- **A secret.** A value a person must bring (a token of an outside forge, a password) cannot be passed
  to a verb: an operation has no way to say that a field is read from standard input and never kept.
- **Asking the site.** Some set-ups need a module the site installs (a machine to build on, a system
  to deploy to). The foundation-manager has no verb for it; the peer has no route.

**What the site console's Setup wizard decided** (ADR-034 D10), which holds here unchanged:

- a wizard is a thin layer over the job model: every step is a verb with its preview and apply;
- its state is **derived from the records, never stored**, so it resumes for free;
- a secret is entered once, handed to the place that reads it, and never shown again; Activity records
  its key, never its value;
- the same pattern serves day 2.

## Decision

### D1 — A manager declares wizards in its model file

Beside `classes`, `relations`, `operations` and `lists`, a top-level `wizards`:

```json
"wizards": [
  { "title": "Set up a shared space for a team",
    "path": "team-space",
    "about": "A group of people and a shared folder only they can use.",
    "makes": "example.space",
    "answers": {
      "name":   { "label": "Name", "hint": "Lower case letters, digits and hyphens", "pattern": "[a-z][a-z0-9-]*" },
      "people": { "label": "Who is in it", "choose": [ { "class": "foundation.user" } ], "multiple": true },
      "size":   { "label": "Size limit", "hint": "For example 50G", "default": "50G" }
    },
    "steps": [
      { "id": "group", "title": "The group", "stack": "foundation",
        "verb": "group add", "values": { "@name": "{environment}-{answers.name}", "--display-name": "{answers.name}" },
        "done": { "class": "foundation.role", "name": "{environment}-{answers.name}" } },
      { "id": "members", "title": "Its people", "stack": "foundation", "each": "people",
        "verb": "user groups", "values": { "@name": "{each}", "--join": "{environment}-{answers.name}" },
        "done": { "class": "foundation.user", "name": "{each}",
                  "related": [ { "relation": "member-of", "to": { "name": "{environment}-{answers.name}" } } ] } },
      { "id": "space", "title": "The space",
        "verb": "space add", "values": { "@name": "{answers.name}", "--for": "group:{environment}-{answers.name}", "--quota": "{answers.size}" },
        "done": { "class": "example.space", "name": "{answers.name}" } }
    ] }
]
```

| Key | Meaning |
|---|---|
| `title` | the menu entry and the page's heading, as an action ("Set up …") |
| `path` | its address segment: `/wizards/<path>`, lower case letters, digits, hyphens |
| `about` | one sentence under the heading |
| `makes` | optional: the class of the object the wizard sets up. The wizard is then also offered as "new" on the list that holds that class, and can be reopened on such an object (D3) |
| `answers` | what is asked, each once: D2 |
| `pages` | optional: the answers grouped into pages with a title each, for a long form; without it, one page |
| `steps` | the verbs to run, in order: D4 |

A malformed wizard, a path that is one of the console's own pages, another wizard's or a list's, a step
whose verb the manager's manifest (`--help --json`) does not have, or an answer no step uses, is left
out and listed with the model's problems, as a malformed list or operation is.

### D2 — Answers: asked once, in the words of the console's forms

An answer is an operation's field (the console plan's section 7) with a name of its own. It has
`label`, `hint`, `choose`, `where`, `also`, `multiple` and `free` exactly as a field has, and besides:

| Key | Meaning |
|---|---|
| `default` | the value it starts with; may be a template over earlier answers |
| `pattern`, `required` | what it must look like; whether it may be left empty |
| `kind` | `text` (the default), `choice` (the values under `also` only), `switch` (yes or no), `secret` (D6) |
| `rows` | a small table: each row picks an object (`choose`) and, for it, one of a few values (`with`: a label and choices). For "these people, each with a role" |
| `when` | asked only when an earlier answer has a value (`{"template": "back-end"}`) |
| `from` | where its value is read back from when the wizard is reopened on an object (D3): an attribute, or the objects related by a relation |

Templates are the console's: `{name}` and `{attributes.<field>}` of the object the wizard is opened on,
and here also `{answers.<name>}`, `{environment}`, `{each}` (D4) and `{steps.<id>.name}` (the object an
earlier step made). No conditions, no code.

Choices come from the Environment CMDB, as for every form. A manager that wants its own data picked
(a template, a profile, a named set of protections) reports it as objects of a class of its model;
nothing new is needed for that.

### D3 — State is derived from the records

Nothing about a wizard's progress is stored.

- **A step is done when its `done` holds**: a match over the Environment CMDB in ADR-055 D4's language
  (an object of a class with these attributes and relations), with the answers filled in. It is read
  again every time the page is shown and after every job.
- **A wizard resumes from what it made.** With `makes`, the wizard can be opened on an object of that
  class: its answers are read back through `from`, the steps that are done are ticked, and the first
  that is not is offered. An administrator who stops halfway finds the object in its list with
  "Continue setting up", and anyone else who may can finish it.
- **Until the first step is applied**, the answers are a draft in the browser (the console's
  per-viewer storage). Nothing is on the server, and nothing is lost that mattered: nothing was made.
- **An answer the records cannot give back** (a choice that left no trace) is asked again on resume.
  A manager that wants a wizard to resume without asking keeps the answer on the object its first step
  makes, as an attribute.
- **A wizard is finished** when every step that applies is done and, where it has a check (D8), the
  check passes. A finished wizard opened on its object shows what it set up, each part a link, and the
  operations that change it.

### D4 — Steps are verbs, run as jobs

| Key | Meaning |
|---|---|
| `id`, `title`, `about` | its name in templates; what the checklist says; one sentence |
| `verb`, `values` | the verb, of this manager unless `stack` says another's, and its values by flag or `@positional`, as an operation's |
| `stack` | the Stack whose manager has the verb. The step is offered only when that manager is installed; otherwise it says what to do and where, and its `done` still ticks it when someone has |
| `each` | an answer with several values, or `rows`: the step runs once per value, `{each}` (and `{each.<column>}`) naming it. The checklist shows one line with a count, opening to one per value |
| `when` | the step applies only when an answer has a value |
| `optional` | may be skipped; the wizard then says what is not set up |
| `done` | D3. A step with no `done` is done when its job has succeeded in this wizard's run of jobs (D9) |
| `makes` | a sentence template for "what this will make", shown before anything runs |
| `waits` | the step asks someone else (D7): it shows who, and ticks when `done` holds |

- **Every step is a job** with the preview and apply of ADR-034 D4, run as the signed-in
  administrator, recorded in Activity. The wizard adds no way to change anything that the verbs do not
  have: what a wizard can do is what the managers' verbs can do.
- **Before the first apply** the wizard shows **what it will make**: each step's `makes` sentence with
  the answers filled in, and the true preview of the first step that is not done. Later steps are
  previewed when their turn comes, because their preview depends on what the earlier ones made.
- **Run all** runs the steps in order, stopping at the first that fails, that waits, or whose preview
  shows something the "what it will make" list did not (a removal, a change to something that was
  there before): then the administrator looks and continues. Without it, each step is applied by hand.
- **A step that fails** leaves the wizard where it is. What it made is in the records, the step shows
  the job's output, and Continue tries it again.
- **A manager that can do the whole set-up in one verb should.** A verb that writes a desired state and
  reconciles it previews everything it will make and resumes by reconciling. A wizard then has one step
  with a long form in pages. Steps are for what one manager cannot do alone: another manager's part,
  the site's part, a person's part.

### D5 — The menu, and where else a wizard is offered

- **In the menu**, under the manager's Stack heading, after its lists, in the order the manager
  declares them. A wizard's entry is marked as an action, so it does not read as a list.
- **On the list that holds its class** (`makes`), beside the "new" operations.
- **On an object of that class**, as "Continue setting up" while it is unfinished.
- **On the Stacks page**, with the manager's other verbs.
- **From a finding** (ADR-055 D3): a rule's fix may be `{"wizard": "<path>", "answers": {…}}`. The
  finding's button opens the wizard with those answers filled in.
- At phone width the menu wraps as it does for lists; a Stack with more than four wizards shows the
  first three and "More…", which opens the Stack's page.

### D6 — A secret is asked once and never kept

An answer of `kind: "secret"` is typed into a password field. It is sent with the job that needs it,
handed to the verb on its standard input, and nowhere else: not in the browser's draft, not in the
job's record, not in Activity (which records that it was given, by whom, and which answer), not in the
CMDB. A step that uses one names it (`"stdin": "{answers.token}"`), and the manager's manifest must
say that the verb reads a secret from standard input. On resume a secret is asked again.

The same key makes a plain operation's field a secret (`"secret": true` in `fields`), which closes the
gap the first managers met: a verb that reads a password from standard input can now be offered as a
button.

### D7 — A step may ask the site for a module: the site's request queue

Some set-ups need something only the site can make: a virtual machine to build on, a system to deploy
to. An Environment's administrators do not install modules, and no Stack manager calls the mothership
(ADR-054 D5). So the way is the one that exists, the foundation-manager and its peer, and at the site
it ends in a **request queue** (decided, operator, 2026-11-29). The queue is the beginning of change
management for a site; it starts small, with one kind of request.

**Asking.** `foundation-manager module request <catalog name> --name <instance> [--set field=value …]
--why <sentence>` asks the peer (`POST /api/v1/requests`). The peer decides by the Environment it is,
as always, and refuses at once what can never be granted:

- the module must be one an Environment may ask for: a new field of the module's definition,
  `environmentMayRequest: true`, set by its author, with the fields an Environment may set;
- the instance is put in the Environment's own zone and named with its prefix;
- the site's limits for that Environment hold (how many such instances; their size by ADR-044).

**The queue** is on the mothership, `tappaas-cicd`, kept by a manager of its own (decided, operator,
2026-11-30; its name proposed as **`itsm-manager`**: the site's requests today, its change management
as it grows). It owns the records (`config/requests/`), and its verbs are the only way they change:
`request list / show / approve / refuse`, each a job with a preview, offered by the site console from
its manifest like every manager's. The peer hands it what an Environment asks and reads back the
state. A request that passes is a record at the site: which Environment, who asked, what, why,
when, and its state: waiting, approved, refused (with a sentence), installed, failed. The site console
gets a **Requests** page: the waiting ones first, each with what it would install, where, and whether
the site has room for it (`health-manager capacity --room-for`, the check an install already makes),
and two buttons, Approve and Refuse. Approving starts the install as a site job (module-manager, as
for every module), recorded in Activity as `env:<environment>` with both names: who asked and who
approved. A new request is told to the site's owner as health tells a warning (the daily digest; at
once where the site's `notify` record says so).

**Approved by itself when the person asking is a site administrator** (decided, operator,
2026-11-29), and the site has room. Then nobody else needs to say yes: the person could install it
from the site console anyway.

- *It must be proven, not said* (decided, operator, 2026-11-30). Today the peer is told who asked as a name (`X-Tappaas-Actor`), which
  is a label for the record: `env-control` could say any name. For this, the Environment Console sends
  the signed token the identity gate gave the person's request (`X-Authentik-Jwt`, which the console
  already verifies), and the peer verifies it the way the site console does: it is the gate's, it is
  fresh, and its groups hold the site console's group. A request without such a token waits in the
  queue like any other. So a compromised `env-control` can still do no more than queue a request
  (ADR-054 D14's boundary holds).
- *Room* is the capacity check's answer. With no room, the request waits, saying so.
- It is recorded as approved by the person who asked.

**The wizard's step `waits`.** It shows "asked the site on …, waiting for its administrator" (or
"approved", "refused: …"), read with `foundation-manager module requests`, and its `done` (the module
is among the Environment's modules, running) ticks it when the module is there. The rest of the wizard
that does not need the module goes on meanwhile.

**Removing** an instance the Environment asked for is a request too, the same way.

Module-manager installs it, as it installs every module; the credential handover of ADR-054 D5 gives
the Stack manager its credential on the new module when it offers one.

**What the queue is not yet**: other kinds of request (more storage, a domain, a firewall opening),
approval by more than one person, a schedule. The record and the page are made so that those can be
added; none is built now.

### D8 — A wizard ends with a check

A wizard may name a check: `"check": { "rules": ["<stack>.*"], "on": "made" }`. After its last step
the console asks `env-health` (ADR-055) for the findings on the objects the wizard made, and shows
them:

- none above a suggestion: the wizard is finished, and says so;
- a warning or a critical: it is listed with its fix, and the wizard is "set up, with 2 things to look
  at". A finding that a choice in the wizard caused has cause `desired` and says so.

So a manager's rules are the acceptance test of what its wizards make: a template that sets up a
secret every writer can read is told so by the manager's own rule, at the end of its own wizard, and a
manager's tests run its wizards against a fixture and expect no finding.

### D9 — Activity, and who did it

The jobs of one wizard run carry the wizard's path and the name of what it sets up; Activity shows them
as one entry that opens to its steps, with who ran each. A step another administrator finished the
next day is in the same entry. Each change a step's verb makes reaches the Environment CMDB as a change
with its job and actor (ADR-055 D6), so nothing a wizard makes is taken for drift.

### D10 — What a wizard is not

| Not | Why |
|---|---|
| A script | no step runs anything but a manager's verb; a wizard cannot do what the buttons cannot |
| A second desired state | the answers are not kept; what was made is in the managers' own desired state and the CMDB |
| A way round the preview | every step previews; Run all stops when a preview shows more than was announced |
| The site console's Setup wizard | that one stays code (`setup.ts`): its steps read site records the Environment has no model for. Declaring it the same way is possible later and not needed now |

### D11 — Where it is documented

| What | Where | Published |
|---|---|---|
| `wizards`, answers, steps, `done`, secrets | the Stack manager template's README, beside operations and lists, with the example above in the template | in *Develop a Stack manager* |
| `module request`, the peer's route, `environmentMayRequest`, the request queue and its page | `src/foundation/foundation-manager/README.md`; the module template's README; the site console's user documentation | as today |
| Wizards in the console | the console's user documentation | as the console's |

## Consequences

- A set-up that took a runbook is a page with a checklist, resumable by anyone who may, with every
  step previewed and recorded.
- One flow can cross Stacks without any manager calling another: the console orders the steps.
- An Environment can get a machine from the site without a mail to its administrator, within what the
  site allows.
- New in the platform: `wizards` in the console's model reader, the wizard page and its menu entries;
  secret answers and fields; a foundation-manager verb, a peer route, a module field, a new
  manager on the mothership for the site's request queue (`itsm-manager`) and its Requests page; the template manager's example.
- A manager author has more to keep right: a `done` that does not match what the verb makes leaves a
  step unticked for ever. The manager's offline test runs each wizard against a fixture and expects
  every step ticked.

## Alternatives considered

| Alternative | Why not |
|---|---|
| **A wizard is one verb of the manager** that does everything | right where one manager can do it all (D4 says so); it cannot cross to another manager or to the site |
| **The manager runs the other managers' verbs itself** | a manager would need the rights of every manager it calls; ADR-054 keeps them apart, each with its own user and credential |
| **Wizard state kept on the server** | a second record to go stale; the site's wizard showed that deriving it is enough and resumes for free |
| **Wizards written as console code per manager** | a closed manager cannot add code to an open console; data keeps the console generic, as lists and operations did |
| **A section of ADR-055** | they share the match language and meet at the check and the fix, but one is about what is wrong and the other about making things; two documents, cross-referenced |

## Phases

| Phase | What | Done when |
|---|---|---|
| **W1** | `wizards` read from the model; the page with answers, pages, the checklist, `done`, `each`, `when`; menu entries; one manager's steps only | the template manager's example wizard sets up its objects in a fixture and resumes after a reload |
| **W2** | steps of another Stack's manager (`stack`); `makes` and reopening on an object; Activity's one entry; Run all | a wizard with foundation steps and its own makes a group, its people and its object, stopped halfway and finished by a second administrator |
| **W3** | secret answers and fields | a verb that reads a password from standard input is offered as a button, and Activity holds no value |
| **W4** | `module request`: the verb, the peer's route, the module field, the request queue and the site console's Requests page; `waits`; approval by itself for a proven site administrator | a wizard asks for a module, the site's administrator approves it on the Requests page, the step ticks; the same request by a site administrator installs at once, and one with a made-up name waits |
| **W5** | the check (with ADR-055 P1); a wizard as a finding's fix | a wizard that sets up something its manager's rule flags says so at its end |

## Open questions

| # | Question | Proposal |
|---|---|---|
| 1 | ~~**May an Environment ask the site for a module**~~ | **Decided (operator, 2026-11-29): yes, as a request in a queue at the site** (D7), small at first; approved by itself when the person asking is also a site administrator and the site has room |
| 1a | ~~**How the site knows the person asking is a site administrator**~~ | **Decided (operator, 2026-11-30): the gate's signed token**, passed on by the Environment Console and verified by the peer (D7); a name alone never approves anything |
| 1b | ~~**Where the queue is kept and shown**~~ | **Decided (operator, 2026-11-30): on the mothership, `tappaas-cicd`**, kept by a manager of its own, proposed as `itsm-manager` (D7); a Requests page in the site console |
| 1c | ~~**`itsm-manager`: the name, and how much of it now**~~ | **Decided (operator, 2026-11-30): that size** (D7): one kind of request, four verbs, records in `config/requests/`, a Requests page, the site's owner told in the digest; nothing more until a second kind of request is wanted |
| 2 | ~~**Steps across managers**~~ | **Decided (operator, 2026-11-30): the console orders them** (D4); no manager calls another |
| 3 | ~~**Where a wizard's answers live**~~ | **Decided (operator, 2026-11-30): read back from what was made**, a draft in the browser until the first step is applied (D3) |
| 4 | ~~**Secrets**~~ | **Decided (operator, 2026-11-30): on standard input, never kept, asked again on resume** (D6) |
| 5 | ~~**Run all**~~ | **Decided (operator, 2026-11-30): offered**, stopping when a preview shows more than was announced (D4) |
| 6 | ~~**The check at the end**~~ | **Decided (operator, 2026-11-30): it does not block**; what it finds is listed with its fix (D8) |
| 7 | **Many wizards** (D5): all in the menu, or the first three and "More…"? | **Three and "More…"** from the fifth on |
