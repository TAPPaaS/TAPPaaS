# ADR-055 — Stack Rules: sanity, security and improvement rules for Stack managers

| | |
|---|---|
| **Status** | **Proposed** — a complete draft for the operator's review; open questions at the end, in priority order |
| **Version** | 0.1 |
| **Date** | 2026-11-29 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | How a Stack manager (ADR-054) declares, evaluates and reports standing rules, and how their findings join the health system. Amends ADR-054 D13 (the Environment's sweep gains a rules step, and the Environment CMDB gains conditions), D7 (the Environment Console's Health page lists findings) and the manager contract (a rules file beside `cmdb-model.json`, a finding shape for `drift --json`). Builds on, and does not change: ADR-049 (one engine, rules as data, re-rate and quiet but never delete), ADR-041 (conditions with an owner and an age, root causes, acknowledgements, events per transition), ADR-039 (one mail per alert, its wording in the rule), ADR-045 (a level a person can read, decided items), ADR-050 D12 (one finding per object and rule, hits and holds), ADR-007e (health is a lens). |
| **Changelog** | v0.1 (2026-11-29): first draft, from the operator's direction of 2026-11-29: one generic engine plus a rule set per manager, the site's health principles reused, drift named as a cause. The DevOps manager is the first and fullest user; its rule set is a document of its own, outside this repository. |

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
| A manager with desired state (home, collaboration) | `drift --json`: one sentence per action its plan would take | the sweep's file in `/var/lib/tappaas/env-console/sweep/`; the module page's "what its checks found" |
| A manager that reads and checks (the first paid one) | `check`: standing rules written in its code, each a name, a sentence and a function; settings switch rules off and set thresholds; "not decided" said when an application could not be read | the same file, as sweep items `{instance, item, actual, desired, rule, class, object, says}` |
| foundation-manager | none: the foundation keeps its desired state on the mothership | — |

What is missing in all of them, measured against the site's health:

- **No state.** A finding exists for one sweep. Nothing records since when, nothing says it went
  away, nothing can be acknowledged ("I know, I am on it") or accepted ("we live with this, because").
- **No severity or kind.** A token that leaked into a public repository and a repository with no
  second copy are the same line.
- **No cause.** "Repository X lacks its protections" does not say whether the manager never set them,
  someone removed them by hand last night, or the protection set itself changed.
- **No way up.** Nothing reaches a mail, a digest, or the site's health; the Health page shows the
  site's conditions per module and the checks' findings only as a fallback.
- **No rule is data.** A threshold is a setting, but a rule's wording, severity and fix are code, so
  an Environment cannot re-rate one, and the console cannot offer the fix.

### What the site's health system already decided

This ADR reuses these principles; it invents none of its own where one exists.

| Principle | Where on the site | What it becomes here |
|---|---|---|
| One engine, decisions as records; the engine is the same everywhere | ADR-049 D1 | one engine in `lib/ts`, rule sets as data per manager (D1, D3) |
| Health is a set of conditions per object, one per type, with `since`, an owner, and an age | ADR-041 D1 | findings become conditions on the Environment CMDB object they are about (D8) |
| Only the owner clears; a record re-rates, routes or quiets, never deletes | ADR-049 D2 | only the rule that raised a finding takes it back; settings re-rate or quiet, never drop (D9) |
| A judgement nobody confirmed becomes `unknown`, never `ok` | ADR-041 D1 | a rule that could not be decided leaves its findings to age (D7) |
| One finding per object and rule, with hits; repeats do not mail again | ADR-050 D12 | the finding's identity is rule and object (D6) |
| An acknowledgement is operator state with an author and an end; a root's acknowledgement covers its symptoms | ADR-041 D4 | acknowledgement as on the site; accepted exceptions with a reason (D9) |
| Maintenance windows silence what the outage accounts for, never a security critical | ADR-049 D14, ADR-050 D12 | the same (D10) |
| One notice per root cause, not one per symptom; criticals at once, the rest in a daily digest | ADR-041 D4, ADR-049 D5 `notify` | one notice per cause, folding a burst (D10) |
| A rule's text is the mail's text; no code in a template | ADR-039 D7 | message templates with placeholders only (D3) |
| A rule change is not a health change and takes effect at once; each run records the rule set's hash | ADR-049 D6, D11 | the same (D14) |
| A preview before every apply shows what a change does to health | ADR-049 D9, D10 | a change verb's preview lists the findings it would add or clear (D7) |
| An update never overwrites what the site changed | ADR-049 D7 | an Environment's rule settings survive manager updates (D14) |
| A number points at its cause | ADR-045 D3 | a finding names its cause, drift in particular (D6) |
| Decided items are kept, not deleted, and come back when what was decided changes | ADR-045 D1, D2 (`carried`) | an accepted exception comes back when its object changes (D9) |

What does **not** carry over: ADR-049's propagation, combination and root-cause derivation across
relations. A Stack's objects are not a dependency graph of failures in the same way (a token does not
"go down"), and the engine is not needed to say what depends on a finding: the relation is shown
instead (D6, and open question 8).

## Decision

### D1 — One engine, many rule sets, three places it runs

**The engine** is open source, in `lib/ts` (`lib/ts/src/stackrules/`): the rule record's schema, the
match language (D4), the message templates, the finding's shape (D6), the evaluation of rules that
need only the Environment CMDB, and the settings and exceptions every manager reads. Every Stack
manager links it, compiled ones included (it is in the binary like the rest of `lib/ts`).

**A rule set** belongs to one manager, ships with it, and is data: `stack-rules.json` in the manager's
stack folder beside `cmdb-model.json`, named by a new descriptor field `rules` (D13). A paid manager's
rules are data in its release like its model; the code that evaluates the rules that need a live
read stays in its binary.

**`env-health`** is a new command on `env-control`, part of the `env-control` module (open source):
the one writer of conditions in the Environment CMDB and the one place that tells. It is to an
Environment what `health-manager assess` and `emit` are to the site (ADR-041 D2): it gathers the
managers' findings, evaluates the rules the CMDB alone can decide, applies the Environment's settings,
exceptions and acknowledgements, writes conditions, and emits one event per transition.

| Runs where | Who runs it | Writes |
|---|---|---|
| A manager's `check` | an administrator, from the CLI or the console's button | nothing; prints every finding, marked with its state |
| The sweep: `report --discover`, `drift --json`, then `env-health assess` | `env-stack-sweep`, nightly and after each delivery (ADR-054 D13) | conditions in the Environment CMDB; events; notices |
| After a change: the manager's `report` of what it changed, then `env-health assess --objects …` | the console's job runner, after every applied job | the same, for the objects the job touched |

### D2 — Words

| Word | Meaning |
|---|---|
| **rule** | a declared check: what it reads, when it fires, how bad it is, what it says, what fixes it |
| **finding** | one rule's verdict on one object: open, or gone. Its identity is `(rule, object)` |
| **condition** | ADR-041's: one per object and type, the worst of the object's open findings of that type |
| **cause** | what made the finding true, as far as it is known: a drift, the desired state, time, another object (D6) |
| **acknowledgement** | "I know, I am on it": the finding stays open, is not told again, and ends when the finding goes or at its date |
| **accepted exception** | "we live with this, because …": the finding is shown as accepted and counts for nothing, until its date, or until its object changes |
| **rule setting** | an Environment's change to a rule: on or off, severity, parameters, how it is told |
| **not decided** | a rule that could not be evaluated on this run, with the reason (an application unreachable, a read the forge does not offer) |

### D3 — The rule record

One envelope for every rule, in the spirit of ADR-049 D3:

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
  "match": { "object": { "attr": { "name": { "glob": "*-admins" } } },
             "related": [ { "relation": "member-of", "walk": "inbound", "count": { "lte": 1 } } ] },
  "evidence": ["related.member-of"],
  "causes": ["desired", "elsewhere"],
  "fix": [ { "operation": "user groups", "label": "Add a second administrator" },
           { "decision": "Accept that one person administers this environment." } ],
  "notify": "digest",
  "since": "0.5.0" }
```

| Field | Meaning |
|---|---|
| `id` | `<stack>.<name>`, stable for the rule's life, never reused. The prefix is the manager's Stack; an Environment's own rules start with `env.` (D14) |
| `kind` | `sanity`, `security` or `improvement` (D5) |
| `type` | the condition type a finding raises: one of ADR-041's (D5) |
| `on` | the class of the object a finding is about, a class of the manager's own model or a stub it declares |
| `title`, `says`, `why` | the rule in a few words; the sentence about this object; the rule as an administrator reads it. `says` is a template (below) |
| `severity` | `critical`, `warning` or `notice` (D5); or `levels`, steps that pick one by what was found |
| `params` | named parameters with defaults and a sentence each (`"warnDays": {"default": 30, "about": "Days before the end to warn"}`); referenced as `{params.warnDays}` in a match or a template |
| `evaluate` | `cmdb`: the engine decides it from the Environment CMDB with `match` (D4). `manager`: the manager decides it in its own code, from a live read, and reports findings with this id |
| `match` | for `cmdb` rules: D4 |
| `evidence` | what the finding is judged on: attributes and relations of the object. Its hash is the finding's evidence fingerprint, which brings back an accepted exception when it changes (D9) |
| `causes` | which causes this rule can name (D6): `drift`, `desired`, `unmanaged`, `changed`, `time`, `elsewhere`, `upstream` |
| `for` | optional: how long a finding must stand before it is a condition (`"24h"`, `"2 runs"`). For what flickers (a copy that fails once) |
| `fix` | what to do, in order of preference (below) |
| `notify` | `at-once`, `digest` or `none` (D10); default by kind and severity |
| `enabled` | `false` ships a rule that does nothing until an Environment turns it on |
| `since`, `replaces` | the manager version that brought it; the rule ids it replaces (D14) |

**Severity steps.** A rule whose gravity depends on what it found gives `levels` instead of
`severity`, each a match over the finding's own values, the most severe that holds wins:

```json
"levels": [ { "severity": "warning",  "when": { "attr": { "ends": { "within": "{params.warnDays}d" } } } },
            { "severity": "critical", "when": { "attr": { "ends": { "within": "{params.criticalDays}d" } } } } ]
```

A `manager` rule reports the severity it found, and the engine checks that the severity is one the
rule declares (in `severity` or `levels`).

**Templates** are ADR-039 D7's kind: `{placeholder}` and nothing else, no conditions, no code.
Placeholders: `{object.label}`, `{object.name}`, `{attr.<field>}`, `{related.<relation>.count}`,
`{related.<relation>.names}` (up to five, then "and 3 more"), `{params.<name>}`, `{since}`, and for a
`manager` rule the values it passes (`{value.<name>}`). The wording follows the console's rules: what
is wrong and what to do, in plain words; no ADR, issue or rule id in what a person reads.

**Fixes.** Each entry is one of:

| Fix | Meaning | In the console |
|---|---|---|
| `{"operation": "<verb>", "values": {…}}` | an operation of the manager's model (`operations[]`), with its form pre-filled from the object | the operation's button, on the finding |
| `{"reconcile": true}` | put the object back as the desired state says (drift only) | "Put it back" |
| `{"adopt": true}` | make what is there the desired state (drift only) | "Keep the change" |
| `{"module": "<catalog name>", "field": "<field>", "value": …}` | a module's field, set with `module-manager modify` by the site's administrator (ADR-054 D5: what a module declares is the site's) | the field and the command, and "ask the site's administrator", or a guided step where the Environment may change that field |
| `{"elsewhere": "<stack>", "operation": "<verb>"}` | an operation of another Stack's manager (a person who left is removed through the foundation-manager) | that manager's button, where installed |
| `{"decision": "<sentence>"}` | a person's decision; nothing to run | "Accept" (an exception, D9), with the sentence as the suggested reason |

Every finding can also be acknowledged and accepted; those are not listed in `fix`.

### D4 — The match language for rules the CMDB can decide

A `cmdb` rule is evaluated by the engine over the Environment CMDB as it was last reported: no
application is read, so it is cheap, can run any time (D7), and works when the manager is broken. It
selects the objects of class `on` for which `match` holds.

| Part | Fields | Holds when |
|---|---|---|
| `object` | `attr: {field: predicate}`, `name`, `managedBy` | the object's attributes match |
| `related` | a list; each `relation` (a type or a list), `walk: "outbound" \| "inbound"`, `to: {class, attr}`, `count: {eq \| gte \| lte}` (default `{gte: 1}`) | the number of related objects that match `to` is in the count |
| `not` | a match | the match does not hold |
| `any`, `all` | lists of matches | one, or every, holds |

**Predicates** are ADR-049 D3's (a literal, a list, `exists`, `glob`), plus:

| Predicate | Holds when |
|---|---|
| `{"gte": n}`, `{"lte": n}` | a number in the interval |
| `{"within": "30d"}` | a date between now and now plus the period |
| `{"before": "now"}`, `{"olderThan": "180d"}` | a date in the past; more than the period ago |
| `{"empty": true}` | a list or text with nothing in it |
| `{"param": "<name>"}` | the value of a parameter (a list parameter is "one of") |

**Why this language may negate where ADR-049's may not.** ADR-049 forbids negation so that
"which record is more specific" is decidable and the spread is a monotone fixpoint. Neither applies
here: a rule does not compete with other rules for one outcome (each rule raises its own findings),
and it reads only what was reported, never what the engine derived. So `not` and `count: {eq: 0}`
("a secret no pipeline reads", "an organisation with no person among its owners") are allowed.

**What a `cmdb` rule cannot say** is what needs a live read or code: a webhook's last delivery, what
a pipeline file references, whether an address answers from outside. Those are `manager` rules. A
rule is written as `cmdb` where it can be: then an Environment can read exactly what it checks.

### D5 — Kinds, severities and condition types

**Three kinds**, which say *why* a rule exists and who acts on it first:

| Kind | Asks | Default type | Default severity |
|---|---|---|---|
| **sanity** | does the setup do what it should: is it what was decided, does it work, will it keep working | `drift` when the object differs from the desired state; `operational` when something fails (a copy, a scheduled run); `upkeep` when something waits on a person (an end date coming) | `warning` |
| **security** | could it be misused, or is something exposed | `vulnerability` for a weakness (a secret a writer can read, a token with no end); `threat` for an exposure that holds now (private content readable by the public) | `warning`; `critical` for an exposure |
| **improvement** | could it be better: a hint for whoever leads the team | `upkeep` | `notice` |

**Three severities.** `critical` and `warning` are ADR-041's statuses and become conditions.
**`notice`** is new and is *not* a condition status: a notice is a finding that is stored, listed on
the object, on the Health page under Suggestions, and in `check`, but colours nothing, never counts in
"need a look", is never mailed, and is in the digest only when an Environment says so. That keeps the
site's statuses as they are (ADR-041 D1) and keeps hints from turning the Environment yellow.

**The type** is the rule's `type`, one of ADR-041's: `operational`, `drift`, `capacity`, `backup`,
`upkeep`, `vulnerability`, `threat`. `impact` is never a rule's type (it is derived). A security
finding's `vulnerability` is not a CVE score: its `reason` is the rule id, never `cve-*`, and the
Health page lists the two apart (D12).

### D6 — The finding, and how it names its cause

What a manager reports for a `manager` rule, and what the engine produces for a `cmdb` rule:

```json
{ "rule": "example.token-expiring",
  "object": "example.token/ci-release",
  "severity": "warning",
  "says": "The token ci-release ends on 12 December, in 13 days. Two secrets use it: …",
  "values": { "ends": "2026-12-12", "days": 13 },
  "evidence": "sha256:…",
  "actual": "ends 2026-12-12",
  "desired": "an end at least 30 days away, or rotated",
  "cause": { "kind": "time" },
  "dependants": [ { "relation": "used-by", "objects": ["example.secret/release-token", "example.secret/upload"] } ] }
```

`actual` and `desired` stay, so the sweep's existing items are a subset of this shape (D13).
`dependants` names what stops working or is exposed with it, from the CMDB's relations: "what breaks
if this token ends" is a line in the finding, not a second finding.

**The cause.** One of:

| `kind` | It means | What it carries | What the console says |
|---|---|---|---|
| `drift` | the object was as the desired state says, and changed outside the manager | `field`, `desired`, `actual`, `changedWithin: [from, to]`, `changedBy` if known, `desiredSet: {by, at, job}` | "Changed outside the manager between 28 Nov 01:30 and 29 Nov 01:30 (by erik, as the forge records it). The desired state says *main is protected*, set by lars on 12 Nov." Fixes: Put it back, Keep the change |
| `desired` | the desired state itself asks for what the rule flags | `desiredSet: {by, at, job}` | "This is how it was set up, by lars on 12 Nov." Fix: change the desired state |
| `unmanaged` | the object is there and no desired state declares it (found, not wanted) | `firstSeen` | "Made outside the manager; first seen on 3 Nov." Fixes: adopt it, remove it |
| `changed` | no desired state covers it, but the object passed this rule on an earlier report and changed since (a manager that only reads and checks) | `field`, `before`, `actual`, `changedWithin`, `changedBy` if known | "Was protected until a change between 28 Nov 01:30 and 29 Nov 01:30." |
| `time` | nothing changed; time passed (an end date, an age, an interval) | — | nothing more than `says` |
| `elsewhere` | another system changed it, or another Stack's object is the reason | `stack` or `system`, `object` | "Their account was ended in the foundation on 20 Nov." |
| `upstream` | another finding explains this one (a revoked token makes a copy fail) | `finding: {rule, object}` | "Because: *the token … was revoked*". Told with its cause, not apart (D10) |
| `unknown` | the rule cannot tell | — | nothing |

**How drift is told apart, and who and when are found.**

1. **The manager's own changes are not drift.** Every applied job is in the console's Activity log
   with who ran it; a manager's report after a job carries the job's id. An object that changed in
   a run the manager made is not drift; the finding, if any, has cause `desired` and names the job.
2. **What another system owns is not drift.** An object the manager marks as managed elsewhere is
   shown and not judged (D9).
3. **When** comes from the Environment CMDB, always: each attribute keeps its history (ADR-040 D13),
   so the change lies between the last report that had the old value and the first with the new.
   After a change job the reports are minutes apart; nightly they are a day apart. That interval is
   `changedWithin`, and the console says it as such, never as a single moment it does not know.
4. **Who** comes from the application, when it records it (an audit log, an event with an actor);
   the manager reads it and fills `changedBy` with the person as the application names them, and the
   foundation user when the account is held by one. When the application keeps no such record, the
   finding says nothing about who: never a guess.
5. **What the desired state says** is the desired value and who set it, from the Activity log entry
   of the job that last wrote that part of the desired state (`desiredSet`).

A rule says in `causes` which causes it can name. A rule that compares with the desired state names
`drift`, `desired` or `unmanaged`; a rule about time names `time`; a manager without desired state
(read and check only) names `changed` where the CMDB's history shows the object passing the rule
before, otherwise `unknown` or `elsewhere`. `changed` is found by the engine, not the manager: it
evaluates the rule's `evidence` fields at the last report where the finding was absent.

**Drift and rules together give one finding, not two.** A manager with desired state has the
built-in rule **`<stack>.drift`** (kind sanity, type `drift`, warning): each of its `drift` items is a
finding with cause `drift` or `unmanaged`. When another rule's finding is about the same object and
field (a protection removed by hand is both a drift item and a security weakness), the drift item is
folded into that finding: the rule's finding stands, with the drift as its cause, because it says why
the difference matters.

### D7 — When rules are evaluated

| Moment | What runs | Rules | Effect |
|---|---|---|---|
| **The nightly sweep** (01:30, ADR-054 D13) | per manager `report --discover`, then `drift --json`; then `env-health assess` | every rule | conditions written, transitions emitted, notices queued |
| **After an applied change** | the manager's `report` for what the job touched, then `env-health assess --objects <ids>` | the rules `on` those objects' classes, and the `cmdb` rules that read their relations | a fix clears its finding at once; a change that opened a weakness shows at once |
| **A change's preview** | the manager evaluates its rules on the state the plan would leave | the rules about the objects the plan touches | the preview lists "this change would add: …" and "would clear: …" before Apply (D13) |
| **Every hour** | `env-health assess --cmdb-only` | `cmdb` rules only, from what is stored | a date crossing a step (an end date now within 7 days) is seen the same day, not the next night |
| **On demand** | the manager's `check`, the console's "Check now" | every rule of that manager | `check` prints; "Check now" runs the sweep step for that manager |

**A rule that cannot be decided** on a run is reported as `notDecided` with its reason, per rule and,
where it applies, per object. Its open findings are not cleared: they keep their status, with
"not checked since …", and become `unknown` after a day (ADR-041 D1's rule for a failure nobody
confirmed). The Health page shows, per manager, which rules were not checked and why. A sweep where an
application could not be read is a failed sweep, not a clean one.

**Only the rule that raised a finding takes it back.** A finding goes when its rule, having decided,
no longer finds it; when its object is retired from the CMDB (closed without a mail, as ADR-050 D12);
or when its rule leaves the rule set (D14). Nothing else ends it: not a setting, not an
acknowledgement, not an exception.

### D8 — Findings in the Environment CMDB

- **Each open finding of severity `warning` or `critical`** is part of a condition on its object in
  the Environment CMDB, in ADR-041's shape: one condition per type, its `status` the worst of the
  object's findings of that type, `owner` the manager's component, `reason` the worst finding's rule
  id, `since` when that status began. Beside it, the condition carries its **findings**: rule,
  severity, `says`, since, `lastChecked`, cause, dependants, and, when they apply, accepted or
  acknowledged with by whom and until when.
- **Notices** are stored the same way under the object's `findings` and raise no condition.
- **`env-health` is the one writer** of `conditions`, `findings` and `acknowledgements` in the
  Environment CMDB. cmdb-controller's environment mode gains a health token that may write those three
  attributes on any class and nothing else; a manager's token cannot write them, as it cannot retire.
- **A finding about another Stack's object** (a module, a person) is placed on that object as the
  Environment CMDB holds it, a stub or placeholder included (ADR-054 D13), with the manager as owner.
- **History is the attribute's history**, so "what was wrong last Tuesday" is a query, as on the site.
- **Events.** One per transition (open, severity changed, gone, acknowledged, accepted, exception
  expired), a structured journal line with identifier `tappaas-env-health`, in ADR-041 D4's fields
  plus `rule`, `kind` and `cause`. `env-control` ships its journal like every module (`logging:logs`),
  so the lines reach the site's Loki.

### D9 — Rule settings, accepted exceptions, acknowledgements, managed elsewhere

| | Scope | Needs | Ends | The finding is |
|---|---|---|---|---|
| **Rule setting** | one rule, the whole Environment | a note | when changed back | re-rated (severity), told differently (`notify`), checked with other parameters, or not checked (off) |
| **Accepted exception** | one rule on one object, or a pattern of objects | a reason; who (from the console's sign-in or the CLI user); optionally until a date | at its date; when the object's evidence changes; when the rule's release changes what it checks | shown, marked accepted with its reason and who, and counts for nothing: not a condition, not told |
| **Acknowledgement** | one finding, or every finding of a condition | who; optionally until; a note | when the finding goes, at its date | still a condition, not counted in "need a look", not told again |
| **Quiet** (a rule setting) | one rule on objects it names | a reason | when changed back | stored, shown greyed with the setting that quieted it, not a condition (ADR-049 D2.3's limits: it must name objects or a pattern, not a whole kind) |

- **An exception comes back when its object changes.** It stores the finding's evidence fingerprint
  (D3 `evidence`). If the object later differs in what the rule reads (the token now has other scopes,
  the repository another team), the exception lapses and the finding is open again, saying "accepted
  on … by …; the object has changed since". This is ADR-045's `carried` applied to a decision.
- **Security criticals** may be accepted and acknowledged like anything else, but never quieted
  Environment-wide by switching a rule off without a note; switching a security rule off or lowering
  it is listed on the Health page under *Rules changed here* and in the summary sent to the site (D11).
- **Managed elsewhere** (an object another system owns, which the manager shows and never changes):
  a manager marks such objects with `managedBy`. The engine raises no finding on them unless the rule
  says `judgesManagedElsewhere: true` (an end date coming is worth knowing whoever owns the token);
  then the finding names the owner and offers no fix but a decision.
- **Where it is kept.** On `env-control`, owned by `env-health`: `~tappaas/config/env-health/settings.json`
  (rule settings, per rule id, with who and when), `exceptions.json` (each with rule, object or
  pattern, reason, by, at, until, evidence). Acknowledgements are the object's `acknowledgements`
  attribute in the Environment CMDB, as on the site. Managers read the settings (parameters, on or
  off) through the engine in `lib/ts`; the files are readable by the managers' users and written only
  by `env-health`'s verbs (ADR-007f: verbs, never a hand edit).

**Verbs**, each a preview and an apply, run from the console as jobs:

| Verb | Does |
|---|---|
| `env-health rules list [--stack S] [--kind K]` · `rules show <id>` | the rules installed, with kind, severity, settings, findings open now, not decided |
| `env-health rules set <id> [--off \| --on] [--severity S] [--param k=v] [--notify N] --note …` | a rule setting; the preview lists the findings that would open, close or change |
| `env-health rules quiet <id> --objects <pattern> --reason …` · `rules reset <id>` | quiet; back to as released |
| `env-health accept <rule> <object\|pattern> --reason … [--until D]` · `unaccept …` | an accepted exception |
| `env-health ack <object> [--rule R \| --type T] [--until D] --note …` · `unack …` | an acknowledgement |
| `env-health show <object>` · `list [--stack S] [--kind K] [--severity S] [--state open\|accepted\|acknowledged\|notice]` | the findings |
| `env-health assess [--objects …] [--cmdb-only]` · `rules check` | D7; D14 |

### D10 — Telling: deduplication, folding, notices, quiet periods

- **One finding per rule and object.** A finding seen again on the next run is the same finding:
  `lastChecked` moves, `hits` counts the runs it was seen on, `since` stays. Nothing is told twice.
- **One notice per cause, not per object.** A burst of findings with one cause is told once: findings
  whose `cause` names the same change (one drift between two reports touching many objects, one
  protection set changed, one desired-state job), the same upstream finding, or the same other-Stack
  object are folded into one notice that names the cause and counts the rest ("40 repositories lost
  their branch protections; the protection set *release lines* changed on 28 Nov"). Folding follows
  ADR-041's principle: a cause is told, its consequences are counted with it.
- **How each is told** is the rule's `notify`, which an Environment may change (D9):

  | Default | When |
  |---|---|
  | `at-once` | a `critical` finding: one notice when it opens, one when it goes, with why (gone, accepted, acknowledged, object retired, rule changed) |
  | `digest` | a `warning`: in the Environment's daily digest while it is open; a new one marked new |
  | `none` | a `notice`: listed, never told |

- **No repeats.** An open critical is not mailed again; the digest lists it every day with how long it
  has been open, and once it is open for more than a week it heads the digest.
- **Quiet periods are maintenance windows and change jobs.** While an applied job of a manager runs,
  and until the `assess` that follows it, the objects it touches are in maintenance for that
  manager's rules: their transitions are recorded, not told. A site maintenance window that covers a
  Stack's module (the module is being updated) puts the findings on that module's objects in
  maintenance, and makes "could not read" a reason for not decided, not a failure. **A security
  critical is told in a window anyway** (ADR-050 D12), unless the rule names it as expected in a window.
- **`for`.** A rule with `for` raises its condition only once the finding has stood that long; a
  copy that failed once and worked the next hour is never told.
- **A rule change is not a health change** (ADR-049 D6). An `assess` whose rule-set hash differs from
  the last one marks the transitions it causes `cause: rules`; they are listed under their own heading
  in the digest, and a notice it opens or closes says "rules changed".
- **Who is told** (open question 4): the Environment's administrators, through the foundation peer,
  which sends with the site's `site-notify.sh` to the members of the Environment's administrators
  group. env-control has no mailer and gets none.

### D11 — What the site sees

The Environment's findings are about the Environment's objects, which are the Environment owner's
business (ADR-054 D4: isolation is between Environments). The site sees **a summary**, not the
objects:

- After each `assess`, `env-health` sends the foundation peer, per Stack manager, the counts of open
  findings by kind, type and severity, the titles of the rules with open criticals, and the rules the
  Environment switched off or lowered. No object names, no messages.
- The site's `health-manager assess` takes it as a source, `stack` (ADR-049 D3), and places a
  condition per type on the Stack manager's module CI (the module instance in the site CMDB), worst
  of the summary, reason `stack-rules`, message "the devops Stack in tappaas: 1 security finding
  critical, 3 warnings". ADR-049's `classify` and `notify` records then decide what the site does with
  it, so the site operator can quiet a Stack's summary like any other source.
- The Environment Console's Health page already shows the site's conditions per module; with this,
  the site console's Health view shows the Stack's summary on the manager module.

### D12 — The Environment Console

**The Health page** (ADR-054 D7, the console plan's section 10) gains the Stacks' findings:

- **The sentence** counts them with the modules: "3 things need a look: 1 security finding critical,
  2 warnings. 4 suggestions." Notices are counted apart, as vulnerability scores are now.
- **Per Stack, worst first**, each open finding: the object (opening its page in the list that holds
  its class), what it says, since when, its cause line (D6), what depends on it, and its fixes as
  buttons, the operation's form pre-filled; then Acknowledge and Accept. A folded group is one row
  that opens.
- **The kind filter** that exists (by condition type) gains the three kinds, sanity, security and
  improvement; a security finding of type `vulnerability` is listed under security, never with the
  CVE scores, which stay in Known vulnerabilities.
- **Accepted** (collapsed): each with its reason, who and until; **Suggestions** (collapsed): the
  notices; **Not checked**: per manager, the rules not decided and why; **Rules changed here**: the
  Environment's rule settings, security ones first.

**An object's view** in a list (Repositories, Accounts…) shows its open findings and notices above
its operations, with the same buttons.

**A Rules page** per Stack, under Health: the rules as sentences, by kind, with severity, settings,
how many findings each has now, and the rules not checked. A setting is changed through a form with a
preview: the findings that would open, close or change.

**A module's page** ("what its checks found") reads the same findings, for the objects that are
`part-of` that module.

### D13 — What the manager contract gains

| Part | Today (ADR-054) | Gains |
|---|---|---|
| Descriptor | `cmdbModel` | `rules`: the rules file's name in the stack folder, `stack-rules.json`; versioned with the manager |
| `drift --json` | `{component, drift: [items]}` | `{component, version: 2, findings: [finding], notDecided: [{rule, object?, why}], drift: [items]}`: findings in D6's shape for every `manager` rule and the drift items; `drift` kept so an older console reads it |
| `check --json` | free shape | the same document as `drift --json`; `check` without `--json` prints the findings with their state (open, accepted, acknowledged) read from `env-health` |
| A change verb's preview `--json` | the plan | optional `findings: {add: [...], clear: [...]}` from the manager's rules over the planned state; the console shows it in the preview |
| Report after a job | the objects | the job's id (`job`), so a change the manager made is not taken for drift (D6) |
| Reading the Environment's settings | — | through `lib/ts`: parameters, on or off, managed-elsewhere patterns |

A manager that declares no rules file has one rule, `<stack>.drift`, from its drift items. So every
installed manager has findings from the day this ships, including the ones that only report drift.

### D14 — Lifecycle of a rule set

- **A rule set ships with its manager** and changes with the manager's version. `env-health` reads
  the rules files of the managers in the stack folder, as the CMDB reads their models, and reloads
  when the folder changes.
- **An Environment's settings survive an update**, per rule id. When a release changes the default of
  a field the Environment has set (the severity, a parameter's default), the setting stays and is
  marked *release changed*, shown on the Rules page until someone looks: ADR-049 D7's per-rule rule,
  simpler, because a setting is a few fields and not a whole record.
- **A rule that leaves** the set closes its findings with reason "rule removed", without a recovery
  notice; its settings and exceptions are kept for 90 days in case the rule comes back, then dropped.
  A rule that `replaces` another takes over its settings, exceptions and open findings.
- **An Environment's own rules** (`env.`, P5) are `cmdb` rules only, written through a form on the
  Rules page with a preview, kept in `settings.json`, checked like any other.
- **`env-health rules check`** runs on every load and in each manager's CI: the schema; that `on`, every
  attribute and relation named, and `evidence` exist in the installed models; that every template
  placeholder resolves; that every `fix.operation` is an operation of the manager's model; that a
  `quiet` names objects; that a `manager` finding names a declared rule and a declared severity (a
  finding naming an undeclared rule is dropped and listed as the manager's problem).
- **Contract scenarios**, as ADR-049 D11: a manager ships small fixtures (objects and relations, and
  the findings that must come out) for its `cmdb` rules, run in its CI and by `rules check`.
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

### D16 — Where it is documented

| What | Where | Published |
|---|---|---|
| The rule record, the match language, the finding shape, the causes | `lib/ts/src/stackrules/README.md` | under **Develop**, a page *Stack Rules*, linked from *Stack managers* |
| How a manager author declares and tests rules | the Stack manager template's README | in *Develop a Stack manager* |
| `env-health`, its verbs and files | `src/foundation/env-control/README.md` | with the managers' pages |
| The Health and Rules pages | the console's user documentation | as the console's |
| A manager's own rules | that manager's README, one line per rule | with its module page; for a paid manager, in its release |

## How it fits each manager

| Manager | Rules it would declare (examples) | Evaluated by | Drift as cause |
|---|---|---|---|
| **foundation-manager** | an administrators group with one person (`cmdb`); an Environment group with nobody in it (`cmdb`, notice); a module open to every user of the site where the Environment's own groups exist (`cmdb`, security, from `access: everyone`); a person in the Environment's groups whose account is disabled at the site (`cmdb`) | the engine, from what it reports | `elsewhere` (the site keeps the desired state) |
| **A home Stack's manager** | a child's profile with no limit on films; a shared space open to everyone with write; an application account that belongs to no person here; storage near its quota | `cmdb` for most; `manager` for what needs the application | `drift` from its plan's actions |
| **A collaboration Stack's manager** | a share link open to anyone with no end date; a group folder no group can read; a user with no storage limit | `manager` for share links, `cmdb` for the rest | `drift` from its plan's actions |
| **The devops Stack's manager** | the first and fullest set, in its own document | both | `drift` once its desired state exists; `unknown` while it only reads |

Each of them gets `<stack>.drift` for free, and the household and collaboration managers need nothing
more than D13's output shape to have state, acknowledgements and exceptions for their drift.

## Consequences

- Every Stack manager's findings have a severity, a kind, a cause, a history and a fix, and can be
  acknowledged and accepted, with one implementation.
- An Environment's administrator sees one Health page for the modules (from the site) and the Stacks
  (from the managers), and gets a mail for what is critical.
- The site operator sees that an Environment has a security problem, not what it is about.
- A manager author writes most rules as data, tested with scenarios; code only where a live read is
  needed.
- cmdb-controller's environment mode gains a health token; the foundation peer gains two endpoints
  (the summary up, the notice out); `env-control` gains `env-health` and an hourly timer.
- The DevOps manager's 13 rules move from code to records, with the same findings (its own document).

## Alternatives considered

| Alternative | Why not |
|---|---|
| **Each manager writes conditions itself** in its report | many writers of one attribute, which ADR-041 D2 removed on the site for good reason; every manager would implement acknowledgements, exceptions, folding and mail |
| **The site's health-manager judges the Environment's objects** | crosses the isolation between Environments (ADR-054 D4), and needs the mothership for an Environment's own health; the Environment Console works while the mothership is down (ADR-054 D7) |
| **Rules stay code, only the output is standardised** | an Environment could not read what a rule checks, re-rate it or offer its fix; the console could not show a fix button |
| **Reuse ADR-049's records as they are** | they decide one outcome per node in a spread (`classify`, `propagate`…); a Stack rule raises a finding from a predicate. The principles carry over; the record kinds do not |
| **A risk score per Stack, as ADR-045's** | a CVE is countable and comparable; Stack findings are not. Open question 11 |

## Phases

| Phase | What | Done when |
|---|---|---|
| **P0** | `lib/ts/src/stackrules`: schema, templates, finding shape, settings; `drift --json` version 2 in the managers; `<stack>.drift` | the four managers' sweep output is version 2 and the console still reads it |
| **P1** | `env-health assess` and the health token: conditions and findings in the Environment CMDB, events; the Health page lists findings with cause and fix | a drift made by hand in an application shows on the Health page with its interval and its fix, and goes when put back |
| **P2** | settings, exceptions, acknowledgements: verbs, files, console; the evidence fingerprint | an accepted finding comes back when its object changes |
| **P3** | the `cmdb` match language and the hourly pass; contract scenarios; `rules check` in the managers' CI | an end date crossing seven days is a critical the same hour |
| **P4** | telling: notices through the peer, the digest, folding, maintenance; the summary to the site | a burst of 40 findings from one change is one mail |
| **P5** | a change's preview lists findings; the Rules page; an Environment's own rules | a change that would open a weakness says so before Apply |

## Open questions

In priority order: the first ones shape the rest.

| # | Question | Proposal |
|---|---|---|
| 1 | **Who writes the conditions**: one `env-health` on `env-control` (a new, small writer), each manager in its own report, or the site's health-manager over the peer? | **`env-health`** (D1, D8): one writer, as ADR-041 D2 decided for the site; works while the mothership is down; keeps object names in the Environment |
| 2 | **Improvement hints**: a third severity `notice` that is not a condition, or `upkeep` warnings like any other? | **`notice`** (D5): stored and listed, never colours, never mailed. Otherwise hints make every Environment yellow and drown the real warnings, as the CVE scores did on the Health page |
| 3 | **Kind and type**: is the split right (kind = why a rule exists, type = ADR-041's condition type), and should security weaknesses be `vulnerability` (beside, but apart from, CVE scores) and exposures `threat`? | **Yes** (D5). Alternative: a new type `exposure`; it would need a change in ADR-041 and every reader |
| 4 | **Who is mailed**: the Environment's administrators through the peer, the site owner, or both? | **The Environment's administrators** for their findings (D10); **the site owner sees the summary** through the site's own health and its `notify` records (D11), so a site decides itself whether a Stack's critical is mailed to it |
| 5 | **What goes up to the site**: counts and rule titles only, or the findings with object names? | **Counts and titles** (D11). An Environment can belong to a customer; their repository and account names are theirs |
| 6 | **The rules file**: its own `stack-rules.json` named by the descriptor, or a `rules` key in `cmdb-model.json` like `lists`? | **Its own file**: rules change more often than the model, which the CMDB checks against stored objects; ADR-049 ships rules beside, not inside, the metamodel |
| 7 | **An exception comes back when its object changes**: by the evidence fingerprint over the fields the rule declares, or never (only by date)? | **By fingerprint** (D9): an exception for "this token never ends" should not cover the same token once it has more scopes |
| 8 | **Impact along relations**: is "what depends on it" in the finding (D6 `dependants`) enough, or should ADR-049's spread run on the Environment CMDB (a token ending impacts its secrets, they impact their pipelines)? | **`dependants` now**; the spread later, if folding by cause (D10) turns out not to be enough |
| 9 | **How often**: nightly, after each change, and an hourly CMDB-only pass? | **Yes, all three** (D7). The hourly pass reads only the CMDB, so it costs nothing on the applications |
| 10 | **Findings in a change's preview**: required of every manager, or optional? | **Optional** (D13), required of a manager whose rules include security rules about what its verbs set |
| 11 | **A score**: should security findings sum into a level per Stack, as ADR-045 does for CVEs? | **No** for now; the worst severity is the level. Revisit when there are enough rules to compare Environments |
| 12 | **May an Environment switch a security rule off or lower it?** | **Yes, with a note**; listed under *Rules changed here* and sent up in the summary (D9, D11). Forbidding it pushes people to accept every finding one by one instead |
