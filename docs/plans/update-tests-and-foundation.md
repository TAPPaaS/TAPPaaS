# Site update: the tests and the foundation phase — options

Status: proposal, 2026-11-25. Measured on hrossen (37 modules) at `updateConcurrency` 4.

## Where a quiet update spends its time now

Sweep D (16:14 in all, every dependency skip and build skip working):

| Phase | Time | Share |
|---|---|---|
| Foundation modules, one at a time | 9:27 | 58% |
| App modules, four at a time | 5:51 | 36% |
| Suspended-module pass, node reboot pass, summary | ~0:56 | 6% |

The foundation phase, per module (seconds):

| Module | Total | Snapshot | Pre-update test | Apply | Post-update test |
|---|---|---|---|---|---|
| cluster | 172 | 1 | 42 | 86 | 43 |
| network | 98 | 2 | 24 | 46 | 26 |
| backup | 80 | 0 | 4 | 72 | 4 |
| logging | 59 | 3 | 7 | 41 | 8 |
| identity | 53 | 3 | 4 | 38 | 7 |
| tappaas-cicd | 46 | 0 | 7 | 35 | 4 |
| tappaas1–3 (nodes) | 56 | 0 | 12 | 31 | 13 |
| templates | 3 | 1 | 0 | 2 | 0 |
| **Sum** | **567** | **10** | **100** | **351** | **105** |

So the next minutes are in the foundation phase: its tests (205 s) and four
applies (cluster, backup, network, logging: 245 s). In the app phase the tests
already overlap four ways, and inside one test run the dependency checks and the
module's own test.sh run side by side.

## What a pre-update test is for

1. **A gate.** A module whose pre-update test fails fatally is not updated
   (unless `--force`): an update on top of a broken guest is not attempted.
2. **A baseline.** A check that failed before and still fails after does not
   fail the update; it is reported once as `TEST-WARN`. Only a check that newly
   fails rolls the module back to its snapshot.

Dropping the pre-update test loses both, so it is not dropped. The options below
keep both roles, or move the baseline somewhere else.

## Options

### 1. The nodes side by side (safe, ~35 s)

`foundation_order` puts the node modules (tappaas1–3) right after `cluster`.
They do not depend on one another; each reconciles its own host. Run them
through the scheduler at the site's concurrency, as the app phase does, and keep
everything else in the foundation phase serial. Gain: ~56 s → ~20 s on three
nodes, more on bigger clusters.

### 2. cluster's live checks in parallel (safe, ~40 s)

cluster's test.sh still takes ~42 s per run with its source checks skipped. Its
node checks (sshd key-only, microcode and audit, guest start hook, notification
mails) ssh to each node one after another, four times over. Collect them in one
pass per node, all nodes at once, then grade. Gain ~20 s per run, twice per sweep.

### 3. The foundation applies (investigate first, 1–2 min)

cluster (86 s), backup (72 s), network (46 s) and logging (41 s) spend their
apply time in their own update.sh, not in dependency re-applies. Each needs a
look of its own: what it re-checks or re-writes on every run, and whether it can
compare before writing, as the dependency skip does for services. No numbers yet.

### 4. The baseline from the last run (largest, needs a decision)

For a module whose inputs are the same as at its last successful update (the
module's source tree, its config minus updateTime, the site files, the
tappaas-cicd tree: the same hash the dependency skip uses), skip the pre-update
test and take the baseline from that last update's post-update test, recorded
beside it.

- Gate: the last post-update test passed (or failed only what it failed before),
  so the guest was healthy when it was last updated. A guest that broke since is
  still caught: its post-update test fails a check its baseline passed, and the
  update rolls back (to a snapshot of a guest that was already broken).
- Baseline: a check that failed at the last update counts as known.
- Saves the pre-update test of every quiet module: ~100 s in the foundation
  phase, ~4:55 of serial app time (~1:15 at concurrency 4).

Risks to weigh:
- A check that started failing between updates for reasons outside the module
  (a provider, the network) rolls back a module whose update changed nothing.
  Today that check counts as pre-existing.
- Modules whose update.sh pulls a floating image tag change without any input
  changing. They should never count as quiet: a `pullsFloatingImage` mark in the
  module, or a list kept by the update.

## Recommendation

Do 1 and 2 now (safe, about a minute and a quarter together). Look into 3 one
module at a time, starting with cluster and backup. Decide 4 after that: it is
the largest saving, but it changes what an update treats as a known failure.
