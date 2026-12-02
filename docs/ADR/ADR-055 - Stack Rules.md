# ADR-055 — Stack Rules

| | |
|---|---|
| **Status** | **Moved** (2026-12-02). A stub: what the open platform still provides. The design of Stack rules is a paid module's, kept with its code in `TAPPaaSBiz/TAPPaaSBiz` (its ADR-002) |
| **Version** | 1.0 (stub of v1.0) |
| **Date** | 2026-12-02 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Still amends ADR-040 D13 (a `findings` field on the root `object` of an Environment CMDB). Builds on ADR-041 and ADR-049, unchanged. |
| **Changelog** | v1.0 (2026-12-02): **moved** with the Environment manager to `TAPPaaSBiz/TAPPaaSBiz`. This stub keeps the decision numbers that the open code cites, each cut to what the open platform provides. v0.1–v1.0 (2026-11-29 to 2026-11-30): the full design, kept in the history of this file. |

A Stack manager (ADR-054) declares standing rules as data, and their findings become health
conditions in its Environment's CMDB. The engine and the formats are open code in the platform; the
rules themselves come with the Stack managers.

## What the open platform provides

| Decision | What is open | Where it is described |
|---|---|---|
| **D1** One engine | `lib/ts` `stack-rules.ts`: the rule record, its check against the installed models, the built-in rules, templates, the finding's shape. `env-health` (`ui/src/envhealth.ts`), which gathers findings, decides each one's cause and writes conditions, is part of the console code | `lib/ts/README.md`, *Stack rules* |
| **D4** The match language | `match` over the Environment CMDB, on `health-records.ts`'s predicates, with `not`, `count` and a relation's own attributes; also what a wizard's `done` uses | `lib/ts/README.md` |
| **D6** The finding and its cause | a report after an applied verb is a change with the console's job and actor (`lib/ts` `job.ts`), so a manager's own change is never marked as drift; the cause is read from the CMDB's change rows and drift mark | `lib/ts/README.md`; `cmdb-controller/README.md` |
| **D7** When rules run | after every applied job the console assesses the objects it touched | `ui/src/envmain.ts` |
| **D8** Findings in the CMDB | cmdb-controller's environment mode has a health writer token that may write `findings`, `conditions`, `acknowledgements` and `flapping` on any class, and nothing else | `cmdb-controller/README.md` |
| **D12** The Health page | the console shows the Stacks' findings worst first, with sentence, cause and fixes (`GET /api/v1/cmdb/findings`) | the console's code |
| **D13** The manager contract | a descriptor's `rules` names `stack-rules.json` beside `cmdb-model.json` (`stack-deploy.sh` writes it); `drift --json` version 2 carries findings | `lib/ts/README.md`; the Stack manager template |
| **D14** The rule set's hash | each assessment records a hash of the active rules | `ui/src/envhealth.ts` |

## Moved

Everything else (the rule record's full design, causes, settings and exceptions, telling, what the
site sees, soundness and the phases) is in `TAPPaaSBiz/TAPPaaSBiz` ADR-002.
