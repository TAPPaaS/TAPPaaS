# ADR-056 — Stack Manager Wizards

| | |
|---|---|
| **Status** | **Moved** (2026-12-02). A stub: what the open platform still provides. The design of Stack manager wizards is a paid module's, kept with its code in `TAPPaaSBiz/TAPPaaSBiz` (its ADR-003) |
| **Version** | 1.1 (stub of v1.0) |
| **Date** | 2026-12-02 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Builds on ADR-034 D10 (the site console's Setup wizard), unchanged. |
| **Changelog** | v1.1 (2026-12-03): D5: the wizards are on the console's Wizards page, no longer menu entries. v1.0 (2026-12-02): **moved** with the Environment manager to `TAPPaaSBiz/TAPPaaSBiz`. This stub keeps the decision numbers that the open code cites, each cut to what the open platform provides. v0.1–v1.0 (2026-11-29 to 2026-11-30): the full design, kept in the history of this file. |

A Stack manager (ADR-054) may declare wizards in its model file: an ordered checklist of its own and
other managers' verbs, run as jobs. The console code that reads and runs them is open.

## What the open platform provides

| Decision | What is open | Where |
|---|---|---|
| **D1** Wizards in the model file | the console reads a manager's `wizards` (title, path, answers, steps) from its `cmdb-model.json` and leaves out a malformed one | `ui/src/envcmdb.ts`, `ui/src/envwizard.ts` |
| **D3** State from the records | a step is done when its `done` matches in the Environment CMDB (ADR-055 D4's match), so a wizard resumes from what it made; nothing about progress is stored | `ui/src/envwizard.ts`; `GET /api/v1/cmdb/wizards/<path>` |
| **D5** The Wizards page | a manager's wizards are panels on the console's Wizards page, under its Stack's name; a panel's button opens the wizard as a dialog | `ui/web/src/envwizards.tsx`, `ui/web/src/envwizard.tsx` |
| **D6** Secrets | an answer or field of kind secret is handed to the verb on standard input and never kept or shown | the console's job runner |

Every step is a verb with its preview and apply, run as the signed-in administrator; a wizard can do
nothing the verbs cannot.

## Moved

The rest (answers, steps across managers, Run all, asking the site for a module through a request
queue, the check at the end, the phases) is in `TAPPaaSBiz/TAPPaaSBiz` ADR-003. When the site's
request queue is built, its manager, the peer's route and the `environmentMayRequest` field are open
code, and are described with them.
