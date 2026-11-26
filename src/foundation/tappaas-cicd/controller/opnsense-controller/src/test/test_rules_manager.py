"""Unit tests for rules_manager.

Covers the pure-Python pieces — helpers, loaders, validation, compilation,
sequence allocation, peer resolution — without touching OPNsense.

Run with:
    cd src && python -m unittest test.test_rules_manager -v
"""

from __future__ import annotations

import contextlib
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

from opnsense_controller import rules_manager as rm
from opnsense_controller.config import Config
from opnsense_controller.firewall_manager import FirewallRuleInfo
from opnsense_controller.firewall_manager import IpProtocol, Protocol
from opnsense_controller.rules_manager import (
    BAND_EGRESS_BASE,
    BAND_INGRESS_BASE,
    SLOT_SIZE,
    ModuleSpec,
    RulesManager,
    ValidationError,
    ZoneSpec,
    _canonical_description,
    _canonical_part,
    _module_alias_name,
    _normalize_protocol,
    _rule_family,
    load_global_aliases,
    load_module,
    load_zones,
    stable_hash_index,
)


# ─────────────────────────────────────────────────────────────────────────────
# Fixtures
# ─────────────────────────────────────────────────────────────────────────────

ZONES_FIXTURE = {
    "mgmt": {"type": "mgmt", "state": "Manual", "typeId": "0", "subId": "0",
              "vlantag": 0, "ip": "10.0.0.0/24", "bridge": "lan",
              "access-to": [], "pinhole-allowed-from": []},
    "srvWork": {"type": "service", "state": "Active", "typeId": "2", "subId": "10",
                  "vlantag": 210, "ip": "10.2.10.0/24", "bridge": "lan",
                  "access-to": ["internet"],
                  "pinhole-allowed-from": ["srvWork", "dmz", "home"]},
    "dmz": {"type": "dmz", "state": "Mandatory", "typeId": "6", "subId": "0",
             "vlantag": 610, "ip": "10.6.0.0/24", "bridge": "lan",
             "access-to": ["internet"], "pinhole-allowed-from": ["internet"]},
    "home": {"type": "client", "state": "Active", "typeId": "3", "subId": "10",
              "vlantag": 310, "ip": "10.3.10.0/24", "bridge": "lan",
              "access-to": ["internet"], "pinhole-allowed-from": []},
}

LITELLM_FIXTURE = {
    "vmname": "litellm",
    "zone0": "srvWork",
    "bridge0": "lan",
    "ports": [
        {"port": 4000, "protocol": "TCP", "description": "API"},
    ],
    "ingress": [
        {"from": "srvWork", "ports": [4000], "description": "Intra-zone"},
        {"from": "dmz", "ports": [4000], "description": "Reverse proxy"},
    ],
    "egress": [
        {"to": "alias:llm_providers", "ports": [443], "description": "Upstream"},
        {"to": "vllm", "ports": [11434], "description": "Local inference"},
    ],
    "aliases": {
        "llm_providers": {
            "type": "host",
            "addresses": ["api.example.com"],
            "description": "Whitelist",
        }
    },
}

VLLM_FIXTURE = {
    "vmname": "vllm",
    "zone0": "srvWork",
    "bridge0": "lan",
    "ports": [{"port": 11434, "protocol": "TCP"}],
}


# ─────────────────────────────────────────────────────────────────────────────
# Helpers under test
# ─────────────────────────────────────────────────────────────────────────────


class TestHelpers(unittest.TestCase):
    def test_stable_hash_index_deterministic(self):
        self.assertEqual(stable_hash_index("litellm"), stable_hash_index("litellm"))

    def test_stable_hash_index_range(self):
        for name in ["a", "vaultwarden", "hassosova", "x-y-z"]:
            self.assertTrue(0 <= stable_hash_index(name) < 100)

    def test_canonical_description_tcp_omits_protocol(self):
        self.assertEqual(
            _canonical_description("litellm", "ingress", "srvWork", 4000, "TCP"),
            "tappaas-module:litellm:ingress:srvWork:4000",
        )

    def test_canonical_description_non_tcp_includes_protocol(self):
        self.assertEqual(
            _canonical_description("hassosova", "egress", "iot-home", 5353, "UDP"),
            "tappaas-module:hassosova:egress:iot-home:5353/UDP",
        )

    def test_module_alias_name(self):
        # Short names (< 28 chars): plain tm_ alias; hyphens normalised to _.
        self.assertEqual(_module_alias_name("vllm-amd"), "tm_vllm_amd")
        self.assertEqual(_module_alias_name("vllm"), "tm_vllm")
        # A 19-char name stays plain under the 28-char threshold.
        self.assertEqual(_module_alias_name("nextcloud-acme-corp"), "tm_nextcloud_acme_corp")
        # A name at/above 28 chars gets a readable prefix + 6-hex hash, <=32.
        long_alias = _module_alias_name("nextcloud-customer-environment-one")
        self.assertLessEqual(len(long_alias), 32)
        self.assertTrue(long_alias.startswith("tm_"))
        self.assertLessEqual(len(_module_alias_name("a" * 50)), 32)

    def test_module_alias_name_deterministic_and_collision_free(self):
        # Hashing is deterministic and distinguishes >=28-char names that share
        # their first sanitised chars (truncation would have collided them).
        self.assertEqual(
            _module_alias_name("nextcloud-customer-environment-one"),
            _module_alias_name("nextcloud-customer-environment-one"),
        )
        self.assertNotEqual(
            _module_alias_name("nextcloud-customer-environment-one"),
            _module_alias_name("nextcloud-customer-environment-two"),
        )

    def test_normalize_protocol_default_tcp(self):
        self.assertEqual(_normalize_protocol(None), "TCP")
        self.assertEqual(_normalize_protocol(""), "TCP")

    def test_normalize_protocol_passthrough(self):
        self.assertEqual(_normalize_protocol("udp"), "UDP")
        self.assertEqual(_normalize_protocol("ICMP"), "ICMP")

    def test_normalize_protocol_tcp_udp_canonical(self):
        for value in ["tcp/udp", "TCP-UDP", "both"]:
            self.assertEqual(_normalize_protocol(value), "TCP/UDP")


# ─────────────────────────────────────────────────────────────────────────────
# Loaders
# ─────────────────────────────────────────────────────────────────────────────


class TestLoaders(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "zones.json").write_text(json.dumps(ZONES_FIXTURE))
        (self.dir / "litellm.json").write_text(json.dumps(LITELLM_FIXTURE))
        (self.dir / "aliases.json").write_text(json.dumps({
            "private_ranges": {
                "type": "network",
                "addresses": ["10.0.0.0/8"],
                "description": "RFC1918",
            },
            "_comment": "ignored",
        }))

    def tearDown(self):
        self.tmp.cleanup()

    def test_load_zones(self):
        zones = load_zones(self.dir / "zones.json")
        self.assertIn("srvWork", zones)
        self.assertEqual(zones["srvWork"].ip_network, "10.2.10.0/24")
        self.assertEqual(zones["srvWork"].vlan_tag, 210)
        self.assertIn("dmz", zones["srvWork"].pinhole_allowed_from)

    def test_load_module(self):
        mod = load_module(self.dir, "litellm")
        self.assertEqual(mod.vmname, "litellm")
        self.assertEqual(mod.zone0, "srvWork")
        self.assertEqual(len(mod.ingress), 2)
        self.assertIn("llm_providers", mod.aliases)

    def test_load_module_missing(self):
        with self.assertRaises(FileNotFoundError):
            load_module(self.dir, "does-not-exist")

    def test_load_global_aliases_filters_non_dict(self):
        aliases = load_global_aliases(self.dir / "aliases.json")
        self.assertIn("private_ranges", aliases)
        self.assertNotIn("_comment", aliases)

    def test_load_global_aliases_missing(self):
        self.assertEqual(load_global_aliases(self.dir / "nope.json"), {})


# ─────────────────────────────────────────────────────────────────────────────
# Validation
# ─────────────────────────────────────────────────────────────────────────────


_FW_SSH = patch.object(rm, "_firewall_ssh", return_value=MagicMock(returncode=0, stderr=""))


def setUpModule():
    # No test reaches the firewall: deleting an alias also drops its table over ssh.
    _FW_SSH.start()


def tearDownModule():
    _FW_SSH.stop()


def _make_manager(zones=None, modules_dir=None, global_aliases=None, firewall_type="opnsense"):
    """Build a RulesManager without connecting."""
    config = Config(firewall="example.invalid", ssl_verify=False)
    mgr = RulesManager(
        config=config,
        zones=zones or {n: ZoneSpec(name=n, ip_network=z.get("ip", ""),
                                      bridge=z.get("bridge", "lan"),
                                      vlan_tag=z.get("vlantag", 0),
                                      access_to=z.get("access-to", []),
                                      pinhole_allowed_from=z.get("pinhole-allowed-from", []))
                          for n, z in ZONES_FIXTURE.items()},
        modules_dir=modules_dir or Path("/tmp"),
        global_aliases=global_aliases or {},
        sequence_map_file=None,
        firewall_type=firewall_type,
    )
    # The firewall's VLAN -> interface map, as OPNsense would answer it: a rule's
    # interface must be found, never guessed (#819).
    mgr._vlan_iface_cache = {z.vlan_tag: f"opt{z.vlan_tag}" for z in mgr.zones.values()
                             if z.vlan_tag > 0}
    return mgr


class TestValidation(unittest.TestCase):
    def _module(self, **overrides) -> ModuleSpec:
        base = dict(
            vmname="litellm", zone0="srvWork", bridge0="lan",
            ports=[{"port": 4000, "protocol": "TCP"}],
            ingress=[], egress=[], aliases={}, firewall_type="opnsense",
        )
        base.update(overrides)
        return ModuleSpec(**base)

    def test_valid_module_has_no_errors(self):
        mgr = _make_manager()
        mod = self._module(ingress=[{"from": "srvWork", "ports": [4000], "description": "ok"}])
        self.assertEqual(mgr._validate(mod), [])

    def test_policy_violation_rejected(self):
        # iotCams not in srvWork.pinhole-allowed-from
        zones = ZONES_FIXTURE.copy()
        zones["iotCams"] = {
            **ZONES_FIXTURE["home"], "ip": "10.4.30.0/24",
            "access-to": [], "pinhole-allowed-from": []
        }
        mgr = _make_manager(zones={
            n: ZoneSpec(name=n, ip_network=z.get("ip", ""),
                          bridge=z.get("bridge", "lan"),
                          vlan_tag=z.get("vlantag", 0),
                          access_to=z.get("access-to", []),
                          pinhole_allowed_from=z.get("pinhole-allowed-from", []))
            for n, z in zones.items()
        })
        mod = self._module(ingress=[{"from": "iotCams", "ports": [4000], "description": "x"}])
        errors = mgr._validate(mod)
        self.assertTrue(any("violates policy" in e.message for e in errors), errors)

    # ── cross-zone policy for module egress and ingress ──────────────────

    def _with_peer(self, mgr, name, zone0):
        mgr._peer_module_cache[name] = self._module(vmname=name, zone0=zone0)

    def _policy_errors(self, mgr, mod):
        return [e.message for e in mgr._validate(mod) if "violates policy" in e.message]

    def test_egress_into_a_zone_that_does_not_accept_it_is_refused(self):
        mgr = _make_manager()
        mod = self._module(zone0="home", ports=[],
                           egress=[{"to": "dmz", "ports": [443], "description": "x"}])
        errs = self._policy_errors(mgr, mod)
        self.assertEqual(len(errs), 1, errs)
        self.assertIn("network-manager modify dmz --set 'pinhole-allowed-from=[\"internet\", \"home\"]'", errs[0])

    def test_egress_allowed_by_pinhole_allowed_from_access_to_or_same_zone(self):
        mgr = _make_manager()
        for zone0, to in (("home", "srvWork"),      # srvWork lists home
                          ("srvWork", "srvWork"),   # same zone
                          ("srvWork", "internet")):
            with self.subTest(f"{zone0}->{to}"):
                mod = self._module(zone0=zone0, ports=[],
                                   egress=[{"to": to, "ports": [443], "description": "x"}])
                self.assertEqual(self._policy_errors(mgr, mod), [])
        zones = {n: ZoneSpec(name=n, ip_network=z["ip"], bridge="lan", vlan_tag=z["vlantag"],
                             access_to=z["access-to"], pinhole_allowed_from=z["pinhole-allowed-from"])
                 for n, z in ZONES_FIXTURE.items()}
        zones["srvWork"].access_to = ["internet", "home"]
        mgr = _make_manager(zones=zones)
        mod = self._module(egress=[{"to": "home", "ports": [80], "description": "x"}])
        self.assertEqual(self._policy_errors(mgr, mod), [])

    def test_egress_to_a_module_is_judged_by_its_zone(self):
        mgr = _make_manager()
        self._with_peer(mgr, "speaker", "home")
        self._with_peer(mgr, "neighbour", "srvWork")
        refused = self._module(egress=[{"to": "speaker", "ports": [1400], "description": "x"}])
        allowed = self._module(egress=[{"to": "neighbour", "ports": [1400], "description": "x"}])
        self.assertEqual(len(self._policy_errors(mgr, refused)), 1)
        self.assertEqual(self._policy_errors(mgr, allowed), [])

    def test_the_foundation_peer_is_the_one_path_into_mgmt(self):
        # ADR-054 D14: an Environment's env-control reaches the foundation peer
        # (tappaas-cicd:9443) though mgmt accepts no pinholes; nothing else does.
        mgr = _make_manager()
        self._with_peer(mgr, "tappaas-cicd", "mgmt")
        self._with_peer(mgr, "firewall", "mgmt")
        def ec(**kw):
            base = dict(vmname="env-control-home", zone0="home", ports=[], stack="foundation", source="official",
                        location="/home/tappaas/TAPPaaS/src/foundation/env-control",
                        egress=[{"to": "tappaas-cicd", "ports": [9443], "description": "peer"}])
            base.update(kw)
            return self._module(**base)
        self.assertEqual(self._policy_errors(mgr, ec()), [], "env-control to the peer, exactly")
        for why, mod in (
            ("another port", ec(egress=[{"to": "tappaas-cicd", "ports": [22], "description": "x"}])),
            ("another mgmt host", ec(egress=[{"to": "firewall", "ports": [9443], "description": "x"}])),
            ("another module", ec(location="/x/src/apps/nextcloud", vmname="nextcloud")),
            ("a fork", ec(source="community")),
            ("not the foundation", ec(stack="home")),
            ("an extra port", ec(egress=[{"to": "tappaas-cicd", "ports": [9443, 22], "description": "x"}])),
        ):
            with self.subTest(why):
                self.assertEqual(len(self._policy_errors(mgr, mod)), 1, why)

    def test_an_isolated_target_is_named_as_such(self):
        zones = {n: ZoneSpec(name=n, ip_network=z["ip"], bridge="lan", vlan_tag=z["vlantag"],
                             access_to=z["access-to"], pinhole_allowed_from=z["pinhole-allowed-from"])
                 for n, z in ZONES_FIXTURE.items()}
        zones["cams"] = ZoneSpec(name="cams", ip_network="10.4.30.0/24", bridge="lan",
                                 vlan_tag=430, access_to=[], pinhole_allowed_from=[],
                                 isolated=True)
        mgr = _make_manager(zones=zones)
        mod = self._module(egress=[{"to": "cams", "ports": [554], "description": "x"}])
        errs = self._policy_errors(mgr, mod)
        self.assertTrue(errs and "isolated zone cams" in errs[0], errs)

    def test_ingress_from_a_module_is_judged_by_its_zone(self):
        mgr = _make_manager()
        self._with_peer(mgr, "proxy", "dmz")       # srvWork lists dmz
        self._with_peer(mgr, "nvr", "mgmt")        # srvWork does not list mgmt
        ok = self._module(ingress=[{"from": "proxy", "ports": [4000], "description": "x"}])
        bad = self._module(ingress=[{"from": "nvr", "ports": [4000], "description": "x"}])
        self.assertEqual(self._policy_errors(mgr, ok), [])
        self.assertEqual(len(self._policy_errors(mgr, bad)), 1)

    def test_ingress_from_the_internet_needs_the_zone_to_accept_it(self):
        mgr = _make_manager()
        inside = self._module(ingress=[{"from": "internet", "ports": [4000], "description": "x"}])
        in_dmz = self._module(zone0="dmz",
                              ingress=[{"from": "internet", "ports": [4000], "description": "x"}])
        errs = self._policy_errors(mgr, inside)
        self.assertEqual(len(errs), 1)
        self.assertIn("does not accept ingress from the internet", errs[0])
        self.assertEqual(self._policy_errors(mgr, in_dmz), [])

    def test_the_firewalls_own_module_is_exempt_from_the_internet_check(self):
        mgr = _make_manager()
        fw = self._module(vmname="network", zone0="mgmt",
                          ports=[{"port": 80, "protocol": "TCP"}, {"port": 443, "protocol": "TCP"}],
                          ingress=[{"from": "internet", "ports": [80, 443], "description": "Caddy"}])
        self.assertEqual(self._policy_errors(mgr, fw), [])

    def test_port_consistency_required(self):
        mgr = _make_manager()
        # Ingress declares port 5000 not in module.ports[]
        mod = self._module(ingress=[{"from": "srvWork", "ports": [5000], "description": "x"}])
        errors = mgr._validate(mod)
        self.assertTrue(any("not declared in module.ports" in e.message for e in errors), errors)

    def test_missing_description_rejected(self):
        mgr = _make_manager()
        mod = self._module(ingress=[{"from": "srvWork", "ports": [4000]}])
        errors = mgr._validate(mod)
        self.assertTrue(any("missing 'description'" in e.message for e in errors), errors)

    def test_unknown_peer_rejected(self):
        # tmp dir does not contain hypothetical-module.json
        with tempfile.TemporaryDirectory() as tmp:
            mgr = _make_manager(modules_dir=Path(tmp))
            mod = self._module(ingress=[
                {"from": "ghost-module", "ports": [4000], "description": "x"}
            ])
            errors = mgr._validate(mod)
            self.assertTrue(any("not a known zone, alias, or module" in e.message
                                  for e in errors), errors)

    def test_alias_peer_accepted_when_module_local(self):
        mgr = _make_manager()
        mod = self._module(
            aliases={"providers": {"type": "host", "addresses": ["x"], "description": "y"}},
            egress=[{"to": "alias:providers", "ports": [443], "description": "x"}],
        )
        self.assertEqual(mgr._validate(mod), [])

    def test_alias_peer_rejected_when_undefined(self):
        mgr = _make_manager()
        mod = self._module(egress=[
            {"to": "alias:missing", "ports": [443], "description": "x"}
        ])
        errors = mgr._validate(mod)
        self.assertTrue(any("alias 'missing' not found" in e.message for e in errors), errors)


# ─────────────────────────────────────────────────────────────────────────────
# Compilation
# ─────────────────────────────────────────────────────────────────────────────


class TestStaleEffectiveZones(unittest.TestCase):
    """A stale zones.effective.json is re-rendered, not silently dropped (review D13)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.cwd = os.getcwd()
        os.chdir(self.tmp.name)
        Path("zones.effective.json").write_text("{}")
        Path("zones.json").write_text("{}")
        # The authored file is newer: the effective one is stale.
        os.utime("zones.effective.json", (1, 1))

    def tearDown(self):
        os.chdir(self.cwd)
        self.tmp.cleanup()

    def _render_ok(self, authored):
        Path("zones.effective.json").write_text("{}")   # fresh mtime
        return True

    def test_a_stale_render_is_refreshed_and_used(self):
        with patch.object(rm, "_render_effective", side_effect=self._render_ok) as render, \
             patch.object(rm.Path, "is_file", lambda p: str(p).startswith("zones")):
            found = rm._find_zones_file(None)
        render.assert_called_once()
        self.assertEqual(found.name, "zones.effective.json")

    def test_when_the_render_fails_the_authored_file_is_used(self):
        with patch.object(rm, "_render_effective", return_value=False), \
             patch.object(rm.Path, "is_file", lambda p: str(p).startswith("zones")):
            found = rm._find_zones_file(None)
        self.assertEqual(found.name, "zones.json")


class TestMachineSelfAlias(unittest.TestCase):
    """A machine's own alias holds its recorded address, as its peer alias does (D10)."""

    def _machine(self, **kw):
        base = dict(vmname="nas", zone0="srvWork", bridge0="lan", ports=[], ingress=[],
                    egress=[], aliases={}, firewall_type="opnsense", address="10.2.10.50")
        base.update(kw)
        return ModuleSpec(**base)

    def test_self_alias_uses_the_recorded_address(self):
        t = _make_manager()._module_aliases_to_provision(self._machine())["tm_nas"]
        self.assertEqual((t.alias_type, list(t.content)), ("host", ["10.2.10.50"]))

    def test_self_and_peer_alias_agree(self):
        mgr = _make_manager()
        nas = self._machine()
        mgr._peer_module_cache["nas"] = nas
        self.assertEqual(mgr._module_aliases_to_provision(nas)["tm_nas"].content,
                         mgr._peer_alias_target("nas").content)

    def test_without_an_address_the_fqdn_is_used(self):
        t = _make_manager()._module_aliases_to_provision(self._machine(address=None))["tm_nas"]
        self.assertEqual(list(t.content), ["nas.srvWork.internal"])


class TestListRulesOneRead(unittest.TestCase):
    """list-rules reads the filter configuration once, not once per prefix.

    Each read fetches the whole filter; many service tests reading side by side
    timed out at the firewall API.
    """

    def _rule(self, desc):
        return MagicMock(uuid=desc, description=desc)

    def _mgr(self, *descs):
        mgr = _make_manager()
        mgr._fw = MagicMock()
        mgr._fw.list_rules.return_value = [self._rule(d) for d in descs]
        return mgr

    def test_all_managed_rules_from_one_read(self):
        mgr = self._mgr("tappaas-module:a:egress:home:443", "tappaas-svcdep:b:logs:loki:3100",
                        "Default allow LAN", "tappaas-ipbl:block")
        got = [r.description for r in mgr.list_rules()]
        self.assertEqual(sorted(got), ["tappaas-module:a:egress:home:443", "tappaas-svcdep:b:logs:loki:3100"])
        self.assertEqual(mgr._fw.list_rules.call_count, 1)

    def test_one_modules_rules_from_one_read(self):
        mgr = self._mgr("tappaas-module:a:egress:home:443", "tappaas-svcdep:a:logs:loki:3100",
                        "tappaas-module:ab:egress:home:443", "tappaas-svcdep:b:logs:loki:3100")
        got = [r.description for r in mgr.list_rules(module_name="a")]
        self.assertEqual(sorted(got), ["tappaas-module:a:egress:home:443", "tappaas-svcdep:a:logs:loki:3100"])
        self.assertEqual(mgr._fw.list_rules.call_count, 1)


class TestAliasOrphan(unittest.TestCase):
    """An alias is in use only when a rule names it whole (review D11)."""

    def _mgr_with_rules(self, *rules):
        mgr = _make_manager()
        mgr._fw = MagicMock()
        mgr._fw.list_rules.side_effect = lambda search_pattern="": [
            r for r in rules if r.description.startswith(search_pattern)]
        return mgr

    def _rule(self, desc, src="any", dst="any"):
        return MagicMock(uuid=desc, description=desc, source_net=src, destination_net=dst)

    def test_a_longer_alias_name_does_not_keep_a_shorter_one(self):
        mgr = self._mgr_with_rules(
            self._rule("tappaas-module:other:egress:foobar:443", dst="tm_foobar"))
        self.assertTrue(mgr._alias_is_orphan("tm_foo", exclude_module="foo"))

    def test_a_rule_naming_the_alias_keeps_it(self):
        mgr = self._mgr_with_rules(
            self._rule("tappaas-module:other:egress:foo:443", dst="tm_foo"),
            self._rule("tappaas-svcdep:x:logs:foo:3101", src="tm_x,tm_foo"))
        self.assertFalse(mgr._alias_is_orphan("tm_foo", exclude_module="foo"))


class TestAddressFamily(unittest.TestCase):
    """Module rules cover IPv4 and IPv6 unless an address or protocol pins one (#815)."""

    def test_interfaces_aliases_and_any_cover_both(self):
        self.assertEqual(_rule_family("TCP", "opt3", "tm_forgejo"), IpProtocol.BOTH)
        self.assertEqual(_rule_family("UDP", "any", "nfs_share_media"), IpProtocol.BOTH)

    def test_a_literal_address_pins_its_family(self):
        self.assertEqual(_rule_family("TCP", "10.2.10.0/24", "tm_x"), IpProtocol.IPV4)
        self.assertEqual(_rule_family("TCP", "tm_x", "2001:db8::/64"), IpProtocol.IPV6)

    def test_icmp_is_ipv4_and_icmpv6_ipv6(self):
        self.assertEqual(_rule_family("ICMP", "opt3", "any"), IpProtocol.IPV4)
        self.assertEqual(_rule_family("IPv6-ICMP", "opt3", "any"), IpProtocol.IPV6)

    def test_icmpv6_can_be_declared(self):
        # It used to normalise to "IPV6-ICMP", match no protocol and become TCP.
        for spelling in ("ICMPv6", "ipv6-icmp", "icmp6"):
            self.assertEqual(_normalize_protocol(spelling), Protocol.ICMPV6.value)

    def test_a_zone_peer_is_its_interface_network(self):
        mgr = _make_manager()
        mgr._vlan_iface_cache = {310: "opt8"}
        self.assertEqual(mgr._zone_net(mgr.zones["home"]), "opt8")
        self.assertEqual(mgr._zone_net(mgr.zones["mgmt"]), "lan")      # untagged mgmt

    def test_an_unresolved_zone_keeps_its_ipv4_subnet(self):
        mgr = _make_manager()
        mgr._vlan_iface_cache = {}
        self.assertEqual(mgr._zone_net(mgr.zones["home"]), "10.3.10.0/24")


class TestInterfaceLookup(unittest.TestCase):
    """#819: a rule's interface is found or the module is refused — never guessed."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "litellm.json").write_text(json.dumps(LITELLM_FIXTURE))
        (self.dir / "vllm.json").write_text(json.dumps(VLLM_FIXTURE))

    def tearDown(self):
        self.tmp.cleanup()

    def test_a_zone_without_an_interface_refuses_the_module(self):
        mgr = _make_manager(modules_dir=self.dir)
        del mgr._vlan_iface_cache[610]                       # dmz has no interface
        rules, errors = mgr._compile(load_module(self.dir, "litellm"))
        self.assertEqual(rules, [])
        self.assertTrue(any("zone 'dmz' (VLAN 610) has no interface" in str(e) for e in errors),
                        [str(e) for e in errors])

    def test_an_unreadable_vlan_map_refuses_rather_than_falls_back(self):
        mgr = _make_manager(modules_dir=self.dir)
        mgr._vlan_iface_cache = None
        with patch.object(rm, "VlanManager", side_effect=RuntimeError("API down")):
            rules, errors = mgr._compile(load_module(self.dir, "litellm"))
        self.assertEqual(rules, [])
        self.assertTrue(any("could not be read: API down" in str(e) for e in errors))

    def test_none_mode_keeps_the_bridge(self):
        mgr = _make_manager(modules_dir=self.dir, firewall_type="NONE")
        mgr._vlan_iface_cache = {}
        self.assertEqual(mgr._zone_to_interface(mgr.zones["dmz"]), "lan")

    def test_an_alias_peer_arrives_on_its_zones_interfaces(self):
        mgr = _make_manager(modules_dir=self.dir)
        mod = load_module(self.dir, "litellm")
        mod.aliases["clients"] = {"type": "host", "description": "d",
                                  "addresses": ["10.3.10.5", "10.6.0.9"]}
        self.assertEqual(mgr._ingress_interface("alias:clients", mod), ["opt310", "opt610"])
        mod.aliases["cloud"] = {"type": "host", "description": "d", "addresses": ["9.9.9.9"]}
        self.assertEqual(mgr._ingress_interface("alias:cloud", mod), "wan")


class TestCompile(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "litellm.json").write_text(json.dumps(LITELLM_FIXTURE))
        (self.dir / "vllm.json").write_text(json.dumps(VLLM_FIXTURE))
        self.mgr = _make_manager(modules_dir=self.dir)

    def tearDown(self):
        self.tmp.cleanup()

    def test_compile_produces_correct_descriptions(self):
        mod = load_module(self.dir, "litellm")
        rules, errors = self.mgr._compile(mod)
        self.assertEqual(errors, [])
        descs = {r.description for r in rules}
        self.assertIn("tappaas-module:litellm:ingress:srvWork:4000", descs)
        self.assertIn("tappaas-module:litellm:ingress:dmz:4000", descs)
        self.assertIn("tappaas-module:litellm:egress:alias:llm_providers:443", descs)
        self.assertIn("tappaas-module:litellm:egress:vllm:11434", descs)

    def test_compile_is_idempotent(self):
        mod = load_module(self.dir, "litellm")
        rules1, _ = self.mgr._compile(mod)
        rules2, _ = self.mgr._compile(mod)
        self.assertEqual([r.description for r in rules1],
                         [r.description for r in rules2])
        self.assertEqual([r.sequence for r in rules1],
                         [r.sequence for r in rules2])

    def test_module_peer_resolved_via_fqdn_alias(self):
        """An egress entry referencing another module's name must point at
        the FQDN-alias (tm_<peer>), not a literal IP."""
        mod = load_module(self.dir, "litellm")
        rules, _ = self.mgr._compile(mod)
        egress_to_vllm = next(r for r in rules if r.peer == "vllm" and r.direction == "egress")
        self.assertEqual(egress_to_vllm.destination_net, "tm_vllm")

    def test_self_destination_is_module_alias(self):
        """Ingress destination is the module's own FQDN alias."""
        mod = load_module(self.dir, "litellm")
        rules, _ = self.mgr._compile(mod)
        ingress = next(r for r in rules if r.direction == "ingress")
        self.assertEqual(ingress.destination_net, "tm_litellm")

    def test_zone_peer_resolved_to_its_interface_network(self):
        mod = load_module(self.dir, "litellm")
        rules, _ = self.mgr._compile(mod)
        ingress_srv = next(r for r in rules if r.peer == "srvWork")
        self.assertEqual(ingress_srv.source_net, "opt210")      # both families

    def test_peer_module_fqdn_alias_generated(self):
        mod = load_module(self.dir, "litellm")
        aliases = self.mgr._module_aliases_to_provision(mod)
        # Self alias — host type, FQDN content
        self_alias = aliases["tm_litellm"]
        self.assertEqual(self_alias.alias_type, "host")
        self.assertEqual(self_alias.content, ["litellm.srvWork.internal"])
        # Peer (egress to vllm)
        peer_alias = aliases["tm_vllm"]
        self.assertEqual(peer_alias.alias_type, "host")
        self.assertEqual(peer_alias.content, ["vllm.srvWork.internal"])


# ─────────────────────────────────────────────────────────────────────────────
# aliasType: host vs network (issue #241)
# ─────────────────────────────────────────────────────────────────────────────


class TestAliasType(unittest.TestCase):
    def _module(self, **overrides) -> ModuleSpec:
        base = dict(
            vmname="sonos-fleet", zone0="srvWork", bridge0="lan",
            ports=[], ingress=[], egress=[], aliases={}, firewall_type="opnsense",
        )
        base.update(overrides)
        return ModuleSpec(**base)

    def test_load_module_defaults_alias_type_host(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "vllm.json").write_text(json.dumps(VLLM_FIXTURE))
            self.assertEqual(load_module(d, "vllm").alias_type, "host")

    def test_load_module_reads_alias_type_network(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "sonos.json").write_text(json.dumps(
                {"vmname": "sonos", "zone0": "srvWork", "aliasType": "network"}
            ))
            self.assertEqual(load_module(d, "sonos").alias_type, "network")

    def test_self_alias_network_targets_zone_subnet(self):
        mgr = _make_manager()
        mod = self._module(alias_type="network")
        aliases = mgr._module_aliases_to_provision(mod)
        target = aliases["tm_sonos_fleet"]
        self.assertEqual(target.alias_type, "network")
        self.assertEqual(target.content, ["10.2.10.0/24"])

    def test_self_alias_host_unchanged(self):
        mgr = _make_manager()
        target = mgr._module_aliases_to_provision(self._module())["tm_sonos_fleet"]
        self.assertEqual(target.alias_type, "host")
        self.assertEqual(target.content, ["sonos-fleet.srvWork.internal"])

    def test_peer_alias_honors_peer_network_type(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "sonos-fleet.json").write_text(json.dumps(
                {"vmname": "sonos-fleet", "zone0": "srvWork", "aliasType": "network"}
            ))
            mgr = _make_manager(modules_dir=d)
            consumer = self._module(
                vmname="hass", egress=[{"to": "sonos-fleet", "ports": [1400], "description": "x"}]
            )
            aliases = mgr._module_aliases_to_provision(consumer)
            peer = aliases["tm_sonos_fleet"]
            self.assertEqual(peer.alias_type, "network")
            self.assertEqual(peer.content, ["10.2.10.0/24"])

    def test_validate_network_requires_zone_subnet(self):
        # A zone present in the map but with an empty subnet → error.
        zones = {n: ZoneSpec(name=n, ip_network=z.get("ip", ""), bridge="lan",
                             vlan_tag=z.get("vlantag", 0), access_to=z.get("access-to", []),
                             pinhole_allowed_from=z.get("pinhole-allowed-from", []))
                 for n, z in ZONES_FIXTURE.items()}
        zones["nosubnet"] = ZoneSpec(name="nosubnet", ip_network="", bridge="lan",
                                     vlan_tag=0, access_to=[], pinhole_allowed_from=[])
        mgr = _make_manager(zones=zones)
        mod = self._module(zone0="nosubnet", alias_type="network")
        errors = mgr._validate(mod)
        self.assertTrue(any("requires zone0" in e.message for e in errors), errors)

    def test_validate_network_ok_with_subnet(self):
        mgr = _make_manager()
        mod = self._module(alias_type="network")
        self.assertFalse(any(e.path == "aliasType" for e in mgr._validate(mod)))

    def test_validate_unknown_alias_type_rejected(self):
        mgr = _make_manager()
        mod = self._module(alias_type="bogus")
        errors = mgr._validate(mod)
        self.assertTrue(any(e.path == "aliasType" for e in errors), errors)


# ─────────────────────────────────────────────────────────────────────────────
# Description suffix: verify + reconcile-prune match on canonical part (#246)
# ─────────────────────────────────────────────────────────────────────────────


def _live_from_compiled(mgr, rules) -> list[FirewallRuleInfo]:
    """Build the FirewallRuleInfo a fresh add-rules would leave in OPNsense:
    descriptions carry the ' | <freetext>' suffix from _to_firewall_rule."""
    live = []
    for i, r in enumerate(rules):
        fw_rule = mgr._to_firewall_rule(r)
        live.append(FirewallRuleInfo(
            uuid=f"U{i}", description=fw_rule.description, enabled=True,
            action="pass", interface=fw_rule.interface, direction="in",
            protocol="TCP", source_net=fw_rule.source_net, source_port=None,
            destination_net=fw_rule.destination_net, destination_port=None,
            log=True, sequence=fw_rule.sequence,
        ))
    return live


class TestCanonicalPart(unittest.TestCase):
    def test_strips_freetext_suffix(self):
        self.assertEqual(
            _canonical_part("tappaas-module:alfen:ingress:home:80 | Alfen web UI"),
            "tappaas-module:alfen:ingress:home:80",
        )

    def test_no_suffix_unchanged(self):
        self.assertEqual(
            _canonical_part("tappaas-module:alfen:ingress:home:80"),
            "tappaas-module:alfen:ingress:home:80",
        )

    def test_freetext_with_pipe_only_splits_once(self):
        self.assertEqual(
            _canonical_part("tappaas-module:x:egress:y:443 | note | extra"),
            "tappaas-module:x:egress:y:443",
        )


class TestVerifyAndPruneSuffix(unittest.TestCase):
    """A described rule (freetext suffix) must verify clean and survive reconcile."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "litellm.json").write_text(json.dumps(LITELLM_FIXTURE))
        (self.dir / "vllm.json").write_text(json.dumps(VLLM_FIXTURE))
        self.mgr = _make_manager(modules_dir=self.dir)

    def tearDown(self):
        self.tmp.cleanup()

    def test_verify_reports_described_rules_present(self):
        desired, _ = self.mgr._compile(load_module(self.dir, "litellm"))
        live = _live_from_compiled(self.mgr, desired)
        self.mgr._list_owned_rules = lambda name: live
        result = self.mgr.verify_rules("litellm")
        self.assertEqual(result.desired, len(desired))
        self.assertEqual(result.present, len(desired))
        self.assertEqual(result.missing, [])
        self.assertEqual(result.extra, [])
        self.assertTrue(result.ok)

    def test_reconcile_keeps_valid_described_rules(self):
        desired, _ = self.mgr._compile(load_module(self.dir, "litellm"))
        live = _live_from_compiled(self.mgr, desired)
        self.mgr._list_owned_rules = lambda name: live
        self.mgr._write_sequence_map = lambda *a, **k: None
        fw = MagicMock()
        fw.create_savepoint.return_value = "rev"
        deleted = []
        fw.delete_rule_by_uuid.side_effect = lambda uuid, apply=False: deleted.append(uuid)
        fw.create_rule.return_value = {"result": {"changed": True}}
        self.mgr._fw = fw
        result = self.mgr._apply("litellm", prune=True)
        self.assertEqual(result.applied, len(desired))
        self.assertEqual(deleted, [])          # nothing pruned
        self.assertEqual(result.deleted, 0)
        fw.apply_changes.assert_called_once()  # a changed rule reloads the filter

    def test_reconcile_counts_only_changed_rules(self):
        # applied is what the firewall changed, not what the module declares:
        # an up-to-date module reconciles to applied=0 (the every-run applied=1).
        desired, _ = self.mgr._compile(load_module(self.dir, "litellm"))
        self.mgr._list_owned_rules = lambda name: _live_from_compiled(self.mgr, desired)
        self.mgr._write_sequence_map = lambda *a, **k: None
        fw = MagicMock()
        fw.create_savepoint.return_value = "rev"
        fw.create_rule.return_value = {"result": {"changed": False}}
        self.mgr._fw = fw
        result = self.mgr._apply("litellm", prune=True)
        self.assertGreater(len(desired), 0)
        self.assertEqual(result.applied, 0)
        fw.apply_changes.assert_not_called()   # nothing changed: no filter reload

    def test_reconcile_prunes_a_truly_removed_rule(self):
        desired, _ = self.mgr._compile(load_module(self.dir, "litellm"))
        live = _live_from_compiled(self.mgr, desired)
        # An orphan that is NOT in the desired set must still be pruned.
        live.append(FirewallRuleInfo(
            uuid="ORPHAN", description="tappaas-module:litellm:ingress:home:9999 | stale",
            enabled=True, action="pass", interface="opt1", direction="in",
            protocol="TCP", source_net="x", source_port=None,
            destination_net="y", destination_port=None, log=True, sequence=10099,
        ))
        self.mgr._list_owned_rules = lambda name: live
        self.mgr._write_sequence_map = lambda *a, **k: None
        fw = MagicMock()
        fw.create_savepoint.return_value = "rev"
        deleted = []
        fw.delete_rule_by_uuid.side_effect = lambda uuid, apply=False: deleted.append(uuid)
        self.mgr._fw = fw
        result = self.mgr._apply("litellm", prune=True)
        self.assertEqual(deleted, ["ORPHAN"])
        self.assertEqual(result.deleted, 1)


# ─────────────────────────────────────────────────────────────────────────────
# Alias pf tables (#542)
# ─────────────────────────────────────────────────────────────────────────────


class TestDescriptionChange(unittest.TestCase):
    """#820: a changed description updates the rule; it never leaves a second one."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "litellm.json").write_text(json.dumps(LITELLM_FIXTURE))
        (self.dir / "vllm.json").write_text(json.dumps(VLLM_FIXTURE))
        self.mgr = _make_manager(modules_dir=self.dir)
        self.mgr._write_sequence_map = lambda *a, **k: None

    def tearDown(self):
        self.tmp.cleanup()

    def _apply(self, live, prune):
        self.mgr._list_owned_rules = lambda name: live
        fw = MagicMock()
        fw.create_savepoint.return_value = "rev"
        deleted = []
        fw.delete_rule_by_uuid.side_effect = lambda uuid, apply=False: deleted.append(uuid)
        fw.create_rule.return_value = {"result": {"changed": True}}
        self.mgr._fw = fw
        self.mgr._apply("litellm", prune=prune)
        return deleted, fw

    def _with_text(self, info, text, uuid):
        canon = _canonical_part(info.description)
        return FirewallRuleInfo(**{**info.__dict__, "uuid": uuid,
                                   "description": f"{canon} | {text}"})

    def test_a_new_text_replaces_the_old_rule_on_add_and_reconcile(self):
        desired, _ = self.mgr._compile(load_module(self.dir, "litellm"))
        live = _live_from_compiled(self.mgr, desired)
        old = self._with_text(live[0], "old wording", "OLD")
        for prune in (False, True):
            deleted, fw = self._apply(live[1:] + [old], prune)
            self.assertEqual(deleted, ["OLD"])
            self.assertEqual(fw.create_rule.call_count, len(desired))

    def test_a_second_copy_is_removed(self):
        desired, _ = self.mgr._compile(load_module(self.dir, "litellm"))
        live = _live_from_compiled(self.mgr, desired)
        copy = FirewallRuleInfo(**{**live[0].__dict__, "uuid": "COPY"})
        deleted, _ = self._apply(live + [copy], prune=False)
        self.assertEqual(deleted, ["COPY"])

    def test_an_unchanged_rule_is_left_alone(self):
        desired, _ = self.mgr._compile(load_module(self.dir, "litellm"))
        deleted, _ = self._apply(_live_from_compiled(self.mgr, desired), prune=True)
        self.assertEqual(deleted, [])


def _raw_reconfigure_calls(fw) -> list:
    """The firewall/alias/reconfigure raw calls recorded on a MagicMock client."""
    calls = []
    for call in fw.client.run_module.call_args_list:
        args, kwargs = call
        if args and args[0] != "raw":
            continue
        params = kwargs.get("params", {})
        if (params.get("controller") == "alias"
                and params.get("command") == "reconfigure"):
            calls.append(params)
    return calls


class TestReconfigureAliases(unittest.TestCase):
    """The population half of #542: aliases must be resolved into pf tables.

    Storing an alias (reload=False) writes config.xml but leaves its pf table
    empty; a filter reload rewrites rules, not tables. The apply pipeline must
    fire firewall/alias/reconfigure once, after the alias set is upserted and
    before rules are applied, or the rule matches an empty table.
    """

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "litellm.json").write_text(json.dumps(LITELLM_FIXTURE))
        (self.dir / "vllm.json").write_text(json.dumps(VLLM_FIXTURE))
        self.mgr = _make_manager(modules_dir=self.dir)
        self.mgr._write_sequence_map = lambda *a, **k: None

    def tearDown(self):
        self.tmp.cleanup()

    def test_apply_reconfigures_aliases_exactly_once(self):
        fw = MagicMock()
        fw.create_savepoint.return_value = "rev"
        self.mgr._fw = fw
        self.mgr._apply("litellm", prune=False)
        self.assertEqual(len(_raw_reconfigure_calls(fw)), 1)

    def test_reconfigure_precedes_rule_apply(self):
        # The table must be populated before the rules that match on it are
        # applied — assert reconfigure lands ahead of the first create_rule.
        events = []
        fw = MagicMock()
        fw.create_savepoint.return_value = "rev"
        fw.create_rule.side_effect = lambda *a, **k: events.append("rule")
        def _run_module(name, **kwargs):
            params = kwargs.get("params", {})
            if (params.get("controller") == "alias"
                    and params.get("command") == "reconfigure"):
                events.append("reconfigure")
            return MagicMock()
        fw.client.run_module.side_effect = _run_module
        self.mgr._fw = fw
        self.mgr._apply("litellm", prune=False)
        self.assertIn("reconfigure", events)
        self.assertIn("rule", events)
        self.assertLess(events.index("reconfigure"), events.index("rule"))

    def test_reconfigure_skipped_in_check_mode(self):
        fw = MagicMock()
        self.mgr._fw = fw
        self.mgr.check_mode = True
        self.mgr.reconfigure_aliases()
        self.assertEqual(_raw_reconfigure_calls(fw), [])


class _FakeAliasTableClient:
    """Stub OPNsense client returning canned alias_util/list tables."""

    def __init__(self, tables: dict[str, list[str]]):
        self._tables = tables

    def run_module(self, name, **kwargs):
        params = kwargs.get("params", {})
        command = params.get("command", "")
        if params.get("controller") == "alias_util" and command.startswith("list/"):
            alias = command[len("list/"):]
            addrs = self._tables.get(alias, [])
            rows = [{"ip": a} for a in addrs]
            return {"result": {"response": {"rows": rows}}}
        return {"result": {"response": {}}}


class TestEmptyTableVerification(unittest.TestCase):
    """The verification half of #542: verify-rules fails and names the empty
    table when a rule matches on an alias whose pf table has no members."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "litellm.json").write_text(json.dumps(LITELLM_FIXTURE))
        (self.dir / "vllm.json").write_text(json.dumps(VLLM_FIXTURE))
        self.mgr = _make_manager(modules_dir=self.dir)
        # Make presence checks pass so only the table state drives the outcome.
        desired, _ = self.mgr._compile(load_module(self.dir, "litellm"))
        self.desired = desired
        self.mgr._list_owned_rules = lambda name: _live_from_compiled(self.mgr, desired)

    def tearDown(self):
        self.tmp.cleanup()

    def _connect_tables(self, tables: dict[str, list[str]]):
        fw = MagicMock()
        fw.client = _FakeAliasTableClient(tables)
        self.mgr._fw = fw

    def test_referenced_alias_names_are_the_rule_tables(self):
        names = self.mgr._referenced_alias_names(
            load_module(self.dir, "litellm"), self.desired
        )
        self.assertEqual(
            set(names), {"tm_litellm", "tm_vllm", "llm_providers"}
        )

    def test_empty_referenced_table_fails_verify(self):
        # tm_vllm resolves to nothing — the classic silent-drop case.
        self._connect_tables({
            "tm_litellm": ["10.2.10.5"],
            "llm_providers": ["93.184.216.34"],
            "tm_vllm": [],
        })
        result = self.mgr.verify_rules("litellm")
        self.assertEqual(result.missing, [])       # rule is present…
        self.assertIn("tm_vllm", result.empty_tables)  # …but its table is empty
        self.assertFalse(result.ok)

    def test_all_tables_populated_verifies_clean(self):
        self._connect_tables({
            "tm_litellm": ["10.2.10.5"],
            "llm_providers": ["93.184.216.34"],
            "tm_vllm": ["10.2.10.9"],
        })
        result = self.mgr.verify_rules("litellm")
        self.assertEqual(result.empty_tables, [])
        self.assertTrue(result.ok)

    def test_unreadable_table_does_not_false_fail(self):
        # Not connected → tables unknown → verify must not invent an empty one.
        self.mgr._fw = None
        result = self.mgr.verify_rules("litellm")
        self.assertEqual(result.empty_tables, [])
        self.assertTrue(result.ok)

    def test_alias_table_addresses_parses_rows(self):
        self._connect_tables({"tm_vllm": ["10.2.10.9", "10.2.10.10"]})
        self.assertEqual(
            self.mgr._alias_table_addresses("tm_vllm"),
            ["10.2.10.9", "10.2.10.10"],
        )
        self.assertEqual(self.mgr._alias_table_addresses("tm_absent"), [])


# ─────────────────────────────────────────────────────────────────────────────
# Auto-pinholes (issue #173)
# ─────────────────────────────────────────────────────────────────────────────


class _PinholeFixtures:
    """Fixture writers shared by the auto-pinhole suites.

    Each test builds a temp modules dir with a consumer+provider pair, optionally
    drops a pinhole.json under the provider's `location`, and exercises
    ``_compile`` directly (no OPNsense connection needed).
    """

    def _make_zones(self, **overrides):
        """Default zone topology: srvWork, dmz, home — see ZONES_FIXTURE.

        Overrides let individual tests tweak access-to / pinhole-allowed-from
        without redefining the whole map.
        """
        zones = {}
        for n, z in ZONES_FIXTURE.items():
            zones[n] = ZoneSpec(
                name=n,
                ip_network=z.get("ip", ""),
                bridge=z.get("bridge", "lan"),
                vlan_tag=z.get("vlantag", 0),
                access_to=list(z.get("access-to", [])),
                pinhole_allowed_from=list(z.get("pinhole-allowed-from", [])),
            )
        for name, attrs in overrides.items():
            existing = zones.get(name)
            if not existing:
                continue
            for k, v in attrs.items():
                setattr(existing, k, list(v))
        return zones

    def _write_provider(
        self,
        dir_: Path,
        *,
        vmname: str,
        zone0: str,
        pinhole_ports: list[dict] | None,
        service: str = "api",
        pinhole_extra: dict | None = None,
        location: Path | None = None,
    ):
        """Create <vmname>.json + (optionally) services/<service>/pinhole.json."""
        location = location or dir_ / f"{vmname}-src"
        location.mkdir(parents=True, exist_ok=True)
        (dir_ / f"{vmname}.json").write_text(json.dumps({
            "vmname": vmname,
            "zone0": zone0,
            "bridge0": "lan",
            "location": str(location),
            "ports": [{"port": p["port"], "protocol": p.get("protocol", "TCP")}
                      for p in (pinhole_ports or [])],
        }))
        if pinhole_ports is not None:
            svc_dir = location / "services" / service
            svc_dir.mkdir(parents=True, exist_ok=True)
            (svc_dir / "pinhole.json").write_text(
                json.dumps({"ports": pinhole_ports, **(pinhole_extra or {})}))
        return location

    def _write_consumer(
        self,
        dir_: Path,
        *,
        vmname: str,
        zone0: str,
        depends_on: list[str] | None = None,
        integrates_with: list[str] | None = None,
        environment: str = "",
    ):
        (dir_ / f"{vmname}.json").write_text(json.dumps({
            "vmname": vmname,
            "zone0": zone0,
            "bridge0": "lan",
            "dependsOn": depends_on or [],
            "integratesWith": integrates_with or [],
            "environment": environment,
        }))

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()


class TestAutoPinholes(_PinholeFixtures, unittest.TestCase):
    """End-to-end-ish tests for the declaration-driven auto-pinhole compile path.

    Each test builds a temp modules dir with a consumer+provider pair, optionally
    drops a pinhole.json under the provider's `location`, and exercises
    ``_compile`` directly (no OPNsense connection needed).
    """

    # ── happy path ───────────────────────────────────────────────────────

    def test_cross_zone_dependency_emits_auto_pinhole(self):
        # dmz -> srvWork: dmz IS in srvWork.pinhole-allowed-from
        # dmz is NOT in srvWork.access-to → policy permits, no zone shortcut
        # → auto-pinhole expected.
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000, "protocol": "TCP", "description": "API"}],
            service="rest",
        )
        self._write_consumer(
            self.dir, vmname="ui", zone0="dmz",
            depends_on=["api:rest", "cluster:vm"],
        )
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        rules, errors = mgr._compile(load_module(self.dir, "ui"))
        self.assertEqual(errors, [])
        descs = [r.description for r in rules]
        self.assertIn("tappaas-svcdep:ui:rest:api:4000", descs)
        rule = next(r for r in rules if r.description.startswith("tappaas-svcdep:"))
        # Owner is the consumer
        self.assertEqual(rule.module_name, "ui")
        # Source is consumer's self alias, destination is provider's alias
        self.assertEqual(rule.source_net, "tm_ui")
        self.assertEqual(rule.destination_net, "tm_api")
        # Sequence is in ingress band, in ui's slot
        self.assertGreaterEqual(rule.sequence, BAND_INGRESS_BASE)
        self.assertLess(rule.sequence, BAND_EGRESS_BASE)
        slot = stable_hash_index("ui")
        self.assertEqual(rule.sequence, BAND_INGRESS_BASE + slot * SLOT_SIZE)

    def test_multiple_ports_emit_multiple_rules(self):
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[
                {"port": 80,  "protocol": "TCP", "description": "HTTP"},
                {"port": 443, "protocol": "TCP", "description": "HTTPS"},
            ],
            service="web",
        )
        self._write_consumer(
            self.dir, vmname="ui", zone0="dmz",
            depends_on=["api:web"],
        )
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        rules, _ = mgr._compile(load_module(self.dir, "ui"))
        descs = {r.description for r in rules}
        self.assertIn("tappaas-svcdep:ui:web:api:80", descs)
        self.assertIn("tappaas-svcdep:ui:web:api:443", descs)

    def test_non_tcp_protocol_appears_in_description(self):
        self._write_provider(
            self.dir, vmname="dns", zone0="srvWork",
            pinhole_ports=[{"port": 53, "protocol": "UDP"}], service="resolver",
        )
        self._write_consumer(
            self.dir, vmname="ui", zone0="dmz",
            depends_on=["dns:resolver"],
        )
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        rules, _ = mgr._compile(load_module(self.dir, "ui"))
        descs = {r.description for r in rules}
        self.assertIn("tappaas-svcdep:ui:resolver:dns:53/UDP", descs)

    # ── skip predicates ──────────────────────────────────────────────────

    def test_intra_zone_dependency_emits_no_pinhole(self):
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000}], service="rest",
        )
        self._write_consumer(
            self.dir, vmname="ui", zone0="srvWork",  # same zone!
            depends_on=["api:rest"],
        )
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        rules, _ = mgr._compile(load_module(self.dir, "ui"))
        self.assertFalse(any(r.description.startswith("tappaas-svcdep:") for r in rules))

    def test_access_to_covers_traffic_so_no_pinhole_needed(self):
        # Make srvWork appear in dmz.access-to → the consumer's zone edge
        # already permits the traffic; the per-module pinhole is redundant.
        zones = self._make_zones(**{"dmz": {"access_to": ["internet", "srvWork"]}})
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000}], service="rest",
        )
        self._write_consumer(
            self.dir, vmname="ui", zone0="dmz",
            depends_on=["api:rest"],
        )
        mgr = _make_manager(zones=zones, modules_dir=self.dir)
        rules, _ = mgr._compile(load_module(self.dir, "ui"))
        self.assertFalse(any(r.description.startswith("tappaas-svcdep:") for r in rules))

    def testPinhole_allowed_from_violation_warns_and_skips(self):
        # Override srvWork.pinhole-allowed-from to NOT include 'home',
        # so the consumer (home) can't pinhole into srvWork.
        # Per #173 design: skip with a warning, do not hard-error.
        zones = self._make_zones(**{
            "srvWork": {"pinhole_allowed_from": ["srvWork", "dmz"]},
        })
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000}], service="rest",
        )
        self._write_consumer(
            self.dir, vmname="ui", zone0="home",
            depends_on=["api:rest"],
        )
        mgr = _make_manager(zones=zones, modules_dir=self.dir)
        rules, errors = mgr._compile(load_module(self.dir, "ui"))
        # No errors — it's a warning, not an error
        self.assertEqual(errors, [])
        self.assertFalse(any(r.description.startswith("tappaas-svcdep:") for r in rules))

    def test_provider_access_to_does_not_cover_the_consumer(self):
        # #770: access-to is where a zone may GO. srvWork reaching dmz says
        # nothing about dmz reaching srvWork, so the pinhole is still needed.
        zones = self._make_zones(**{"srvWork": {"access_to": ["internet", "dmz"]}})
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000}], service="rest",
        )
        self._write_consumer(self.dir, vmname="ui", zone0="dmz", depends_on=["api:rest"])
        mgr = _make_manager(zones=zones, modules_dir=self.dir)
        rules, _ = mgr._compile(load_module(self.dir, "ui"))
        self.assertIn("tappaas-svcdep:ui:rest:api:4000", {r.description for r in rules})

    def test_consumer_access_to_all_covers_it(self):
        # A mgmt consumer ("access-to": ["all"]) reaches every zone already.
        zones = self._make_zones(**{"mgmt": {"access_to": ["internet", "all"]}})
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000}], service="rest",
        )
        self._write_consumer(self.dir, vmname="ui", zone0="mgmt", depends_on=["api:rest"])
        mgr = _make_manager(zones=zones, modules_dir=self.dir)
        rules, _ = mgr._compile(load_module(self.dir, "ui"))
        self.assertFalse(any(r.description.startswith("tappaas-svcdep:") for r in rules))

    def _write_logging(self, foundation: bool):
        """A mgmt sink whose pinhole.json says fromZones: any (#770)."""
        base = self.dir / ("src/foundation" if foundation else "src/community")
        self._write_provider(
            self.dir, vmname="logging", zone0="mgmt",
            pinhole_ports=[{"port": 3101, "protocol": "TCP"}], service="logs",
            pinhole_extra={"fromZones": "any"}, location=base / "logging",
        )

    def test_foundation_from_zones_any_lifts_the_policy_gate(self):
        # mgmt.pinhole-allowed-from is [] — only fromZones lets dmz in, and only
        # to the declared port, from the consumer's own alias.
        zones = self._make_zones(**{"mgmt": {"access_to": ["internet", "all"]}})
        self._write_logging(foundation=True)
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             integrates_with=["logging:logs"])
        mgr = _make_manager(zones=zones, modules_dir=self.dir)
        rules, errors = mgr._compile(load_module(self.dir, "ui"))
        self.assertEqual(errors, [])
        rule = next(r for r in rules if r.description == "tappaas-svcdep:ui:logs:logging:3101")
        self.assertEqual(rule.source_net, "tm_ui")
        self.assertEqual(rule.destination_net, "tm_logging")

    def test_from_zones_any_outside_foundation_is_refused(self):
        zones = self._make_zones(**{"mgmt": {"access_to": ["internet", "all"]}})
        self._write_logging(foundation=False)
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             integrates_with=["logging:logs"])
        mgr = _make_manager(zones=zones, modules_dir=self.dir)
        rules, _ = mgr._compile(load_module(self.dir, "ui"))
        self.assertFalse(any(r.description.startswith("tappaas-svcdep:") for r in rules))

    def test_service_without_pinhole_json_is_a_noop(self):
        # Provider has no pinhole.json for the 'metrics' service → no rule.
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=None, service="metrics",  # no pinhole.json written
        )
        self._write_consumer(
            self.dir, vmname="ui", zone0="dmz",
            depends_on=["api:metrics"],
        )
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        rules, _ = mgr._compile(load_module(self.dir, "ui"))
        self.assertFalse(any(r.description.startswith("tappaas-svcdep:") for r in rules))

    # ── alias provisioning ───────────────────────────────────────────────

    def test_auto_pinhole_provider_alias_is_provisioned(self):
        # The provider must show up in _module_aliases_to_provision so that
        # OPNsense gets its FQDN alias before any rule references it.
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000}], service="rest",
        )
        self._write_consumer(
            self.dir, vmname="ui", zone0="dmz",
            depends_on=["api:rest"],
        )
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        consumer = load_module(self.dir, "ui")
        aliases = mgr._module_aliases_to_provision(consumer)
        self.assertEqual(aliases["tm_api"].content, ["api.srvWork.internal"])
        # And self alias is still emitted
        self.assertEqual(aliases["tm_ui"].content, ["ui.dmz.internal"])


# ─────────────────────────────────────────────────────────────────────────────
# Sequence allocation
# ─────────────────────────────────────────────────────────────────────────────


class TestIntegratesWithPinholes(_PinholeFixtures, unittest.TestCase):
    """#632 — an OPTIONAL coordinate carries a network path, and the provider is
    resolved the way the installer resolves it.

    Two independent defects with one root, both in the auto-pinhole pass:

      * it walked `dependsOn` only, so a cross-zone `integratesWith` got no
        rule. Where the module had previously declared the coordinate as a hard
        dependency, the rule already in OPNsense became one nothing declared,
        and the next `reconcile --apply` pruned it — inference stopped, with
        nothing in the configuration to explain it.
      * it loaded the provider by BARE name, so an environment-deployed provider
        (`<name>-<env>.json`) was invisible — silently no rule even for a HARD
        dependency the installer had already validated and passed.

    Shares _PinholeFixtures with TestAutoPinholes; the zone topology and the
    dmz→srvWork policy grant are the same.
    """

    def _svcdeps(self, mgr, consumer):
        rules, errors = mgr._compile(load_module(self.dir, consumer))
        self.assertEqual(errors, [])
        return [r.description for r in rules
                if r.description.startswith("tappaas-svcdep:")]

    # ── the reported case ────────────────────────────────────────────────

    def test_integrates_with_emits_the_same_pinhole_as_depends_on(self):
        for field, label in (("depends_on", "dependsOn"), ("integrates_with", "integratesWith")):
            with self.subTest(field=label):
                self._write_provider(
                    self.dir, vmname="api", zone0="srvWork",
                    pinhole_ports=[{"port": 4000, "protocol": "TCP", "description": "API"}],
                    service="rest",
                )
                self._write_consumer(self.dir, vmname="ui", zone0="dmz", **{field: ["api:rest"]})
                mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
                self.assertIn("tappaas-svcdep:ui:rest:api:4000", self._svcdeps(mgr, "ui"))

    def test_both_lists_are_walked_together(self):
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000, "protocol": "TCP", "description": "API"}],
            service="rest")
        self._write_provider(
            self.dir, vmname="infer", zone0="srvWork",
            pinhole_ports=[{"port": 8000, "protocol": "TCP", "description": "inference"}],
            service="inference")
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             depends_on=["api:rest", "cluster:vm"],
                             integrates_with=["infer:inference"])
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        descs = self._svcdeps(mgr, "ui")
        self.assertIn("tappaas-svcdep:ui:rest:api:4000", descs)
        self.assertIn("tappaas-svcdep:ui:inference:infer:8000", descs)

    def test_optional_provider_absent_is_a_silent_no_op(self):
        # The documented contract for integratesWith: a provider that is not
        # installed is skipped, never an error.
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             integrates_with=["nope:rest"])
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        self.assertEqual(self._svcdeps(mgr, "ui"), [])

    def test_same_zone_optional_needs_no_rule(self):
        # Why this went unnoticed: intra-zone traffic already flows, so the
        # release's own litellm/vllm-amd pair never drifted.
        self._write_provider(
            self.dir, vmname="api", zone0="dmz",
            pinhole_ports=[{"port": 4000, "protocol": "TCP", "description": "API"}],
            service="rest")
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             integrates_with=["api:rest"])
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        self.assertEqual(self._svcdeps(mgr, "ui"), [])

    def test_policy_gate_applies_to_optional_too(self):
        # Withdraw home from srvWork.pinhole-allowed-from: policy refuses, and
        # it refuses for EITHER list. Softness must not buy a pinhole that
        # policy denies, and hardness must not be needed to earn one.
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000, "protocol": "TCP", "description": "API"}],
            service="rest")
        self._write_consumer(self.dir, vmname="ui", zone0="home",
                             integrates_with=["api:rest"])
        zones = self._make_zones(srvWork={"pinhole_allowed_from": ["srvWork", "dmz"]})
        mgr = _make_manager(zones=zones, modules_dir=self.dir)
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            descs = self._svcdeps(mgr, "ui")
        self.assertEqual(descs, [])
        # The refusal must name the field it came from, or the operator is sent
        # to look for a dependsOn entry that does not exist.
        self.assertIn("integratesWith 'api:rest'", buf.getvalue())
        self.assertIn("pinhole-allowed-from", buf.getvalue())

    # ── provider resolution ──────────────────────────────────────────────

    def test_environment_deployed_provider_is_resolved(self):
        # The provider is deployed as api-dev.json; the consumer names it by
        # its bare coordinate, as every module does. install-module.sh resolves
        # this and passes — so must the pinhole pass.
        self._write_provider(
            self.dir, vmname="api-dev", zone0="srvWork",
            pinhole_ports=[{"port": 4000, "protocol": "TCP", "description": "API"}],
            service="rest")
        self._write_consumer(self.dir, vmname="ui-dev", zone0="dmz",
                             depends_on=["api:rest"], environment="dev")
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        self.assertIn("tappaas-svcdep:ui-dev:rest:api-dev:4000", self._svcdeps(mgr, "ui-dev"))

    def test_environment_copy_wins_over_the_shared_provider(self):
        for vm, zone in (("api", "srvWork"), ("api-dev", "srvWork")):
            self._write_provider(
                self.dir, vmname=vm, zone0=zone,
                pinhole_ports=[{"port": 4000, "protocol": "TCP", "description": "API"}],
                service="rest")
        self._write_consumer(self.dir, vmname="ui-dev", zone0="dmz",
                             depends_on=["api:rest"], environment="dev")
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        descs = self._svcdeps(mgr, "ui-dev")
        self.assertIn("tappaas-svcdep:ui-dev:rest:api-dev:4000", descs)
        self.assertNotIn("tappaas-svcdep:ui-dev:rest:api:4000", descs)

    def test_shared_provider_still_resolves_without_an_environment(self):
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000, "protocol": "TCP", "description": "API"}],
            service="rest")
        self._write_consumer(self.dir, vmname="ui", zone0="dmz", depends_on=["api:rest"])
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        self.assertIn("tappaas-svcdep:ui:rest:api:4000", self._svcdeps(mgr, "ui"))

    # ── the three walks agree ────────────────────────────────────────────

    def test_peer_names_match_the_compiled_rules(self):
        # _auto_pinhole_provider_names drives alias provisioning; when it
        # disagreed with the compile pass a rule referenced an alias nothing
        # created. Both now share one predicate.
        self._write_provider(
            self.dir, vmname="infer", zone0="srvWork",
            pinhole_ports=[{"port": 8000, "protocol": "TCP", "description": "inference"}],
            service="inference")
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             integrates_with=["infer:inference"])
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        mod = load_module(self.dir, "ui")
        self.assertEqual(mgr._auto_pinhole_provider_names(mod), ["infer"])
        self.assertIn("tappaas-svcdep:ui:inference:infer:8000", self._svcdeps(mgr, "ui"))


class TestSequenceAllocation(unittest.TestCase):
    def test_ingress_band(self):
        mgr = _make_manager()
        slot = stable_hash_index("litellm")
        seq = mgr._assign_sequence("ingress", slot, 0)
        self.assertEqual(seq, BAND_INGRESS_BASE + slot * SLOT_SIZE)

    def test_egress_band(self):
        mgr = _make_manager()
        slot = stable_hash_index("hassosova")
        seq = mgr._assign_sequence("egress", slot, 3)
        self.assertEqual(seq, BAND_EGRESS_BASE + slot * SLOT_SIZE + 3)

    def test_slot_exhaustion_returns_none(self):
        mgr = _make_manager()
        self.assertIsNone(mgr._assign_sequence("ingress", 0, SLOT_SIZE))

    def test_different_modules_get_different_slots_likely(self):
        # Not a strict guarantee, but should hold for common names
        slots = {stable_hash_index(n) for n in
                 ["vaultwarden", "litellm", "hassosova", "nextcloud", "openwebui"]}
        self.assertTrue(len(slots) >= 4, slots)


# ─────────────────────────────────────────────────────────────────────────────
# Peer resolution edge cases
# ─────────────────────────────────────────────────────────────────────────────


class TestPeerResolution(unittest.TestCase):
    def setUp(self):
        self.mgr = _make_manager()
        self.module = ModuleSpec(
            vmname="litellm", zone0="srvWork", bridge0="lan",
            ports=[], ingress=[], egress=[], aliases={}, firewall_type="opnsense",
        )

    def test_internet_resolves_to_any(self):
        self.assertEqual(self.mgr._resolve_peer_net("internet", self.module), "any")

    def test_alias_prefix_stripped(self):
        self.assertEqual(self.mgr._resolve_peer_net("alias:foo", self.module), "foo")

    def test_zone_resolves_to_its_interface_network(self):
        self.assertEqual(self.mgr._resolve_peer_net("dmz", self.module), "opt610")

    def test_module_name_resolves_to_alias(self):
        self.assertEqual(self.mgr._resolve_peer_net("some-module", self.module),
                         "tm_some_module")


# ─────────────────────────────────────────────────────────────────────────────
# NONE firewall type — no connection, no errors
# ─────────────────────────────────────────────────────────────────────────────


class TestNoneFirewallType(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "litellm.json").write_text(json.dumps(LITELLM_FIXTURE))
        (self.dir / "vllm.json").write_text(json.dumps(VLLM_FIXTURE))

    def tearDown(self):
        self.tmp.cleanup()

    def test_add_rules_in_none_mode_does_not_connect(self):
        mgr = _make_manager(modules_dir=self.dir, firewall_type="NONE")
        # No connect() called — no FirewallManager interactions expected
        result = mgr.add_rules("litellm")
        self.assertEqual(result.applied, 0)
        self.assertEqual(result.errors, [])

    def test_is_none_mode_true(self):
        mgr = _make_manager(firewall_type="NONE")
        self.assertTrue(mgr.is_none_mode)

    def test_is_none_mode_default_false(self):
        mgr = _make_manager(firewall_type="opnsense")
        self.assertFalse(mgr.is_none_mode)


# ─────────────────────────────────────────────────────────────────────────────
# Global flag position (#253): flags must be honored both before and after the
# subcommand token, not silently reset to the subparser's default.
# ─────────────────────────────────────────────────────────────────────────────
class TestGlobalFlagPosition(unittest.TestCase):
    def _parse(self, argv):
        """Run main() with a fake argv, capturing the parsed namespace.

        _build_manager and _dispatch are stubbed so nothing touches OPNsense;
        we only care about how the argument parser populated the namespace.
        """
        captured = {}

        def fake_build(args):
            captured["args"] = args
            return MagicMock(__enter__=lambda s: s, __exit__=lambda *a: False)

        with patch.object(rm.sys, "argv", ["rules-manager", *argv]), \
                patch.object(rm, "_build_manager", side_effect=fake_build), \
                patch.object(rm, "_dispatch", return_value=0):
            rm.main()
        return captured["args"]

    def test_no_ssl_verify_before_subcommand(self):
        args = self._parse(["--no-ssl-verify", "reconcile", "homeassistant"])
        self.assertTrue(args.no_ssl_verify)

    def test_no_ssl_verify_after_subcommand(self):
        args = self._parse(["reconcile", "--no-ssl-verify", "homeassistant"])
        self.assertTrue(args.no_ssl_verify)

    def test_no_ssl_verify_default_false(self):
        args = self._parse(["reconcile", "homeassistant"])
        self.assertFalse(args.no_ssl_verify)

    def test_firewall_value_before_subcommand(self):
        args = self._parse(["--firewall", "fw.example", "reconcile", "homeassistant"])
        self.assertEqual(args.firewall, "fw.example")

    def test_firewall_value_after_subcommand(self):
        args = self._parse(["reconcile", "--firewall", "fw.example", "homeassistant"])
        self.assertEqual(args.firewall, "fw.example")



# ─────────────────────────────────────────────────────────────────────────────
# mail-relay: outbound SMTP policy-routed through a satellite (ADR-010 §8.4.11)
# ─────────────────────────────────────────────────────────────────────────────


MAILSERVER_FIXTURE = {
    "vmname": "mailserver", "zone0": "dmz", "bridge0": "lan",
    "dependsOn": ["network:nat", "network:rules"],
    "egress": [
        {"to": "internet", "ports": [25], "protocol": "TCP", "description": "outbound SMTP"},
        {"to": "internet", "ports": [443], "protocol": "TCP", "description": "updates"},
    ],
    "config": {"network:nat": {"natRules": [{"externalPort": 25}, {"externalPort": 993}]}},
}


class TestMailRelayPolicyRoute(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "mailserver.json").write_text(json.dumps(MAILSERVER_FIXTURE))
        self._satellite("hel1", ["reverse-proxy", "mail-relay"], ["mailserver"])
        self.mgr = _make_manager(modules_dir=self.dir)
        os.environ.pop("TAPPAAS_RELAY_EXCLUDE", None)

    def tearDown(self):
        os.environ.pop("TAPPAAS_RELAY_EXCLUDE", None)
        self.tmp.cleanup()

    def _satellite(self, inst, roles, modules, name=None):
        d = {"moduleSource": "/r/satellite", "kind": "machine", "roles": roles,
             "mailRelay": {"modules": modules}}
        if name:
            d["name"] = name
        (self.dir / f"{inst}.json").write_text(json.dumps(d))

    def _egress(self):
        rules, errors = self.mgr._compile(load_module(self.dir, "mailserver"))
        self.assertEqual(errors, [])
        return {int(r.port): r for r in rules if r.direction == "egress"}

    def test_relayed_smtp_egress_is_policy_routed_to_the_tunnel_gateway_ipv4_only(self):
        eg = self._egress()
        self.assertEqual(eg[25].gateway, "SAT_HEL1_GW")
        fw = self.mgr._to_firewall_rule(eg[25])
        self.assertEqual(fw.gateway, "SAT_HEL1_GW")
        self.assertEqual(fw.ip_protocol, IpProtocol.IPV4)      # the satellite carries IPv4 only
        self.assertEqual(fw.destination_port, "25")

    def test_other_egress_of_a_relayed_module_keeps_the_default_route(self):
        eg = self._egress()
        self.assertIsNone(eg[443].gateway)
        self.assertEqual(self.mgr._to_firewall_rule(eg[443]).ip_protocol, IpProtocol.BOTH)

    def test_the_policy_route_sorts_before_the_zone_rules(self):
        self.assertLess(self._egress()[25].sequence, 30000)    # zone_manager band 5

    def test_an_unrelayed_module_has_no_policy_route(self):
        (self.dir / "hel1.json").unlink()
        self.assertIsNone(self._egress()[25].gateway)

    def test_naming_it_without_the_role_relays_nothing(self):
        self._satellite("hel1", ["reverse-proxy"], ["mailserver"])
        self.assertIsNone(self._egress()[25].gateway)

    def test_a_satellite_being_taken_down_holds_the_smtp_egress(self):
        # Never out of the WAN instead: no TCP 25 rule at all (#954/#956).
        os.environ["TAPPAAS_RELAY_EXCLUDE"] = "other hel1"
        with patch.object(rm, "warn") as w:
            eg = self._egress()
        self.assertNotIn(25, eg)
        self.assertIsNone(eg[443].gateway)                     # the rest is untouched
        self.assertTrue(any("held" in str(c) and "being taken down" in str(c) for c in w.call_args_list))

    def test_natvia_satellite_without_a_satellite_holds_the_smtp_egress(self):
        (self.dir / "hel1.json").unlink()
        mod = json.loads(json.dumps(MAILSERVER_FIXTURE))
        mod["config"]["network:nat"]["natVia"] = "satellite"
        (self.dir / "mailserver.json").write_text(json.dumps(mod))
        with patch.object(rm, "warn"):
            eg = self._egress()
        self.assertNotIn(25, eg)
        self.assertIn(443, eg)

    def test_natvia_wan_without_a_satellite_is_a_plain_egress(self):
        (self.dir / "hel1.json").unlink()
        mod = dict(MAILSERVER_FIXTURE, natVia="wan")
        (self.dir / "mailserver.json").write_text(json.dumps(mod))
        self.assertIsNone(self._egress()[25].gateway)

    def test_a_gateway_missing_on_the_firewall_holds_the_smtp_egress(self):
        class _Client:
            def __init__(self, rows): self.rows = rows
            def run_module(self, *_a, **_k): return {"result": {"response": {"rows": self.rows}}}
        class _Fw:
            def __init__(self, rows): self.client = _Client(rows)
        self.mgr._fw = _Fw([{"name": "WAN_DHCP"}])
        with patch.object(rm, "warn") as w:
            eg = self._egress()
        self.assertNotIn(25, eg)
        self.assertTrue(any("SAT_HEL1_GW is not on the firewall yet" in str(c) for c in w.call_args_list))
        self.mgr._fw = _Fw([{"name": "SAT_HEL1_GW"}])
        self.assertEqual(self._egress()[25].gateway, "SAT_HEL1_GW")
        self.mgr._fw = None

    def test_the_gateway_follows_the_satellite_name(self):
        self._satellite("hel1", ["mail-relay"], ["mailserver"], name="satellite-1.x")
        self.assertEqual(self._egress()[25].gateway, "SAT_SATELLITE_1_X_GW")

    def test_two_satellites_relaying_one_module_are_refused(self):
        self._satellite("fsn1", ["mail-relay"], ["mailserver"])
        with self.assertRaisesRegex(ValueError, "more than one satellite.*fsn1.*hel1"):
            load_module(self.dir, "mailserver")

    def test_a_relayed_module_without_smtp_egress_is_warned_about(self):
        mod = dict(MAILSERVER_FIXTURE, egress=[MAILSERVER_FIXTURE["egress"][1]])
        (self.dir / "mailserver.json").write_text(json.dumps(mod))
        with patch.object(rm, "warn") as w:
            self.mgr._compile(load_module(self.dir, "mailserver"))
        self.assertTrue(any("TCP 25" in str(c) for c in w.call_args_list))

    def test_tunnel_names_match_the_satellite_module(self):
        from opnsense_controller.satellite_relay import tunnel_gateway, tunnel_ifdescr
        # The same vectors as satellite/test.sh (sat_tunnel_ifdescr / sat_tunnel_gw).
        self.assertEqual(tunnel_ifdescr("hel1"), "SAT_HEL1")
        self.assertEqual(tunnel_ifdescr("my-sat.x"), "SAT_MY_SAT_X")
        self.assertEqual(tunnel_ifdescr("a-very-long-satellite-name-indeed"), "SAT_A_VERY_LONG_SATELLITE_NA")
        self.assertEqual(tunnel_gateway("hel1"), "SAT_HEL1_GW")

if __name__ == "__main__":
    unittest.main()


# ─────────────────────────────────────────────────────────────────────────────
# #682 — the provider directory is moduleSource, or the pre-#609 location
# ─────────────────────────────────────────────────────────────────────────────
#
# Reading only `location` made every provider path empty once migration 0006 had
# run: no auto-pinhole compiled, and because reconcile prunes, the live ones were
# deleted as orphans (24 rules across four consumers on one site).

from opnsense_controller.instance import module_source_of  # noqa: E402


class TestModuleSourceField(unittest.TestCase):
    def test_module_source_is_read(self):
        self.assertEqual(module_source_of({"moduleSource": "/x/litellm"}), "/x/litellm")

    def test_the_pre_609_location_still_works(self):
        self.assertEqual(module_source_of({"location": "/x/litellm"}), "/x/litellm")

    def test_module_source_wins_over_location(self):
        self.assertEqual(
            module_source_of({"moduleSource": "/new/litellm", "location": "/old/litellm"}),
            "/new/litellm",
        )

    def test_a_place_is_not_a_path(self):
        # site.json's `location` is a physical place (ADR-026 D6.2).
        self.assertEqual(module_source_of({"location": {"country": "DK"}}), "")
        # …and nor is a location's name, which a peer or device records.
        self.assertEqual(module_source_of({"location": "hareskov"}), "")

    def test_neither_is_empty(self):
        for data in ({}, {"location": ""}, {"moduleSource": ""}, None, []):
            self.assertEqual(module_source_of(data), "")


class TestAutoPinholeReadsModuleSource(unittest.TestCase):
    """The regression itself: a pinhole compiles from a 0006-migrated config.

    Zones are the fixture's: srvWork allows pinholes from dmz and does not
    already grant it access, so the provider sits in srvWork and the consumer
    in dmz — every precondition but the provider path is satisfied.
    """

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        src = self.dir / "src" / "nextcloud"
        (src / "services" / "fileservice").mkdir(parents=True)
        (src / "services" / "fileservice" / "pinhole.json").write_text(json.dumps(
            {"ports": [{"port": 443, "protocol": "TCP", "description": "https"}]}))
        self.src = src

    def tearDown(self):
        self.tmp.cleanup()

    def _write(self, provider_field):
        (self.dir / "nextcloud.json").write_text(json.dumps(
            {"vmname": "nextcloud", "zone0": "srvWork", provider_field: str(self.src)}
            if provider_field else {"vmname": "nextcloud", "zone0": "srvWork"}))
        (self.dir / "litellm.json").write_text(json.dumps({
            "vmname": "litellm", "zone0": "dmz",
            "dependsOn": ["nextcloud:fileservice"]}))

    def _candidates(self):
        mgr = _make_manager(modules_dir=self.dir)
        return list(mgr._auto_pinhole_candidates(load_module(self.dir, "litellm")))

    def test_moduleSource_yields_the_pinhole(self):
        self._write("moduleSource")
        found = self._candidates()
        self.assertEqual(len(found), 1, "a 0006-migrated provider must still compile (#682)")
        self.assertEqual(found[0][3], "fileservice")
        self.assertEqual(found[0][4][0]["port"], 443)

    def test_the_pre_609_location_still_yields_it(self):
        self._write("location")
        self.assertEqual(len(self._candidates()), 1)

    def test_no_source_at_all_yields_nothing(self):
        self._write("")
        self.assertEqual(self._candidates(), [])


class TestExpectedPinholes(_PinholeFixtures, unittest.TestCase):
    """`expected-pinholes`: the question a provider's test-service.sh asks (#689).

    Every case here is one a test used to get wrong by assuming a rule was due:
    the answer must distinguish "the rule is missing" from "no rule was ever
    required", and it must hand back the rule STRING so no caller rebuilds one.
    """

    def _expect(self, consumer="ui", coordinate=None, **zone_overrides):
        mgr = _make_manager(
            zones=self._make_zones(**zone_overrides), modules_dir=self.dir
        )
        return mgr.expected_pinholes(consumer, coordinate)

    def test_cross_zone_dependency_is_expected_with_its_rule_string(self):
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000, "protocol": "TCP"}], service="rest",
        )
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             depends_on=["api:rest"])
        exp = self._expect()
        self.assertEqual(exp.rules, ["tappaas-svcdep:ui:rest:api:4000"])
        self.assertEqual(exp.skipped, [])

    def test_same_zone_consumer_expects_nothing_and_says_why(self):
        # The deconz:hue-bridge case: the SysAP consumes it from inside the
        # provider's own zone, so rules-manager never writes a rule — and the
        # provider's test called that MISSING.
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000, "protocol": "TCP"}], service="rest",
        )
        self._write_consumer(self.dir, vmname="ui", zone0="srvWork",
                             depends_on=["api:rest"])
        exp = self._expect()
        self.assertEqual(exp.rules, [])
        self.assertEqual(len(exp.skipped), 1)
        dep, reason = exp.skipped[0]
        self.assertEqual(dep, "api:rest")
        self.assertIn("intra-zone", reason)
        self.assertIn("srvWork", reason)

    def test_policy_refusal_is_reported_as_a_reason_not_a_rule(self):
        # home is NOT in srvWork.pinhole-allowed-from once we clear it.
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000, "protocol": "TCP"}], service="rest",
        )
        self._write_consumer(self.dir, vmname="ui", zone0="home",
                             depends_on=["api:rest"])
        exp = self._expect(srvWork={"pinhole_allowed_from": ["dmz"]})
        self.assertEqual(exp.rules, [])
        self.assertIn("pinhole-allowed-from", exp.skipped[0][1])

    def test_zone_access_to_already_covers_it(self):
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000, "protocol": "TCP"}], service="rest",
        )
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             depends_on=["api:rest"])
        exp = self._expect(dmz={"access_to": ["srvWork"]})
        self.assertEqual(exp.rules, [])
        self.assertIn("access-to", exp.skipped[0][1])

    def test_provider_without_pinhole_json_expects_nothing(self):
        self._write_provider(self.dir, vmname="api", zone0="srvWork",
                             pinhole_ports=None, service="rest")
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             depends_on=["api:rest"])
        exp = self._expect()
        self.assertEqual(exp.rules, [])
        self.assertIn("no pinhole.json", exp.skipped[0][1])

    def test_undeployed_provider_expects_nothing(self):
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             integrates_with=["ghost:rest"])
        exp = self._expect()
        self.assertEqual(exp.rules, [])
        self.assertIn("not deployed", exp.skipped[0][1])

    def test_non_tcp_port_carries_the_protocol_suffix(self):
        # A test that greps for ':1900' would also match ':19000'; the canonical
        # string is handed back so the caller never guesses this form.
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 1900, "protocol": "UDP"}], service="ssdp",
        )
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             depends_on=["api:ssdp"])
        self.assertEqual(self._expect().rules,
                         ["tappaas-svcdep:ui:ssdp:api:1900/UDP"])

    def test_coordinate_narrows_to_one_provider_service(self):
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 80, "protocol": "TCP"}], service="web",
        )
        self._write_provider(
            self.dir, vmname="db", zone0="srvWork",
            pinhole_ports=[{"port": 5432, "protocol": "TCP"}], service="sql",
        )
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             depends_on=["api:web", "db:sql"])
        self.assertEqual(self._expect(coordinate="db:sql").rules,
                         ["tappaas-svcdep:ui:sql:db:5432"])

    def test_integrateswith_is_expected_too(self):
        # #632: both relationship lists synthesise a pinhole, so a test that
        # only knows about dependsOn reports a live rule as unverified.
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 4000, "protocol": "TCP"}], service="rest",
        )
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             integrates_with=["api:rest"])
        self.assertEqual(self._expect().rules, ["tappaas-svcdep:ui:rest:api:4000"])

    def test_the_answer_matches_what_compile_actually_writes(self):
        # The point of the verb: one predicate, not two. If these ever diverge,
        # a test-service.sh is asserting something the compile pass disagrees
        # with — which is the whole of #689.
        self._write_provider(
            self.dir, vmname="api", zone0="srvWork",
            pinhole_ports=[{"port": 80, "protocol": "TCP"},
                           {"port": 1900, "protocol": "UDP"}],
            service="web",
        )
        self._write_consumer(self.dir, vmname="ui", zone0="dmz",
                             depends_on=["api:web"])
        mgr = _make_manager(zones=self._make_zones(), modules_dir=self.dir)
        compiled = {r.description for r in mgr._compile(load_module(self.dir, "ui"))[0]
                    if r.description.startswith("tappaas-svcdep:")}
        self.assertEqual(set(mgr.expected_pinholes("ui").rules), compiled)


class TestAliasAndFirewallTypeArePatternA(unittest.TestCase):
    """aliasType/firewallType are read nested-first, like their neighbours (#704).

    Both moved from network:proxy to network:rules, which is the service that
    actually reads them out of a module's config. The converter therefore nests
    them under config."network:rules" — and this reader used to look only at the
    top level, so a nested value would have fallen back to the default in
    silence: firewallType NONE becoming "opnsense" makes the controller program
    a firewall it was told not to touch, and aliasType "network" becoming "host"
    empties the alias table, leaving every rule that references it matching
    nothing (#542, #660).
    """

    def _load(self, data: dict):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "sonos.json"
            path.write_text(json.dumps(data))
            return rm.load_module(Path(d), "sonos")

    def test_nested_values_are_found(self):
        spec = self._load({
            "vmname": "sonos",
            "dependsOn": ["network:rules"],
            "config": {"network:rules": {"aliasType": "network",
                                         "firewallType": "NONE"}},
        })
        self.assertEqual(spec.alias_type, "network")
        self.assertEqual(spec.firewall_type, "NONE")

    def test_top_level_still_wins_for_a_not_yet_converted_module(self):
        spec = self._load({
            "vmname": "sonos",
            "dependsOn": ["network:rules"],
            "aliasType": "network",
            "firewallType": "NONE",
        })
        self.assertEqual(spec.alias_type, "network")
        self.assertEqual(spec.firewall_type, "NONE")

    def test_defaults_when_the_module_declares_neither(self):
        spec = self._load({"vmname": "sonos", "dependsOn": ["network:rules"]})
        self.assertEqual(spec.alias_type, "host")
        self.assertEqual(spec.firewall_type, "opnsense")


# ─────────────────────────────────────────────────────────────────────────────
# ADR-029 D1 — a provider reached through its instances
# ─────────────────────────────────────────────────────────────────────────────
#
# pvehost has no pvehost.json: its instances are named after the nodes. The
# coordinate must resolve to the first instance by name, as the bash and the
# module-manager resolvers do — and never to an environment's own copy (#438).


class TestProviderInstance(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.d = Path(self._tmp.name)
        (self.d / "tappaas2.json").write_text(json.dumps({"moduleSource": "/r/src/foundation/pvehost"}))
        (self.d / "tappaas1.json").write_text(json.dumps({"moduleSource": "/r/src/foundation/pvehost/"}))
        (self.d / "0-half-written.json").write_text("broken{")
        (self.d / "coturn-demo.json").write_text(json.dumps({"moduleSource": "/r/coturn"}))

    def tearDown(self):
        self._tmp.cleanup()

    def test_first_instance_by_name(self):
        self.assertEqual(rm.resolve_provider_module(self.d, "pvehost"), "tappaas1")

    def test_an_environment_copy_never_answers_for_the_shared_name(self):
        self.assertEqual(rm.resolve_provider_module(self.d, "coturn"), "coturn")
        self.assertEqual(rm.resolve_provider_module(self.d, "coturn", "demo"), "coturn-demo")

    def test_no_instance_echoes_the_name(self):
        self.assertEqual(rm.resolve_provider_module(self.d, "ghost"), "ghost")


# ─────────────────────────────────────────────────────────────────────────────
# ADR-029 v0.8 D5 layer 2 — the path to a share is derived from the mounts
# ─────────────────────────────────────────────────────────────────────────────
#
# A consumer's storage:nfs mounts become host-to-host egress rules to the share
# alias nfs-<share>.mgmt.internal, so a share that moves keeps its rule. None for
# a pending mount, an ungranted share, or the consumer's own zone (#766, #772).


class TestNfsDerivedEgress(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        node = {"kind": "machine", "management": "managed", "zone0": "mgmt",
                "address": "tappaas1.mgmt.internal"}
        nas = {"kind": "machine", "management": "unmanaged", "zone0": "home",
               "address": "nas1.home.internal"}
        shares = {"nfs": {"shares": {
            "media": {"server": "tappaas1", "pool": "tankb1", "backup": {"enabled": True},
                      "grants": {"jellyfin": "rw"}},
            "old": {"server": "nas1", "path": "/v", "version": "3",
                    "v3Ports": {"mountd": 892, "nlockmgr": 32803, "statd": 662},
                    "grants": {"jellyfin": "ro"}},
        }}}
        (self.dir / "tappaas1.json").write_text(json.dumps(node))
        (self.dir / "nas1.json").write_text(json.dumps(nas))
        (self.dir / "shares.json").write_text(json.dumps(shares))
        self.mgr = _make_manager(modules_dir=self.dir)

    def tearDown(self):
        self.tmp.cleanup()

    def _consumer(self, mounts, zone="srvWork", deps=("cluster:vm", "storage:nfs"), egress=None, name="jellyfin"):
        data = {"vmname": name, "zone0": zone, "dependsOn": list(deps),
                "config": {"storage:nfs": {"mounts": mounts}}}
        if egress is not None:
            data["egress"] = egress
        (self.dir / f"{name}.json").write_text(json.dumps(data))
        return load_module(self.dir, name)

    def test_a_share_is_one_tcp_2049_rule_to_its_alias(self):
        mod = self._consumer([{"path": "/m", "share": "media", "access": "rw"}])
        rules, errors = self.mgr._compile(mod)
        self.assertEqual(errors, [])
        nfs = [r for r in rules if r.direction == "egress"]
        self.assertEqual([(r.port, r.protocol) for r in nfs], [(2049, "TCP")])
        self.assertEqual(nfs[0].destination_net, "nfs_share_media")
        self.assertEqual(mod.aliases["nfs_share_media"]["addresses"], ["nfs-media.mgmt.internal"])

    def test_the_rule_does_not_name_the_server(self):
        mod = self._consumer([{"path": "/m", "share": "media"}])
        self.assertNotIn("tappaas1", json.dumps(mod.egress) + json.dumps(mod.aliases))

    def test_two_mounts_of_one_share_are_one_rule(self):
        mod = self._consumer([{"path": "/a", "share": "media", "subdir": "x"},
                              {"path": "/b", "share": "media", "subdir": "y"}])
        rules, _ = self.mgr._compile(mod)
        self.assertEqual(len([r for r in rules if r.direction == "egress"]), 1)

    def test_a_pending_mount_has_no_rule(self):
        mod = self._consumer([{"path": "/m", "share": "nope"}])
        self.assertEqual(mod.egress, [])

    def test_without_shares_json_every_mount_is_pending(self):
        (self.dir / "shares.json").unlink()
        mod = self._consumer([{"path": "/m", "share": "media"}])
        self.assertEqual(mod.egress, [])

    def test_an_ungranted_share_has_no_rule(self):
        mod = self._consumer([{"path": "/m", "share": "media"}], name="stranger")
        self.assertEqual(mod.egress, [])

    def test_same_zone_needs_no_rule(self):
        mod = self._consumer([{"path": "/m", "share": "media"}], zone="mgmt")
        self.assertEqual(mod.egress, [])

    def test_without_the_dependency_nothing_is_derived(self):
        mod = self._consumer([{"path": "/m", "share": "media"}], deps=("cluster:vm",))
        self.assertEqual(mod.egress, [])

    def test_the_old_coordinate_derives_nothing(self):
        mod = self._consumer([{"path": "/m", "share": "media"}], deps=("cluster:vm", "pvehost:nfs"))
        self.assertEqual(mod.egress, [])

    def test_declared_egress_is_kept(self):
        mod = self._consumer([{"path": "/m", "share": "media"}],
                             egress=[{"to": "internet", "ports": [443], "description": "updates"}])
        self.assertEqual([e["to"] for e in mod.egress], ["internet", "alias:nfs_share_media"])

    def test_nfsv3_on_a_registered_server_opens_its_pinned_ports(self):
        mod = self._consumer([{"path": "/o", "share": "old"}])
        entry = mod.egress[0]
        self.assertEqual(entry["protocol"], "TCP/UDP")
        self.assertEqual(entry["ports"], [111, 2049, 892, 32803, 662])
        self.assertEqual(mod.aliases["nfs_share_old"]["addresses"], ["nfs-old.mgmt.internal"])

    def test_an_unmodelled_server_gets_a_module_local_alias(self):
        mod = self._consumer([{"path": "/f", "share": "files.partner.example:/exports/shared"}])
        rules, errors = self.mgr._compile(mod)
        self.assertEqual(errors, [])
        r = next(r for r in rules if r.direction == "egress")
        self.assertEqual(r.destination_net, "nfs_files_partner_example")
        self.assertEqual(mod.aliases["nfs_files_partner_example"]["addresses"], ["files.partner.example"])

    def test_a_long_name_still_makes_a_valid_alias(self):
        mod = self._consumer([{"path": "/f", "share": "a-very-long-server-name.storage.partner.example:/x"}])
        name = next(iter(mod.aliases))
        self.assertLessEqual(len(name), 32)
        self.assertRegex(name, r"^[A-Za-z0-9_]+$")

    def test_the_withdrawn_instance_form_derives_nothing(self):
        mod = self._consumer([{"path": "/m", "share": "tappaas1:media"}])
        self.assertEqual(mod.egress, [])


class TestDropDerivedAliases(unittest.TestCase):
    """A share's alias leaves with the last rule that used it (ADR-029 v0.8).

    Once a share is undeclared, the consumer's config no longer derives its alias,
    so removal and prune find it through the deleted rule's description instead.
    """

    def setUp(self):
        self.mgr = _make_manager(modules_dir=Path(tempfile.gettempdir()))
        self.mgr._delete_alias = MagicMock(return_value=True)
        self.orphan = True
        self.mgr._alias_is_orphan = lambda name, exclude_module: self.orphan

    def test_the_alias_of_a_deleted_nfs_rule_goes(self):
        n = self.mgr._drop_derived_aliases("jf", ["tappaas-module:jf:egress:alias:nfs_share_media:2049 | storage:nfs"])
        self.assertEqual(n, 1)
        self.mgr._delete_alias.assert_called_once_with("nfs_share_media")

    def test_an_alias_another_module_still_uses_stays(self):
        self.orphan = False
        self.assertEqual(self.mgr._drop_derived_aliases("jf", ["tappaas-module:jf:egress:alias:nfs_share_media:2049"]), 0)
        self.mgr._delete_alias.assert_not_called()

    def test_an_alias_the_config_still_derives_stays(self):
        self.assertEqual(self.mgr._drop_derived_aliases(
            "jf", ["tappaas-module:jf:egress:alias:nfs_share_media:2049"], keep={"nfs_share_media"}), 0)

    def test_other_aliases_are_not_this_rules_business(self):
        self.assertEqual(self.mgr._drop_derived_aliases(
            "jf", ["tappaas-module:jf:egress:alias:llm_providers:443", "tappaas-module:jf:ingress:dmz:80"]), 0)
        self.mgr._delete_alias.assert_not_called()


class TestNfsAliasTableWait(unittest.TestCase):
    """An apply waits for both ends of an NFS rule (ADR-029 D11): the reconfigure
    only queues the resolution, and a mount right after the apply raced it."""

    def setUp(self):
        self.mgr = _make_manager(modules_dir=Path(tempfile.gettempdir()))
        self.mgr._fw = MagicMock()
        self.mgr.NFS_TABLE_POLL = 0.0
        self.mgr.reconfigure_aliases = MagicMock()
        self.mgr._referenced_alias_names = lambda module, rules: ["nfs_share_media", "tm_jellyfin", "tm_other"]
        self.module = MagicMock(vmname="jellyfin")
        self.rules = [
            MagicMock(source_net="tm_jellyfin", destination_net="nfs_share_media"),
            MagicMock(source_net="tm_other", destination_net="tm_jellyfin"),
        ]
        self.expected = {}
        self.mgr._expected_alias_addresses = lambda module, n: self.expected.get(n)
        self.mgr._reresolve_alias_tables = MagicMock()

    def test_it_returns_once_the_tables_have_members(self):
        answers = {"nfs_share_media": iter([[], ["10.0.0.10"]]), "tm_jellyfin": iter([[], [], ["10.2.0.5"]])}
        self.mgr._alias_table_addresses = lambda n: next(answers[n])
        self.assertEqual(self.mgr._wait_for_nfs_tables(self.module, self.rules), [])

    def test_both_ends_of_an_nfs_rule_and_nothing_else_are_waited_for(self):
        seen = []
        self.mgr._alias_table_addresses = lambda n: seen.append(n) or ["10.0.0.10"]
        self.mgr._wait_for_nfs_tables(self.module, self.rules)
        self.assertEqual(sorted(seen), ["nfs_share_media", "tm_jellyfin"])

    def test_an_unreadable_table_is_not_waited_for(self):
        self.mgr._alias_table_addresses = lambda n: None
        self.assertEqual(self.mgr._wait_for_nfs_tables(self.module, self.rules), [])

    def test_at_the_deadline_it_warns_and_names_the_empty_table(self):
        self.mgr.NFS_TABLE_WAIT = 0.0
        self.mgr._alias_table_addresses = lambda n: [] if n == "tm_jellyfin" else ["10.0.0.10"]
        with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(self.mgr._wait_for_nfs_tables(self.module, self.rules), ["tm_jellyfin"])

    def test_halfway_it_reconfigures_once_more(self):
        self.mgr.NFS_TABLE_WAIT = 0.05
        self.mgr.NFS_TABLE_POLL = 0.01
        self.mgr._alias_table_addresses = lambda n: []
        with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            self.mgr._wait_for_nfs_tables(self.module, self.rules)
        self.mgr.reconfigure_aliases.assert_called_once()

    def test_a_table_holding_an_earlier_address_is_re_resolved_at_once(self):
        # The consumer's alias held its previous lease's address: full, but wrong.
        self.expected = {"tm_jellyfin": {"10.2.0.139"}, "nfs_share_media": {"10.0.0.10"}}
        answers = {"nfs_share_media": iter([["10.0.0.10"]] * 5),
                   "tm_jellyfin": iter([["10.2.0.93"], ["10.2.0.93"], ["10.2.0.139"]])}
        self.mgr._alias_table_addresses = lambda n: next(answers[n])
        self.assertEqual(self.mgr._wait_for_nfs_tables(self.module, self.rules), [])
        self.mgr._reresolve_alias_tables.assert_called_once_with(["tm_jellyfin"])
        self.mgr.reconfigure_aliases.assert_not_called()

    def test_a_table_that_stays_wrong_is_named_at_the_deadline(self):
        self.mgr.NFS_TABLE_WAIT = 0.0
        self.expected = {"nfs_share_media": {"10.0.0.12"}}
        self.mgr._alias_table_addresses = lambda n: ["10.0.0.10"]
        with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(self.mgr._wait_for_nfs_tables(self.module, self.rules), ["nfs_share_media"])

    def test_a_dual_stack_table_matches_its_names(self):
        # OPNsense holds a name's AAAA answer too: IPv4 and IPv6, both current.
        self.expected = {"tm_jellyfin": {"10.2.0.172", "2001:db8:3:4520:67:b6ff:fed8:83e5"},
                         "nfs_share_media": {"10.0.0.10"}}
        self.mgr._alias_table_addresses = lambda n: (["10.2.0.172", "2001:db8:3:4520:67:b6ff:fed8:83e5"]
                                                     if n == "tm_jellyfin" else ["10.0.0.10"])
        self.assertEqual(self.mgr._wait_for_nfs_tables(self.module, self.rules), [])
        self.mgr._reresolve_alias_tables.assert_not_called()

    def test_table_matches_compares_each_family(self):
        from opnsense_controller.rules_manager import _table_matches
        self.assertTrue(_table_matches(["10.2.0.172", "2001:db8::1"], {"10.2.0.172"}))        # no AAAA here
        self.assertTrue(_table_matches(["10.2.0.172"], {"10.2.0.172", "2001:db8::1"}))        # none on the firewall
        self.assertFalse(_table_matches(["10.2.0.93", "2001:db8::1"], {"10.2.0.172", "2001:db8::1"}))
        self.assertFalse(_table_matches(["10.2.0.172", "2001:db8::2"], {"10.2.0.172", "2001:db8::1"}))

    def test_without_an_expected_address_any_member_will_do(self):
        self.mgr._alias_table_addresses = lambda n: ["10.9.9.9"]
        self.assertEqual(self.mgr._wait_for_nfs_tables(self.module, self.rules), [])
        self.mgr._reresolve_alias_tables.assert_not_called()

    def test_a_module_without_nfs_rules_does_not_wait(self):
        self.mgr._alias_table_addresses = MagicMock()
        self.assertEqual(self.mgr._wait_for_nfs_tables(self.module, self.rules[1:]), [])
        self.mgr._alias_table_addresses.assert_not_called()

    def test_check_mode_does_not_wait(self):
        self.mgr.check_mode = True
        self.mgr._alias_table_addresses = MagicMock()
        self.assertEqual(self.mgr._wait_for_nfs_tables(self.module, self.rules), [])
        self.mgr._alias_table_addresses.assert_not_called()


class TestDropAliasTable(unittest.TestCase):
    """OPNsense keeps a deleted alias's pf table and /var/db/aliastables file, and
    a delete stored without a reload stays in filter_tables.conf, where the
    periodic table update re-creates both. So: delete, reconfigure once, then drop."""

    def setUp(self):
        self.mgr = _make_manager(modules_dir=Path(tempfile.gettempdir()))
        self.mgr._fw = MagicMock()
        self.order = []
        self.mgr.reconfigure_aliases = MagicMock(side_effect=lambda: self.order.append("reconfigure"))
        rm._firewall_ssh.reset_mock()
        rm._firewall_ssh.side_effect = lambda host, script, **kw: self.order.append("drop") or MagicMock(returncode=0, stderr="")

    def tearDown(self):
        rm._firewall_ssh.side_effect = None

    def test_a_removed_alias_takes_its_table_and_file_after_a_reconfigure(self):
        self.assertTrue(self.mgr.remove_alias("nfs_share_media"))
        self.assertEqual(self.order, ["reconfigure", "drop"])
        host, script = rm._firewall_ssh.call_args[0]
        self.assertEqual(host, "example.invalid")
        self.assertIn("<name>nfs_share_media</name>", script)
        self.assertIn("filter_tables.conf", script)
        self.assertIn("pfctl -t nfs_share_media -T kill", script)
        self.assertIn("rm -f /var/db/aliastables/nfs_share_media.*", script)

    def test_several_deletes_share_one_reconfigure(self):
        self.mgr._delete_alias("tm_a")
        self.mgr._delete_alias("nfs_share_b")
        self.assertEqual(self.order, [])
        self.mgr._finish_alias_deletes()
        self.assertEqual(self.order, ["reconfigure", "drop", "drop"])
        self.mgr._finish_alias_deletes()
        self.assertEqual(self.order, ["reconfigure", "drop", "drop"])

    def test_a_failed_delete_leaves_the_table(self):
        self.mgr._fw.client.run_module.side_effect = RuntimeError("api down")
        with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            self.assertFalse(self.mgr.remove_alias("nfs_share_media"))
        self.assertEqual(self.order, [])

    def test_an_ssh_failure_does_not_fail_the_delete(self):
        rm._firewall_ssh.side_effect = OSError("no ssh")
        self.assertTrue(self.mgr.remove_alias("nfs_share_media"))

    def test_a_still_listed_alias_is_reported(self):
        rm._firewall_ssh.side_effect = lambda host, script, **kw: MagicMock(returncode=1, stderr="still listed in filter_tables.conf")
        err = io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(err):
            self.mgr.remove_alias("nfs_share_media")
        self.assertIn("still listed", err.getvalue())

    def test_a_name_that_is_not_an_alias_name_is_never_put_in_a_command(self):
        self.mgr._drop_alias_table("x; rm -rf /")
        rm._firewall_ssh.assert_not_called()

    def test_check_mode_touches_nothing(self):
        self.mgr.check_mode = True
        self.mgr.remove_alias("nfs_share_media")
        self.assertEqual(self.order, [])


class TestExpectedAliasAddresses(unittest.TestCase):
    """What a host alias should hold now: its IPs, and its names as resolved here."""

    def setUp(self):
        self.mgr = _make_manager(modules_dir=Path(tempfile.gettempdir()))
        self.module = MagicMock(aliases={
            "nfs_share_media": {"type": "host", "addresses": ["nfs-media.mgmt.internal"]},
            "nfs_lit": {"type": "host", "addresses": ["10.3.10.50"]},
            "nets": {"type": "network", "addresses": ["10.0.0.0/24"]},
        })
        self.mgr._module_aliases_to_provision = lambda module: {
            "tm_jf": MagicMock(alias_type="host", content=["jf.rossen.internal"]),
            "tm_iot": MagicMock(alias_type="network", content=["10.4.0.0/24"]),
        }

    def _resolve(self, name, *args, **kwargs):
        # getaddrinfo's shape; jf is dual-stack, as a guest on a site with IPv6 is.
        table = {"nfs-media.mgmt.internal": ["10.0.0.10"], "jf.rossen.internal": ["10.2.0.139", "2001:db8::139"]}
        if name not in table:
            raise OSError("no such name")
        return [(None, None, None, "", (a, 0)) for a in table[name]]

    def test_names_resolve_and_literals_stay(self):
        with patch.object(rm.socket, "getaddrinfo", side_effect=self._resolve):
            self.assertEqual(self.mgr._expected_alias_addresses(self.module, "nfs_share_media"), {"10.0.0.10"})
            self.assertEqual(self.mgr._expected_alias_addresses(self.module, "tm_jf"), {"10.2.0.139", "2001:db8::139"})
            self.assertEqual(self.mgr._expected_alias_addresses(self.module, "nfs_lit"), {"10.3.10.50"})

    def test_unknown_when_it_cannot_be_told(self):
        with patch.object(rm.socket, "getaddrinfo", side_effect=self._resolve):
            self.assertIsNone(self.mgr._expected_alias_addresses(self.module, "nets"))
            self.assertIsNone(self.mgr._expected_alias_addresses(self.module, "tm_iot"))
            self.assertIsNone(self.mgr._expected_alias_addresses(self.module, "not_an_alias"))
            self.module.aliases["nfs_share_gone"] = {"type": "host", "addresses": ["nfs-gone.mgmt.internal"]}
            self.assertIsNone(self.mgr._expected_alias_addresses(self.module, "nfs_share_gone"))


class TestReresolveAliasTables(unittest.TestCase):
    """OPNsense re-resolves a host alias only once its table file is gone (measured)."""

    def setUp(self):
        self.mgr = _make_manager(modules_dir=Path(tempfile.gettempdir()))
        rm._firewall_ssh.reset_mock()
        rm._firewall_ssh.side_effect = None

    def test_it_removes_the_files_then_refreshes(self):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.mgr._reresolve_alias_tables(["tm_jf", "nfs_share_media"])
        script = rm._firewall_ssh.call_args[0][1]
        self.assertIn("rm -f /var/db/aliastables/tm_jf.*", script)
        self.assertIn("rm -f /var/db/aliastables/nfs_share_media.*", script)
        self.assertLess(script.index("aliastables/nfs_share_media"), script.index("refresh_aliases"))

    def test_a_name_that_is_not_an_alias_name_is_never_put_in_a_command(self):
        self.mgr._reresolve_alias_tables(["x; reboot"])
        rm._firewall_ssh.assert_not_called()


class TestWarnKeepsJsonClean(unittest.TestCase):
    """--output json sets TAPPAAS_SILENT; a warning then goes to stderr, so a
    shared slot's warning cannot break `list-slots --output json | jq`."""

    def test_warn_goes_to_stderr_when_silent(self):
        from opnsense_controller.log import warn
        out, err = io.StringIO(), io.StringIO()
        with patch.dict(os.environ, {"TAPPAAS_SILENT": "1"}), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            warn("slot 48 is shared by a, b")
        self.assertEqual(out.getvalue(), "")
        self.assertIn("slot 48 is shared", err.getvalue())

    def test_warn_stays_on_stdout_otherwise(self):
        from opnsense_controller.log import warn
        out = io.StringIO()
        with patch.dict(os.environ, {"TAPPAAS_SILENT": "0"}), contextlib.redirect_stdout(out):
            warn("plain")
        self.assertIn("plain", out.getvalue())
