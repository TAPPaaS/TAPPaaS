"""The second factor on a route: the TAPPaaS second-factor flow,
a gate that runs it, and the check that the gate asks for it."""

from __future__ import annotations

import contextlib
import io
import unittest
from types import SimpleNamespace

from identity_controller.authentik_cli import cmd_app_mfa_check
from identity_controller.authentik_manager import (
    MFA_FLOW_SLUG,
    MFA_TOTP_SETUP_STAGE_NAME,
    MFA_VALIDATE_STAGE_NAME,
    MFA_WEBAUTHN_SETUP_STAGE_NAME,
    ProxyApp,
)
from test.test_authentik_manager import _make_manager

VALIDATE = "/stages/authenticator/validate/"
TOTP = "/stages/authenticator/totp/"
WEBAUTHN = "/stages/authenticator/webauthn/"


def _fresh() -> dict:
    """Nothing of ours exists: every ensure creates."""
    return {
        ("GET", "/flows/instances/"): {"results": []},
        ("POST", "/flows/instances/"): {"pk": "MFAFLOW"},
        ("GET", TOTP): {"results": []},
        ("POST", TOTP): {"pk": "TOTP"},
        ("GET", WEBAUTHN): {"results": []},
        ("POST", WEBAUTHN): {"pk": "WEBAUTHN"},
        ("GET", VALIDATE): {"results": []},
        ("POST", VALIDATE): {"pk": "VALIDATE"},
        ("GET", "/flows/bindings/"): {"results": []},
        ("POST", "/flows/bindings/"): {"pk": "B"},
    }


def _converged() -> dict:
    return {
        ("GET", "/flows/instances/"): {"results": [
            {"pk": "MFAFLOW", "slug": MFA_FLOW_SLUG, "designation": "authorization"}]},
        ("GET", TOTP): {"results": [{"pk": "TOTP", "name": MFA_TOTP_SETUP_STAGE_NAME}]},
        ("GET", WEBAUTHN): {"results": [{"pk": "WEBAUTHN", "name": MFA_WEBAUTHN_SETUP_STAGE_NAME}]},
        ("GET", VALIDATE): {"results": [{
            "pk": "VALIDATE", "name": MFA_VALIDATE_STAGE_NAME,
            "device_classes": ["totp", "webauthn"], "not_configured_action": "configure"}]},
        ("GET", "/flows/bindings/"): {"results": [
            {"pk": "B", "target": "MFAFLOW", "stage": "VALIDATE", "order": 10}]},
    }


def _posted(calls, path):
    return [c["json"] for c in calls if c["method"] == "POST" and c["path"] == path]


class TestMfaFlowEnsure(unittest.TestCase):
    def test_creates_an_authorization_flow_for_signed_in_users(self):
        mgr, calls = _make_manager(_fresh())
        res = mgr.mfa_flow_ensure()
        self.assertTrue(res["created"])
        self.assertEqual(res["flow_pk"], "MFAFLOW")
        flow = _posted(calls, "/flows/instances/")[0]
        self.assertEqual(flow["slug"], MFA_FLOW_SLUG)
        # Authorization, not authentication: it runs for a user already signed
        # in to Authentik (with a password alone, for another app) too.
        self.assertEqual(flow["designation"], "authorization")
        self.assertEqual(flow["authentication"], "require_authenticated")

    def test_validation_asks_for_totp_or_webauthn_every_time(self):
        mgr, calls = _make_manager(_fresh())
        mgr.mfa_flow_ensure()
        stage = _posted(calls, VALIDATE)[0]
        self.assertEqual(sorted(stage["device_classes"]), ["totp", "webauthn"])
        self.assertEqual(stage["last_auth_threshold"], "seconds=0")

    def test_a_user_without_a_device_is_sent_to_enrol_one(self):
        mgr, calls = _make_manager(_fresh())
        mgr.mfa_flow_ensure()
        stage = _posted(calls, VALIDATE)[0]
        self.assertEqual(stage["not_configured_action"], "configure")
        self.assertEqual(stage["configuration_stages"], ["TOTP", "WEBAUTHN"])
        self.assertEqual(_posted(calls, TOTP)[0]["name"], MFA_TOTP_SETUP_STAGE_NAME)
        self.assertEqual(_posted(calls, WEBAUTHN)[0]["name"], MFA_WEBAUTHN_SETUP_STAGE_NAME)

    def test_the_validation_stage_is_bound_into_the_flow(self):
        mgr, calls = _make_manager(_fresh())
        res = mgr.mfa_flow_ensure()
        self.assertTrue(res["binding_created"])
        b = _posted(calls, "/flows/bindings/")[0]
        self.assertEqual((b["target"], b["stage"], b["order"]), ("MFAFLOW", "VALIDATE", 10))

    def test_a_second_run_creates_nothing_and_reconciles_in_place(self):
        mgr, calls = _make_manager(_converged())
        res = mgr.mfa_flow_ensure()
        self.assertFalse(res["created"])
        self.assertFalse(res["binding_created"])
        self.assertFalse([c for c in calls if c["method"] == "POST"])
        patched = {c["path"] for c in calls if c["method"] == "PATCH"}
        self.assertIn(f"/flows/instances/{MFA_FLOW_SLUG}/", patched)
        self.assertIn(f"{VALIDATE}VALIDATE/", patched)


class TestGateWithSecondFactor(unittest.TestCase):
    def _routes(self) -> dict:
        r = _fresh()
        # One list for every slug lookup: the default flows resolve to it too.
        r[("GET", "/flows/instances/")] = {"results": [{"pk": "DEFAULTFLOW"}]}
        r.update({
            ("GET", "/providers/proxy/"): {"results": []},
            ("POST", "/providers/proxy/"): {"pk": 5},
            ("GET", "/core/applications/"): {"results": []},
            ("POST", "/core/applications/"): {"pk": "APP"},
        })
        return r

    def test_an_mfa_gate_is_authorized_by_the_second_factor_flow(self):
        mgr, calls = _make_manager(self._routes())
        mgr.proxy_app_ensure(ProxyApp(name="c", slug="console-foo",
                                      external_host="https://console.foo.example", mfa=True))
        self.assertTrue(_posted(calls, VALIDATE), "the flow's stage is ensured")
        self.assertEqual(_posted(calls, "/providers/proxy/")[0]["authorization_flow"], "MFAFLOW")

    def test_an_mfa_gate_takes_no_app_password(self):
        mgr, calls = _make_manager(self._routes())
        mgr.proxy_app_ensure(ProxyApp(name="c", slug="c", external_host="https://c", mfa=True))
        self.assertFalse(_posted(calls, "/providers/proxy/")[0]["intercept_header_auth"])

    def test_a_gate_without_it_is_unchanged(self):
        mgr, calls = _make_manager(self._routes())
        mgr.proxy_app_ensure(ProxyApp(name="c", slug="c", external_host="https://c"))
        prov = _posted(calls, "/providers/proxy/")[0]
        self.assertTrue(prov["intercept_header_auth"])
        self.assertEqual(prov["authorization_flow"], "DEFAULTFLOW")
        self.assertFalse(_posted(calls, VALIDATE), "no second-factor objects for a plain gate")


class TestAppMfaProblems(unittest.TestCase):
    def _routes(self, *, flow="MFAFLOW", header=False, classes=("totp", "webauthn")) -> dict:
        r = _converged()
        r[("GET", "/flows/instances/")] = {"results": [
            {"pk": "MFAFLOW", "slug": MFA_FLOW_SLUG},
            {"pk": "IMPLICIT", "slug": "default-provider-authorization-implicit-consent"}]}
        r[("GET", VALIDATE)]["results"][0]["device_classes"] = list(classes)
        r.update({
            ("GET", "/core/applications/"): {"results": [{"pk": "APP", "slug": "c", "provider": 5}]},
            ("GET", "/providers/proxy/"): {"results": [
                {"pk": 5, "authorization_flow": flow, "intercept_header_auth": header}]},
        })
        return r

    def test_a_gate_that_asks_has_no_problems(self):
        mgr, _ = _make_manager(self._routes())
        self.assertEqual(mgr.app_mfa_problems("c"), [])

    def test_the_default_flow_is_a_problem(self):
        mgr, _ = _make_manager(self._routes(flow="IMPLICIT"))
        p = mgr.app_mfa_problems("c")
        self.assertEqual(len(p), 1)
        self.assertIn("default-provider-authorization-implicit-consent", p[0])

    def test_header_auth_is_a_problem(self):
        mgr, _ = _make_manager(self._routes(header=True))
        self.assertIn("app password", mgr.app_mfa_problems("c")[0])

    def test_a_stage_without_totp_or_webauthn_is_a_problem(self):
        mgr, _ = _make_manager(self._routes(classes=("static",)))
        self.assertIn("no stage", mgr.app_mfa_problems("c")[0])

    def test_a_missing_app_is_a_problem(self):
        mgr, _ = _make_manager(self._routes())
        self.assertIn("no application", mgr.app_mfa_problems("other")[0])

    def test_the_cli_check_exits_1_with_the_reasons(self):
        mgr, _ = _make_manager(self._routes(flow="IMPLICIT"))
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = cmd_app_mfa_check(mgr, SimpleNamespace(slug="c"))
        self.assertEqual(rc, 1)
        self.assertIn("not the second-factor flow", out.getvalue())

    def test_the_cli_check_exits_0_when_it_asks(self):
        mgr, _ = _make_manager(self._routes())
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(cmd_app_mfa_check(mgr, SimpleNamespace(slug="c")), 0)


if __name__ == "__main__":
    unittest.main()
