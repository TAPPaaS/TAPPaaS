"""The second factor on a route: the TAPPaaS second-factor flow, the gate's
own sign-in, a gate that runs both, and the check that the gate asks for it."""

from __future__ import annotations

import contextlib
import io
import unittest
from types import SimpleNamespace

from identity_controller.authentik_cli import cmd_app_mfa_check
from identity_controller.authentik_manager import (
    MFA_FLOW_SLUG,
    MFA_LAST_AUTH_THRESHOLD,
    MFA_SIGNIN_FLOW_SLUG,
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


def _site_login(*, with_mfa=True, with_login=True) -> dict:
    """The site's login flow as the stock one is: identification, password
    (with a binding policy), authenticator validation, user login."""
    bindings = [
        {"pk": "SB10", "target": "LOGIN", "stage": "IDENT", "order": 10},
        {"pk": "SB20", "target": "LOGIN", "stage": "PASS", "order": 20,
         "evaluate_on_plan": False, "re_evaluate_policies": True},
    ]
    if with_mfa:
        bindings.append({"pk": "SB30", "target": "LOGIN", "stage": "STOCKMFA", "order": 30})
    if with_login:
        bindings.append({"pk": "SB100", "target": "LOGIN", "stage": "LOGINSTAGE", "order": 100})
    return {
        ("GET", "/core/brands/"): {"results": [
            {"brand_uuid": "BR", "default": True, "flow_authentication": "LOGIN"}]},
        ("GET", "/flows/instances/"): {"results": [
            {"pk": "LOGIN", "slug": "default-authentication-flow", "title": "Welcome",
             "designation": "authentication", "authentication": "none"},
            {"pk": "SIGNIN", "slug": MFA_SIGNIN_FLOW_SLUG}]},
        ("GET", VALIDATE): {"results": [
            {"pk": "STOCKMFA", "name": "default-authentication-mfa-validation"}]},
        ("POST", VALIDATE): {"pk": "VALIDATE"},
        ("GET", "/stages/user_login/"): {"results": [{"pk": "LOGINSTAGE"}]},
        ("GET", "/flows/bindings/"): {"results": bindings},
        ("POST", "/flows/bindings/"): {"pk": "NEWB"},
        ("GET", "/policies/bindings/"): {"results": [
            {"pk": "PB1", "target": "SB20", "policy": "POL", "order": 0,
             "negate": False, "enabled": True, "timeout": 30}]},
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

    def test_validation_asks_for_totp_or_webauthn(self):
        mgr, calls = _make_manager(_fresh())
        mgr.mfa_flow_ensure()
        stage = _posted(calls, VALIDATE)[0]
        self.assertEqual(sorted(stage["device_classes"]), ["totp", "webauthn"])

    def test_a_code_just_given_to_the_same_stage_counts_for_a_few_minutes(self):
        # Authentik keeps it in a cookie signed with this stage's own key, so
        # the code given at the gate's sign-in authorizes the gate too, and is
        # not asked again and refused as reused.
        mgr, calls = _make_manager(_fresh())
        mgr.mfa_flow_ensure()
        self.assertEqual(_posted(calls, VALIDATE)[0]["last_auth_threshold"], MFA_LAST_AUTH_THRESHOLD)
        self.assertEqual(MFA_LAST_AUTH_THRESHOLD, "minutes=5")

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


class TestSigninFlowEnsure(unittest.TestCase):
    def _signin_bindings(self, calls):
        return [(b["stage"], b["order"]) for b in _posted(calls, "/flows/bindings/")
                if b["target"] == "SIGNIN"]

    def test_the_site_login_with_our_validation_in_place_of_its_own(self):
        mgr, calls = _make_manager(_site_login())
        res = mgr.mfa_signin_flow_ensure("VALIDATE")
        self.assertEqual(res["copied_from"], "default-authentication-flow")
        self.assertEqual(self._signin_bindings(calls),
                         [("IDENT", 10), ("PASS", 20), ("VALIDATE", 30), ("LOGINSTAGE", 40)])
        self.assertNotIn("STOCKMFA", [s for s, _ in self._signin_bindings(calls)])

    def test_it_is_an_authentication_flow_titled_as_the_site_login(self):
        mgr, calls = _make_manager(_site_login())
        mgr.mfa_signin_flow_ensure("VALIDATE")
        flow = next(c["json"] for c in calls
                    if c["method"] == "PATCH" and c["path"] == f"/flows/instances/{MFA_SIGNIN_FLOW_SLUG}/")
        self.assertEqual((flow["designation"], flow["title"]), ("authentication", "Welcome"))

    def test_a_login_without_a_second_factor_gets_ours_before_its_login_stage(self):
        mgr, calls = _make_manager(_site_login(with_mfa=False))
        mgr.mfa_signin_flow_ensure("VALIDATE")
        self.assertEqual([s for s, _ in self._signin_bindings(calls)],
                         ["IDENT", "PASS", "VALIDATE", "LOGINSTAGE"])

    def test_a_binding_keeps_its_settings_and_policies(self):
        # The stock login skips its password stage by a binding policy when the
        # identification stage took the password: without it, asked twice.
        mgr, calls = _make_manager(_site_login())
        mgr.mfa_signin_flow_ensure("VALIDATE")
        pw = next(b for b in _posted(calls, "/flows/bindings/") if b["stage"] == "PASS")
        self.assertEqual((pw["evaluate_on_plan"], pw["re_evaluate_policies"]), (False, True))
        pol = _posted(calls, "/policies/bindings/")
        self.assertEqual(len(pol), 1)
        self.assertEqual((pol[0]["policy"], pol[0]["target"], pol[0]["timeout"]), ("POL", "NEWB", 30))

    def test_a_binding_policy_is_written_by_the_base_id(self):
        # Authentik 2026.11 resolves a written target by the base
        # policy-binding-model id only; reads give the stage binding's pk.
        r = _site_login()
        r[("GET", "/flows/bindings/")]["results"].append(
            {"pk": "MINE20", "policybindingmodel_ptr_id": "PBM20",
             "target": "SIGNIN", "stage": "PASS", "order": 20})
        r[("GET", "/policies/bindings/")]["results"].append(
            {"pk": "PB2", "target": "MINE20", "policy": "POL", "order": 0})
        mgr, calls = _make_manager(r)
        mgr.mfa_signin_flow_ensure("VALIDATE")
        patch = next(c["json"] for c in calls
                     if c["method"] == "PATCH" and c["path"] == "/policies/bindings/PB2/")
        self.assertEqual(patch["target"], "PBM20")
        self.assertEqual(_posted(calls, "/policies/bindings/"), [])

    def test_a_new_binding_policy_targets_the_new_bindings_base_id(self):
        r = _site_login()
        r[("POST", "/flows/bindings/")] = {"pk": "NEWB", "policybindingmodel_ptr_id": "NEWPBM"}
        mgr, calls = _make_manager(r)
        mgr.mfa_signin_flow_ensure("VALIDATE")
        self.assertEqual(_posted(calls, "/policies/bindings/")[0]["target"], "NEWPBM")

    def test_a_stage_no_longer_in_the_site_login_is_unbound(self):
        r = _site_login()
        r[("GET", "/flows/bindings/")]["results"].append(
            {"pk": "OLD", "target": "SIGNIN", "stage": "GONE", "order": 50})
        mgr, calls = _make_manager(r)
        mgr.mfa_signin_flow_ensure("VALIDATE")
        self.assertIn({"method": "DELETE", "path": "/flows/bindings/OLD/"}, calls)

    def test_a_login_with_neither_a_second_factor_nor_a_login_stage_is_refused(self):
        mgr, _ = _make_manager(_site_login(with_mfa=False, with_login=False))
        with self.assertRaises(RuntimeError):
            mgr.mfa_signin_flow_ensure("VALIDATE")


class TestGateWithSecondFactor(unittest.TestCase):
    def _routes(self) -> dict:
        r = _fresh()
        r.update(_site_login())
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

    def test_an_mfa_gate_signs_in_with_the_tappaas_sign_in(self):
        # A fresh browser: one code, at our own stage, covers sign-in and gate.
        mgr, calls = _make_manager(self._routes())
        mgr.proxy_app_ensure(ProxyApp(name="c", slug="c", external_host="https://c", mfa=True))
        self.assertEqual(_posted(calls, "/providers/proxy/")[0]["authentication_flow"], "SIGNIN")

    def test_an_mfa_gate_takes_no_app_password(self):
        mgr, calls = _make_manager(self._routes())
        mgr.proxy_app_ensure(ProxyApp(name="c", slug="c", external_host="https://c", mfa=True))
        self.assertFalse(_posted(calls, "/providers/proxy/")[0]["intercept_header_auth"])

    def test_a_gate_without_it_is_unchanged(self):
        mgr, calls = _make_manager(self._routes())
        mgr.proxy_app_ensure(ProxyApp(name="c", slug="c", external_host="https://c"))
        prov = _posted(calls, "/providers/proxy/")[0]
        self.assertTrue(prov["intercept_header_auth"])
        self.assertEqual(prov["authorization_flow"], "LOGIN")   # the route's one list
        self.assertNotIn("authentication_flow", prov)
        self.assertFalse(_posted(calls, VALIDATE), "no second-factor objects for a plain gate")

    def _turned_off(self, authentication_flow):
        r = self._routes()
        r[("GET", "/providers/proxy/")] = {"results": [
            {"pk": 5, "name": "c", "authentication_flow": authentication_flow}]}
        r[("GET", "/core/applications/")] = {"results": [{"pk": "APP", "slug": "c", "provider": 5}]}
        mgr, calls = _make_manager(r)
        mgr.proxy_app_ensure(ProxyApp(name="c", slug="c", external_host="https://c"))
        return next(c["json"] for c in calls if c["method"] == "PATCH" and c["path"] == "/providers/proxy/5/")

    def test_turning_it_off_gives_back_the_site_sign_in(self):
        self.assertIsNone(self._turned_off("SIGNIN")["authentication_flow"])

    def test_turning_it_off_leaves_a_sign_in_set_by_hand(self):
        self.assertNotIn("authentication_flow", self._turned_off("OPERATORS"))


class TestAppMfaProblems(unittest.TestCase):
    def _routes(self, *, flow="MFAFLOW", header=False, classes=("totp", "webauthn"),
                signin="SIGNIN") -> dict:
        r = _converged()
        r[("GET", "/flows/instances/")] = {"results": [
            {"pk": "MFAFLOW", "slug": MFA_FLOW_SLUG},
            {"pk": "SIGNIN", "slug": MFA_SIGNIN_FLOW_SLUG},
            {"pk": "IMPLICIT", "slug": "default-provider-authorization-implicit-consent"}]}
        r[("GET", VALIDATE)]["results"][0]["device_classes"] = list(classes)
        r[("GET", "/flows/bindings/")]["results"].append(
            {"pk": "S", "target": "SIGNIN", "stage": "VALIDATE", "order": 30})
        r.update({
            ("GET", "/core/applications/"): {"results": [{"pk": "APP", "slug": "c", "provider": 5}]},
            ("GET", "/providers/proxy/"): {"results": [
                {"pk": 5, "authorization_flow": flow, "intercept_header_auth": header,
                 "authentication_flow": signin}]},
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

    def test_the_site_sign_in_is_a_problem(self):
        mgr, _ = _make_manager(self._routes(signin=None))
        p = mgr.app_mfa_problems("c")
        self.assertEqual(len(p), 1)
        self.assertIn("asks for the code twice", p[0])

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
