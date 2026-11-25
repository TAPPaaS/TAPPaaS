"""Unit tests for update_tappaas.scheduler (python3 -m unittest, no site needed)."""

import os
import sys
import threading
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from update_tappaas.scheduler import schedule  # noqa: E402


class Recorder:
    """A fake module update: records start/end, sleeps, tracks peak overlap."""

    def __init__(self, fail=(), sleep=0.02, crash=()):
        self.fail, self.sleep, self.crash = set(fail), sleep, set(crash)
        self.events, self.lock = [], threading.Lock()
        self.inflight, self.peak = 0, 0

    def __call__(self, m):
        with self.lock:
            self.events.append(("start", m))
            self.inflight += 1
            self.peak = max(self.peak, self.inflight)
        time.sleep(self.sleep)
        with self.lock:
            self.inflight -= 1
            self.events.append(("end", m))
        if m in self.crash:
            raise RuntimeError("boom")
        return m not in self.fail

    def started(self):
        return [m for e, m in self.events if e == "start"]

    def end_before_start(self, a, b):
        return self.events.index(("end", a)) < self.events.index(("start", b))


MODS = ["a", "b", "c", "d", "e"]
DEPS = {"c": ["a"], "d": ["c"], "e": ["b"]}


class Serial(unittest.TestCase):
    def test_concurrency_one_keeps_the_serial_order(self):
        r = Recorder()
        res = schedule(MODS, DEPS, r, probe=lambda: [], concurrency=1)
        self.assertEqual(r.started(), MODS)
        self.assertEqual(r.peak, 1)
        self.assertEqual(res.failed, [])
        self.assertEqual(res.not_attempted, [])
        self.assertEqual(res.last_good, "e")

    def test_a_failed_module_still_releases_its_dependents(self):
        r = Recorder(fail={"a"})
        res = schedule(MODS, DEPS, r, probe=lambda: [], concurrency=1)
        self.assertEqual(res.failed, ["a"])
        self.assertIn("c", r.started())

    def test_a_crash_fails_that_module_only(self):
        r = Recorder(crash={"b"})
        res = schedule(MODS, DEPS, r, probe=lambda: [], concurrency=2)
        self.assertEqual(res.failed, ["b"])
        self.assertEqual(sorted(r.started()), MODS)


class Parallel(unittest.TestCase):
    def test_runs_up_to_n_at_once_and_waits_for_providers(self):
        r = Recorder(sleep=0.05)
        res = schedule(MODS, DEPS, r, probe=lambda: [], concurrency=3)
        self.assertEqual(sorted(r.started()), MODS)
        self.assertLessEqual(r.peak, 3)
        self.assertGreaterEqual(r.peak, 2)
        for mod, providers in DEPS.items():
            for p in providers:
                self.assertTrue(r.end_before_start(p, mod), f"{p} must end before {mod} starts")
        self.assertEqual(res.not_attempted, [])

    def test_independent_modules_overlap(self):
        r = Recorder(sleep=0.1)
        t0 = time.monotonic()
        schedule(["x", "y", "z", "w"], {}, r, probe=lambda: [], concurrency=4)
        self.assertLess(time.monotonic() - t0, 0.3)
        self.assertEqual(r.peak, 4)

    def test_a_cycle_does_not_hang(self):
        r = Recorder()
        res = schedule(["p", "q"], {"p": ["q"], "q": ["p"]}, r, probe=lambda: [], concurrency=2)
        self.assertEqual(sorted(r.started()), ["p", "q"])
        self.assertEqual(res.not_attempted, [])


class Probe(unittest.TestCase):
    def test_serial_down_halts_and_names_the_culprit(self):
        calls = {"n": 0}

        def probe():
            calls["n"] += 1
            return [{"dependency": "unbound-dns"}] if calls["n"] == 2 else []

        r = Recorder()
        res = schedule(MODS, DEPS, r, probe=probe, concurrency=1, last_good="network")
        self.assertTrue(res.down)
        self.assertEqual(res.culprit, "b")
        self.assertEqual(res.suspects, ["b"])
        self.assertEqual(res.last_good, "a")
        self.assertEqual(res.not_attempted, ["c", "d", "e"])

    def test_parallel_down_names_the_modules_in_flight_too(self):
        gate = threading.Event()

        def run(m):
            if m == "slow":
                gate.wait(2)
            return True

        def probe():
            if not gate.is_set():
                gate.set()
                return [{"dependency": "opnsense"}]
            return []

        res = schedule(["fast", "slow", "later"], {"later": ["fast"]}, run, probe=probe, concurrency=2)
        self.assertTrue(res.down)
        self.assertEqual(res.culprit, "fast")
        self.assertEqual(res.suspects, ["fast", "slow"])
        self.assertEqual(res.not_attempted, ["later"])

    def test_stop_starts_nothing_new_and_lets_running_finish(self):
        r = Recorder(sleep=0.05)
        stops = {"n": 0}

        def stop():
            stops["n"] += 1
            return stops["n"] > 1

        res = schedule(MODS, DEPS, r, probe=lambda: [], stop=stop, concurrency=2)
        self.assertEqual(r.started(), ["a", "b"])
        self.assertEqual([e for e in r.events if e[0] == "end"], [("end", "a"), ("end", "b")]
                         if r.events.index(("end", "a")) < r.events.index(("end", "b"))
                         else [("end", "b"), ("end", "a")])
        self.assertEqual(res.not_attempted, ["c", "d", "e"])


if __name__ == "__main__":
    unittest.main()
