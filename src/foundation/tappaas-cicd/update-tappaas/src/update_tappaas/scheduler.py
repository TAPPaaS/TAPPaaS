"""Run module updates in dependsOn order, several at a time.

The app phase of a sweep used to update one module after another, so a site
with 25 apps waited for each one's snapshot, apply, readiness and tests in turn,
although most of them have nothing to do with each other. Here a module starts
as soon as every module it depends on has finished, with at most `concurrency`
updates in flight (site.json updateConcurrency, 4 unless a site sets it). With
concurrency 1 the order is exactly the serial one (topological, ties by name).

What the caller supplies, so this stays testable without a site:
  run(module)   -> bool   one module's update (True = it succeeded)
  probe()       -> list   the shared-dependency check; non-empty = down
  stop()        -> bool   an operator asked the run to stop

Between modules the shared-dependency probe runs as before. When it finds a
service down, nothing new starts, the updates in flight finish, and the culprit
is the module that just finished — or, when others were running at the same
time, one of them: the result names them all rather than guess.
"""

from __future__ import annotations

import threading
from dataclasses import dataclass, field
from typing import Callable


@dataclass
class ScheduleResult:
    failed: list[str] = field(default_factory=list)
    not_attempted: list[str] = field(default_factory=list)
    # Set when the probe found a shared service down.
    down: bool = False
    culprit: str | None = None          # the module that finished just before
    suspects: list[str] = field(default_factory=list)  # culprit + those in flight then
    failures: list = field(default_factory=list)
    last_good: str | None = None
    order: list[str] = field(default_factory=list)      # start order, for the log


def schedule(
    modules: list[str],
    deps: dict[str, list[str]],
    run: Callable[[str], bool],
    probe: Callable[[], list],
    stop: Callable[[], bool] = lambda: False,
    concurrency: int = 1,
    last_good: str | None = None,
) -> ScheduleResult:
    """Update `modules` (already topologically sorted by the caller); `deps`
    maps a module to the modules in this list it must wait for. A dependency
    that failed still releases its dependents — a failed update was rolled back
    to its snapshot, so the provider runs as before, exactly as in the serial
    sweep."""
    concurrency = max(1, int(concurrency))
    res = ScheduleResult(last_good=last_good)
    rank = {m: i for i, m in enumerate(modules)}
    waiting = {m: {d for d in deps.get(m, []) if d in rank and d != m} for m in modules}
    pending = list(modules)
    running: set[str] = set()
    cond = threading.Condition()
    halted = False

    def ready() -> list[str]:
        return [m for m in pending if not waiting[m]]

    def worker(m: str) -> None:
        nonlocal halted
        ok = False
        try:
            ok = run(m)
        except Exception:  # an unexpected crash in one update fails that module only
            ok = False
        failures = probe()
        with cond:
            running.discard(m)
            if not ok:
                res.failed.append(m)
            if failures and not res.down:
                res.down = True
                res.culprit = m
                res.suspects = [m] + sorted(running, key=rank.get)
                res.failures = failures
                halted = True
            elif not failures and not res.down:
                res.last_good = m
            for other in pending:
                waiting[other].discard(m)
            cond.notify_all()

    threads: list[threading.Thread] = []
    with cond:
        while True:
            if not halted and stop():
                halted = True
            if halted:
                break
            r = ready()
            if not r and not running and pending:
                # A dependency cycle (topological_sort appends those modules at
                # the end): nothing will ever release them, so go on serially.
                r = [pending[0]]
            starts = r[: concurrency - len(running)]
            for m in starts:
                pending.remove(m)
                running.add(m)
                res.order.append(m)
                t = threading.Thread(target=worker, args=(m,), name=f"update-{m}", daemon=True)
                threads.append(t)
                t.start()
            if not pending and not running:
                break
            if not starts:
                cond.wait()
        # Halted or done: let what is in flight finish.
        while running:
            cond.wait()
    for t in threads:
        t.join()
    res.not_attempted = sorted(pending, key=rank.get)
    return res
