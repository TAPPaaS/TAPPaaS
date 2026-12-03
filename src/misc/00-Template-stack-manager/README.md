# 00-Template-stack-manager

A working Stack manager to copy. It manages the inside of its Stack's running
modules from the Environment's control plane (`env-control`): it reads what each
module holds, keeps a desired state, shows drift, and changes one thing on
request. Each verb appears in the Environment Console as a button.

How to write one from it, and what every Stack manager must do, is in
[README-stack-manager.md](../00-Template/README-stack-manager.md).

| File | What it is |
|---|---|
| `template-manager.json` | the module: an application on `env-control`, with `stackManager` |
| `src/main.ts` | the program: its verbs (`--help --json`), and the three functions to replace for your application (`probe`, `apply`, `reportOf`) |
| `cmdb-model.json` | its classes in the Environment CMDB |
| `install.sh`, `update.sh` | build it on the mothership and put it on `env-control` |
| `test.sh` | it is on `env-control` and answers as its own user |

It manages `template-app`, a module that does not exist: replace it with yours.

## Rules and the change report

- After every applied verb, report what changed as a **change**: spread
  `changeFields("<verb>")` (lib/ts `job.ts`) into the report. It names the verb
  and the console's job and actor; an observation instead would make the
  Environment CMDB mark your own change as drift.
- `drift --json` is **version 2** (`driftDocument()` in lib/ts
  `stack-rules.ts`): each difference from the desired state is a finding of
  the built-in rule `<stack>.drift`, on the object it is about; the version 1
  items stay under `drift`.
- Rules of your own go in `stack-rules.json` beside `cmdb-model.json`
  (`{"schema": 1, "rules": [...]}`); see lib/ts's README, *Stack rules*. Write a
  rule as `cmdb` (decided from what your report carries) where you can, and as
  `manager` only for what needs a live read.

## Wizards

A set-up of several steps is a **wizard** in `cmdb-model.json` (`wizards`, beside
`operations` and `lists`; this template's is *Set up items in a module*). The
Environment Console lists it in its menu under your Stack, after your lists, at
`/wizards/<path>`:

- `answers`: what is asked, once, in the words of an operation's fields (`label`,
  `hint`, `choose`, `also`, `multiple`, `free`), plus `default`, `pattern`,
  `required`, `kind` (`text`, `choice`, `switch`) and `when`. `pages` groups them.
- `steps`: your verbs in order, each with `values` by flag or `@positional`
  (templates over `{answers.<name>}`, `{environment}`, `{each}` and
  `{steps.<id>.name}`), optional `each` (once per value of an answer), `when`,
  `optional`, `makes` (a sentence of what it will make) and `done`: what the
  Environment CMDB holds once the step is done (`class`, `name`, `attr`,
  `related`, whose `to` may also match by `attr`), the same match language as the
  Stack rules. `done` may be a list of such matches: the step is done when any holds.
  With `"absent": true` a match is done when nothing matches it: a person gone, a
  membership ended. Values are text; "true", "false" and numbers also match the CMDB's
  typed values.
- A step may be another Stack's: `"stack": "foundation"` runs its verb with that
  Stack's installed manager (the console orders the steps; no manager calls another).
  Without that manager installed the step says so, and its `done` still ticks it.
- A step may wait for someone else (`waits`: whom, a sentence such as "the site's
  administrator, to let the team sign in"). It needs a `done`, may have a verb that
  helps meanwhile, and holds the steps after it until its `done` holds: put what does
  not need the wait before it.
- Nothing about a wizard's progress is stored: the answers are a draft in the
  browser, and a step is ticked when its `done` holds, so the wizard resumes after
  a reload. Each step runs as a job with its preview.
- Not offered yet: secret answers, `rows`, asking the site for a module, reopening a wizard on what it made, Run all, the check at the end.
