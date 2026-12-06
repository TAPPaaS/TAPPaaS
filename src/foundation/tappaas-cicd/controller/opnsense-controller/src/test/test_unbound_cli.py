"""Offline unit tests for the unbound-manager post-write resolver guard (#516).

A host-override write can return changed=True while the write itself killed
Unbound (redirect-zone collision → unbound-checkconf fails, resolver stops).
These tests cover the guard that catches that at the write instead of silently
returning 0. No OPNsense API, no real DNS — check_unbound_dns is mocked.
"""

import unittest
from unittest.mock import patch

from opnsense_controller import unbound_cli


class TestResolverProbeIp(unittest.TestCase):
    def test_ip_literal_passes_through(self):
        self.assertEqual(unbound_cli._resolver_probe_ip("10.6.0.1"), "10.6.0.1")

    def test_hostname_falls_back_to_mgmt_ip(self):
        # Probing a hostname would need the very resolver we are testing.
        self.assertEqual(
            unbound_cli._resolver_probe_ip("firewall.mgmt.internal"), "10.0.0.1")


class TestVerifyResolverAfterWrite(unittest.TestCase):
    def test_healthy_resolver_returns_true(self):
        with patch.object(unbound_cli, "check_unbound_dns", return_value=True) as m:
            self.assertTrue(
                unbound_cli._verify_resolver_after_write("10.0.0.1", "some write"))
            m.assert_called_once()

    def test_dead_resolver_returns_false_and_reports_validator_output(self):
        import io
        import contextlib
        buf = io.StringIO()
        checkconf = (False, "local-data in redirect zone must reside at top of zone")
        with patch.object(unbound_cli, "check_unbound_dns", return_value=False), \
             patch.object(unbound_cli, "unbound_checkconf", return_value=checkconf) as m:
            with contextlib.redirect_stderr(buf):
                ok = unbound_cli._verify_resolver_after_write(
                    "firewall.mgmt.internal", "host override a.b -> 10.6.0.1")
        self.assertFalse(ok)
        err = buf.getvalue()
        # Validator ran against the IP-literal probe target (not the unresolvable
        # hostname), and its deterministic fatal line is surfaced to the operator.
        m.assert_called_once_with("10.0.0.1")
        self.assertIn("stopped", err)
        self.assertIn("10.0.0.1:53", err)
        self.assertIn("unbound-checkconf", err)
        self.assertIn("redirect zone must reside at top of zone", err)


class TestDnsDownHint(unittest.TestCase):
    def test_python_module_failure_points_at_packages(self):
        cause = ("ModuleNotFoundError: No module named 'dns'\n"
                 "error: pythonmod: can't parse Python script unbound-dnsbl/dnsbl_module.py")
        hint = unbound_cli._dns_down_hint(cause)
        self.assertIn("blocklist (Python) module", hint)
        self.assertIn("opnsense-update -p", hint)
        self.assertNotIn("redirect zone", hint)

    def test_other_failure_keeps_the_override_hint(self):
        hint = unbound_cli._dns_down_hint(
            "local-data in redirect zone must reside at top of zone")
        self.assertIn("redirect zone", hint)


def _row(hostname, domain, server="10.6.0.1", rr="A"):
    return {"hostname": hostname, "domain": domain, "server": server, "rr": rr}


class TestRedirectZoneGuard(unittest.TestCase):
    """#649: a '*' override is a redirect zone; nothing may sit anywhere below it."""

    def _args(self, hostname, domain, ip="10.6.0.1"):
        from types import SimpleNamespace
        return SimpleNamespace(hostname=hostname, domain=domain, ip=ip)

    def test_grandparent_wildcard_covers_nested_name(self):
        # The live case: *.example.com, then service.demo.example.com. The old
        # shell guard compared only the immediate parent (demo.example.com).
        rows = [_row("*", "example.com")]
        wc = unbound_cli._covering_wildcard(rows, "service", "demo.example.com")
        self.assertEqual(wc["domain"], "example.com")

    def test_deepest_wildcard_wins(self):
        rows = [_row("*", "example.com"), _row("*", "demo.example.com", "10.6.0.2")]
        wc = unbound_cli._covering_wildcard(rows, "service", "demo.example.com")
        self.assertEqual(wc["domain"], "demo.example.com")

    def test_unrelated_and_lookalike_domains_are_not_covered(self):
        rows = [_row("*", "example.com")]
        self.assertIsNone(unbound_cli._covering_wildcard(rows, "svc", "example.org"))
        # Suffix match must be on a label boundary.
        self.assertIsNone(unbound_cli._covering_wildcard(rows, "svc", "badexample.com"))

    def test_match_is_case_insensitive(self):
        rows = [_row("*", "Example.COM")]
        self.assertIsNotNone(unbound_cli._covering_wildcard(rows, "svc", "demo.example.com"))

    def test_same_ip_under_wildcard_is_skipped_as_success(self):
        rows = [_row("*", "example.com")]
        self.assertTrue(unbound_cli._check_redirect_zone(
            rows, self._args("service", "demo.example.com")))

    def test_different_ip_under_wildcard_is_refused(self):
        import io
        import contextlib
        rows = [_row("*", "example.com")]
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertFalse(unbound_cli._check_redirect_zone(
                rows, self._args("service", "demo.example.com", "10.9.9.9")))

    def test_wildcard_over_existing_nested_records_is_refused(self):
        import io
        import contextlib
        rows = [_row("service", "demo.example.com"), _row("cloud", "example.com"),
                _row("cloud", "example.org")]
        buf = io.StringIO()
        with contextlib.redirect_stderr(buf):
            self.assertFalse(unbound_cli._check_redirect_zone(
                rows, self._args("*", "example.com")))
        err = buf.getvalue()
        self.assertIn("'service' 'demo.example.com'", err)
        self.assertIn("'cloud' 'example.com'", err)
        self.assertNotIn("example.org", err)

    def test_unrelated_writes_pass(self):
        rows = [_row("*", "example.com"), _row("cloud", "example.org")]
        self.assertIsNone(unbound_cli._check_redirect_zone(
            rows, self._args("svc", "example.org")))
        self.assertIsNone(unbound_cli._check_redirect_zone(
            rows, self._args("*", "example.net")))


class TestRollbackOnDeadResolver(unittest.TestCase):
    """#649: a write that stops Unbound is undone, not left for 9 hours."""

    def _add(self, was_up):
        from types import SimpleNamespace
        from unittest.mock import MagicMock
        args = SimpleNamespace(hostname="svc", domain="example.com", ip="10.6.0.1",
                               description=None, check_mode=False,
                               firewall="10.0.0.1")
        mgr = MagicMock()
        mgr.client.run_module.return_value = {"result": {"changed": True}}
        client = MagicMock()
        client.__enter__.return_value = mgr
        with patch.object(unbound_cli, "_client", return_value=client), \
             patch.object(unbound_cli, "_search_overrides", return_value=[]), \
             patch.object(unbound_cli, "_find_a_overrides", return_value=[]), \
             patch.object(unbound_cli, "check_unbound_dns", return_value=was_up), \
             patch.object(unbound_cli, "_verify_resolver_after_write", return_value=False), \
             patch.object(unbound_cli, "_rollback_add") as rb:
            ok = unbound_cli.add_override(args)
        return ok, rb

    def test_write_that_kills_resolver_is_rolled_back(self):
        ok, rb = self._add(was_up=True)
        self.assertFalse(ok)
        rb.assert_called_once()

    def test_resolver_already_down_is_not_blamed_on_this_write(self):
        ok, rb = self._add(was_up=False)
        self.assertFalse(ok)
        rb.assert_not_called()


def _wrow(hostname, domain, server="10.6.0.1", rr="A", uuid=None, description="stub"):
    r = _row(hostname, domain, server, rr)
    r.update(uuid=uuid or f"u-{hostname}-{domain}-{rr}", description=description)
    return r


class TestRetirePlan(unittest.TestCase):
    """A `*` override becomes one record per published name."""

    def test_names_below_get_records_pointing_where_the_wildcard_did(self):
        rows = [_wrow("*", "example.com"), _wrow("*", "example.com", "fd00::1", "AAAA")]
        p = unbound_cli.retire_plan(rows, "example.com", [
            ("cloud.example.com", "TAPPaaS: nextcloud"),
            ("svc.demo.example.com", "TAPPaaS: svc"),
        ])
        self.assertEqual(p["target"], "10.6.0.1")
        self.assertEqual(len(p["wildcards"]), 2)  # the AAAA `*` goes too
        self.assertEqual(p["add"], [
            {"hostname": "cloud", "domain": "example.com", "server": "10.6.0.1",
             "description": "TAPPaaS: nextcloud"},
            {"hostname": "svc", "domain": "demo.example.com", "server": "10.6.0.1",
             "description": "TAPPaaS: svc"},
        ])

    def test_domain_itself_gets_no_record(self):
        # A record at the domain would hide its MX and TXT records.
        p = unbound_cli.retire_plan([_wrow("*", "example.com")], "example.com",
                                    [("example.com", "TAPPaaS: www")])
        self.assertEqual(p["add"], [])
        self.assertTrue(p["apex"])

    def test_other_domains_wildcard_names_and_duplicates_are_skipped(self):
        p = unbound_cli.retire_plan([_wrow("*", "example.com")], "example.com", [
            ("cloud.example.org", "x"), ("badexample.com", "x"), ("*.example.com", "x"),
            ("Cloud.Example.com.", "a"), ("cloud.example.com", "b"),
        ])
        self.assertEqual([(a["hostname"], a["description"]) for a in p["add"]], [("cloud", "a")])

    def test_a_name_with_its_own_record_is_kept_not_rewritten(self):
        rows = [_wrow("*", "example.com"), _wrow("turn", "example.com", "10.6.0.20")]
        p = unbound_cli.retire_plan(rows, "example.com", [("turn.example.com", "x")])
        self.assertEqual(p["add"], [])
        self.assertEqual(p["kept"], ["turn.example.com"])

    def test_a_name_under_a_deeper_wildcard_that_stays_is_skipped(self):
        rows = [_wrow("*", "example.com"), _wrow("*", "demo.example.com", "10.6.0.2")]
        p = unbound_cli.retire_plan(rows, "example.com", [("svc.demo.example.com", "x")])
        self.assertEqual(p["add"], [])
        self.assertEqual(len(p["wildcards"]), 1)

    def test_no_wildcard_is_an_empty_plan(self):
        p = unbound_cli.retire_plan([_wrow("cloud", "example.com")], "example.com",
                                    [("cloud.example.com", "x")])
        self.assertEqual(p["wildcards"], [])
        self.assertEqual(p["add"], [])

    def test_description_defaults_to_the_name(self):
        p = unbound_cli.retire_plan([_wrow("*", "example.com")], "example.com",
                                    [("cloud.example.com", "")])
        self.assertEqual(p["add"][0]["description"], "TAPPaaS: cloud.example.com")


class TestRetireWildcard(unittest.TestCase):
    """The swap is written first and loaded by ONE reload; a refused reload is undone."""

    def _run(self, rows, names, verify=True, check_mode=False, was_up=True):
        from types import SimpleNamespace
        from unittest.mock import MagicMock
        args = SimpleNamespace(domain="example.com", name=names, from_caddy=False,
                               check_mode=check_mode, firewall="10.0.0.1")
        calls = []

        def api(_mgr, controller, command, action, data=None, params=None):
            calls.append((command, data, params))
            if command == "addHostOverride":
                return {"result": "saved", "uuid": f"new-{len(calls)}"}
            if command == "delHostOverride":
                return {"result": "deleted"}
            return {}

        client = MagicMock()
        client.__enter__.return_value = MagicMock()
        with patch.object(unbound_cli, "_client", return_value=client), \
             patch.object(unbound_cli, "_search_overrides", return_value=rows), \
             patch.object(unbound_cli, "_unbound_api", side_effect=api), \
             patch.object(unbound_cli, "read_interfaces", return_value=[]), \
             patch.object(unbound_cli, "check_unbound_dns", return_value=was_up), \
             patch.object(unbound_cli, "_verify_resolver_after_write", return_value=verify), \
             patch.object(unbound_cli, "_retire_rollback") as rb:
            ok = unbound_cli.retire_wildcard(args)
        return ok, calls, rb

    def test_adds_then_deletes_then_reloads_once(self):
        rows = [_wrow("*", "example.com", uuid="wc")]
        ok, calls, rb = self._run(rows, ["cloud.example.com", "auth.example.com"])
        self.assertTrue(ok)
        cmds = [c[0] for c in calls]
        self.assertEqual(cmds, ["addHostOverride", "addHostOverride", "delHostOverride", "reconfigure"])
        self.assertEqual(calls[2][2], ["wc"])
        self.assertEqual(calls[0][1]["host"]["hostname"], "cloud")
        self.assertEqual(calls[0][1]["host"]["server"], "10.6.0.1")
        rb.assert_not_called()

    def test_no_wildcard_writes_nothing(self):
        ok, calls, _ = self._run([_wrow("cloud", "example.com")], ["cloud.example.com"])
        self.assertTrue(ok)
        self.assertEqual(calls, [])

    def test_check_mode_writes_nothing(self):
        ok, calls, _ = self._run([_wrow("*", "example.com")], ["cloud.example.com"], check_mode=True)
        self.assertTrue(ok)
        self.assertEqual(calls, [])

    def test_a_reload_that_kills_the_resolver_is_rolled_back(self):
        ok, _, rb = self._run([_wrow("*", "example.com", uuid="wc")], ["cloud.example.com"], verify=False)
        self.assertFalse(ok)
        rb.assert_called_once()
        added, wildcards = rb.call_args[0][1], rb.call_args[0][2]
        self.assertEqual(len(added), 1)
        self.assertEqual(wildcards[0]["uuid"], "wc")

    def test_resolver_already_down_is_not_rolled_back(self):
        ok, _, rb = self._run([_wrow("*", "example.com")], ["cloud.example.com"],
                              verify=False, was_up=False)
        self.assertFalse(ok)
        rb.assert_not_called()


if __name__ == "__main__":
    unittest.main()
