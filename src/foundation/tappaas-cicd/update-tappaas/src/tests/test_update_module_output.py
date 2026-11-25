"""update_module() prefixes its lines only when asked (python3 -m unittest)."""

import io
import os
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from update_tappaas import main  # noqa: E402


class Prefix(unittest.TestCase):
    def _run(self, prefix: bool) -> tuple[str, list, list]:
        with tempfile.TemporaryDirectory() as d:
            stub = os.path.join(d, "mm")
            with open(stub, "w") as f:
                f.write("#!/bin/sh\necho first\necho 'DEFERRED: m disk needs a reboot'\n"
                        "echo 'TEST-WARN: m: still failing'\necho last\n")
            os.chmod(stub, 0o755)
            main.DEFERRED_CHANGES.clear()
            main.TEST_WARNINGS.clear()
            out = io.StringIO()
            with mock.patch.object(main, "MODULE_MANAGER_CMD", stub), mock.patch.object(sys, "stdout", out):
                ok = main.update_module("m", prefix=prefix)
            self.assertTrue(ok)
            return out.getvalue(), list(main.DEFERRED_CHANGES), list(main.TEST_WARNINGS)

    def test_serial_lines_are_not_prefixed(self):
        text, deferred, warns = self._run(False)
        self.assertNotIn("[m]", text)
        self.assertEqual(deferred, ["m disk needs a reboot"])
        self.assertEqual(warns, ["m: still failing"])

    def test_parallel_lines_are_all_prefixed(self):
        text, _, _ = self._run(True)
        lines = [l for l in text.splitlines() if l]
        self.assertTrue(all(l.startswith("[m] ") for l in lines), lines)


if __name__ == "__main__":
    unittest.main()
