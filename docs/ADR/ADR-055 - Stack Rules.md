# ADR-055 — Stack Rules: sanity, security and improvement rules for Stack managers

| | |
|---|---|
| **Status** | **Accepted** (operator, 2026-11-30; no question open). Not implemented |
| **Version** | 1.0 |
| **Date** | 2026-11-30 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | How a Stack manager (ADR-054) declares, evaluates and reports standing rules, and how their findings join the health system. Amends ADR-054 D13 (the Environment's sweep gains a rules step; the Environment CMDB gains conditions and a health writer), D7 (the Environment Console's Health page lists findings), D14 (the foundation peer takes a summary and sends notices) and the manager contract (a rules file beside `cmdb-model.json`, a finding shape for `drift --json`, change reports after a change). Amends ADR-040 D13 (a `findings` field on the root `object`). Builds on, and does not change: ADR-049 (one engine, rules as data, re-rate and quiet but never delete), ADR-041 (conditions with an owner and an age, acknowledgements, events per transition, one notice per root), ADR-040 D6 and D15 (a change links to its job; an observation with no change behind it is drift), ADR-039 (the wording is in the rule; what a mail carries), ADR-045 (decided items that come back), ADR-050 D12 (one finding per object and rule, hits and holds), ADR-007e (health is a lens). |
| **Changelog** | v1.0 (2026-11-30): **Accepted** by the operator as v0.9. Implementation starts with P0. · v0.9 (2026-11-30): **the operator's last answers; no question is open.** Impact stays simple: what depends on a finding, and one finding as another's cause (Q9). Rules run nightly, after each change, every hour from the CMDB, **and whenever a drift is detected** (Q10; D7). Findings in a change's preview are optional, expected where a manager has security rules about what its own verbs set (Q11). No score for now (Q12). An Environment may switch a security rule off or lower it, with a note (Q13). A new rule that would open findings on more than a quarter of its class's objects is held until accepted (Q14). · v0.8 (2026-11-30): the match language reads a relation's attributes (`related[].edge.attr`), for ADR-057's roles on a team membership. · v0.7 (2026-11-30): the operator's answer to question 6: an Environment's own mails may name the object. · v0.6 (2026-11-30): the operator's answers. An accepted exception whose object changes **stays and is marked changed since it was accepted**, until someone confirms or withdraws it; a rule may ask for the finding to reopen instead (D9, Q8). The third severity's word is `info` (Q3). · v0.5 (2026-11-29): the operator's answer to question 2: the cause is built on the CMDB's change rows and drift mark, and the managers report their own changes as changes. · v0.4 (2026-11-29): a rule's fix may open a wizard, and a wizard ends with a check by these rules (ADR-056 D5, D8). · v0.3 (2026-11-29): **the operator's first answers.** `env-health` writes the conditions (Q1). A third severity that is no condition, for hints (Q3). Kind and type as drafted, weaknesses as `vulnerability` and exposures as `threat` (Q4). The Environment's administrators are mailed; the site owner sees the summary (Q5). The site gets counts and rule titles, no object names (Q6, its half). The rules are a file of their own (Q7). Whether an exception comes back when its object changes stays open, with a third option now that a finding has a key (Q8). · v0.2 (2026-11-29): second pass, checked against the code. **The cause of a finding is built on what the CMDB engine already keeps**: reports of kind change with job, verb and actor, and the drift mark on an object whose observation changed with no change behind it (D6); the Stack managers report every run as an observation today, so their own changes are marked as drift, which P0 fixes. **The way up is the foundation-manager** and its peer, as ADR-054 D5 requires (D10, D11). The third severity is **`info`**, as ADR-050 D12 has it, because "notice" already means the mail (ADR-041). A finding's identity gains a **key** (D6); its sentence is rendered from the rule's template when it is read (D3). Causes gain `missing` and `changed`. Built-in rules for every manager (D7). What a bad rule or a wrong manager can break (*Soundness*). A worked example. What a mail may carry (D10, open question 6). · v0.1 (2026-11-29): first draft, from the operator's direction of 2026-11-29: one generic engine plus a rule set per manager, the site's health principles reused, drift named as a cause. The DevOps manager is the first and fullest user; its rule set is a document of its own, outside this repository. |

Every Stack manager checks something. Today each does it its own way: one has a dozen rules written
as code, two list what differs from their desired state as sentences, one checks nothing. Their
findings live for one sweep in a file, cannot be acknowledged or accepted, have no history, and say
nothing about why. The site has had all of that for its own health since ADR-041 and ADR-049. This
ADR gives the Stack managers the same: **one engine in the open-source platform, and per manager a
rule set as data**, evaluated in the manager's `check`, in the Environment's nightly sweep and after
every change, written as conditions to the Environment CMDB, shown on the Environment Console's
Health page, and told the way the site tells. A finding says what is wrong, what to do, and **what
caused it**: in particular when someone changed an object outside the manager's desired state.

## Context

### What the Stack managers do today

| Manager | Checks | Where the findings go |
|---|---|---|
| A manager with desired state (home, collaboration) | `drift --json`: one sentence per action its plan would take, and who is waiting | the sweep's file in `/var/lib/tappaas/env-console/sweep/`; the module page's "what its checks found" |
| A manager that reads and checks (the devops Stack's, the first paid one) | `check`: standing rules written in its code, each a name, a sentence and a function; settings switch rules off and set thresholds; "not decided" said when an application could not be read | the same file, as sweep items `{instance, item, actual, desired, rule, class, object, says}` |
| foundation-manager | none: the foundation keeps its desired state on the mothership | — |

What is missing in all of them, measured against the site's health:

- **No state.** A finding exists for one sweep. Nothing records since when, nothing says it went
  away, nothing can be acknowledged ("I know, I am on it") or accepted ("we live with this, because").
- **No severity or kind.** A token that leaked into a public repository and a repository with no
  second copy are the same line.
- **No cause.** "Repository X lacks its protections" does not say whether the manager never set them,
  someone removed them by hand last night, or the protection set itself changed.
- **No way up.** Nothing reaches a mail, a digest, or the site's health. The plan for the
  collaboration manager already asks for it ("sent through the site's alerting once ADR-039 reaches
  Environments"); this is that step.
- **No rule is data.** A threshold is a setting, but a rule's wording, severity and fix are code, so
  an Environment cannot re-rate one, and the console cannot offer the fix.

### What the engine underneath already does

Read in the code on 2026-11-29; the design below builds on it rather than beside it.

| Already there | Where | Used by the Stack managers today |
|---|---|---|
| A report is an **observation** or a **change**; a change carries `job`, `verb` and `actor`, and every attribute and relation row links to the change that wrote it (ADR-040 D6) | cmdb-controller `store.ts`; `lib/ts` `cmdb-reporter.ts`, `job.ts` | **No.** Every manager reports with no kind, so as an observation, also right after its own applied verb |
| The console's job runner gives every verb `TAPPAAS_JOB_ID` (its Activity id) and `TAPPAAS_ACTOR` (the signed-in user); `changeJob()` puts them on a change report | `ui/src/jobs.ts`, shared by both consoles | The Environment Console sets them; the managers do not pass them on |
| **The drift mark.** An observation that differs from the stored value with no change behind it writes `drift` on the object: `{since, source, attributes: {<field>: {was, now}}, desired}`. A change report clears it | `store.ts` (ADR-040 D6) | It is written in the Environment CMDB too, and nothing reads it. Because the managers never report a change, **their own changes are marked as drift** |
| The root `object` carries `conditions`, `acknowledgements`, `flapping` and `drift`, in an Environment CMDB as on the site (the root comes from the same file) | `metamodel/ci.json` | Nothing writes conditions in an Environment CMDB |
| An **assessment** report: names objects by id, neither revives nor expires them | `store.ts` | — |
| A token per manager names the reporter; a manager writes only its own classes | `server.ts` (environment mode) | Yes. Nothing stops a manager writing `conditions` on its own objects |
| Predicates: a literal, a list, `exists`, `glob`, `over` (an age), `gte`/`lte` | `lib/ts` `health-records.ts` | — |
| A notice with a key, its RESOLVED as a reply, another recipient (`--to`) | `scripts/site-notify.sh` | — |

### What the site's health system already decided

This ADR reuses these principles; it invents none of its own where one exists.

| Principle | Where on the site | What it becomes here |
|---|---|---|
| One engine, decisions as records; the engine is the same everywhere | ADR-049 D1 | one engine in `lib/ts`, rule sets as data per manager (D1, D3) |
| Health is a set of conditions per object, one per type, with `since`, an owner, and an age | ADR-041 D1 | findings become conditions on the Environment CMDB object they are about (D8) |
| One writer of conditions; others keep their own attribute | ADR-041 D2 | `env-health` is the one writer in an Environment CMDB (D1, D8) |
| Only the owner clears; a record re-rates, routes or quiets, never deletes | ADR-049 D2 | only the rule that raised a finding takes it back; settings re-rate or quiet, never drop (D9) |
| A judgement nobody confirmed becomes `unknown`, never `ok` | ADR-041 D1 | a rule that could not be decided leaves its findings to age (D7) |
| A change links to its job; an observation with no change behind it is drift | ADR-040 D6, D15 | the cause of a finding: what changed, when, by which job or by nobody known (D6) |
| Found and unmanaged; desired and missing | ADR-040 D15 | two of the causes (D6) |
| One finding per object and rule, with hits; repeats do not mail again | ADR-050 D12 | the finding's identity (D6); nothing is told twice (D10) |
| An acknowledgement is operator state with an author and an end | ADR-041 D4 | the same attribute, the same lifecycle (D9) |
| Maintenance windows silence what the outage accounts for, never a security critical | ADR-049 D14, ADR-050 D12 | the same (D10) |
| One notice per root cause, not one per symptom; criticals at once, the rest in a daily digest | ADR-041 D4, ADR-049 D5 `notify` | one notice per cause, folding a burst (D10) |
| The wording is the rule's; a template has placeholders and no code | ADR-039 D7 | message templates (D3) |
| What a mail carries is decided where the data is, and the site decides last | ADR-039 D7 | what a notice may name (D10) |
| A rule change is not a health change and takes effect at once; each run records the rule set's hash | ADR-049 D6, D11 | the same (D14) |
| A preview before every apply shows what a change does to health | ADR-049 D9, D10 | a change verb's preview lists the findings it would add or clear (D7) |
| An update never overwrites what the site changed | ADR-049 D7 | an Environment's rule settings survive manager updates (D14) |
| Contract scenarios catch "valid but wrong" | ADR-049 D11 | scenarios shipped with a rule set (D14) |
| Decided items are kept, and come back when what was decided changes | ADR-045 D1, D2 (`carried`) | an accepted exception comes back when its object changes (D9) |

What does **not** carry over: ADR-049's propagation, combination and root-cause derivation across
relations. A Stack's objects are not a dependency graph of failures in the same way (a token does not
"go down"), and the engine is not needed to say what depends on a finding: the relation is shown
instead (D6 `dependants`), and one finding may name another as its cause (`upstream`). Open
question 9 keeps the spread for later.

## Decision

### D1 — One engine, many rule sets, three places it runs

**The engine** is open source, in `lib/ts` (`src/foundation/tappaas-cicd/lib/ts/src/stack-rules.ts`
and beside it): the rule record's schema, the match language (D4, on `health-records.ts`'s
predicates), the message templates, the finding's shape (D6), the evaluation of rules that need only
the Environment CMDB, and the reading of settings and exceptions. Every Stack manager links it,
compiled ones included (it is in the binary like the rest of `lib/ts`).

**A rule set** belongs to one manager, ships with it, and is data: `stack-rules.json` in the manager's
stack folder beside `cmdb-model.json`, named by a new descriptor field `rules` (D13). A paid manager's
rules are data in its release like its model; the code that evaluates the rules that need a live
read stays in its binary.

**`env-health`** is a new command on `env-control`, part of the `env-control` module (open source):
the one writer of conditions in the Environment CMDB and the one place that tells. It is to an
Environment what `health-manager assess` and `emit` are to the site (ADR-041 D2): it gathers the
managers' findings, evaluates the rules the CMDB alone can decide, finds each finding's cause, applies
the Environment's settings, exceptions and acknowledgements, writes conditions, and emits one event
per transition. What it shares with health-manager (the acknowledgement lifecycle, notice keys and
retry, flapping, the digest's shape) moves into `lib/ts` and is used by both; it is not written twice.

| Runs where | Who runs it | Writes |
|---|---|---|
| A manager's `check` | an administrator, from the CLI or the console's button | nothing; prints every finding, marked with its state |
| The sweep: `report --discover`, `drift --json`, then `env-health assess` | `env-stack-sweep`, nightly at 01:30 and after each delivery (ADR-054 D13) | conditions and findings in the Environment CMDB; events; notices |
| After a change: the manager's change report, then `env-health assess --objects …` | the console's job runner, after every applied job | the same, for the objects the job touched |
| Every hour: `env-health assess --cmdb-only` | a timer on `env-control` | the same, for the rules the CMDB alone decides |
| When a drift is detected: `env-health assess --objects …` | `env-health`, following the Environment CMDB's change stream | the same, for the objects an observation just marked as drifted |

### D2 — Words

| Word | Meaning |
|---|---|
| **rule** | a declared check: what it reads, when it fires, how bad it is, what it says, what fixes it |
| **finding** | one rule's verdict on one object (and, where a rule can find several things on one object, one key): open, or gone |
| **condition** | ADR-041's: one per object and type, the worst of the object's open findings of that type |
| **cause** | what made the finding true, as far as it is known: a change outside the manager, the desired state, time, another object (D6) |
| **acknowledgement** | "I know, I am on it": the finding stays open, is not told again, and ends when the finding goes or at its date |
| **accepted exception** | "we live with this, because …": the finding is shown as accepted and counts for nothing, until its date, or until its object changes |
| **rule setting** | an Environment's change to a rule: on or off, severity, parameters, how it is told |
| **not decided** | a rule that could not be evaluated on this run, with the reason (an application unreachable, a read the application does not offer) |
| **notice** | ADR-041's: one mail when something that is told at once opens, one when it goes |

### D3 — The rule record

One envelope for every rule, in the spirit of ADR-049 D3. This one is decided from the CMDB alone:

```json
{ "id": "foundation.admins-single-person",
  "kind": "sanity",
  "type": "upkeep",
  "on": "foundation.role",
  "title": "one administrator",
  "says": "{object.label} has one member, {related.member-of.names}: if they are away, nobody can administer this environment.",
  "why": "An administrators group with one person has no stand-in.",
  "severity": "warning",
  "evaluate": "cmdb",
  "match": { "object": { "name": { "glob": "*-admins" } },
             "related": [ { "relation": "member-of", "walk": "inbound", "count": { "lte": 1 } } ] },
  "evidence": ["related.member-of"],
  "causes": ["elsewhere", "changed"],
  "fix": [ { "operation": "user groups", "label": "Add a second administrator" },
           { "decision": "One person administers this environment." } ],
  "notify": "digest",
  "since": "0.5.0" }
```

And one a manager decides itself, from a live read (the classes are illustrative):

```json
{ "id": "example.share-link-without-end",
  "kind": "security",
  "type": "vulnerability",
  "on": "example.space",
  "title": "public link with no end date",
  "says": "{value.count} public links into {object.label} never end: {value.paths}. Anyone who has one can read it for good.",
  "severity": "warning",
  "evaluate": "manager",
  "keyed": true,
  "evidence": ["value.links"],
  "causes": ["unmanaged", "changed"],
  "fix": [ { "operation": "shares revoke", "values": { "@id": "{value.id}" } },
           { "decision": "These links are meant to stay." } ] }
```

| Field | Meaning |
|---|---|
| `id` | `<stack>.<name>`, stable for the rule's life, never reused. The prefix is the manager's Stack; an Environment's own rules start with `env.` (D14) |
| `kind` | `sanity`, `security` or `improvement` (D5) |
| `type` | the condition type a finding raises: one of ADR-041's (D5) |
| `on` | the class of the object a finding is about: a class of the manager's own model, or a stub it declares (a module, a person) |
| `title`, `says`, `why` | the rule in a few words; the sentence about this object; the rule as an administrator reads it. `says` is a template (below) |
| `severity` | `critical`, `warning` or `info` (D5); or `levels`, steps that pick one by what was found |
| `params` | named parameters with a default and a sentence each (`"warnDays": {"default": 30, "about": "Days before the end to warn"}`); used as `{params.warnDays}` in a match or a template, and read by the manager for a `manager` rule |
| `evaluate` | `cmdb`: the engine decides it from the Environment CMDB with `match` (D4). `manager`: the manager decides it in its own code, from a live read, and reports findings with this id |
| `match` | for `cmdb` rules: D4 |
| `keyed` | `true` when one object can have several findings of this rule; each then carries a `key` (D6) |
| `evidence` | what the finding is judged on: attributes and relations of the object, or values the manager passes. Its hash is the finding's evidence fingerprint, which brings back an accepted exception when it changes (D9), and its fields are where the engine looks for a change (D6) |
| `causes` | which causes this rule can name (D6) |
| `for` | optional: how long a finding must stand before it is a condition (`"24h"`). For what flickers (a copy that fails once) |
| `judgesManagedElsewhere` | optional: `true` for a rule that should speak also about an object another system owns (D9) |
| `fix` | what to do, in order of preference (below) |
| `notify` | `at-once`, `digest` or `none` (D10); default by severity |
| `enabled` | `false` ships a rule that does nothing until an Environment turns it on |
| `since`, `replaces` | the manager version that brought it; the rule ids it replaces (D14) |

**Severity steps.** A rule whose gravity depends on what it found gives `levels` instead of
`severity`: each a severity and a match over the object or the finding's values; the most severe that
holds wins, and a finding that matches none is not raised.

```json
"levels": [ { "severity": "warning",  "when": { "attr": { "ends": { "within": "{params.warnDays}d" } } } },
            { "severity": "critical", "when": { "attr": { "ends": { "within": "{params.criticalDays}d" } } } } ]
```

A `manager` rule reports the severity it found, and the engine refuses one the rule does not declare.

**Templates** are ADR-039 D7's kind: `{placeholder}` and nothing else, no conditions, no code.
Placeholders: `{object.label}`, `{object.name}`, `{attr.<field>}`, `{related.<relation>.count}`,
`{related.<relation>.names}` (up to five, then "and 3 more"), `{params.<name>}`, `{since}`, and
`{value.<name>}` for what a `manager` rule passes. A manager passes values, not prose: a count, a
date, a list, or a short phrase already worded where a template cannot word it (a list joined with
"and"). **The sentence is rendered when it is read**, from the rule's template and the finding's
stored values, so "ends in 13 days" is right tomorrow too, a reworded rule rewords its open findings,
and a manager cannot put its own text in front of an administrator. The wording follows the console's
rules: what is wrong and what to do, in plain words; no ADR, issue or rule id in what a person reads.

**Fixes.** Each entry is one of:

| Fix | Meaning | In the console |
|---|---|---|
| `{"operation": "<verb>", "values": {…}}` | an operation of the manager's model (`operations[]`), its form filled from the object and the finding's values | the operation's button, on the finding |
| `{"reconcile": true}` | put the object back as the desired state says (causes `drift`, `missing`) | "Put it back" |
| `{"adopt": true}` | make what is there the desired state (causes `drift`, `unmanaged`) | "Keep the change" |
| `{"module": "<catalog name>", "field": "<field>", "value": …}` | a module's field, set with `module-manager modify` by the site's administrator (ADR-054 D1: what a module declares is the site's) | the field, its value and the command, under "Ask the site's administrator"; a guided step where the Environment may change that field |
| `{"elsewhere": "<stack>", "operation": "<verb>"}` | an operation of another Stack's manager (a person who left is removed through the foundation-manager) | that manager's button, where it is installed |
| `{"wizard": "<path>", "answers": {…}}` | a wizard of the manager's (ADR-056), opened with these answers filled in, for a fix of several steps | the wizard's button |
| `{"decision": "<sentence>"}` | a person's decision; nothing to run | "Accept" (an exception, D9), with the sentence as the suggested reason |

Every finding can also be acknowledged and accepted; those are not listed in `fix`.

### D4 — The match language for rules the CMDB can decide

A `cmdb` rule is evaluated by the engine over the Environment CMDB as it was last reported: no
application is read, so it is cheap, can run every hour (D7), and works when the manager is broken. It
selects the objects of class `on` for which `match` holds.

| Part | Fields | Holds when |
|---|---|---|
| `object` | `attr: {field: predicate}`, `name`, `managedBy` | the object's attributes match |
| `related` | a list; each `relation` (a type or a list), `walk: "outbound" \| "inbound"`, `to: {class, attr}`, `edge: {attr}` (the relation's own attributes, as ADR-049's edge selector: the roles on a membership), `count: {eq \| gte \| lte}` (default `{gte: 1}`), `via` (one further step, for "the people in the teams that may write it") | the number of related objects that match `to` is in the count |
| `not` | a match | the match does not hold |
| `any`, `all` | lists of matches | one, or every, holds |

**Predicates** are `health-records.ts`'s (a literal, a list for "one of", `exists`, `glob`, `gte`/`lte`,
`over` for an age), plus:

| Predicate | Holds when |
|---|---|
| `{"within": "30d"}` | a date between now and now plus the period |
| `{"past": true}` | a date before now |
| `{"empty": true}` | a list or text with nothing in it |
| `{"contains": v}` | a list that holds the value (or one of a list) |
| `{"param": "<name>"}` | the value of a parameter (a list parameter is "one of"; a pattern list is matched as globs) |

**Why this language may negate where ADR-049's may not.** ADR-049 forbids negation so that
"which record is more specific" is decidable and the spread is a monotone fixpoint. Neither applies
here: a rule does not compete with other rules for one outcome (each rule raises its own findings),
and it reads only what was reported, never what the engine derived. So `not` and `count: {eq: 0}`
("a secret no pipeline uses", "a group nobody is in") are allowed.

**What a `cmdb` rule cannot say** is what needs a live read or code: what a file refers to, whether an
address answers from outside, a comparison of two lists by pattern. Those are `manager` rules. A rule
is written as `cmdb` where it can be: then an Environment can read exactly what it checks, the hourly
pass sees it, and the manager's report must carry the fields it reads, which makes the object's page
say the same thing the rule does.

### D5 — Kinds, severities and condition types

**Three kinds**, which say *why* a rule exists and who acts on it first:

| Kind | Asks | Default type | Default severity |
|---|---|---|---|
| **sanity** | does the setup do what it should: is it what was decided, does it work, will it keep working | `drift` when the object differs from the desired state; `operational` when something fails (a copy, a scheduled run); `upkeep` when something waits on a person (an end date coming) | `warning` |
| **security** | could it be misused, or is something exposed | `vulnerability` for a weakness (a secret a writer can read, a token with no end); `threat` for an exposure that holds now (private content readable by the public) | `warning`; `critical` for an exposure |
| **improvement** | could it be better: a hint for whoever leads the team | `upkeep`, or `backup` for a missing copy | `info` |

**Three severities.** `critical` and `warning` are ADR-041's statuses and become conditions.
**`info`** is ADR-050 D12's lowest level, with the same meaning here: **no condition**. An `info`
finding is stored, listed on its object, on the Health page under Suggestions, and in `check`, but
colours nothing, never counts in "need a look", is never mailed, and is in the digest only when an
Environment says so. That keeps the site's statuses as they are (ADR-041 D1) and keeps hints from
turning the Environment yellow, which is what the CVE scores did to the Health page before they were
set apart.

**The type** is the rule's `type`, one of ADR-041's: `operational`, `drift`, `capacity`, `backup`,
`upkeep`, `vulnerability`, `threat`. `impact` and `performance` are never a rule's type. A security
finding's `vulnerability` is not a CVE score: its `reason` is the rule id, never `cve-*`, and the
Health page lists the two apart (D12).

### D6 — The finding, and how it names its cause

What a manager reports for a `manager` rule, and what the engine produces for a `cmdb` rule:

```json
{ "rule": "example.token-expiring",
  "object": { "class": "example.token", "name": "ci-release" },
  "key": null,
  "severity": "warning",
  "values": { "ends": "2026-12-12" },
  "actual": "ends 2026-12-12",
  "desired": "an end at least 30 days away" }
```

`env-health` adds what it knows and stores: `since`, `lastChecked`, `hits`, the evidence fingerprint,
the cause, the `dependants`, and its state (open, acknowledged, accepted, quiet, in maintenance).

- **Identity** is `(rule, object)`, or `(rule, object, key)` for a `keyed` rule: a secret an
  organisation shares is one object readable in several repositories, and each of those is a finding of
  its own, keyed by the repository. Acknowledgements, exceptions and `since` hang on the identity.
- **`actual` and `desired`** stay, so the sweep's existing items are a subset of this shape (D13).
- **`dependants`** are filled by the engine from relations the rule names (`"dependants": ["used-by"]`):
  what stops working or is exposed with this object. "What breaks if this token ends" is a line in the
  finding, not a second finding.
- **A desired object that is not there** has no object to hang on. Its finding is placed on the object
  the rule names with `missingOn` (its organisation, its module), keyed by the missing object's name.

**The cause.** One of:

| `kind` | It means | From | What the console says |
|---|---|---|---|
| `drift` | the object was as the desired state says, and an observation found it changed with no change behind it | the store's drift mark on a field in the rule's `evidence`, and the manager's drift item | "Changed outside the manager between 28 Nov 01:30 and 29 Nov 01:30. It was *protected, only release-team may push*; the desired state says the same, set by lars on 12 Nov." Fixes: Put it back, Keep the change |
| `desired` | the desired state itself asks for what the rule flags, or was changed and is not applied yet | the last change row whose verb wrote that part of the desired state | "This is how it was set up, by lars on 12 Nov." Fix: change the desired state |
| `unmanaged` | the object is there and no desired state declares it (found, not wanted: ADR-040 D15) | the manager's drift item; the object's `created` | "Made outside the manager; first seen on 3 Nov." Fixes: Keep it (adopt), remove it |
| `missing` | the desired state declares it and it is not there (ADR-040 D15) | the manager's drift item; the object's `ended` | "It was removed outside the manager between … and …" Fix: Put it back |
| `changed` | no desired state covers it, but the object passed this rule on an earlier report and changed since (a manager that only reads and checks) | the store's drift mark, or the history of the `evidence` fields | "It was *private* until a change between 28 Nov 01:30 and 29 Nov 01:30." |
| `time` | nothing changed; time passed (an end date, an age, an interval) | the rule | nothing more than the sentence |
| `elsewhere` | another system or another Stack's object is the reason | a relation to that object, and its history | "Their account was ended in the foundation on 20 Nov." |
| `upstream` | another open finding explains this one (a protection removed makes a secret readable; a token past its end makes a copy fail) | the manager names it, or the rule declares `upstreamOf` | "Because: *release-tags is no longer protected*". Told with its cause, not apart (D10) |
| `unknown` | none of the above can be shown | — | nothing |

**How the cause is found**, by `env-health`, the same way for every manager:

1. **The manager's own changes are changes.** After an applied verb a manager reports with
   `kind: "change"` and the console's job and actor (`changeJob()`, as the site's managers do). The
   store then links every row it wrote to that change and clears the drift mark. *This is new for the
   Stack managers and is part of P0: today they report an observation after their own change, and the
   store marks it as drift.*
2. **The sweep reports observations.** `report --discover` is an observation. A field that differs
   from what is stored, with no change behind it, gets the store's drift mark: which field, what it
   was, what it is, since when.
3. **A finding whose `evidence` holds a marked field has a change as its cause.** With a desired state
   that covers the field: `drift`. Without: `changed`. The mark's `was` and `now` are the message's
   "it was … it is …".
4. **When** is always known, as an interval: the last report that still had the old value and the
   first that had the new (the attribute rows' validity, ADR-040 D6). After a change job the two are
   minutes apart; between nightly sweeps a day apart. The console says the interval, never a single
   moment it does not know.
5. **Who** is known in three cases, and said only then:
   - *a job*: the change row's actor and job, with a link to the Activity entry. Then it is not drift;
   - *the application records it*: the manager reads the application's own record of the change (an
     audit entry, an activity feed) inside the interval and passes `changedBy`, as the application
     names the account; `env-health` adds the person when the account is held by one;
   - *another system owns the object*: the owner named by `managedBy`.

   Otherwise the finding says "by whom is not recorded". Never a guess, and never "the last person
   who signed in".
6. **What the desired state says** is the desired value and who set it: the actor, time and job of the
   last change row whose verb wrote that part of the desired state. A manager's verbs that write only
   the desired state (`adopt`, a settings verb) report a change too, so this is there.

A rule says in `causes` which causes it can name. A `manager` rule may pass a cause it knows better
(`upstream`, `elsewhere`, `changedBy`); otherwise the engine finds it as above.

**Drift and rules together give one finding, not two.** A manager with desired state has the built-in
rule `<stack>.drift` (D7): each action its plan would take is a finding. When another rule's finding is
about the same object and its `evidence` holds the drifted field (a protection removed by hand is both
a difference from the desired state and a security weakness), the drift item is folded into that
finding: the rule's finding stands, with the drift as its cause, because it says why the difference
matters.

### D7 — When rules are evaluated, and the rules every manager has

| Moment | What runs | Rules | Effect |
|---|---|---|---|
| **The nightly sweep** (01:30, ADR-054 D13) | per manager `report --discover`, then `drift --json`; then `env-health assess` | every rule | conditions written, transitions emitted, notices queued |
| **After an applied change** | the manager's change report for what the job touched, then `env-health assess --objects <ids>` | the rules `on` those objects' classes, the `cmdb` rules that read their relations, and the manager's rules for them (`drift --json --objects`, where it offers it) | a fix clears its finding at once; a change that opened a weakness shows at once |
| **A change's preview** | the manager evaluates its rules on the state the plan would leave | the rules about the objects the plan touches | the preview lists "this change would add: …" and "would clear: …" before Apply (D13) |
| **Every hour** | `env-health assess --cmdb-only` | `cmdb` rules only, from what is stored | a date crossing a step (an end date now within 7 days) is seen the same hour, not the next night |
| **When a drift is detected** (operator, 2026-11-30) | `env-health` follows the Environment CMDB's change stream; an observation that leaves a drift mark (D6) starts `env-health assess --objects` for the objects it marked | the rules `on` those objects' classes and the `cmdb` rules that read their relations | whoever's report found the change, and whenever: a finding whose cause is that drift is there within the minute, not at the next sweep |
| **On demand** | the manager's `check`; the console's "Check now" | every rule of that manager | `check` prints; "Check now" runs the sweep's three steps for that manager |

**Built-in rules**, which every manager has without declaring them:

| Rule | Kind · type · severity | Fires when |
|---|---|---|
| `<stack>.drift` | sanity · `drift` · warning | the manager's plan would change something: an object differs from the desired state (causes `drift`, `desired`, `unmanaged`, `missing`) |
| `<stack>.not-read` | sanity · `operational` · warning, for two runs | the manager could not read an application it manages (it holds no credential, the application did not answer); on that application's module |
| `<stack>.report-failed` | sanity · `operational` · warning | the manager's `report` or `drift` failed in the sweep; on the manager's module |

**A rule that cannot be decided** on a run is reported as `notDecided` with its reason, per rule and,
where it applies, per object. Its open findings are not cleared: they keep their status, with
"not checked since …", and become `unknown` when their owner has not confirmed them for 49 hours (a
`manager` rule, as ADR-041 D1 has it for the nightly sweep) or 3 hours (a `cmdb` rule). The Health
page shows, per manager, which rules were not checked and why. A sweep where an application could not
be read is a failed sweep, not a clean one.

**Only the rule that raised a finding takes it back.** A finding goes when its rule, having decided,
no longer finds it; when its object is retired from the CMDB (closed without a mail, as ADR-050 D12);
or when its rule leaves the rule set (D14). Nothing else ends it: not a setting, not an
acknowledgement, not an exception.

### D8 — Findings in the Environment CMDB

- **`findings`** is a new field on the root `object` (ADR-040 D13; volatile, like `conditions`): every
  finding of the object, of every severity and state, in D6's shape with what `env-health` added.
- **`conditions`** follow from it, in ADR-041's shape: one per type, its `status` the worst of the
  object's open `warning` and `critical` findings of that type that are not accepted or quiet,
  `owner` the rule's manager, `reason` the worst finding's rule id, `since` when that status began,
  `acknowledged` and maintenance as on the site. An `info` finding raises no condition.
- **`env-health` is the one writer** of `findings`, `conditions`, `acknowledgements` and `flapping` in
  the Environment CMDB, with assessment reports. cmdb-controller's environment mode gains a health
  token that may write those four attributes on any class and nothing else; a manager's token is
  refused them, as it is refused another manager's classes.
- **A finding about another Stack's object** (a module, a person) is placed on that object as the
  Environment CMDB holds it, a stub or placeholder included (ADR-054 D13), with the rule's manager as
  owner. A module's conditions from the site (through the peer) and from the Stacks are then on one
  object, by different owners.
- **History is the attribute's history**, so "what was wrong last Tuesday" is a query, as on the site.
- **Events.** One per transition (opened, severity changed, gone, acknowledged, accepted, exception
  lapsed), a structured journal line with identifier `tappaas-env-health`, in ADR-041 D4's fields
  plus `rule`, `ruleKind` and `cause`. `env-control` ships its journal where the site has logging
  (`logging:logs`), so the lines reach the site's Loki; nothing depends on that.

### D9 — Rule settings, accepted exceptions, acknowledgements, managed elsewhere

| | Scope | Needs | Ends | The finding is |
|---|---|---|---|---|
| **Rule setting** | one rule, the whole Environment | a note | when changed back | re-rated (severity), told differently (`notify`), checked with other parameters, or not checked (off) |
| **Quiet** (a rule setting) | one rule on objects it names by pattern | a reason | when changed back | stored, shown greyed with the setting that quieted it, not a condition (ADR-049 D2.3's limits: it names objects, never a whole kind) |
| **Accepted exception** | one finding: a rule on one object (and key), or on a pattern of objects | a reason; who (the console's signed-in user or the CLI user); optionally until a date | at its date; when withdrawn; it is marked for another look when the object's evidence changes or the rule's release changes what it checks | shown, marked accepted with its reason and who, and counts for nothing: not a condition, not told |
| **Acknowledgement** | one finding, or every finding of a condition | who; optionally until; a note | when the finding goes; at its date | still a condition, not counted in "need a look", not told again |

- **An exception is looked at again when its object changes** (decided, operator, 2026-11-30). It
  stores the finding's evidence fingerprint. If the object later differs in what the rule reads (five
  accounts listed to visitors have become fifty), the exception **stays**, and is marked *changed
  since it was accepted*: it moves to the top of Accepted on the Health page, saying what it was and
  what it is, and is listed once in the digest. Whoever accepted it, or another administrator,
  confirms it (the new state is then what is accepted) or withdraws it (the finding is open again).
  A decision is never undone behind the person who made it, and a change is never silent. This is
  ADR-045's `carried` applied to a decision.
  - **A finding's key carries the dangerous cases** (D6): "this service account owns organisation A"
    and "… owns B" are two findings, and accepting the first never covers the second.
  - **A rule may ask for more**: with `reopenOnChange: true` the exception lapses and the finding is
    open again, for a rule where growing is the danger itself.
  - An exception by pattern keeps a fingerprint per object it has covered.
- **An exception is not a quiet.** Quiet is for what is not worth hearing about at all; an exception
  is a recorded decision with a name on it, shown wherever the finding is shown, and reported to the
  site as a count (D11).
- **Security rules** may be switched off, lowered or quieted like any other, with a note; the change
  is listed on the Health page under *Rules changed here* and goes up to the site by rule title (D11).
- **Managed elsewhere** (an object another system owns, which the manager shows and never changes): a
  manager marks such objects with `managedBy`. The engine raises no finding on them unless the rule
  says `judgesManagedElsewhere: true` (an end date coming is worth knowing whoever owns the token);
  then the finding names the owner and offers no fix but a decision.
- **Where it is kept.** On `env-control`, owned by `env-health`: `~tappaas/config/env-health/settings.json`
  (rule settings, per rule id, each with who, when and the note) and `exceptions.json` (rule, object or
  pattern, key, reason, by, at, until, fingerprints). Acknowledgements are the object's
  `acknowledgements` attribute, as on the site. Managers read the settings (parameters, on or off)
  through the engine in `lib/ts`; the files are readable by the managers' users and written only by
  `env-health`'s verbs (ADR-007f: verbs, never a hand edit). Every write is a change report, so the
  history says who accepted what.

**Verbs**, each a preview and an apply, run from the console as jobs:

| Verb | Does |
|---|---|
| `env-health rules list [--stack S] [--kind K]` · `rules show <id>` | the rules installed, with kind, severity, settings, findings open now, not decided |
| `env-health rules set <id> [--off \| --on] [--severity S] [--param k=v] [--notify N] --note …` | a rule setting; the preview lists the findings that would open, close or change |
| `env-health rules quiet <id> --objects <pattern> --reason …` · `rules reset <id>` | quiet; back to as released |
| `env-health accept <rule> <object\|pattern> [--key K] --reason … [--until D]` · `unaccept …` | an accepted exception |
| `env-health ack <object> [--rule R \| --type T] [--until D] --note …` · `unack …` | an acknowledgement |
| `env-health show <object>` · `list [--stack S] [--kind K] [--severity S] [--state open\|accepted\|acknowledged\|info]` · `explain <object> [--rule R]` | the findings; for one, how it was decided: the fields read, the match, the cause and where it came from |
| `env-health assess [--objects …] [--cmdb-only]` · `rules check` · `rules simulate --with <file>` | D7; D14; what a rule file or setting would find on the CMDB as it is, writing nothing |

### D10 — Telling: deduplication, folding, notices, quiet periods

- **One finding per identity.** A finding seen again on the next run is the same finding:
  `lastChecked` moves, `hits` counts the runs it was seen on, `since` stays. Nothing is told twice.
- **One notice per cause, not per object.** A burst of findings with one cause is told once. Findings
  are folded when their causes name the same thing: the same change (one drift mark's interval and
  source touching many objects, one desired-state job), the same upstream finding, or the same
  other-Stack object. The notice names the cause and counts the rest ("40 repositories lost their
  branch protections between 28 Nov 01:30 and 29 Nov 01:30"). This is ADR-041's principle: a cause is
  told, its consequences are counted with it. An `upstream` finding is never told on its own while
  its cause is open.
- **How each is told** is the rule's `notify`, which an Environment may change (D9):

  | Default | When |
  |---|---|
  | `at-once` | a `critical` finding: one notice when it opens, one when it goes, saying why (gone, accepted, acknowledged, object retired, rule changed) |
  | `digest` | a `warning`: in the Environment's daily digest while it is open; a new one marked new |
  | `none` | an `info` finding: listed, never told |

- **No repeats.** An open critical is not mailed again; the digest lists it every day with how long it
  has been open, and one open for more than a week heads the digest. No digest on a quiet day.
- **Quiet periods are maintenance windows and change jobs.**
  - While an applied job of a manager runs, and until the `assess` that follows it, the objects it
    touches are in maintenance for that manager's rules: their transitions are recorded, not told.
  - A site maintenance window that covers a Stack's module (the module is being updated) reaches the
    Environment as it does today: the module's condition from the peer says `maintenance`. While it
    does, "could not read that module" is a reason for not decided, not a failure, and the findings on
    that module's objects are in maintenance.
  - **A security critical is told in a window anyway** (ADR-050 D12), unless its rule says it is
    expected in one.
- **`for`.** A rule with `for` raises its condition only once the finding has stood that long; a copy
  that failed once and worked the next hour is never told.
- **Flapping** is ADR-041 D4's rule over the finding's transitions, kept by `env-health`: a finding
  that keeps coming and going is held at its worse state and told once as flapping.
- **A rule change is not a health change** (ADR-049 D6). An `assess` whose rule-set hash differs from
  the last one marks the transitions it causes `cause: rules`; they are listed under their own heading
  in the digest, and a notice it opens or closes says "rules changed".
- **How a notice leaves.** `env-control` has no mailer and gets none, and nothing on it calls the
  mothership but the foundation-manager (ADR-054 D5). So `env-health` hands each notice and the digest
  to a new foundation-manager verb, `foundation-manager notice send`, which calls its peer
  (`POST /api/v1/notices`). The peer sends it with the site's `site-notify.sh` (`--to`, `--key`, and
  `--resolve` for the RESOLVED) to the members of the Environment's administrators group, whose
  addresses it already has. A notice the peer did not take is tried again on the next run, as emit
  does.
- **What a notice names.** A mail leaves the site through a mail provider (ADR-039 D7's concern). A
  notice carries the Environment, the rule's title, the object's label, the rendered sentence, the
  cause line and a link to the Health page. It never carries `actual` values, and an Environment may
  set `notices.names: false` to send titles and counts only (decided, operator, 2026-11-30: the
  Environment's mails may name the object).

### D11 — What the site sees

The Environment's findings are about the Environment's objects, which are the Environment owner's
business (ADR-054 D4: isolation is between Environments). The site sees **a summary**, not the
objects:

- After each `assess`, `env-health` gives `foundation-manager health report` a summary, which sends it
  to the peer (`PUT /api/v1/stack-health`): per Stack manager, the counts of open findings by kind,
  type and severity, the counts acknowledged and accepted, the titles of the rules with open
  criticals, the rules not decided, and the rules the Environment switched off, lowered or quieted. No
  object names, no sentences.
- The site's `health-manager assess` takes it as a source, `stack` (ADR-049 D3), and places a
  condition per type on the Stack manager's module in the site CMDB (where it has no object of its
  own, on that Environment's `env-control`): the worst of the summary, reason `stack-rules`, message
  "the devops Stack in tappaas: 1 security finding critical, 3 warnings". The owner is `stack`, so an
  Environment that stops reporting ages to `unknown` like any source (ADR-041 D1).
- ADR-049's `classify` and `notify` records then decide what the site does with it. Shipped: a
  summary is a warning on its module and goes to the site's digest; a site that wants a Stack's
  critical mailed to its owner writes one `notify` record, and one that hosts customers' Environments
  quiets it.
- The site console's Health view shows the summary on the manager's module; the Environment Console
  shows the findings.

### D12 — The Environment Console

**The Health page** (ADR-054 D7; the console plan's section 10) gains the Stacks' findings:

- **The sentence** counts them with the modules: "3 things need a look: 1 security finding critical,
  2 warnings. 4 suggestions." Suggestions are counted apart, as vulnerability scores are now.
- **Per Stack, worst first**, each open finding: the object (opening its page in the list that holds
  its class), the sentence, since when, its cause line (D6), what depends on it, and its fixes as
  buttons, the operation's form filled in; then Acknowledge and Accept. A folded group is one row that
  opens. A finding whose cause is `upstream` sits under its cause.
- **The kind filter** that exists (by condition type) gains the three kinds, sanity, security and
  improvement. A security finding of type `vulnerability` is listed under security, never with the CVE
  scores, which stay in Known vulnerabilities.
- **Accepted** (collapsed): each with its reason, who and until, and "changed since" when it lapsed.
  **Suggestions** (collapsed): the `info` findings. **Not checked**: per manager, the rules not decided
  and why. **Rules changed here**: the Environment's rule settings, security ones first.

**An object's view** in a list shows its open findings and suggestions above its operations, with the
same buttons, and its history shows the changes with their job, or "outside the manager".

**A Rules page** per Stack, under Health: the rules as sentences, by kind, with severity, settings,
how many findings each has now, and the rules not checked. A setting is changed through a form with a
preview (`rules simulate`): the findings that would open, close or change.

**A module's page** ("what its checks found") reads the same findings, for the objects that are
`part-of` that module, in place of the sweep's file.

### D13 — What the manager contract gains

| Part | Today (ADR-054) | Gains |
|---|---|---|
| Descriptor | `cmdbModel` | `rules`: the rules file's name in the stack folder, `stack-rules.json`; versioned with the manager; its top-level `schema` number says which rule format it is |
| The report after an applied verb | an observation | **a change**: `kind: "change"` with the console's job and actor (`changeJob()`), for a verb that changed an application and for one that changed only the desired state |
| `drift --json` | `{component, drift: [items]}` | `{component, version: 2, findings: [...], notDecided: [{rule, object?, why}], unreached: [...], drift: [items]}`: findings in D6's shape for every `manager` rule and for each plan action; `drift` is kept, so an older console still reads it. `--objects` limits it to some objects, where the manager can |
| `check --json` | free shape | the same document; `check` without `--json` prints the findings with their state (open, accepted, acknowledged), read from `env-health` |
| A change verb's preview `--json` | the plan | optional `findings: {add: [...], clear: [...]}` from the manager's rules over the planned state; the console shows it in the preview |
| Settings | the manager's own | parameters and on or off for its rules come from the Environment's rule settings, read through `lib/ts` |

A manager that declares no rules file has the built-in rules, from its drift items. So every installed
manager has findings with state, cause, acknowledgement and exception from the day this ships, with
no more than the version 2 output and the change report.

**Versions.** `env-health` reads every rule `schema` and output `version` it knows. A rules file with
a newer schema than it knows is left out and named, as a model that does not fit is (ADR-054 D13); an
output with no `version` is version 1: its items are findings of `<stack>.drift` with cause `unknown`.

### D14 — Lifecycle of a rule set

- **A rule set ships with its manager** and changes with the manager's version. `env-health` reads
  the rules files of the managers in the stack folder, as the CMDB reads their models, and reloads
  when the folder changes. A paid manager's rules arrive in its signed release (ADR-033, ADR-054 D8).
- **An Environment's settings survive an update**, per rule id. When a release changes the default of
  a field the Environment has set (the severity, a parameter), the setting stays and is marked
  *release changed*, shown on the Rules page until someone looks: ADR-049 D7's per-rule merge, simpler,
  because a setting is a few fields and not a whole record.
- **A rule that leaves** the set closes its findings with reason "rule removed", without a recovery
  notice; its settings and exceptions are kept for 90 days in case it comes back, then dropped. A rule
  that `replaces` another takes over its settings, exceptions, acknowledgements and open findings.
- **A manager that is removed** takes its rules with it; its objects are retired (ADR-054 D13), and
  their findings close without a mail.
- **An Environment's own rules** (`env.`, the last phase) are `cmdb` rules only, written through a form
  on the Rules page with a preview, kept in `settings.json`, checked like any other.
- **`env-health rules check`** runs on every load and in each manager's CI: the schema; that `on`,
  every attribute and relation named, and `evidence` exist in the installed models; that every
  template placeholder resolves; that every `fix.operation` is an operation of the manager's model;
  that a quiet names objects; that `levels` cover what `severity` would. At run time, a `manager`
  finding that names an undeclared rule, an undeclared severity or an object of another manager's
  class is dropped and listed as that manager's problem.
- **Contract scenarios**, as ADR-049 D11: a manager ships small fixtures (objects and relations, and
  the findings that must come out) for its `cmdb` rules, run in its CI and by `rules check`; and for
  its `manager` rules a faulty fixture per rule in its own offline test.
- **The rule-set hash** (SHA-256 over the active rules and settings in canonical form) is stored with
  each `assess` run and carried by each notice.

### D15 — What is not a rule here

| Stays where it is | Why |
|---|---|
| CVEs, their scores and VEX decisions | ADR-045, ADR-047: the one authority on vulnerable packages, the site operator's to triage |
| Threats found in logs (sign-in bursts, exploit attempts) | ADR-050: the SIEM, on the site |
| The health of the modules themselves (up, backed up, full) | ADR-041 on the site; the Environment sees it through the peer |
| Making the applications hold the desired state | the manager's `reconcile`: a rule finds and names, it never changes anything |
| Thresholds over time series | a source with history (ADR-046); a rule reads values, not series |
| Scanning content for secrets or malware | a pipeline's or a scanner's job; a rule may say that none runs |

### D16 — Where it is documented

| What | Where | Published |
|---|---|---|
| The rule record, the match language, the finding shape, the causes | `lib/ts`'s README, a section *Stack rules* | under **Develop**, a page *Stack Rules*, linked from *Stack managers* |
| How a manager author declares and tests rules; the change report | the Stack manager template's README | in *Develop a Stack manager* |
| `env-health`, its verbs and files | `src/foundation/env-control/README.md` | with the modules' pages |
| The health token and `findings` | `controller/cmdb-controller/README.md` | as today |
| The peer's two routes and the foundation-manager's two verbs | `src/foundation/foundation-manager/README.md` | as today |
| The Health and Rules pages | the console's user documentation | as the console's |
| A manager's own rules | that manager's README, one line per rule | with its module page; for a paid manager, in its release |

## A worked example

A forge repository's tags are protected so that only the release team may push them, and a secret
with the publishing token may be read by runs on a tag. Someone removes the tag protection in the
forge's own screen on a Friday afternoon.

1. **01:30, the sweep.** The manager's `report --discover` is an observation. The repository's
   `protectedTags` differs from what is stored, with no change behind it: the store writes the drift
   mark, `protectedTags: {was: ["v*"], now: []}`, since Saturday 01:30.
2. **`drift --json`.** The manager's protection rule finds the repository without its tag protection.
   Its secret rule finds the secret readable by everyone who may push, and passes
   `cause: {kind: "upstream", rule: "…lacks-protection…", object: <the repository>}`, because it knows
   the tag event became open through the protection.
3. **`env-health assess`.** The protection finding's evidence holds the marked field and the desired
   state covers it: cause `drift`, changed between Friday 01:30 and Saturday 01:30, by whom not
   recorded, desired value set by lars on 12 Nov. The plan's own drift item for the same field is
   folded into it. Two findings are stored; the repository gets a `vulnerability` condition, the
   secret another.
4. **Telling.** The secret's finding is critical and told at once, but it is `upstream` of the
   protection's: one notice goes, about the cause: "*release-tags of Org/product is no longer
   protected*, changed outside the manager between Fri 01:30 and Sat 01:30. Because of it,
   PUBLISH_TOKEN can be read by everyone who may push." The site gets "1 security finding critical".
5. **Saturday morning.** The administrator opens Health, sees the pair under the repository, presses
   **Put it back**. The job runs `repository protect`; the manager reports a change with the job and
   the actor; the store clears the drift mark; `assess --objects` finds neither finding; one RESOLVED
   goes, "gone: put back by lars".

Had the administrator pressed **Keep the change** instead, the desired state would lose the tag
protection (a change, by lars), the protection finding would go, and the secret's finding would stay
open with cause `desired`: "this is how it was set up, by lars on Saturday".

## How it fits each manager

Checked against each manager's model file.

| Manager | Rules it would declare (examples) | Evaluated | Causes |
|---|---|---|---|
| **foundation-manager** (`foundation.module`, `.user`, `.role`; `member-of`, `may-use`) | an administrators group with one person; a group of the Environment's with nobody in it (info); a module every user of the site may sign in to (`access: everyone`) where the Environment has groups of its own; a user of the Environment whose `state` is disabled and who is still in its groups | all `cmdb`: its report carries what they read | `elsewhere` and `changed` (the site keeps the desired state) |
| **A home Stack's manager** (accounts, libraries, profiles; `held-by`, `open-to`) | an account held by no person here; a child's profile with no rating limit; an administrator account in an application who is not an administrator of the Environment; pictures near their quota | `cmdb`; `manager` only for what the report does not carry | `drift`, `missing` and `unmanaged` from its plan |
| **A collaboration Stack's manager** (spaces, storage; `granted-to`, `owned-by`) | what its plan already asks for: a space or a person at 90 % of quota, a public link with no end, a space nobody used in 90 days; a space open to everyone with write | `cmdb` for quota and grants; `manager` for links and use | `drift` from its plan; `changed` |
| **The devops Stack's manager** | the first and fullest set, in its own document | both | `changed` while it only reads; `drift` once it has a desired state |

Each of them gets the built-in rules for free, and the home and collaboration managers need nothing
more than D13's output and the change report to have state, causes, acknowledgements and exceptions
for their drift. foundation-manager needs no code at all: four records.

## Soundness: what can go wrong, and what catches it

| What | Outcome | Caught by |
|---|---|---|
| A rule that matches everything (a wrong `match`) | a burst of findings | `rules check` in the manager's CI (scenarios); at install, a rule that would open more findings than a quarter of its class's objects is installed **held**, shown with the number, until someone accepts it (ADR-049 D8.5's reach hold) |
| A rule that matches nothing | silence | the Rules page shows "0 now" and, for a `cmdb` rule, the scenario that must fire |
| A manager reports a finding for a rule it does not declare, or on another Stack's class it does not stub | dropped | run time (D14), listed as the manager's problem |
| A manager stops reporting findings it reported before, without deciding | they would look fixed | they are not cleared: `notDecided` or a failed run ages them to `unknown` (D7) |
| A compromised or wrong manager hides its own findings | silence for its `manager` rules | not prevented: a manager is trusted with its applications. Its `cmdb` rules still run on what it reported, and its report failing or going stale is a built-in finding |
| A manager marks its own change as an observation (the mistake of today) | its change is told as drift | P0's test: an applied verb leaves no drift mark |
| A manager marks an outside change as its own | a drift is hidden | the change row needs a job id the console issued; a change with no job is shown as "from a shell, by <OS user>" |
| An exception by a broad pattern hides new findings | silence | the preview lists what it covers now; each covered object has its own fingerprint; the site sees the count of accepted |
| A setting switches a security rule off | silence | *Rules changed here*, and the summary to the site (D11) |
| The mothership is down | no mail, no summary | findings and the Health page keep working (ADR-054 D7); notices are held and sent on the next run |
| An older manager with a newer `env-health`, or the reverse | — | D13 *Versions* |
| Cost | an hourly pass over a few thousand objects and a few hundred rules: each rule reads one class and its relations by index. The site's derivation takes 67 ms for 1,161 objects and 300 records (ADR-049); this does less per object | measured in P3 |

## Consequences

- Every Stack manager's findings have a severity, a kind, a cause, a history and a fix, and can be
  acknowledged and accepted, with one implementation.
- An Environment's administrator sees one Health page for the modules (from the site) and the Stacks
  (from the managers), and gets a mail for what is critical.
- The site operator sees that an Environment has a security problem, not what it is about.
- A manager author writes most rules as data, tested with scenarios; code only where a live read is
  needed.
- The Stack managers start reporting their own changes as changes, which also fixes the drift marks
  they leave today.
- New in the platform: `lib/ts` stack rules; `env-health` and an hourly timer on `env-control`; a
  health token and `findings` in cmdb-controller; two foundation-manager verbs and two peer routes; a
  `stack` source and two shipped records in health-manager; the console's Health page, Rules page and
  object view.
- The devops manager's rules move from code to records, with the same findings (its own document).

## Alternatives considered

| Alternative | Why not |
|---|---|
| **Each manager writes conditions itself** in its report | many writers of one attribute, which ADR-041 D2 removed on the site for good reason; every manager would implement acknowledgements, exceptions, folding and mail; a closed manager would decide what an administrator is told |
| **The site's health-manager judges the Environment's objects** | crosses the isolation between Environments (ADR-054 D4), and needs the mothership for an Environment's own health; the Environment Console works while the mothership is down (ADR-054 D7) |
| **Rules stay code, only the output is standardised** | an Environment could not read what a rule checks, re-rate it or offer its fix; the console could not show a fix button; no hourly pass |
| **Reuse ADR-049's seven record kinds as they are** | they decide one outcome per node in a spread (`classify`, `propagate`…); a Stack rule raises a finding from a predicate. The predicates, the principles and the tooling carry over; the kinds do not |
| **A cause worked out by each manager** | the store already knows what changed, when and by which job; every manager would redo it differently |
| **A risk score per Stack, as ADR-045's** | a CVE is countable and comparable; Stack findings are not. Open question 12 |

## Phases

| Phase | What | Done when |
|---|---|---|
| **P0** | The managers report changes as changes. `lib/ts` stack rules: schema, templates, finding shape. `drift --json` version 2 in the four managers; the built-in rules | an applied verb leaves no drift mark; the four managers' sweep output is version 2 and the console still reads it |
| **P1** | `env-health assess` with the health token and `findings`: findings, causes and conditions in the Environment CMDB, events; the Health page lists findings with cause and fix; the module page reads them | a change made by hand in an application shows on the Health page with its interval, what it was and its fix, and goes when put back |
| **P2** | Settings, exceptions, acknowledgements: verbs, files, console; the evidence fingerprint | an accepted finding whose object changes is marked changed since it was accepted, and can be confirmed or withdrawn |
| **P3** | The `cmdb` match language and the hourly pass; contract scenarios; `rules check` in the managers' CI; foundation-manager's first rules | an end date crossing seven days is a critical the same hour |
| **P4** | Telling: notices and the digest through the foundation-manager and its peer, folding, maintenance, flapping; the summary to the site and the `stack` source | a burst of 40 findings from one change is one mail; the site shows the Stack's summary |
| **P5** | A change's preview lists findings; the Rules page with `simulate`; an Environment's own rules | a change that would open a weakness says so before Apply |

## Open questions

All decided; kept in the order they were asked.

| # | Question | Proposal |
|---|---|---|
| 1 | ~~**Who writes the conditions**~~ | **Decided (operator, 2026-11-29): `env-health`** on `env-control`, the one writer (D1, D8) |
| 2 | ~~**The cause from the store**~~ | **Decided (operator, 2026-11-29): yes** (D6): built on the change rows and the drift mark the CMDB keeps; the managers report their own changes as changes, from P0 |
| 3 | ~~**Improvement hints**: a third severity that is not a condition~~ | **Decided (operator, 2026-11-29 and 11-30): yes, and its word is `info`** (D5); the console says "Suggestion" |
| 4 | ~~**Kind and type**~~ | **Decided (operator, 2026-11-29): as drafted** (D5): kind says why a rule exists, type is ADR-041's; weaknesses are `vulnerability`, apart from CVE scores, and exposures `threat` |
| 5 | ~~**Who is mailed**~~ | **Decided (operator, 2026-11-29): the Environment's administrators**, through the foundation-manager and its peer (D10); the site owner sees the summary through the site's own health and its `notify` records (D11) |
| 6 | ~~**What a mail may name; what the site may see**~~ | **Decided (operator, 2026-11-29 and 11-30): the Environment's own mails name the object** (never `actual` values; `notices.names: false` for titles and counts only), and **the site gets counts and rule titles, no object names** (D10, D11) |
| 7 | ~~**The rules file**~~ | **Decided (operator, 2026-11-29): its own file**, `stack-rules.json`, named by the descriptor (D1, D13) |
| 8 | ~~**When an accepted exception's object changes**~~ | **Decided (operator, 2026-11-30): the exception stays and is marked *changed since it was accepted*** until someone confirms or withdraws it; a rule may ask for the finding to reopen instead (D9) |
| 9 | ~~**Impact along relations**~~ | **Decided (operator, 2026-11-30): keep it simple for now**: `dependants` and `upstream` (D6); the spread only if folding by cause turns out not to be enough |
| 10 | ~~**How often**~~ | **Decided (operator, 2026-11-30): nightly, after each change, an hourly CMDB-only pass, and whenever a drift is detected** (D7) |
| 11 | ~~**Findings in a change's preview**~~ | **Decided (operator, 2026-11-30): optional** (D13); expected of a manager that has security rules about what its own verbs set |
| 12 | ~~**A score**~~ | **Decided (operator, 2026-11-30): not now**; the worst severity is the level |
| 13 | ~~**May an Environment switch a security rule off or lower it?**~~ | **Decided (operator, 2026-11-30): yes, with a note**; listed under *Rules changed here* and sent up by title (D9, D11) |
| 14 | ~~**A new rule that would open very many findings**~~ | **Decided (operator, 2026-11-30): held until accepted**, at a quarter of its class's objects (*Soundness*) |
