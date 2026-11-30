# env-control

An Environment's control plane: a small NixOS VM, one per Environment, that the
Environment's Stack managers run on.

The foundation's own managers run on the mothership and manage what every
module declares: its VM, network, identity, backup and updates. A Stack (home,
ai, …) can bring managers of its own, which configure the inside of its
running modules: the libraries in Jellyfin, the models vLLM serves, who may use
what. Those managers run here, apart from every other Environment.

- **One per Environment.** It is installed the first time a Stack manager is
  installed in an Environment, and removed when the Environment is deleted.
  Removing the last Stack manager leaves it in place. `mgmt` has none.
- **Its name** is `env-control-<env>`, and `env-control` in the default
  Environment.
- **What runs on it** are Stack managers, each an application module of its
  Stack (see [services/stackHost](services/stackHost/README.md)). A module of
  another Environment is never placed on it.
- **Each manager runs as its own user**, never as `tappaas`, so the
  credentials its modules issued for it are readable by it alone.
- **State.** Each Stack keeps its config and desired state under
  `~tappaas/config/<stack>/`. The VM is backed up as a whole.
- **The Environment Console** runs on it, at `console.<environment domain>`
  (`console-<environment>.<domain>` in the default Environment), behind the
  identity gate, for the group `<environment>-admins` only. It offers the
  verbs of the Stack managers installed here, each run as the manager's own
  user, every change a job with its preview.
- **The Environment CMDB** runs on it too: what the modules of this
  Environment really hold, as each Stack manager reports it, in the classes
  that manager brings. Each manager reports with a token of its own and only
  its own classes; the console reads it.
- **Updates** come with the nightly run, like every module; each update also
  brings the console's and the CMDB's newest builds from the mothership.

Nothing to install by hand: install a Stack manager and the control plane comes
with it.

## env-health: the Stack rules' findings

`console env-health` (part of the console's build on env-control) is the one
writer of findings and conditions in the Environment CMDB (ADR-055):

```
console env-health assess [--objects <id>[,<id>]] [--cmdb-only] [--json]
console env-health list [--json]
console env-health show <object id> [--json]
```

`assess` reads each installed manager's rules (its `stack-rules.json`, and the
built-in ones every manager has) and its last sweep, decides the rules the CMDB
alone can decide, finds each finding's cause from the CMDB's drift mark (a
change made outside the manager: what it was and what it is), keeps a finding's
since and hits across runs, and writes `findings` and `conditions` on the
objects with the health token. A finding goes only when its rule decided and no
longer finds it; one its manager could not decide stays, and is unknown after 49
hours (3 for a CMDB rule). Each transition is a line of JSON on stdout.

It runs at the end of the nightly sweep, every hour (`env-health.timer`,
`--cmdb-only`), and after every applied job of a Stack manager in the
Environment Console: the console reads that manager's `drift --json` again into
its sweep file, then assesses, so a fix clears its finding at once. The health token is made once by `env-cmdb-health-token`:
`/var/lib/env-cmdb/tokens/env-health` names the writer to the CMDB, and
`/var/lib/env-cmdb/health-token` is the console group's copy. The Health page
lists the findings under *What the Stacks' rules found*.

Not yet: rule settings, accepted exceptions and acknowledgements; notices and
the digest; the summary to the site; a pass when a drift is detected; only the
objects a job touched (`--objects`) after a job.
