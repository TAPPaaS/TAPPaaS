"""outpost-attach picks the app by slug client-side (#947)."""

import argparse
import contextlib
import io
import unittest
from unittest.mock import MagicMock

from identity_controller import authentik_cli as cli
from identity_controller.authentik_manager import AuthentikManager

# Authentik ignores ?slug= and serves a cached list: the asked-for app is not first.
APPS = [
    {"slug": "webhost", "provider": 16},
    {"slug": "console", "provider": 15},
    {"slug": "bare", "provider": None},
]


def _mgr() -> MagicMock:
    mgr = MagicMock()
    mgr._applications.return_value = APPS
    mgr._find_by_field.side_effect = AuthentikManager._find_by_field
    return mgr


class TestOutpostAttach(unittest.TestCase):
    def test_attaches_the_named_apps_provider(self):
        mgr = _mgr()
        with contextlib.redirect_stdout(io.StringIO()):
            rc = cli.cmd_outpost_attach(mgr, argparse.Namespace(slug="console"))
        self.assertEqual(rc, 0)
        mgr.outpost_attach_provider.assert_called_once_with(15)

    def test_unknown_slug_attaches_nothing(self):
        mgr = _mgr()
        with contextlib.redirect_stderr(io.StringIO()):
            rc = cli.cmd_outpost_attach(mgr, argparse.Namespace(slug="amp"))
        self.assertEqual(rc, 1)
        mgr.outpost_attach_provider.assert_not_called()

    def test_app_without_provider_attaches_nothing(self):
        mgr = _mgr()
        with contextlib.redirect_stderr(io.StringIO()):
            rc = cli.cmd_outpost_attach(mgr, argparse.Namespace(slug="bare"))
        self.assertEqual(rc, 1)
        mgr.outpost_attach_provider.assert_not_called()


if __name__ == "__main__":
    unittest.main()
