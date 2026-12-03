# itsm-manager

The site's **request queue**: what an Environment asks the site for, and a site administrator
approves or refuses. Today one kind of request: a module whose definition lets an Environment ask
for it (`environmentMayRequest`), installed in that Environment once it is approved.

## How a request comes

An Environment's administrator asks from the Environment Console (a wizard's step, or the
foundation-manager's `module request`). The foundation peer refuses at once what can never be
granted, and otherwise records the request here as a site job:

- the module must say `environmentMayRequest` in its definition;
- only the fields it lists there may be set;
- the instance is named `<environment>-<name>` and goes into that Environment;
- an Environment may hold at most `most` of the module;
- a name the site already has, or one asked for already, is refused.

The Environment reads back where its requests stand (`GET /api/v1/requests` on the peer); the
wizard's step ticks when the module is among the Environment's, running.

## Verbs

| Verb | Does |
|---|---|
| `request list [--environment E] [--json]` | the requests, waiting ones first |
| `request show <id> [--json]` | one in full |
| `request approve <id> [--apply]` | installs the module in the Environment that asked (`module-manager add … --environment E --instance N`), with the fields it set; the request is then installed, or failed |
| `request refuse <id> --why <sentence> [--apply]` | refuses it; the Environment reads the reason |
| `request add <module> --environment E --name N [--set f=v]… --why W [--by B] [--apply]` | records a request; the peer's call |

Every change previews without `--apply` (exit 2). The records are `config/requests/<id>.json`; these
verbs are the only way they change, one change at a time (a lock in that folder; the install itself
runs outside it). Who asked and who approved are both on the record, and the job in Activity.

What is never granted is refused when asked and again at approval: a field the module does not
list, a value starting with `-`, a name that belongs to another Environment (the longest
Environment name it starts with is the one that may ask), and more than the module's `most`. An
installed request counts toward `most` while its instance is there. A request left approved
because its install stopped half-way may be approved or refused again once that job is gone.

## Not yet

A Requests page of its own (approve and refuse are the manager's buttons, as for every manager),
the room check before an install, the site owner told of a new request, removing an instance
by request, and approval by itself when the person asking is proven to be a site administrator.

## Test

`./test.sh`: the checks (unit) and the verbs over a temp config with a fake module-manager.
