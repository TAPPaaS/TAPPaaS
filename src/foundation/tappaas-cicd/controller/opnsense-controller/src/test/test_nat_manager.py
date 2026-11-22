"""Unit tests for nat_manager: port forwards on the WAN (rdr-pass) and through a
satellite tunnel (mail-relay, ADR-010 §8.4.11): a plain rdr on the tunnel's
interface with an associated filter rule replying through the tunnel's gateway.

Run with:
    cd src && python -m unittest test.test_nat_manager -v
"""

from __future__ import annotations

import unittest

from opnsense_controller.config import Config
from opnsense_controller.nat_manager import NatManager, NatRule


class FakeApi:
    """Records raw calls; answers the reads a NatManager makes."""

    def __init__(self, nat_rules=None, filter_rows=None, interfaces=None, filter_refuses=None):
        self.filter_refuses = filter_refuses   # "raise" | "result" | None
        self.calls: list[tuple] = []
        self.nat_rules = nat_rules or {}
        self.filter_rows = filter_rows or []
        self.interfaces = interfaces if interfaces is not None else [
            {"identifier": "wan", "description": "WAN", "device": "vtnet0"},
            {"identifier": "opt7", "description": "SAT_HEL1", "device": "wg2"},
        ]

    def __call__(self, command, action="get", data=None, module="firewall", controller="d_nat"):
        self.calls.append((controller, command, action, data))
        if controller == "overview" and command == "interfacesInfo":
            return {"rows": self.interfaces}
        if controller == "d_nat" and command == "get":
            return {"DNat": {"rule": self.nat_rules}}
        if controller == "filter" and command == "searchRule":
            return {"rows": self.filter_rows}
        if controller == "filter" and command.startswith(("addRule", "setRule")) and self.filter_refuses:
            if self.filter_refuses == "raise":
                raise RuntimeError("API call failed | {'rule.replyto': 'Specify a valid gateway'}")
            return {"result": "failed", "validations": {"rule.replyto": "Specify a valid gateway"}}
        return {"result": "saved", "uuid": "NEW"}

    def writes(self, controller=None):
        return [c for c in self.calls if c[2] == "post" and (controller is None or c[0] == controller)]


def _manager(api: FakeApi) -> NatManager:
    mgr = NatManager(Config(firewall="example.invalid", ssl_verify=False, token="t", secret="s"))
    mgr._raw = api  # type: ignore[method-assign]
    return mgr


def _relayed(**over) -> NatRule:
    base = dict(description="TAPPaaS: mailserver - SMTP (inbound MX)", external_port=25,
                internal_port=25, target="10.6.0.10", protocol="TCP",
                interface="SAT_HEL1", destination_net="10.255.0.1", reply_to="SAT_HEL1_GW")
    base.update(over)
    return NatRule(**base)


class TestWanForward(unittest.TestCase):
    def test_wan_forward_is_rdr_pass_and_carries_no_filter_rule(self):
        api = FakeApi()
        rule = NatRule(description="TAPPaaS: forgejo - SSH", external_port=2022,
                       internal_port=22, target="10.6.0.20")
        _manager(api).add_rule(rule, apply=False)
        (ctrl, cmd, _, data), = api.writes("d_nat")
        self.assertEqual(cmd, "addRule")
        self.assertEqual(data["rule"]["pass"], "pass")
        self.assertEqual(data["rule"]["interface"], "wan")
        self.assertEqual(data["rule"]["destination"], {"network": "wanip", "port": "2022"})
        self.assertEqual(api.writes("filter"), [])

    def test_a_forward_moved_back_to_the_wan_loses_its_tunnel_filter_rule(self):
        desc = "TAPPaaS: mailserver - SMTP (inbound MX)"
        api = FakeApi(filter_rows=[{"uuid": "F1", "description": desc}])
        _manager(api).add_rule(NatRule(description=desc, external_port=25, internal_port=25,
                                       target="10.6.0.10"), apply=False)
        self.assertIn(("filter", "delRule/F1", "post", None), api.calls)


class TestTunnelForward(unittest.TestCase):
    def test_tunnel_forward_is_plain_rdr_on_the_tunnel_interface(self):
        api = FakeApi()
        _manager(api).add_rule(_relayed(), apply=False)
        (_, cmd, _, data), = api.writes("d_nat")
        r = data["rule"]
        self.assertEqual(cmd, "addRule")
        self.assertEqual(r["interface"], "opt7")               # SAT_HEL1 resolved
        self.assertEqual(r["pass"], "")                        # no rdr-pass: the filter rule replies
        self.assertEqual(r["destination"], {"network": "10.255.0.1", "port": "25"})
        self.assertEqual((r["target"], r["local-port"]), ("10.6.0.10", "25"))

    def test_tunnel_forward_has_a_filter_rule_with_reply_to_the_tunnel_gateway(self):
        api = FakeApi()
        _manager(api).add_rule(_relayed(external_port=465, internal_port=4650), apply=False)
        (_, cmd, _, data), = api.writes("filter")
        f = data["rule"]
        self.assertEqual(cmd, "addRule")
        self.assertEqual(f["action"], "pass")
        self.assertEqual(f["interface"], "opt7")
        self.assertEqual(f["source_net"], "any")               # the client's own address
        self.assertEqual(f["destination_net"], "10.6.0.10")    # after the translation
        self.assertEqual(f["destination_port"], "4650")        # the target's port only
        self.assertEqual(f["replyto"], "SAT_HEL1_GW")
        self.assertEqual(f["description"], "TAPPaaS: mailserver - SMTP (inbound MX)")

    def test_an_existing_filter_rule_is_updated_in_place(self):
        desc = "TAPPaaS: mailserver - SMTP (inbound MX)"
        api = FakeApi(filter_rows=[{"uuid": "F9", "description": desc}],
                      nat_rules={"N1": {"descr": desc, "interface": "opt7"}})
        _manager(api).add_rule(_relayed(), apply=False)
        cmds = [(c[0], c[1]) for c in api.writes()]
        self.assertEqual(cmds, [("d_nat", "setRule/N1"), ("filter", "setRule/F9")])

    def test_an_unknown_tunnel_interface_names_the_satellite_update(self):
        api = FakeApi(interfaces=[{"identifier": "wan", "description": "WAN"}])
        with self.assertRaisesRegex(ValueError, "SAT_HEL1.*satellite's update"):
            _manager(api).add_rule(_relayed(), apply=False)
        self.assertEqual(api.writes(), [])

    def test_identifiers_are_taken_as_they_are(self):
        api = FakeApi(interfaces=[])
        mgr = _manager(api)
        for name in ("wan", "lan", "wireguard", "opt12"):
            self.assertEqual(mgr.resolve_interface(name), name)
        self.assertEqual(api.calls, [])


class TestRefusedFilterRule(unittest.TestCase):
    """A forward whose reply-to filter rule is refused leaves no rdr behind (#959)."""

    def test_a_new_rdr_is_removed_when_its_filter_rule_raises(self):
        api = FakeApi(filter_refuses="raise")
        with self.assertRaises(RuntimeError):
            _manager(api).add_rule(_relayed(), apply=True)
        cmds = [(c[0], c[1]) for c in api.writes()]
        self.assertEqual(cmds, [("d_nat", "addRule"), ("filter", "addRule"), ("d_nat", "delRule/NEW")])

    def test_a_refusal_returned_as_a_result_counts_too(self):
        api = FakeApi(filter_refuses="result")
        with self.assertRaisesRegex(ValueError, "replyto"):
            _manager(api).add_rule(_relayed(), apply=False)
        self.assertIn(("d_nat", "delRule/NEW", "post", None), api.calls)

    def test_an_updated_rdr_is_removed_too(self):
        desc = "TAPPaaS: mailserver - SMTP (inbound MX)"
        api = FakeApi(filter_refuses="raise", nat_rules={"N1": {"descr": desc, "interface": "opt7"}})
        with self.assertRaises(RuntimeError):
            _manager(api).add_rule(_relayed(), apply=False)
        self.assertEqual([(c[0], c[1]) for c in api.writes()],
                         [("d_nat", "setRule/N1"), ("filter", "addRule"), ("d_nat", "delRule/N1")])


class TestDeleteAndApply(unittest.TestCase):
    def test_delete_by_uuid_takes_the_filter_rule_with_it(self):
        desc = "TAPPaaS: mailserver - IMAPS"
        api = FakeApi(nat_rules={"N4": {"descr": desc}},
                      filter_rows=[{"uuid": "F4", "description": desc},
                                   {"uuid": "F5", "description": "TAPPaaS: other"}])
        _manager(api).delete_rule_by_uuid("N4", apply=False)
        self.assertEqual([(c[0], c[1]) for c in api.writes()],
                         [("d_nat", "delRule/N4"), ("filter", "delRule/F4")])

    def test_delete_by_description_takes_the_filter_rule_with_it(self):
        desc = "TAPPaaS: mailserver - IMAPS"
        api = FakeApi(nat_rules={"N4": {"descr": desc}},
                      filter_rows=[{"uuid": "F4", "description": desc}])
        _manager(api).delete_rule(desc, apply=False)
        self.assertIn(("filter", "delRule/F4", "post", None), api.calls)

    def test_apply_applies_the_forwards_and_the_filter(self):
        api = FakeApi()
        _manager(api).apply_changes()
        self.assertEqual([(c[0], c[1]) for c in api.writes()],
                         [("d_nat", "apply"), ("filter", "apply")])


if __name__ == "__main__":
    unittest.main()
