"""How long a sign-in to a forward-auth gate lasts: hours=12 for every gate
proxy-app-ensure makes or reconciles, in one place, overridable per gate."""

from __future__ import annotations

import contextlib
import io
import unittest
from unittest.mock import MagicMock, patch

from identity_controller import authentik_cli
from identity_controller.authentik_manager import (
    GATE_SESSION_VALIDITY,
    ProxyApp,
    gate_session_duration,
)
from test.test_authentik_manager import _make_manager


def _routes(existing: bool) -> dict:
    return {
        ("GET", "/flows/instances/"): {"results": [{"pk": "FLOW"}]},
        ("GET", "/providers/proxy/"): {"results": [
            {"pk": 7, "name": "app", "access_token_validity": "hours=1"}] if existing else []},
        ("POST", "/providers/proxy/"): {"pk": 7},
        ("GET", "/core/applications/"): {"results": [
            {"pk": "APP", "slug": "app", "provider": 7}] if existing else []},
        ("POST", "/core/applications/"): {"pk": "APP"},
    }


def _provider_body(calls) -> dict:
    return next(c["json"] for c in calls
                if c["method"] in ("POST", "PATCH") and c["path"].startswith("/providers/proxy/"))


class TestGateSession(unittest.TestCase):
    def test_the_default_is_twelve_hours(self):
        self.assertEqual(GATE_SESSION_VALIDITY, "hours=12")

    def test_a_new_gate_lasts_twelve_hours(self):
        mgr, calls = _make_manager(_routes(existing=False))
        mgr.proxy_app_ensure(ProxyApp(name="app", slug="app", external_host="https://app"))
        self.assertEqual(_provider_body(calls)["access_token_validity"], "hours=12")

    def test_a_gate_made_before_is_brought_to_twelve_hours(self):
        mgr, calls = _make_manager(_routes(existing=True))
        mgr.proxy_app_ensure(ProxyApp(name="app", slug="app", external_host="https://app"))
        body = _provider_body(calls)
        self.assertEqual(calls[[c.get("json") for c in calls].index(body)]["method"], "PATCH")
        self.assertEqual(body["access_token_validity"], "hours=12")

    def test_a_gate_may_set_its_own(self):
        mgr, calls = _make_manager(_routes(existing=False))
        mgr.proxy_app_ensure(ProxyApp(name="app", slug="app", external_host="https://app",
                                      session_validity="1d"))
        self.assertEqual(_provider_body(calls)["access_token_validity"], "days=1")

    def test_an_unknown_duration_is_refused_before_anything_is_sent(self):
        # Authentik drops an unknown key without a word: the gate would get
        # next to no session.
        mgr, calls = _make_manager(_routes(existing=False))
        with self.assertRaises(ValueError):
            mgr.proxy_app_ensure(ProxyApp(name="app", slug="app", external_host="https://app",
                                          session_validity="hour=12"))
        self.assertFalse([c for c in calls if c["method"] in ("POST", "PATCH")])

    def test_durations(self):
        self.assertEqual(gate_session_duration(None), "hours=12")
        self.assertEqual(gate_session_duration("12h"), "hours=12")
        self.assertEqual(gate_session_duration("hours=8;minutes=30"), "hours=8;minutes=30")
        for bad in ("0m", "31d", "12x", "hours=12;hours=1"):
            with self.assertRaises(ValueError, msg=bad):
                gate_session_duration(bad)


class TestCliSessionValidity(unittest.TestCase):
    def _run(self, *extra):
        """The ProxyApp proxy-app-ensure hands the manager, and main's exit code."""
        with patch.object(authentik_cli, "_make_manager", MagicMock()) as mk, \
                contextlib.redirect_stdout(io.StringIO()):
            mgr = mk.return_value.__enter__.return_value
            mgr.proxy_app_ensure.return_value = MagicMock(slug="app", provider_pk=7, application_pk="APP")
            rc = authentik_cli.main(["proxy-app-ensure", "app", "--external-host", "https://app", *extra])
        call = mgr.proxy_app_ensure.call_args
        return (call.args[0] if call else None), rc, mk

    def test_the_cli_defaults_to_twelve_hours(self):
        app, rc, _ = self._run()
        self.assertEqual((rc, app.session_validity), (0, "hours=12"))

    def test_the_cli_takes_an_override(self):
        app, _, _ = self._run("--session-validity", "8h")
        self.assertEqual(app.session_validity, "hours=8")

    def test_the_cli_refuses_a_bad_one_before_connecting(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as cm:
            self._run("--session-validity", "hour=12")
        self.assertEqual(cm.exception.code, 2)


if __name__ == "__main__":
    unittest.main()
