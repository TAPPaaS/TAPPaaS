#!/usr/bin/env python3
"""TAPPaaS Rules Manager — per-module firewall rules from module.json.

Compiles `ports`, `ingress`, `egress`, and `aliases` from a consuming module's
JSON declaration into OPNsense firewall rules and aliases. Operates as a
TAPPaaS-aware orchestrator on top of the lower-level FirewallManager.

Description-based identity makes apply operations idempotent:
    tappaas-module:<vmname>:<direction>:<peer>:<port>[/<protocol>]

When a peer is another module's name (rather than a zone, 'internet', or an
'alias:<name>' reference), the manager creates and references an OPNsense alias
`tm_<peer_vmname>` (OPNsense aliases use underscores; any hyphens in
vmname are normalised). The alias content depends on the module's `aliasType`:

  - "host" (default): a host alias of the peer's FQDN `<vmname>.<zone0>.internal`.
    OPNsense's Unbound resolver looks up the FQDN against dnsmasq, so DHCP-driven
    IP changes flow through transparently without rule rewrites.
  - "network": a network alias of the peer's zone0 subnet CIDR (from zones.json).
    Used for modules that represent multiple devices with no single resolvable
    hostname — IoT device fleets, sets of physical appliances (#241).

Rules reference the alias by name, so the same compiled rule works regardless of
the alias's type.

CLI: rules-manager <subcommand> [--module <name>] ...
"""

from __future__ import annotations

import argparse
import hashlib
import ipaddress
import json
import os
import socket
import subprocess
import sys
import time
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Iterable, Iterator, Literal

from oxl_opnsense_client import Client

from .cli_globals import StrictArgumentParser
from .zone_access import expand_access_all
from .config import Config
from .firewall_manager import (
    FirewallManager,
    FirewallRule,
    FirewallRuleInfo,
    IpProtocol,
    Protocol,
    RuleAction,
    RuleDirection,
)
from .instance import module_source_of
from .satellite_relay import MAIL_OUT_PORTS, held_reason, relaying_satellite
from .log import debug, error, info, warn
from .service_health import _firewall_ssh
from .vlan_manager import VlanManager

# ─────────────────────────────────────────────────────────────────────────────
# Constants
# ─────────────────────────────────────────────────────────────────────────────

DESCRIPTION_PREFIX = "tappaas-module"
# Auto-pinhole rules synthesised from <consumer>.dependsOn + <provider>/services/<svc>/pinhole.json
# (issue #173). Same shape as manual ingress rules but distinct prefix so the
# reconcile/teardown paths can tell them apart from manually-authored entries.
DESCRIPTION_PREFIX_SVCDEP = "tappaas-svcdep"
# All per-module rule prefixes recognised by remove/list/verify scans.
MODULE_RULE_PREFIXES: tuple[str, ...] = (DESCRIPTION_PREFIX, DESCRIPTION_PREFIX_SVCDEP)
MODULE_ALIAS_PREFIX = "tm_"
# A vmname (including any variant suffix) must be under this many characters to
# get a plain `tm_<vmname>` alias; at or above it, the alias is hashed to stay
# within OPNsense's 32-char limit (#300, #316).
MODULE_ALIAS_HASH_THRESHOLD = 28
DEFAULT_DOMAIN_SUFFIX = "internal"

BAND_INGRESS_BASE = 10000
BAND_EGRESS_BASE = 20000
SLOT_SIZE = 100        # rules per module per direction
SLOT_COUNT = 100       # number of distinct slots within a band

DEFAULT_MODULES_DIR = Path("/home/tappaas/config")
DEFAULT_ZONES_FILE = Path("/home/tappaas/TAPPaaS/src/foundation/tappaas-cicd/manager/network-manager/zones.json")
DEFAULT_GLOBAL_ALIASES_FILE = Path(
    "/home/tappaas/TAPPaaS/src/foundation/network/aliases.json"
)
DEFAULT_SEQUENCE_MAP_FILE = Path("/home/tappaas/config/firewall/sequence-map.json")

# What `internet` must not reach (#817): a module's egress to the internet is
# written as "not this alias", so it cannot pass into another zone or a
# special-purpose range ahead of the zone's own blocks. The zones' networks come
# in through zone-manager's alias of them, both families.
NOT_INTERNET_ALIAS = "tappaas_not_internet"
NOT_INTERNET_RANGES = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
                       "100.64.0.0/10", "169.254.0.0/16", "fc00::/7"]
ZONE_NETWORKS_ALIAS = "tappaas_zone_networks"


# ─────────────────────────────────────────────────────────────────────────────
# Dataclasses
# ─────────────────────────────────────────────────────────────────────────────


@dataclass
class ZoneSpec:
    """Minimal zone view used by the rules manager."""

    name: str
    ip_network: str
    bridge: str
    vlan_tag: int
    access_to: list[str]
    pinhole_allowed_from: list[str]
    isolated: bool = False


# The firewall's own module. Its ingress from the internet is the WAN entry to
# Caddy, which terminates on the firewall itself, not in the zone the module is
# recorded in — so the zone's pinhole-allowed-from does not govern it.
FIREWALL_MODULES = frozenset({"network", "firewall"})


@dataclass
class ModuleSpec:
    """Minimal module view used by the rules manager."""

    vmname: str
    zone0: str
    bridge0: str
    ports: list[dict]
    ingress: list[dict]
    egress: list[dict]
    aliases: dict[str, dict]
    firewall_type: str  # "opnsense" | "NONE"
    # OPNsense alias type for tm_<vmname>: "host" (FQDN, default) or
    # "network" (zone0 subnet, for multi-device modules with no single FQDN — #241).
    alias_type: str = "host"
    # `dependsOn`, `integratesWith`, `environment` and `location` are needed by
    # the auto-pinhole pass (issues #173, #632). `location` is the absolute path
    # of the module directory in the source tree (set by copy-update-json.sh);
    # auto-pinhole reads <provider.location>/services/<service>/pinhole.json for
    # each declared coordinate.
    #
    # BOTH relationship lists are walked (#632). `integratesWith` is the OPTIONAL
    # counterpart of `dependsOn` and carries the same `module:service` shape; the
    # difference is lifecycle (a missing provider is skipped, not an error), not
    # reachability. Walking only the hard list meant a cross-zone optional
    # integration got no path — and where the module had previously declared the
    # coordinate as a hard dependency, the rule already in OPNsense became one
    # nothing declared, which the next `reconcile --apply` pruned.
    depends_on: list[str] = field(default_factory=list)
    integrates_with: list[str] = field(default_factory=list)
    environment: str = ""
    location: str = ""
    # A machine instance (ADR-026) is reached at its own recorded `address`, not
    # at <name>.<zone0>.internal — the satellite and a registered NAS have no
    # such name. Empty for a guest.
    address: str = ""
    # The gateway of the satellite tunnel that carries this module's mail
    # (mail-relay, ADR-010 §8.4.11): its egress to the internet on TCP 25 is
    # policy-routed there. Empty when no satellite relays it.
    relay_gateway: str = ""
    # Why its outbound SMTP is held — relayed (natVia satellite, or named by a
    # satellite), but no satellite carries it: no TCP 25 egress rule at all,
    # rather than one out of the WAN. Empty when not held.
    relay_held: str = ""
    # Its stack and source (ADR-007b): the foundation peer's exception below
    # is for an official foundation module alone.
    stack: str = ""
    source: str = ""


# The foundation peer (ADR-054 D14): the one path from an Environment's zone into
# mgmt that the zone policy does not otherwise allow. An Environment's
# env-control (the official foundation module) reaches the site console's peer
# listener on the mothership, which admits only its client certificate. Nothing
# else is let in: no other destination, no other port, no other module, and
# mgmt's pinhole-allowed-from stays as it is.
FOUNDATION_PEER = "tappaas-cicd"
FOUNDATION_PEER_PORTS = ["9443"]


def is_foundation_peer_egress(module: "ModuleSpec", peer: str, entry: dict) -> bool:
    """An env-control instance's egress to the foundation peer, exactly."""
    ports = [str(p) for p in entry.get("ports", [])]
    return (
        peer == FOUNDATION_PEER
        and ports == FOUNDATION_PEER_PORTS
        and module.stack == "foundation"
        and module.source in ("", "official")
        and Path(module.location).name == "env-control"
    )


@dataclass
class AliasTarget:
    """The OPNsense alias to provision for a tm_<name> reference.

    `alias_type` is "host" (content = the module FQDN) or "network" (content =
    the module's zone0 subnet CIDR). Rules reference the alias by name, so the
    same rule works regardless of which target the alias resolves to (#241).
    """

    alias_type: str
    content: list[str]
    description: str


@dataclass
class ModuleFirewallRule:
    """A single compiled rule, before delegation to FirewallManager."""

    module_name: str
    direction: Literal["ingress", "egress"]
    peer: str                              # zone | 'internet' | module | 'alias:<n>'
    port: int | str
    protocol: str
    description: str                       # canonical, used as upsert key
    rule_description: str                  # human-readable, recorded in OPNsense
    sequence: int
    source_net: str                        # CIDR | alias-name | 'any'
    destination_net: str                   # CIDR | alias-name | 'any'
    interface: str | list[str]             # OPNsense interface identifier(s)
    destination_invert: bool = False       # `to: internet`: not the site's own networks
    gateway: str | None = None             # policy route (mail-relay: the satellite tunnel)
    ip_protocol: str | None = None         # pins the family; None = derived from the nets


class InterfaceLookupError(Exception):
    """A rule's interface cannot be determined; writing it elsewhere would be silent (#819)."""


@dataclass
class ValidationError:
    """A compile-time validation failure."""

    module: str
    path: str
    message: str

    def __str__(self) -> str:
        return f"{self.module}: {self.path}: {self.message}"


@dataclass
class ApplyResult:
    """Outcome of add_rules / reconcile."""

    module: str
    applied: int = 0
    deleted: int = 0
    aliases_created: int = 0
    errors: list[ValidationError] = field(default_factory=list)


@dataclass
class RemoveResult:
    """Outcome of remove_rules."""

    module: str
    deleted: int = 0
    aliases_removed: int = 0


@dataclass
class PinholeExpectation:
    """What the auto-pinhole predicate expects for one consumer (#689).

    `rules` holds canonical rule descriptions — the exact strings the compile
    pass would write, ports and protocol included, so a caller never has to
    rebuild one. An empty `rules` with a non-empty `skipped` is a POSITIVE
    answer: no pinhole is due, and each entry says why.
    """

    consumer: str
    rules: list[str] = field(default_factory=list)
    skipped: list[tuple[str, str]] = field(default_factory=list)


@dataclass
class VerifyResult:
    """Outcome of verify_rules."""

    module: str
    desired: int = 0
    present: int = 0
    missing: list[str] = field(default_factory=list)
    extra: list[str] = field(default_factory=list)
    # Aliases a compiled rule matches on whose pf table has no members (#542):
    # the rule is present and correctly ordered, yet the traffic it permits is
    # silently dropped. A non-empty list makes verify fail.
    empty_tables: list[str] = field(default_factory=list)

    @property
    def ok(self) -> bool:
        return not self.missing and not self.extra and not self.empty_tables


# ─────────────────────────────────────────────────────────────────────────────
# Helpers
# ─────────────────────────────────────────────────────────────────────────────


def stable_hash_index(name: str, count: int = SLOT_COUNT) -> int:
    """Return a deterministic 0..count-1 index for `name`."""
    digest = hashlib.sha256(name.encode("utf-8")).digest()
    return int.from_bytes(digest[:8], "big") % count



def _table_matches(have: list[str], expected: set[str]) -> bool:
    """Does a host alias's pf table hold what its names resolve to now?

    Per family: the IPv4 members must be the expected ones; the IPv6 members
    only when both sides have some — a firewall that resolves no AAAA, or a
    resolver here that returns none, is not a stale table.
    """
    def fam(addrs, v):
        out = set()
        for a in addrs:
            try:
                ip = ipaddress.ip_address(str(a).split("%")[0])
            except ValueError:
                continue
            if ip.version == v:
                out.add(str(ip))
        return out
    if fam(have, 4) != fam(expected, 4):
        return False
    h6, e6 = fam(have, 6), fam(expected, 6)
    return not (h6 and e6) or h6 == e6

def _normalize_protocol(value: str | None) -> str:
    if not value:
        return Protocol.TCP.value
    upper = value.upper()
    if upper in {"TCP", "UDP", "ICMP"}:
        return upper
    if upper in {"TCP/UDP", "TCP-UDP", "BOTH"}:
        return Protocol.TCP_UDP.value
    if upper in {"ICMPV6", "IPV6-ICMP", "ICMP6"}:
        return Protocol.ICMPV6.value
    return upper


def _net_names(net: str | None) -> set[str]:
    """The names a rule's source or destination holds: a comma list, possibly negated.

    Matched whole, so alias `tm_foo` is not "referenced" by a rule using `tm_foobar`.
    """
    return {part.strip().lstrip("!") for part in (net or "").split(",") if part.strip()}


def _is_public(net: ipaddress.IPv4Network | ipaddress.IPv6Network) -> bool:
    """True for an address range on the public internet — not private, link-local,
    reserved, or carrier-grade NAT (which `ipaddress` does not count as private)."""
    if net.is_private or net.is_link_local or net.is_reserved or net.is_multicast:
        return False
    return not (net.version == 4 and net.overlaps(ipaddress.ip_network("100.64.0.0/10")))


def _rule_family(protocol: str, *nets: str) -> IpProtocol:
    """The address family a module rule can match.

    Interface networks, aliases and `any` hold either family, so the rule
    covers both — unless a literal address pins it, or the protocol does (ICMP
    is IPv4's, ICMPv6 IPv6's). OPNsense refuses a both-family rule with a
    literal address of one family.
    """
    if protocol == Protocol.ICMP.value:
        return IpProtocol.IPV4
    if protocol == Protocol.ICMPV6.value:
        return IpProtocol.IPV6
    for net in nets:
        try:
            version = ipaddress.ip_network(str(net).lstrip("!"), strict=False).version
        except ValueError:
            continue
        return IpProtocol.IPV4 if version == 4 else IpProtocol.IPV6
    return IpProtocol.BOTH


def _port_to_str(value: int | str) -> str:
    return str(value).replace(":", "-")


def _canonical_description(
    module: str, direction: str, peer: str, port: int | str, protocol: str
) -> str:
    proto = protocol.upper()
    base = f"{DESCRIPTION_PREFIX}:{module}:{direction}:{peer}:{port}"
    if proto and proto != Protocol.TCP.value:
        base += f"/{proto}"
    return base


def _canonical_description_svcdep(
    consumer: str, service: str, provider: str, port: int | str, protocol: str
) -> str:
    """Canonical description for an auto-pinhole rule (issue #173).

    Format: ``tappaas-svcdep:<consumer>:<service>:<provider>:<port>[/<proto>]``

    The owner-module (position 1, the part `_extract_module` returns) is the
    *consumer* — auto-pinholes are created when a consumer's install runs and
    removed when the consumer is deleted, regardless of provider state.
    """
    proto = protocol.upper()
    base = f"{DESCRIPTION_PREFIX_SVCDEP}:{consumer}:{service}:{provider}:{port}"
    if proto and proto != Protocol.TCP.value:
        base += f"/{proto}"
    return base


def resolve_provider_module(
    modules_dir: Path, provider: str, environment: str = ""
) -> str:
    """The deployed config name for a provider, as the installer resolves it.

    Mirrors ``resolve_provider_module`` in common-install-routines.sh and
    ``resolveProviderModule`` in module-manager: an environment's own copy wins,
    then the shared one, then the network<->firewall legacy counterpart.

    The auto-pinhole pass used to look the provider up by its BARE name and
    treat a miss as "install-module.sh already rejected this upstream". That
    assumption does not hold for an environment-deployed provider: the installer
    resolved `<provider>-<env>.json` and passed, this looked for
    `<provider>.json`, found nothing, and silently emitted no rule — a HARD
    cross-zone dependency with no path and no diagnostic (#632).
    """
    if environment and (modules_dir / f"{provider}-{environment}.json").is_file():
        return f"{provider}-{environment}"
    if (modules_dir / f"{provider}.json").is_file():
        return provider
    alias = {"network": "firewall", "firewall": "network"}.get(provider, "")
    if alias and (modules_dir / f"{alias}.json").is_file():
        return alias
    return provider_instance_of(modules_dir, provider) or provider


def provider_instance_of(modules_dir: Path, module: str) -> str:
    """The first deployed instance (by name) of a module with no config of its own name.

    A module whose instances are named after something else (pvehost:
    tappaas1..3, ADR-026 D6) is reached through any instance: its services are
    the module's (ADR-029 D2). Never an instance named ``<module>-<env>``: an
    environment's own copy must not answer for the shared name (#438). Mirrors
    ``_provider_instance_of`` in common-install-routines.sh and
    ``providerInstanceOf`` in module-manager.
    """
    for f in sorted(modules_dir.glob("*.json")):
        if f.name.startswith(f"{module}-"):
            continue
        try:
            raw = json.loads(f.read_text())
        except (OSError, ValueError):
            continue
        if not isinstance(raw, dict):
            continue
        src = module_source_of(raw)
        if src and src.rstrip("/").rsplit("/", 1)[-1] == module:
            return f.stem
    return ""


def _parse_dependency(dep: str) -> tuple[str, str] | None:
    """Parse a ``"<module>:<service>"`` dependsOn entry; return (module, service) or None."""
    if not dep or ":" not in dep:
        return None
    parts = dep.split(":", 1)
    provider, service = parts[0].strip(), parts[1].strip()
    if not provider or not service:
        return None
    return provider, service


def load_pinhole(provider_location: str, service: str) -> dict | None:
    """Load <provider.location>/services/<service>/pinhole.json (issue #173).

    Returns the parsed file, or ``None`` when it is absent (the normal case for
    services that expose no network ports, e.g. ``cluster:vm``).
    """
    if not provider_location:
        return None
    path = Path(provider_location) / "services" / service / "pinhole.json"
    if not path.is_file():
        return None
    with open(path) as f:
        return json.load(f)


def load_pinhole_ports(provider_location: str, service: str) -> list[dict] | None:
    """The port specs (``{port, protocol, description}``) of a pinhole.json, or
    ``None`` when there is none."""
    data = load_pinhole(provider_location, service)
    if data is None:
        return None
    ports = data.get("ports", []) or []
    if not isinstance(ports, list):
        return None
    return ports


def pinhole_from_any_zone(provider_location: str, service: str) -> bool:
    """True when a FOUNDATION provider's pinhole.json says ``"fromZones": "any"``
    (#770): the one exception to the provider zone's ``pinhole-allowed-from``.

    It exists for platform sinks every module feeds — logging:logs, a push-only
    port into mgmt, which no zone may otherwise pinhole into. The path is still
    per consumer VM and only to the ports the file names. Honoured for foundation
    providers alone: a community module cannot widen the zone policy by shipping
    a file.
    """
    data = load_pinhole(provider_location, service)
    if not data or data.get("fromZones") != "any":
        return False
    return "foundation" in Path(provider_location).parts


def _module_alias_name(peer_vmname: str) -> str:
    """Generate an OPNsense-safe host alias name for a TAPPaaS module.

    OPNsense aliases must match `^[a-zA-Z_][a-zA-Z0-9_]{0,31}$` — alphanumerics
    and underscores, max 32 chars. We use a short ``tm_`` prefix and sanitise the
    vmname (non-alphanumeric -> underscore). A vmname (including any variant
    suffix) under MODULE_ALIAS_HASH_THRESHOLD chars gets the plain
    ``tm_<sanitised>`` alias. At/above the threshold we keep a readable prefix and
    append a short deterministic hash of the *full* vmname — staying within 32
    chars AND avoiding collisions between two long names sharing a prefix
    (ADR-005 / #316; supersedes the truncation/reject behaviour of #300).
    """
    sanitised = "".join(c if c.isalnum() else "_" for c in peer_vmname)
    if len(peer_vmname) < MODULE_ALIAS_HASH_THRESHOLD:
        return f"{MODULE_ALIAS_PREFIX}{sanitised}"
    # Hashed: <prefix><sanitised[:keep]>_<6-hex-hash>  == at most 32 chars.
    digest = hashlib.sha1(peer_vmname.encode()).hexdigest()[:6]
    keep = 32 - len(MODULE_ALIAS_PREFIX) - 1 - len(digest)
    return f"{MODULE_ALIAS_PREFIX}{sanitised[:keep]}_{digest}"


# ─────────────────────────────────────────────────────────────────────────────
# Loaders
# ─────────────────────────────────────────────────────────────────────────────


def load_zones(path: Path) -> dict[str, ZoneSpec]:
    """Load zones.json into a name→ZoneSpec map."""
    with open(path) as f:
        data = expand_access_all(json.load(f))   # the `all` sentinel (#375)
    result: dict[str, ZoneSpec] = {}
    for name, entry in data.items():
        # Keys beginning with '_' (e.g. _README) are documentation, not zones.
        if name.startswith("_") or not isinstance(entry, dict):
            continue
        result[name] = ZoneSpec(
            name=name,
            ip_network=entry.get("ip", ""),
            bridge=entry.get("bridge", "lan"),
            vlan_tag=int(entry.get("vlantag", 0) or 0),
            access_to=entry.get("access-to", []) or [],
            pinhole_allowed_from=entry.get("pinhole-allowed-from", []) or [],
            isolated=bool(entry.get("isolated", False)),
        )
    return result


def load_module(modules_dir: Path, name: str) -> ModuleSpec:
    """Load <name>.json from the modules config directory."""
    path = modules_dir / f"{name}.json"
    if not path.is_file():
        raise FileNotFoundError(f"module config not found: {path}")
    with open(path) as f:
        data = json.load(f)
    # Pattern A (#207) nests rules fields under config."network:rules"
    # (legacy: config."firewall:rules" — ADR-007 P8 module rename, back-compat).
    # Fall back to nested form when the top-level key is absent or empty.
    _cfg = data.get("config", {})
    fr = _cfg.get("network:rules") or _cfg.get("firewall:rules", {})
    # The NFS servers this module mounts from need a path too (ADR-029 D5 layer
    # 2). They are derived from its storage:nfs mounts, never authored twice, and
    # join the declared egress so alias provisioning, verify, prune and removal
    # treat them like any other rule the module owns.
    nfs_egress, nfs_aliases = nfs_derived_egress(modules_dir, data, name)
    return ModuleSpec(
        vmname=data.get("vmname", name),
        zone0=data.get("zone0", ""),
        bridge0=data.get("bridge0", "lan"),
        ports=data.get("ports") or fr.get("ports") or [],
        ingress=data.get("ingress") or fr.get("ingress") or [],
        egress=list(data.get("egress") or fr.get("egress") or []) + nfs_egress,
        aliases={**(data.get("aliases") or fr.get("aliases") or {}), **nfs_aliases},
        # Read nested-first-then-top-level like their neighbours above (#704).
        # Both fields moved to network:rules, so the converter now nests them
        # under config."network:rules" — and a top-level-only read would have
        # silently fallen back to the defaults: firewallType NONE becoming
        # "opnsense" makes the controller program a firewall it was told not to
        # touch, and aliasType "network" becoming "host" empties the alias table
        # so every rule referencing it matches nothing (#542, #660).
        firewall_type=data.get("firewallType") or fr.get("firewallType") or "opnsense",
        alias_type=data.get("aliasType") or fr.get("aliasType") or "host",
        depends_on=data.get("dependsOn", []) or [],
        integrates_with=data.get("integratesWith", []) or [],
        environment=data.get("environment", "") or "",
        # moduleSource, or the pre-#609 location: reading only the old name made
        # every provider path empty after migration 0006, so no auto-pinhole
        # compiled and the prune deleted the live ones (#682).
        location=module_source_of(data),
        address=data.get("address", "") if data.get("kind") == "machine" else "",
        relay_gateway=_relay_gateway(modules_dir, name),
        relay_held=held_reason(modules_dir, name, data),
        stack=data.get("stack", "") or "",
        source=data.get("source", "") or "",
    )


def _relay_gateway(modules_dir: Path, name: str) -> str:
    """The gateway of the satellite tunnel relaying `name`'s mail, or ""."""
    relay = relaying_satellite(modules_dir, name)
    return relay.gateway if relay else ""


def _is_mail_out(peer: str, port: int | str, protocol: str) -> bool:
    """An egress the relaying satellite carries: to the internet, TCP 25."""
    if peer != "internet" or protocol not in ("TCP", "TCP/UDP"):
        return False
    try:
        return int(str(port)) in MAIL_OUT_PORTS
    except ValueError:
        return False


NFS_COORDINATE = "storage:nfs"
NFS_ALIAS_DOMAIN = "mgmt.internal"


def _nfs_alias_name(host: str) -> str:
    """A module-local host alias name: [A-Za-z0-9_], at most 32 characters (OPNsense)."""
    safe = "".join(c if c.isalnum() else "_" for c in host)
    name = f"nfs_{safe}"
    if len(name) > 32:
        name = f"nfs_{safe[:19]}_{hashlib.sha1(host.encode()).hexdigest()[:8]}"
    return name


def _nfs_share_server(modules_dir: Path, share: str) -> tuple[dict, dict] | None:
    """The server instance carrying ``share``, and the share's declaration.

    Shares are declared once, in ``config/shares.json`` ``nfs.shares`` (ADR-029 v0.9
    D4, D18). None when the share is not declared (a pending mount, D11) or its
    server has no config.
    """
    try:
        doc = json.loads((modules_dir / "shares.json").read_text())
    except (OSError, ValueError):
        return None
    decl = ((doc.get("nfs") or {}).get("shares") or {}).get(share) if isinstance(doc, dict) else None
    if not isinstance(decl, dict) or not decl.get("server"):
        return None
    try:
        server = json.loads((modules_dir / f"{decl['server']}.json").read_text())
    except (OSError, ValueError):
        return None
    return (server, decl) if isinstance(server, dict) else None


def nfs_derived_egress(modules_dir: Path, data: dict, instance: str = "") -> tuple[list[dict], dict[str, dict]]:
    """The egress a consumer's storage:nfs mounts need (ADR-029 v0.9 D5 layer 2).

    One entry per share the module mounts, host to host:
      * a named share → a module-local host alias holding the share alias
        ``nfs-<share>.mgmt.internal`` (D2b), tcp/2049 — so a share that moves to
        another server keeps its rule; NFSv3 on a registered, unmanaged server
        adds rpcbind (111) and its pinned v3Ports, tcp and udp (D2a);
      * an unmodelled server (``<host>:/<path>``) → a module-local host alias of
        that host, tcp/2049.
    None for a pending mount (no server declares the share), a share that does not
    grant the consumer (refused elsewhere), or a server in the consumer's own zone
    (that traffic never crosses the firewall).
    """
    deps = list(data.get("dependsOn") or []) + list(data.get("integratesWith") or [])
    if NFS_COORDINATE not in deps:
        return [], {}
    mounts = ((data.get("config") or {}).get(NFS_COORDINATE) or {}).get("mounts") or []
    zone = data.get("zone0", "")
    consumer = instance or data.get("vmname", "")
    seen: dict[tuple[str, str], dict] = {}
    aliases: dict[str, dict] = {}
    for m in mounts:
        share = m.get("share", "") if isinstance(m, dict) else ""
        if not share:
            continue
        if ":" in share:
            host, _, path = share.partition(":")
            if not host or not path.startswith("/"):
                continue
            alias = _nfs_alias_name(host)
            aliases[alias] = {
                "type": "host",
                "addresses": [host],
                "description": f"storage:nfs server {host} (unmodelled, ADR-029 D2)",
            }
            label, ports, proto = host, [2049], "TCP"
        else:
            found = _nfs_share_server(modules_dir, share)
            if found is None:
                continue
            server, export = found
            if server.get("zone0", "") == zone:
                continue
            grants = export.get("grants") or {}
            if consumer and not (isinstance(grants, dict) and consumer in grants):
                continue
            fqdn = f"nfs-{share}.{NFS_ALIAS_DOMAIN}"
            alias = _nfs_alias_name(f"share_{share}")
            aliases[alias] = {
                "type": "host",
                "addresses": [fqdn],
                "description": f"storage:nfs share {share} — follows its server (ADR-029 D2b)",
            }
            label, ports, proto = f"share {share}", [2049], "TCP"
            if server.get("management") == "unmanaged" and str(export.get("version", "4.2")) == "3":
                v3 = export.get("v3Ports") or {}
                ports = [111, 2049] + [v3[k] for k in ("mountd", "nlockmgr", "statd") if k in v3]
                proto = "TCP/UDP"
        key = (alias, proto)
        entry = seen.setdefault(key, {
            "to": f"alias:{alias}",
            "ports": [],
            "protocol": proto,
            "description": f"storage:nfs to {label} (ADR-029)",
            # Derived by the platform from a granted mount, not authored: the
            # share's grant is its policy, so the zone check on alias: peers
            # does not apply (#818).
            "derived": NFS_COORDINATE,
        })
        for p in ports:
            if p not in entry["ports"]:
                entry["ports"].append(p)
    return list(seen.values()), aliases



def _selected_list(v) -> list[str]:
    """An OPNsense alias field as its values: {key: {selected}} or "a\nb"."""
    if isinstance(v, dict):
        return [k for k, o in v.items() if k and isinstance(o, dict) and str(o.get("selected")) == "1"]
    return [x for x in str(v or "").replace(",", "\n").split("\n") if x.strip()]


def _selected_one(v) -> str:
    vals = _selected_list(v)
    return vals[0] if vals else ""


def _alias_matches(current: dict, item: dict) -> bool:
    """Does a stored URL-table alias hold what TAPPaaS would write?"""
    try:
        freq_ok = float(current.get("updatefreq") or 0) == float(item["updatefreq"])
    except (TypeError, ValueError):
        freq_ok = False
    return (str(current.get("enabled", "")) == "1"
            and _selected_one(current.get("type")) == item["type"]
            and _selected_list(current.get("content")) == [item["content"]]
            and freq_ok)


def _rule_differs(have: "FirewallRuleInfo | None", want: FirewallRule) -> bool:
    """Is the stored rule missing or different from what TAPPaaS would write?"""
    if have is None:
        return True
    want_if = want.interface if isinstance(want.interface, list) else [want.interface]
    have_if = sorted(x for x in str(have.interface or "").split(",") if x)
    return (not have.enabled or have.action != want.action.value
            or have_if != sorted(want_if)
            or have.source_net != want.source_net or have.destination_net != want.destination_net
            or have.sequence != want.sequence or have.ip_protocol != want.ip_protocol.value)

def load_global_aliases(path: Path | None) -> dict[str, dict]:
    """Load firewall/aliases.json; returns {} if file missing."""
    if path is None or not path.is_file():
        return {}
    with open(path) as f:
        data = json.load(f)
    return {k: v for k, v in data.items() if isinstance(v, dict) and "type" in v}


def discover_modules(modules_dir: Path) -> list[str]:
    """Yield module names from <modules_dir>/*.json (excluding non-module configs)."""
    skip = {"configuration", "firewall", "zones", "aliases", "sequence-map"}
    return sorted(
        p.stem for p in modules_dir.glob("*.json") if p.stem not in skip
    )


# ─────────────────────────────────────────────────────────────────────────────
# RulesManager
# ─────────────────────────────────────────────────────────────────────────────


class RulesManager:
    """Orchestrate per-module firewall rules from module.json declarations."""

    def __init__(
        self,
        config: Config,
        zones: dict[str, ZoneSpec],
        modules_dir: Path = DEFAULT_MODULES_DIR,
        global_aliases: dict[str, dict] | None = None,
        sequence_map_file: Path | None = DEFAULT_SEQUENCE_MAP_FILE,
        check_mode: bool = False,
        firewall_type: str = "opnsense",
    ):
        self.config = config
        self.zones = zones
        self.modules_dir = modules_dir
        self.global_aliases = global_aliases or {}
        self.sequence_map_file = sequence_map_file
        self.check_mode = check_mode
        self.firewall_type = firewall_type.upper() if firewall_type else "OPNSENSE"
        self._fw: FirewallManager | None = None
        self._client: Client | None = None
        # Aliases deleted in this operation, whose pf tables are dropped once the
        # alias set is reconfigured (see _finish_alias_deletes).
        self._deleted_aliases: list[str] = []
        # Cache: peer-module spec lookup for alias targets (avoids re-reading JSON)
        self._peer_module_cache: dict[str, ModuleSpec | None] = {}
        # Cache: VLAN-tag → OPNsense interface identifier (lazy-loaded at first use)
        self._vlan_iface_cache: dict[int, str] | None = None
        self._vlan_map_error = ""
        # Rules the last compile left out because a zone edge already passes
        # them (#256): {"rule", "from", "to"} each, recorded in the sequence map
        # so a zone change can bring them back (recheck_covered).
        self._covered: list[dict] = []

    @property
    def is_none_mode(self) -> bool:
        """True when firewallType is NONE — no OPNsense connection is used."""
        return self.firewall_type == "NONE"

    # ── Connection management ────────────────────────────────────────────

    def connect(self) -> "RulesManager":
        if self.is_none_mode:
            return self
        self._fw = FirewallManager(self.config).connect()
        self._client = self._fw.client
        return self

    def disconnect(self) -> None:
        if self._fw:
            self._fw.disconnect()
        self._fw = None
        self._client = None

    def __enter__(self) -> "RulesManager":
        return self.connect()

    def __exit__(self, exc_type, exc_val, exc_tb) -> None:
        self.disconnect()

    @property
    def fw(self) -> FirewallManager:
        if not self._fw:
            raise RuntimeError("Not connected. Use connect() or context manager.")
        return self._fw

    # ── Public verbs (CLI-aligned) ───────────────────────────────────────

    def add_rules(self, module_name: str) -> ApplyResult:
        """Compile and apply rules for a single module."""
        return self._apply(module_name, prune=False)

    def reconcile(self, module_name: str) -> ApplyResult:
        """Compile, apply, and delete orphan rules for a single module."""
        return self._apply(module_name, prune=True)

    def remove_rules(self, module_name: str) -> RemoveResult:
        """Remove every rule and module-local alias owned by `module_name`."""
        module = load_module(self.modules_dir, module_name)
        result = RemoveResult(module=module.vmname)

        if self.is_none_mode:
            info(f"firewallType=NONE for {module.vmname}: nothing to remove on firewall")
            return result

        # Pick up both manual rules (tappaas-module:...) and auto-pinholes
        # (tappaas-svcdep:...) owned by this module.
        existing = self._list_owned_rules(module.vmname)
        if self.check_mode:
            info(f"[check] would delete {len(existing)} rule(s) for {module.vmname}")
            return result

        owned_prefixes = tuple(
            f"{p}:{module.vmname}:" for p in MODULE_RULE_PREFIXES
        )
        revision = self.fw.create_savepoint()
        deleted_descs: list[str] = []
        try:
            for rule in existing:
                if rule.description.startswith(owned_prefixes):
                    self.fw.delete_rule_by_uuid(rule.uuid, apply=False)
                    result.deleted += 1
                    deleted_descs.append(rule.description)
            if result.deleted:
                self.fw.apply_changes()
        except Exception:
            self._revert(revision)
            raise

        # Remove module-local aliases (created in OPNsense by this module's rules).
        for alias_name in module.aliases.keys():
            if self._delete_alias(alias_name):
                result.aliases_removed += 1
        # …and a derived NFS alias the current config no longer names (ADR-029).
        result.aliases_removed += self._drop_derived_aliases(
            module.vmname, deleted_descs, keep=set(module.aliases))

        # Remove the FQDN alias for this module if no other module's rules still
        # reference it (refcount via description-prefix scan).
        own_alias = _module_alias_name(module.vmname)
        if self._alias_is_orphan(own_alias, exclude_module=module.vmname):
            if self._delete_alias(own_alias):
                result.aliases_removed += 1

        # Also drop any peer-module aliases this module's rules created if no
        # remaining module references them.
        for peer_alias in self._peer_module_aliases_for(module):
            if self._alias_is_orphan(peer_alias, exclude_module=module.vmname):
                if self._delete_alias(peer_alias):
                    result.aliases_removed += 1

        self._finish_alias_deletes()
        self._forget_in_sequence_map(module.vmname)
        return result

    def list_rules(
        self, module_name: str | None = None, orphans: bool = False
    ) -> list[FirewallRuleInfo]:
        """List rules currently in OPNsense, optionally filtered.

        Covers both manual rules (``tappaas-module:``) and auto-pinholes
        (``tappaas-svcdep:``).
        """
        if module_name:
            return self._list_owned_rules(module_name)
        rules: list[FirewallRuleInfo] = []
        seen: set[str] = set()
        for prefix in MODULE_RULE_PREFIXES:
            for r in self.fw.list_rules(search_pattern=f"{prefix}:"):
                key = getattr(r, "uuid", None) or r.description
                if key in seen:
                    continue
                seen.add(key)
                rules.append(r)
        if not orphans:
            return rules
        known = set(discover_modules(self.modules_dir))
        return [r for r in rules if _extract_module(r.description) not in known]

    def _list_owned_rules(self, module_name: str) -> list[FirewallRuleInfo]:
        """Return every rule (manual + auto-pinhole) owned by ``module_name``."""
        rules: list[FirewallRuleInfo] = []
        seen: set[str] = set()
        for prefix in MODULE_RULE_PREFIXES:
            for r in self.fw.list_rules(
                search_pattern=f"{prefix}:{module_name}:"
            ):
                key = getattr(r, "uuid", None) or r.description
                if key in seen:
                    continue
                seen.add(key)
                rules.append(r)
        return rules

    def verify_rules(self, module_name: str, deep: bool = False) -> VerifyResult:
        """Verify that desired rules exist in OPNsense."""
        module = load_module(self.modules_dir, module_name)
        result = VerifyResult(module=module.vmname)
        if self.is_none_mode:
            info(f"firewallType=NONE for {module.vmname}: skipping verify")
            return result

        desired, errors = self._compile(module)
        if errors:
            for e in errors:
                error(str(e))
            return result

        result.desired = len(desired)
        desired_descs = {r.description for r in desired}
        existing = self._list_owned_rules(module.vmname)
        # Strip the " | <freetext>" suffix _to_firewall_rule stored, so a live
        # rule matches its compiled canonical description (#246).
        existing_descs = {_canonical_part(r.description) for r in existing}

        result.present = len(existing_descs & desired_descs)
        result.missing = sorted(desired_descs - existing_descs)
        result.extra = sorted(existing_descs - desired_descs)

        # #542 (verification half): a rule can be present and correctly ordered
        # while the pf table its alias matches on is empty — an FQDN that never
        # resolved, or an alias that was stored but never reconfigured into pf.
        # Every presence check above still passes, so the dead path reports
        # green. Read each referenced alias table and fail, naming it, when one
        # a rule depends on has no members.
        for alias_name in self._referenced_alias_names(module, desired):
            addresses = self._alias_table_addresses(alias_name)
            if addresses is not None and not addresses:
                result.empty_tables.append(alias_name)
        result.empty_tables.sort()

        if deep:
            debug("--deep connectivity probing is not yet implemented")
        return result

    def _referenced_alias_names(
        self, module: ModuleSpec, desired: list[ModuleFirewallRule]
    ) -> list[str]:
        """Alias names a compiled rule matches on (source or destination).

        A rule's ``source_net``/``destination_net`` is ``any``, a CIDR, or an
        alias name. Keep only the values that are known aliases — the module's
        own and peer FQDN aliases (``tm_*``), module-local aliases, and
        referenced globals — since those are the ones backed by a pf table that
        can come up empty. CIDRs and ``any`` are literals in the rule and need
        no table.
        """
        universe: set[str] = set(self._module_aliases_to_provision(module))
        universe.update(module.aliases)
        universe.update(self._referenced_global_aliases(module))
        referenced: set[str] = set()
        for r in desired:
            for net in (r.source_net, r.destination_net):
                if net in universe:
                    referenced.add(net)
        return sorted(referenced)

    def detect_overlaps(self, module_name: str | None = None):
        """Overlap analysis of the TAPPaaS rules on the firewall (#160).

        Read-only. Names in the rules are resolved to what the firewall holds
        now: an interface's networks (`optN`) and addresses (`optNip`), and each
        alias's live table. With `module_name`, only findings that involve one of
        that module's rules are kept. Returns a `rule_overlap.Report`.
        """
        from .dual_stack import read_interfaces
        from . import rule_overlap

        ifaces = {i.identifier: i for i in read_interfaces(self.fw.client)}
        cache: dict[str, list[str] | None] = {}

        def resolve(name: str) -> list[str] | None:
            if name in cache:
                return cache[name]
            base, is_ip = (name[:-2], True) if name.endswith("ip") and name[:-2] in ifaces else (name, False)
            nets: list[str] | None
            if name == "(self)":
                # Every address the firewall holds: what pf's (self) matches.
                nets = [str(a.ip) for i in ifaces.values()
                        for a in ([i.v4] if i.v4 is not None else []) + list(i.v6)]
            elif base in ifaces:
                i = ifaces[base]
                addrs = ([i.v4] if i.v4 is not None else []) + list(i.v6)
                nets = [str(a.ip) if is_ip else str(a.network) for a in addrs]
            else:
                table = self._alias_table_addresses(name)
                nets = None if table is None else [a for a in table if a]
            cache[name] = nets
            return nets

        def managed(desc: str) -> bool:
            return desc.startswith(("tappaas-", "Zone "))

        rep = rule_overlap.report(self.fw.list_rules(), resolve, managed)
        if module_name:
            own = (f"tappaas-module:{module_name}:", f"tappaas-svcdep:{module_name}:")
            rep.findings = [f for f in rep.findings
                            if f.rule.description.startswith(own) or f.by.description.startswith(own)]
        return rep

    def _alias_table_addresses(self, alias_name: str) -> list[str] | None:
        """Return the live pf-table entries for ``alias_name``.

        Reads ``/api/firewall/alias_util/list/<alias>``. A populated host alias
        returns its resolved addresses; an alias whose FQDN did not resolve, or
        that was stored but never reconfigured into pf, returns an empty list —
        the silent-drop condition of #542. Returns ``None`` when the table
        cannot be read (not connected, or the API call failed) so the caller
        degrades to "unknown" rather than a false empty.
        """
        if self._fw is None:
            return None
        try:
            result = self.fw.client.run_module(
                "raw",
                params={
                    "module": "firewall",
                    "controller": "alias_util",
                    "command": f"list/{alias_name}",
                    "action": "get",
                },
            )
        except Exception as exc:  # network/API error — treat as unknown
            debug(f"could not read pf table for alias '{alias_name}': {exc}")
            return None
        rows = result.get("result", {}).get("response", {}).get("rows", [])
        if not isinstance(rows, list):
            return None
        return [row.get("ip", "") for row in rows if isinstance(row, dict)]

    def create_alias(
        self, name: str, alias_type: str, addresses: list[str], description: str = ""
    ) -> None:
        """Create or update an OPNsense alias."""
        self._upsert_alias(name, alias_type, addresses, description)

    def remove_alias(self, name: str) -> bool:
        """Delete an OPNsense alias by name."""
        ok = self._delete_alias(name)
        self._finish_alias_deletes()
        return ok

    # ── Apply pipeline ───────────────────────────────────────────────────

    def _apply(self, module_name: str, prune: bool) -> ApplyResult:
        module = load_module(self.modules_dir, module_name)
        result = ApplyResult(module=module.vmname)

        if self.is_none_mode:
            self._emit_manual_instructions(module)
            return result

        rules, errors = self._compile(module)
        if errors:
            for e in errors:
                error(str(e))
            result.errors = errors
            return result

        if self.check_mode:
            for r in rules:
                info(f"[check] +rule seq={r.sequence} desc='{r.description}'")
            if prune:
                live = self._list_owned_rules(module.vmname)
                desired_descs = {r.description for r in rules}
                for live_rule in live:
                    if _canonical_part(live_rule.description) not in desired_descs:
                        info(f"[check] -rule desc='{live_rule.description}'")
            return result

        # 1. Ensure aliases exist in OPNsense before any rule references them:
        #    a) module-local aliases declared in module.aliases
        #    b) peer-module FQDN aliases (tm_<peer>)
        #    c) global aliases from firewall/aliases.json that are referenced
        #       via "alias:<name>" in this module's ingress/egress
        for alias_name, alias_def in module.aliases.items():
            self._upsert_alias(
                alias_name,
                alias_def.get("type", "host"),
                alias_def.get("addresses", []),
                alias_def.get("description", ""),
            )
            result.aliases_created += 1
        for alias_name, target in self._module_aliases_to_provision(module).items():
            self._upsert_alias(
                alias_name,
                target.alias_type,
                target.content,
                target.description,
            )
            result.aliases_created += 1
        for global_name in self._referenced_global_aliases(module):
            alias_def = self.global_aliases[global_name]
            self._upsert_alias(
                global_name,
                alias_def.get("type", "host"),
                alias_def.get("addresses", []),
                alias_def.get("description", ""),
            )
            result.aliases_created += 1

        if any(r.destination_net == NOT_INTERNET_ALIAS for r in rules):
            self._ensure_not_internet_alias()
            result.aliases_created += 1

        # 1b. Resolve those aliases into their pf tables. Rules are applied
        #     under a savepoint below; aliases have no equivalent step, and a
        #     rule whose table is empty matches nothing while looking correct
        #     in every listing.
        self.reconfigure_aliases()

        # 2. Apply rules atomically with a savepoint
        revision = self.fw.create_savepoint()
        try:
            live = self._list_owned_rules(module.vmname)
            existing = live if prune else []
            desired_descs = {r.description for r in rules}

            # A rule is matched on its full description, which carries the
            # human text after its canonical identity: a changed text would be
            # a new rule next to the old one, and both share the identity, so
            # no prune ever removed it (#820). Before writing, drop every live
            # rule with a desired identity but not the description being
            # written, and every second copy — the write then updates the one
            # left, or creates it. Same savepoint, one apply.
            by_identity: dict[str, list[FirewallRuleInfo]] = {}
            for lr in live:
                by_identity.setdefault(_canonical_part(lr.description), []).append(lr)
            for r in rules:
                want = self._to_firewall_rule(r).description
                kept = False
                for lr in by_identity.get(r.description, []):
                    if lr.description == want and not kept:
                        kept = True
                        continue
                    debug(f"{module.vmname}: replacing '{lr.description}' with '{want}'")
                    self.fw.delete_rule_by_uuid(lr.uuid, apply=False)
                    result.deleted += 1

            for r in rules:
                res = self.fw.create_rule(self._to_firewall_rule(r), apply=False)
                # applied counts rules the firewall actually changed, not rules
                # declared: an up-to-date module reports applied=0.
                if ((res or {}).get("result") or {}).get("changed"):
                    result.applied += 1

            pruned: list[str] = []
            if prune:
                for live_rule in existing:
                    # Compare on canonical identity — the live description carries
                    # a " | <freetext>" suffix the desired set doesn't (#246).
                    if _canonical_part(live_rule.description) not in desired_descs:
                        self.fw.delete_rule_by_uuid(live_rule.uuid, apply=False)
                        result.deleted += 1
                        pruned.append(live_rule.description)

            # A filter reload per module per update, for rules that did not
            # change, is churn on the firewall; reload only when something did.
            # (apply_changes is a plain apply, not the savepoint's timed one, so
            # skipping it leaves no rollback pending.)
            if result.applied or result.deleted:
                self.fw.apply_changes()
            else:
                debug(f"{module.vmname}: no rule changed — firewall not reloaded")
        except Exception:
            self._revert(revision)
            raise

        self._drop_derived_aliases(module.vmname, pruned, keep=set(module.aliases))
        self._finish_alias_deletes()
        self._write_sequence_map(module, rules)
        self._wait_for_nfs_tables(module, rules)
        return result

    # How long an apply waits for a share alias's pf table (ADR-029 D11). The alias
    # reconfigure only queues the resolution; a consumer that mounts right after
    # its rules were compiled — an install, a grant — otherwise races it and times out.
    NFS_TABLE_WAIT = 90.0
    NFS_TABLE_POLL = 3.0

    def _wait_for_nfs_tables(self, module: ModuleSpec, rules: list[ModuleFirewallRule]) -> list[str]:
        """Wait until both ends of each NFS rule hold the addresses their names have now.

        Both ends, because the consumer's own alias (``tm_<consumer>``, the source) is
        created by the same apply as the share alias. The right addresses, not just
        some: OPNsense resolves a host alias once and keeps the answer for its TTL
        (300 s) — a consumer whose name still pointed at an earlier lease, or a share
        whose alias just moved to another node, has a full table that drops the
        mount. Such a table is re-resolved at once (``_reresolve_alias_tables``);
        an empty one gets one more alias reconfigure halfway through.

        Returns the aliases still wrong or empty at the deadline (warned, not fatal:
        the mount then reports its own timeout). A table that cannot be read is not
        waited for; one whose names do not resolve here only has to be non-empty.
        """
        if self.check_mode or self._fw is None:
            return []
        known = set(self._referenced_alias_names(module, rules))
        pending: list[str] = []
        for r in rules:
            if r.destination_net.startswith("nfs_"):
                pending += [n for n in (r.source_net, r.destination_net) if n in known and n not in pending]
        expected = {n: self._expected_alias_addresses(module, n) for n in pending}
        start = time.monotonic()
        nudged = reresolved = False
        while pending:
            empty: list[str] = []
            stale: list[str] = []
            for n in pending:
                have = self._alias_table_addresses(n)
                if have is None:
                    continue
                if not have:
                    empty.append(n)
                elif expected[n] is not None and not _table_matches(have, expected[n]):
                    stale.append(n)
            pending = empty + stale
            if not pending:
                break
            waited = time.monotonic() - start
            if waited >= self.NFS_TABLE_WAIT:
                warn(f"{module.vmname}: alias table(s) {', '.join(pending)} still empty or out of date after "
                     f"{int(waited)} s — an NFS mount through them will time out until they resolve")
                return pending
            if stale and not reresolved:
                self._reresolve_alias_tables(stale)
                reresolved = True
            elif not nudged and waited >= self.NFS_TABLE_WAIT / 2:
                self.reconfigure_aliases()
                nudged = True
            time.sleep(self.NFS_TABLE_POLL)
        if time.monotonic() - start >= self.NFS_TABLE_POLL:
            info(f"{module.vmname}: NFS alias tables resolved after {int(time.monotonic() - start)} s")
        return []

    def _expected_alias_addresses(self, module: ModuleSpec, name: str) -> set[str] | None:
        """The addresses a host alias of the module should hold now: its literal IPs,
        and its names as this machine's resolver (the same DNS as the firewall's)
        answers them. None when that cannot be told — not a host alias of this
        module, a network or range entry, or a name that does not resolve."""
        content: list[str] | None = None
        if name in module.aliases:
            d = module.aliases[name]
            if d.get("type", "host") == "host":
                content = list(d.get("addresses", []))
        else:
            t = self._module_aliases_to_provision(module).get(name)
            if t is not None and t.alias_type == "host":
                content = list(t.content)
        if not content:
            return None
        out: set[str] = set()
        for c in content:
            try:
                out.add(str(ipaddress.ip_address(c)))
                continue
            except ValueError:
                pass
            if "/" in c or all(ch.isdigit() or ch in ".-" for ch in c):  # a CIDR or a range
                return None
            # Both families: OPNsense puts a name's AAAA answers in the table too.
            # Asked for IPv4 only, a dual-stack guest's table never matched, and
            # every update of it waited the full 90 s (jellyfin, from #26 on).
            try:
                out.update(str(ipaddress.ip_address(ai[4][0].split("%")[0]))
                           for ai in socket.getaddrinfo(c, None, proto=socket.IPPROTO_TCP))
            except (OSError, ValueError):
                return None
        return out or None

    def _reresolve_alias_tables(self, names: list[str]) -> None:
        """Make OPNsense resolve these host aliases again now, not at their TTL.

        Measured on OPNsense: refresh_aliases keeps a cached answer, and so does a
        flushed table — it is reloaded from /var/db/aliastables/<name>.txt. Only
        removing that file before the refresh re-resolves the name. Best effort.
        """
        safe = [n for n in names if all(c.isalnum() or c == "_" for c in n)]
        if not safe:
            return
        script = "".join(f"pfctl -t {n} -T flush 2>/dev/null; rm -f /var/db/aliastables/{n}.*; " for n in safe)
        try:
            r = _firewall_ssh(self.config.firewall, script + "configctl filter refresh_aliases >/dev/null\n", timeout=60.0)
            if r.returncode == 0:
                info(f"re-resolving alias table(s) {', '.join(safe)}: they held an earlier address")
            else:
                debug(f"could not re-resolve {', '.join(safe)}: {(r.stderr or '').strip()}")
        except Exception as exc:  # ssh missing, timeout — the TTL still corrects it later
            debug(f"could not re-resolve {', '.join(safe)}: {exc}")

    def _drop_derived_aliases(self, vmname: str, descriptions: list[str], keep: set[str] | None = None) -> int:
        """Delete the derived NFS aliases the given (deleted) rules pointed at.

        A share's alias (``nfs_*``, ADR-029) is derived from the consumer's mounts
        at load time. Once the share is undeclared the derivation no longer names
        it, so a removal or prune that only deletes ``module.aliases`` would leave
        it behind. The deleted rule's own description still says which alias it
        used; that alias goes too, unless another module's rule still uses it.
        """
        removed = 0
        for desc in descriptions:
            parts = _canonical_part(desc).split(":")
            # tappaas-module:<vm>:egress:alias:<name>:<port>
            if len(parts) >= 6 and parts[3] == "alias" and parts[4].startswith("nfs_"):
                name = parts[4]
                if (keep and name in keep) or not self._alias_is_orphan(name, exclude_module=vmname):
                    continue
                if self._delete_alias(name):
                    removed += 1
        return removed

    # ── Compilation ──────────────────────────────────────────────────────

    def _gateway_missing(self, name: str) -> bool:
        """True only when the firewall is read and has no gateway `name`. Offline,
        or when the gateways cannot be read, it is not called missing: a rule
        naming an absent gateway is refused by OPNsense, it never goes out of
        the WAN."""
        if self._fw is None:
            return False
        try:
            res = self.fw.client.run_module("raw", params={
                "module": "routing", "controller": "settings",
                "command": "searchGateway", "action": "get"})
        except Exception as exc:  # network/API error — unknown, not missing
            debug(f"could not read the gateways: {exc}")
            return False
        rows = res.get("result", {}).get("response", {}).get("rows")
        if not isinstance(rows, list):
            return False
        return not any(isinstance(r, dict) and r.get("name") == name for r in rows)

    def _compile(self, module: ModuleSpec) -> tuple[list[ModuleFirewallRule], list[ValidationError]]:
        try:
            return self._compile_rules(module)
        except InterfaceLookupError as exc:
            return [], [ValidationError(module.vmname, "interface",
                                        f"{exc} — no rule is written rather than one on an "
                                        f"interface its traffic never arrives on")]

    def _compile_rules(self, module: ModuleSpec) -> tuple[list[ModuleFirewallRule], list[ValidationError]]:
        errors = self._validate(module)
        if errors:
            return [], errors

        rules: list[ModuleFirewallRule] = []
        slot = stable_hash_index(module.vmname)
        self._covered = []

        for idx, entry in enumerate(module.ingress):
            peer = entry["from"]
            protocol = _normalize_protocol(entry.get("protocol"))
            desc_human = entry["description"]
            if self._skip_covered(module, "ingress", peer, entry["ports"], protocol,
                                  self._peer_zone(peer), module.zone0):
                continue
            interface = self._ingress_interface(peer, module)
            src_net = self._resolve_peer_net(peer, module=module)
            dst_net = self._resolve_self(module)

            for port_idx, port in enumerate(entry["ports"]):
                seq = self._assign_sequence("ingress", slot, len(rules))
                if seq is None:
                    errors.append(
                        ValidationError(
                            module.vmname,
                            f"ingress[{idx}]",
                            "module slot exhausted (>100 rules in band)",
                        )
                    )
                    continue
                rules.append(
                    ModuleFirewallRule(
                        module_name=module.vmname,
                        direction="ingress",
                        peer=peer,
                        port=port,
                        protocol=protocol,
                        description=_canonical_description(
                            module.vmname, "ingress", peer, port, protocol
                        ),
                        rule_description=desc_human,
                        sequence=seq,
                        source_net=src_net,
                        destination_net=dst_net,
                        interface=interface,
                    )
                )

        # A relayed module's outbound SMTP leaves through its satellite or not at
        # all: held while none carries it, or while the tunnel's gateway is not
        # on the firewall yet.
        held = module.relay_held
        if module.relay_gateway and not held and self._gateway_missing(module.relay_gateway):
            held = f"the satellite tunnel's gateway {module.relay_gateway} is not on the firewall yet"
        held_ports: list[str] = []

        for idx, entry in enumerate(module.egress):
            peer = entry["to"]
            protocol = _normalize_protocol(entry.get("protocol"))
            desc_human = entry["description"]
            if self._skip_covered(module, "egress", peer, entry["ports"], protocol,
                                  module.zone0, self._peer_zone(peer)):
                continue
            interface = self._egress_interface(module)
            src_net = self._resolve_self(module)
            dst_net = self._resolve_peer_net(peer, module=module)
            dst_invert = peer == "internet"
            if dst_invert:
                dst_net = NOT_INTERNET_ALIAS

            for port in entry["ports"]:
                if held and _is_mail_out(peer, port, protocol):
                    held_ports.append(str(port))
                    continue
                # mail-relay: outbound SMTP leaves through the satellite (IPv4 only).
                relayed = bool(module.relay_gateway) and _is_mail_out(peer, port, protocol)
                seq = self._assign_sequence("egress", slot, sum(
                    1 for r in rules if r.direction == "egress"
                ))
                if seq is None:
                    errors.append(
                        ValidationError(
                            module.vmname,
                            f"egress[{idx}]",
                            "module slot exhausted (>100 rules in band)",
                        )
                    )
                    continue
                rules.append(
                    ModuleFirewallRule(
                        module_name=module.vmname,
                        direction="egress",
                        peer=peer,
                        port=port,
                        protocol=protocol,
                        description=_canonical_description(
                            module.vmname, "egress", peer, port, protocol
                        ),
                        rule_description=desc_human,
                        sequence=seq,
                        source_net=src_net,
                        destination_net=dst_net,
                        interface=interface,
                        destination_invert=dst_invert,
                        gateway=module.relay_gateway if relayed else None,
                        ip_protocol=IpProtocol.IPV4.value if relayed else None,
                    )
                )

        if held_ports:
            warn(f"{module.vmname}: its outbound mail (TCP {', '.join(held_ports)} to the internet) "
                 f"is held, not sent from the WAN — {held}")
        elif module.relay_gateway and not any(r.gateway for r in rules):
            warn(f"{module.vmname}: a satellite relays its mail, but it declares no egress to "
                 f"the internet on TCP 25 — its outbound mail does not go through the satellite "
                 f'(add {{"to": "internet", "ports": [25], "protocol": "TCP"}} to its egress)')

        # Auto-pinholes from dependsOn + provider's pinhole.json (issue #173).
        # Auto-pinholes are ingress-shaped rules; they share the consumer's
        # ingress slot, so seed the sequence allocator with the count of
        # manual ingress rules already compiled.
        manual_ingress_count = sum(1 for r in rules if r.direction == "ingress")
        rules.extend(self._compile_auto_pinholes(module, slot, manual_ingress_count))

        return rules, errors

    def _compile_auto_pinholes(
        self,
        module: ModuleSpec,
        slot: int,
        ingress_count_so_far: int,
    ) -> list[ModuleFirewallRule]:
        """Synthesise ingress pinhole rules from cross-zone service dependencies.

        For each ``<provider>:<service>`` the module declares — in ``dependsOn``
        or in ``integratesWith`` (#632) — where the provider ships a
        ``services/<service>/pinhole.json``: if the consumer's zone differs from
        the provider's zone AND the consumer's zone is not already in
        ``provider_zone.access-to``, emit one pinhole rule per port.

        The predicate itself lives in ``_auto_pinhole_candidates``, shared with
        the NONE-mode report and the peer-name helper.

        Auto-pinholes share the consumer's ingress slot (band 3); the
        ``ingress_count_so_far`` argument is the number of manual ingress rules
        already compiled, so sequence numbers continue without collision.

        Policy: when the consumer's zone is missing from the provider zone's
        ``pinhole-allowed-from``, the pinhole is skipped with a warning
        (per #173 design choice — warn-and-skip rather than hard-error).
        """
        rules: list[ModuleFirewallRule] = []
        declarations = self._pinhole_declarations(module)
        if not declarations:
            return rules

        consumer_zone = self.zones.get(module.zone0)
        if not consumer_zone:
            return rules
        # Same convention as manual ingress: rules permitting "A -> B" sit on
        # A's zone interface (where the traffic enters the firewall).
        interface = self._zone_to_interface(consumer_zone)
        consumer_self_alias = _module_alias_name(module.vmname)

        def _policy_blocked(dep, origin, provider, provider_zone):
            warn(
                f"{module.vmname}: {origin} '{dep}' would need a pinhole "
                f"from zone '{module.zone0}' into '{provider.zone0}', but "
                f"'{module.zone0}' is not in "
                f"{provider.zone0}.pinhole-allowed-from = "
                f"{provider_zone.pinhole_allowed_from}. "
                f"Auto-pinhole skipped; add '{module.zone0}' to "
                f"{provider.zone0}.pinhole-allowed-from in zones.json "
                f"to enable it."
            )

        def _covered(provider, service, port_specs):
            for spec in port_specs:
                if spec.get("port") is None:
                    continue
                self._note_covered(
                    module,
                    _canonical_description_svcdep(module.vmname, service, provider.vmname,
                                                  spec["port"], _normalize_protocol(spec.get("protocol"))),
                    module.zone0, provider.zone0)

        for dep, _origin, provider, service, port_specs in self._auto_pinhole_candidates(
            module, on_policy_block=_policy_blocked, on_covered=_covered
        ):
            dst_alias = _module_alias_name(provider.vmname)

            for spec in port_specs:
                port = spec.get("port")
                if port is None:
                    continue
                protocol = _normalize_protocol(spec.get("protocol"))
                human_desc = (
                    spec.get("description")
                    or f"auto-pinhole: {module.vmname} -> {provider.vmname}:{service}"
                )

                seq = self._assign_sequence("ingress", slot, ingress_count_so_far)
                if seq is None:
                    warn(
                        f"{module.vmname}: ingress slot exhausted; "
                        f"auto-pinhole for {dep}:{port} skipped"
                    )
                    continue
                ingress_count_so_far += 1

                rules.append(
                    ModuleFirewallRule(
                        module_name=module.vmname,
                        direction="ingress",
                        peer=provider.vmname,
                        port=port,
                        protocol=protocol,
                        description=_canonical_description_svcdep(
                            module.vmname, service, provider.vmname, port, protocol
                        ),
                        rule_description=human_desc,
                        sequence=seq,
                        source_net=consumer_self_alias,
                        destination_net=dst_alias,
                        interface=interface,
                    )
                )

        return rules

    # ── Validation ───────────────────────────────────────────────────────

    def _validate(self, module: ModuleSpec) -> list[ValidationError]:
        errors: list[ValidationError] = []
        declared_ports = {str(p.get("port")).replace(":", "-") for p in module.ports}

        # aliasType must be a recognised value, and "network" needs a zone0 subnet
        # to derive the alias content from (#241).
        if module.alias_type not in ("host", "network"):
            errors.append(
                ValidationError(
                    module.vmname,
                    "aliasType",
                    f"must be 'host' or 'network', got '{module.alias_type}'",
                )
            )
        elif module.alias_type == "network":
            subnet = self.zones[module.zone0].ip_network if module.zone0 in self.zones else ""
            if not subnet:
                errors.append(
                    ValidationError(
                        module.vmname,
                        "aliasType",
                        f"aliasType 'network' requires zone0 '{module.zone0}' to "
                        f"define a subnet ('ip') in zones.json",
                    )
                )

        # Module-local aliases must declare type+addresses+description
        for name, alias in module.aliases.items():
            if not isinstance(alias, dict):
                errors.append(
                    ValidationError(module.vmname, f"aliases.{name}", "must be an object")
                )
                continue
            for field_name in ("type", "addresses", "description"):
                if field_name not in alias:
                    errors.append(
                        ValidationError(
                            module.vmname,
                            f"aliases.{name}",
                            f"missing required field '{field_name}'",
                        )
                    )
            if name in self.global_aliases:
                warn(
                    f"{module.vmname}: alias '{name}' shadows a global alias from "
                    f"firewall/aliases.json (module-local takes precedence)"
                )

        # Ingress validation
        dest_zone = self.zones.get(module.zone0)
        for idx, entry in enumerate(module.ingress):
            path = f"ingress[{idx}]"
            for required in ("from", "ports", "description"):
                if required not in entry:
                    errors.append(
                        ValidationError(module.vmname, path, f"missing '{required}'")
                    )
            if "from" not in entry or "ports" not in entry:
                continue
            peer = entry["from"]
            self._validate_peer(peer, module, path + ".from", errors)
            if peer.startswith("alias:") and dest_zone:
                self._check_alias_peer(module, peer, "ingress", f"{path}.from", errors)
            if dest_zone and peer == "internet" and module.vmname not in FIREWALL_MODULES:
                if "internet" not in dest_zone.pinhole_allowed_from:
                    errors.append(ValidationError(
                        module.vmname, f"{path}.from",
                        f"'internet' violates policy — {module.zone0} does not accept "
                        f"ingress from the internet. Only a zone that lists 'internet' "
                        f"in pinhole-allowed-from (the dmz) does: "
                        f"{self._fix_hint(module.zone0, 'internet')}",
                    ))
            peer_zone = self._peer_module_zone(peer)
            if dest_zone and peer_zone:
                refusal = self._cross_zone_refusal(peer_zone, module.zone0)
                if refusal:
                    errors.append(ValidationError(
                        module.vmname, f"{path}.from",
                        f"'{peer}' (zone {peer_zone}) violates policy — {refusal}",
                    ))
            # Policy: a zone peer is allowed like any other — its access-to
            # reaches this zone, or this zone lists it in pinhole-allowed-from
            # (#821: this path alone used to demand pinhole-allowed-from).
            if dest_zone and peer in self.zones:
                refusal = self._cross_zone_refusal(peer, module.zone0)
                if refusal:
                    errors.append(ValidationError(
                        module.vmname, f"{path}.from", f"'{peer}' violates policy — {refusal}"))
            # Port consistency: every ingress.ports must be in module.ports[]
            if declared_ports:
                for port in entry.get("ports", []):
                    if str(port).replace(":", "-") not in declared_ports:
                        errors.append(
                            ValidationError(
                                module.vmname,
                                f"{path}.ports",
                                f"port {port} not declared in module.ports[]",
                            )
                        )

        # Egress validation
        source_zone = self.zones.get(module.zone0)
        for idx, entry in enumerate(module.egress):
            path = f"egress[{idx}]"
            for required in ("to", "ports", "description"):
                if required not in entry:
                    errors.append(
                        ValidationError(module.vmname, path, f"missing '{required}'")
                    )
            if "to" not in entry:
                continue
            peer = entry["to"]
            self._validate_peer(peer, module, path + ".to", errors)
            if peer.startswith("alias:") and source_zone and not entry.get("derived"):
                self._check_alias_peer(module, peer, "egress", f"{path}.to", errors)
            # Policy: reaching another zone needs that zone in our access-to, or
            # our zone in its pinhole-allowed-from. A module peer is judged by
            # the zone it runs in.
            target_zone = peer if peer in self.zones else self._peer_module_zone(peer)
            if source_zone and target_zone:
                refusal = self._cross_zone_refusal(module.zone0, target_zone)
                if refusal and is_foundation_peer_egress(module, peer, entry):
                    refusal = None  # the foundation peer's one path into mgmt (see FOUNDATION_PEER)
                if refusal:
                    errors.append(ValidationError(
                        module.vmname, f"{path}.to",
                        f"'{peer}' (zone {target_zone}) violates policy — {refusal}",
                    ))

        return errors

    def _alias_peer_places(self, name: str, module: ModuleSpec,
                           seen: frozenset = frozenset()) -> tuple[set[str], bool, list[str]]:
        """Where an alias's addresses are (#818): (zones, internet?, unplaced).

        An address or network inside one zone's network is that zone; a
        `<host>.<zone>.internal` name is that zone; a public address or a name
        outside `.internal` is the internet. A private range that is no single
        zone's (or holds several), and anything undefined, cannot be placed.
        """
        zones: set[str] = set()
        internet = False
        unplaced: list[str] = []
        definition = (module.aliases or {}).get(name) or self.global_aliases.get(name)
        if definition is None:
            return zones, internet, [f"alias '{name}' is not defined"]
        nets = {z: ipaddress.ip_network(spec.ip_network, strict=False)
                for z, spec in self.zones.items() if spec.ip_network}
        for addr in definition.get("addresses") or []:
            addr = str(addr).strip()
            try:
                net = ipaddress.ip_network(addr, strict=False)
            except ValueError:
                net = None
            if net is not None:
                owner = [z for z, zn in nets.items()
                         if zn.version == net.version and net.subnet_of(zn)]
                if owner:
                    zones.add(owner[0])
                elif not _is_public(net):
                    unplaced.append(addr)
                else:
                    internet = True
                continue
            host = addr.rstrip(".").lower()
            if host.endswith(".internal"):
                zone = host.rsplit(".", 2)[-2] if host.count(".") >= 2 else ""
                match = next((z for z in self.zones if z.lower() == zone), None)
                if match:
                    zones.add(match)
                else:
                    unplaced.append(addr)
            elif addr in (module.aliases or {}) or addr in self.global_aliases:
                if addr in seen or addr == name:
                    continue
                z2, i2, u2 = self._alias_peer_places(addr, module, seen | {name})
                zones |= z2
                internet |= i2
                unplaced += u2
            else:
                internet = True
        return zones, internet, unplaced

    def _check_alias_peer(self, module: ModuleSpec, peer: str, direction: str,
                          path: str, errors: list[ValidationError]) -> None:
        """An alias: peer is held to the zone policy of what it contains (#818)."""
        name = peer[len("alias:"):]
        if name not in (module.aliases or {}) and name not in self.global_aliases:
            return                                    # _validate_peer reports it
        zones, internet, unplaced = self._alias_peer_places(name, module)
        for addr in unplaced:
            errors.append(ValidationError(
                module.vmname, path,
                f"'{peer}' holds {addr}, which is not in one zone and not on the internet, so "
                f"the zone policy cannot be checked — name the zone or module instead, or "
                f"narrow the alias to one zone's addresses"))
        for zone in sorted(zones - {module.zone0}):
            src, dst = (zone, module.zone0) if direction == "ingress" else (module.zone0, zone)
            refusal = self._cross_zone_refusal(src, dst)
            if refusal:
                errors.append(ValidationError(
                    module.vmname, path, f"'{peer}' (zone {zone}) violates policy — {refusal}"))
        if internet and direction == "ingress" and module.vmname not in FIREWALL_MODULES:
            dest_zone = self.zones.get(module.zone0)
            if dest_zone and "internet" not in dest_zone.pinhole_allowed_from:
                errors.append(ValidationError(
                    module.vmname, path,
                    f"'{peer}' holds internet addresses — {module.zone0} does not accept ingress "
                    f"from the internet: {self._fix_hint(module.zone0, 'internet')}"))

    def _peer_module_zone(self, peer: str) -> str | None:
        """The zone a module peer runs in; None for a zone, alias, internet or unknown."""
        if peer == "internet" or peer.startswith("alias:") or peer in self.zones:
            return None
        peer_module = self._load_peer_cached(peer)
        return peer_module.zone0 if peer_module and peer_module.zone0 else None

    def _peer_zone(self, peer: str) -> str | None:
        """The zone a zone or module peer stands for; None for internet, alias: or unknown."""
        if peer in self.zones:
            return peer
        return self._peer_module_zone(peer)

    def _zone_edge_covers(self, src: str | None, dst: str | None) -> bool:
        """True when zone `src`'s access-to already passes all traffic into `dst` (#256).

        zone-manager writes that pass on src's interface, from src's whole network
        to dst's (or to any, for `all`), every protocol and port — broader than any
        module rule between the two zones, at the same place in the evaluation
        order relative to the protective blocks. Within one zone nothing crosses
        the firewall, so that is not a cover.
        """
        if not src or not dst or src == dst:
            return False
        s, t = self.zones.get(src), self.zones.get(dst)
        if s is None or t is None:
            return False
        return dst in s.access_to or "all" in s.access_to

    def _note_covered(self, module: ModuleSpec, description: str, src: str, dst: str) -> None:
        debug(f"{module.vmname}: {description} not written — {src}.access-to already "
             f"passes all traffic into {dst}")
        self._covered.append({"rule": description, "from": src, "to": dst})

    def _skip_covered(self, module: ModuleSpec, direction: str, peer: str,
                      ports: list, protocol: str, src: str | None, dst: str | None) -> bool:
        """Leave a module rule out when a zone edge already passes it (#256)."""
        if not self._zone_edge_covers(src, dst):
            return False
        for port in ports:
            self._note_covered(module, _canonical_description(module.vmname, direction, peer,
                                                              port, protocol), src, dst)
        return True

    def recheck_covered(self) -> list[str]:
        """Reconcile every module a zone change has uncovered (#256).

        The sequence map records, per module, the rules left out because a zone
        edge passed them. When that edge is gone — an access-to narrowed — the
        module is reconciled now, so its rules are written in the same update
        rather than at the module's next one. Returns the modules reconciled.
        """
        doc = self._read_sequence_map()
        uncovered = []
        for name, entry in sorted((doc.get("modules") or {}).items()):
            gone = [c for c in entry.get("covered") or []
                    if not self._zone_edge_covers(c.get("from"), c.get("to"))]
            if not gone:
                continue
            if not (self.modules_dir / f"{name}.json").is_file():
                continue
            info(f"{name}: {gone[0]['from']}.access-to no longer passes into "
                 f"{gone[0]['to']} — writing its rules ({len(gone)} left out before)")
            uncovered.append(name)
            if not self.check_mode:
                self.reconcile(name)
        return uncovered

    def _cross_zone_refusal(self, src: str, dst: str) -> str | None:
        """Why traffic from zone `src` into zone `dst` is not allowed; None if it is.

        Allowed within one zone, when `dst` is in src's access-to, or when dst's
        pinhole-allowed-from names `src`. An unknown zone is reported elsewhere.
        """
        if src == dst:
            return None
        s, t = self.zones.get(src), self.zones.get(dst)
        if s is None or t is None:
            return None
        if dst in s.access_to or src in t.pinhole_allowed_from:
            return None
        kind = "isolated zone " if t.isolated else "zone "
        return (f"{kind}{dst} does not accept it from {src} ({src}.access-to has no "
                f"{dst}, {dst}.pinhole-allowed-from has no {src}). If {dst} should accept "
                f"pinholes from {src}: {self._fix_hint(dst, src)}")

    def _fix_hint(self, zone: str, add: str) -> str:
        """The command that adds `add` to zone's pinhole-allowed-from."""
        current = self.zones[zone].pinhole_allowed_from if zone in self.zones else []
        wanted = json.dumps(list(current) + [add])
        return (f"network-manager modify {zone} --set 'pinhole-allowed-from={wanted}' "
                f"&& network-manager reconcile --apply")

    def _validate_peer(
        self,
        peer: str,
        module: ModuleSpec,
        path: str,
        errors: list[ValidationError],
    ) -> None:
        if peer == "internet":
            return
        if peer.startswith("alias:"):
            name = peer[len("alias:") :]
            if name not in module.aliases and name not in self.global_aliases:
                errors.append(
                    ValidationError(
                        module.vmname,
                        path,
                        f"alias '{name}' not found in module.aliases or "
                        f"firewall/aliases.json",
                    )
                )
            return
        if peer in self.zones:
            return
        # Treat as module name — peer module must exist on disk
        peer_path = self.modules_dir / f"{peer}.json"
        if not peer_path.is_file():
            errors.append(
                ValidationError(
                    module.vmname,
                    path,
                    f"'{peer}' is not a known zone, alias, or module on disk "
                    f"(expected {peer_path})",
                )
            )

    # ── Peer & interface resolution ──────────────────────────────────────

    def _resolve_peer_net(self, peer: str, module: ModuleSpec) -> str:
        """Resolve a peer reference to a source/destination_net value."""
        if peer == "internet":
            return "any"
        if peer.startswith("alias:"):
            return peer[len("alias:") :]
        if peer in self.zones:
            return self._zone_net(self.zones[peer])
        # Module-named peer: ensure FQDN alias exists, reference by alias name.
        return _module_alias_name(peer)

    def _zone_net(self, zone: ZoneSpec) -> str:
        """A zone's network as a rule names it: its interface, so the rule covers
        whichever addresses the zone carries (IPv4 and IPv6).

        A VLAN zone is its assigned interface; the untagged management zone is
        `lan`. When neither resolves, the literal IPv4 subnet — and the rule
        then matches IPv4 only.
        """
        if zone.vlan_tag > 0:
            iface = self._vlan_interface_for_tag(zone.vlan_tag)
            if iface:
                return iface
        elif zone.bridge.lower() == "lan":
            return "lan"
        return zone.ip_network or "any"

    def _resolve_self(self, module: ModuleSpec) -> str:
        """Resolve self (the module itself) for rules destined to/from this module."""
        return _module_alias_name(module.vmname)

    def _module_aliases_to_provision(self, module: ModuleSpec) -> dict[str, AliasTarget]:
        """Return {alias_name: AliasTarget} for the module itself and every peer.

        Walks manual ingress/egress entries plus auto-pinhole providers
        (issue #173) so that every alias referenced by a compiled rule has a
        corresponding OPNsense alias before the rule is applied. Each target is
        a "host" alias (the module FQDN) or, when the module declares
        ``aliasType: network``, a "network" alias of its zone0 subnet (#241).
        """
        result: dict[str, AliasTarget] = {}
        # Self alias — destination for ingress, source for egress (and for
        # auto-pinhole rules, which use the self alias as the source).
        self_target = self._module_alias_target(module)
        if self_target:
            result[_module_alias_name(module.vmname)] = self_target
        # Peer aliases (module-name peers in ingress.from and egress.to)
        peers: list[str] = []
        for entry in module.ingress:
            peers.append(entry.get("from"))
        for entry in module.egress:
            peers.append(entry.get("to"))
        # Auto-pinhole peers: every provider whose pinhole.json would emit a
        # cross-zone rule. We re-derive the same predicate the compile step
        # uses (cross-zone, not covered by zone access-to, and policy-allowed).
        peers.extend(self._auto_pinhole_provider_names(module))
        for peer in peers:
            if not peer or peer == "internet" or peer.startswith("alias:") or peer in self.zones:
                continue
            target = self._peer_alias_target(peer)
            if target:
                result[_module_alias_name(peer)] = target
        return result

    def _referenced_global_aliases(self, module: ModuleSpec) -> list[str]:
        """Return the names of global aliases referenced by this module's rules.

        A rule entry `from: "alias:foo"` or `to: "alias:foo"` references alias
        `foo`. Module-local aliases override globals (per design), so this only
        includes names that are in `self.global_aliases` AND NOT in
        `module.aliases`. The caller upserts these into OPNsense before applying
        any rule that depends on them.
        """
        names: set[str] = set()
        for entry in (*module.ingress, *module.egress):
            peer = entry.get("from") or entry.get("to") or ""
            if peer.startswith("alias:"):
                alias_name = peer[len("alias:") :]
                if alias_name in self.global_aliases and alias_name not in module.aliases:
                    names.add(alias_name)
        return sorted(names)

    def _peer_module_aliases_for(self, module: ModuleSpec) -> list[str]:
        """Return the list of peer-module alias names referenced by `module`.

        Includes peers from auto-pinhole rules (issue #173) so removal also
        considers them for orphan checking.
        """
        names: list[str] = []
        for entry in (*module.ingress, *module.egress):
            peer = entry.get("from") or entry.get("to")
            if peer and peer != "internet" and not peer.startswith("alias:") and peer not in self.zones:
                names.append(_module_alias_name(peer))
        for provider_name in self._auto_pinhole_provider_names(module):
            names.append(_module_alias_name(provider_name))
        return names

    # ── The auto-pinhole predicate, in ONE place ─────────────────────────
    #
    # This predicate had three copies — the compile pass, the NONE-mode report,
    # and the peer-name helper — each re-deciding cross-zone/access-to/policy
    # for itself. That is why #632 is a three-line bug in one place and a
    # three-place bug in practice: teaching one walk about `integratesWith`
    # would have left the other two answering differently about the same module.
    # They now share this generator, so a rule that compiles is a rule the
    # report predicts and a peer the alias pass provisions.

    def _pinhole_declarations(self, module: ModuleSpec) -> list[tuple[str, str]]:
        """Every coordinate that may carry a network path, with the field it came from.

        Both lists (#632): hardness is about lifecycle ordering and blocking,
        reachability is a separate property, and `integratesWith` exists to
        express optional-but-reachable.
        """
        return (
            [(dep, "dependsOn") for dep in module.depends_on]
            + [(dep, "integratesWith") for dep in module.integrates_with]
        )

    def _auto_pinhole_candidates(
        self,
        module: ModuleSpec,
        on_policy_block: "Callable[[str, str, ModuleSpec, ZoneSpec], None] | None" = None,
        on_skip: "Callable[[str, str, str], None] | None" = None,
        on_covered: "Callable[[ModuleSpec, str, list[dict]], None] | None" = None,
    ) -> Iterator[tuple[str, str, ModuleSpec, str, list[dict]]]:
        """Yield (dep, origin, provider, service, port_specs) for each coordinate
        that clears every auto-pinhole precondition.

        A coordinate is skipped when: it does not parse; the provider has no
        deployed config; the service ships no pinhole.json (the normal case —
        cluster:vm and friends expose no ports); consumer and provider share a
        zone (intra-zone traffic already flows); the provider's zone is unknown;
        zone-level `access-to` already covers it; or the consumer's zone is not
        in the provider zone's `pinhole-allowed-from`.

        Only that last one is a POLICY refusal rather than a "nothing to do", so
        it is the only one `on_policy_block` is told about, because the compile
        pass and the dry-run report word it differently.

        `on_skip(dep, origin, reason)` reports EVERY skip, in the words a person
        needs when the question is "why is there no rule" rather than "which
        rules do I write" (#689). A provider's test-service.sh asserted that a
        pinhole existed with no way to ask whether one was ever required, so a
        rule that was correctly absent failed the consumer that did not need it.
        """
        for dep, origin in self._pinhole_declarations(module):
            parsed = _parse_dependency(dep)
            if not parsed:
                if on_skip:
                    on_skip(dep, origin, f"'{dep}' is not a provider:service coordinate")
                continue
            provider_name, service = parsed

            # Resolve as the installer does, not by bare name (#632).
            try:
                provider = load_module(
                    self.modules_dir,
                    resolve_provider_module(self.modules_dir, provider_name, module.environment),
                )
            except FileNotFoundError:
                # dependsOn: install-module.sh refused the install already.
                # integratesWith: an absent provider is the documented no-op.
                if on_skip:
                    on_skip(dep, origin, f"provider '{provider_name}' is not deployed")
                continue

            port_specs = load_pinhole_ports(provider.location, service)
            if not port_specs:
                if on_skip:
                    on_skip(dep, origin,
                            f"{provider.vmname}:{service} declares no pinhole.json — "
                            "the service exposes no ports")
                continue
            if module.zone0 == provider.zone0:
                if on_skip:
                    on_skip(dep, origin,
                            f"consumer and {provider.vmname} are both in zone "
                            f"'{module.zone0}' — intra-zone traffic needs no rule")
                continue
            provider_zone = self.zones.get(provider.zone0)
            if not provider_zone:
                if on_skip:
                    on_skip(dep, origin,
                            f"{provider.vmname} is in zone '{provider.zone0}', "
                            "which is not in zones.json")
                continue
            # The consumer opens the connection, so it is the CONSUMER's zone edge
            # that may already carry it: access-to lists where a zone may go
            # (#770). This read the provider's list, the reverse direction — so
            # every consumer of a mgmt service ("access-to": ["all"]) was
            # skipped as covered while its traffic was in fact refused.
            if self._zone_edge_covers(module.zone0, provider.zone0):
                if on_covered is not None:
                    on_covered(provider, service, port_specs)
                if on_skip:
                    on_skip(dep, origin,
                            f"'{provider.zone0}' is already in {module.zone0}.access-to — "
                            "the zone edge covers it")
                continue
            if (module.zone0 not in provider_zone.pinhole_allowed_from
                    and not pinhole_from_any_zone(provider.location, service)):
                if on_policy_block is not None:
                    on_policy_block(dep, origin, provider, provider_zone)
                if on_skip:
                    on_skip(dep, origin,
                            f"'{module.zone0}' is not in "
                            f"{provider.zone0}.pinhole-allowed-from — policy refuses it")
                continue

            yield dep, origin, provider, service, port_specs

    def expected_pinholes(
        self, module_name: str, coordinate: str | None = None
    ) -> "PinholeExpectation":
        """Which auto-pinhole rules a consumer SHOULD carry, and why any are not.

        The answer comes from `_auto_pinhole_candidates` itself, so it is the
        same predicate the compile pass applies — not a restatement of it. That
        matters more than it looks: the tests that assert a pinhole exists used
        to hard-code both the rule name and the assumption that a rule was due,
        and #632 is the standing proof that a second copy of this predicate
        answers differently from the first one within a release.

        `coordinate` narrows the answer to one provider:service, which is what a
        provider's own test-service.sh wants; it matches either the declared
        spelling (`deconz:zigbee`) or the resolved one (`deconz-lab:zigbee`), so
        an environment-deployed provider does not have to be spelled out.
        """
        module = load_module(self.modules_dir, module_name)
        expectation = PinholeExpectation(consumer=module.vmname)

        def _resolved(dep: str) -> str:
            """A coordinate in the spelling the installer resolved it to."""
            parsed = _parse_dependency(dep)
            if not parsed:
                return dep
            provider_name, service = parsed
            return "%s:%s" % (
                resolve_provider_module(self.modules_dir, provider_name, module.environment),
                service,
            )

        want = _resolved(coordinate) if coordinate else None

        def _matches(dep: str, provider_vmname: str = "", service: str = "") -> bool:
            if want is None:
                return True
            return want in (_resolved(dep),) or coordinate in (
                dep, "%s:%s" % (provider_vmname, service) if provider_vmname else None
            )

        def _skipped(dep, origin, reason):
            if _matches(dep):
                expectation.skipped.append((dep, reason))

        for dep, _origin, provider, service, port_specs in self._auto_pinhole_candidates(
            module, on_skip=_skipped
        ):
            if not _matches(dep, provider.vmname, service):
                continue
            for spec in port_specs:
                port = spec.get("port")
                if port is None:
                    continue
                expectation.rules.append(_canonical_description_svcdep(
                    module.vmname, service, provider.vmname, port,
                    _normalize_protocol(spec.get("protocol")),
                ))
        return expectation

    def _auto_pinhole_provider_names(self, module: ModuleSpec) -> list[str]:
        """Return providers whose declared coordinate would emit an auto-pinhole.

        Same predicate as the compile pass (shared generator), so callers —
        alias provisioning, orphan checks — see the same peer set that is
        actually installed. Silent on a policy block: this answers "which peers",
        and the compile pass is what reports why one is missing.
        """
        names: list[str] = []
        for _dep, _origin, provider, _service, _ports in self._auto_pinhole_candidates(module):
            if provider.vmname not in names:
                names.append(provider.vmname)
        return names

    def _alias_target_for(
        self, vmname: str, zone0: str, alias_type: str
    ) -> AliasTarget | None:
        """Build the AliasTarget for tm_<vmname> from its alias type.

        "host" → the module FQDN (resolved via Unbound/dnsmasq). "network" →
        the zone0 subnet CIDR from zones.json, for multi-device modules with no
        single resolvable hostname (#241). Returns None if the module has no
        zone0 (host) or its zone0 has no subnet (network) — the caller / the
        validation pass surfaces that.
        """
        if not zone0:
            return None
        if alias_type == "network":
            subnet = self.zones[zone0].ip_network if zone0 in self.zones else ""
            if not subnet:
                return None
            return AliasTarget(
                "network",
                [subnet],
                f"Network alias for module '{vmname}' (zone '{zone0}' subnet) "
                f"— multi-device module, no single FQDN",
            )
        # OPNsense alias validation rejects underscores in hostnames (#277).
        # Use the hyphen-compat form (zone rename kept both compat aliases).
        fqdn = f"{vmname}.{zone0.replace('_', '-')}.{DEFAULT_DOMAIN_SUFFIX}"
        return AliasTarget(
            "host",
            [fqdn],
            f"FQDN alias for module '{vmname}' (DHCP IP resolved via Unbound/dnsmasq)",
        )

    def _peer_alias_target(self, peer_vmname: str) -> AliasTarget | None:
        """Resolve a peer module's AliasTarget by reading its module.json.

        Honors the peer's own ``aliasType`` so a module that references e.g. a
        multi-device peer gets a network alias just like the peer's self alias.
        """
        peer_module = self._load_peer_cached(peer_vmname)
        if peer_module is None:
            return None
        return self._module_alias_target(peer_module)

    def _module_alias_target(self, module: ModuleSpec) -> AliasTarget | None:
        """tm_<vmname> for a module — the same whether it is the module itself or
        a peer. A machine with a recorded address is where that record says it
        is (ADR-026 D8.1); anything else follows its alias type."""
        if module.address and module.alias_type == "host":
            return AliasTarget(
                "host",
                [module.address],
                f"Host alias for machine '{module.vmname}' (its recorded address)",
            )
        return self._alias_target_for(module.vmname, module.zone0, module.alias_type)

    def _load_peer_cached(self, peer_vmname: str) -> ModuleSpec | None:
        """Load (and cache) a peer module spec; None if its JSON is missing."""
        if peer_vmname in self._peer_module_cache:
            return self._peer_module_cache[peer_vmname]
        try:
            peer_module: ModuleSpec | None = load_module(self.modules_dir, peer_vmname)
        except FileNotFoundError:
            peer_module = None
        self._peer_module_cache[peer_vmname] = peer_module
        return peer_module

    def _ingress_interface(self, peer: str, module: ModuleSpec | None = None) -> str | list[str]:
        """The OPNsense interface(s) inbound traffic from `peer` arrives on.

        An `alias:` peer arrives where its addresses are (#819): the interfaces
        of the zones they are in, and the WAN for internet addresses. A peer
        whose interface cannot be found is an error (InterfaceLookupError), not
        a rule on some other interface that would never match.
        """
        if peer == "internet":
            return "wan"
        if peer.startswith("alias:"):
            zones, internet, _ = self._alias_peer_places(peer[len("alias:"):], module) \
                if module is not None else (set(), False, [])
            ifaces = sorted({self._zone_to_interface(self.zones[z]) for z in zones})
            if internet:
                ifaces.append("wan")
            if not ifaces:
                raise InterfaceLookupError(f"'{peer}' holds no address in a zone or on the internet")
            return ifaces[0] if len(ifaces) == 1 else ifaces
        if peer in self.zones:
            return self._zone_to_interface(self.zones[peer])
        # Module-named peer — resolve to that module's zone interface.
        peer_zone = self.zones.get(self._peer_module_zone(peer) or "")
        if peer_zone is None:
            raise InterfaceLookupError(f"module '{peer}' runs in no zone of zones.json")
        return self._zone_to_interface(peer_zone)

    def _egress_interface(self, module: ModuleSpec) -> str:
        """Egress rules sit on the source module's zone interface."""
        zone = self.zones.get(module.zone0)
        if zone:
            return self._zone_to_interface(zone)
        if self.is_none_mode:
            return module.bridge0 or "lan"
        raise InterfaceLookupError(f"{module.vmname} runs in zone '{module.zone0}', which is not in zones.json")

    def _zone_to_interface(self, zone: ZoneSpec) -> str:
        """Map a zone to its OPNsense interface identifier.

        VLAN zones: queries OPNsense for the actual interface ID (opt1, opt5, ...)
        assigned to the zone's VLAN tag. zone-manager assigns VLAN interfaces
        with description = zone name, but the OPNsense rule API requires the
        underlying identifier (opt<n>), not the description.

        Non-VLAN zones: the bridge name (lan/wan).

        A VLAN zone with no interface on the firewall, or a VLAN map that cannot
        be read, is an InterfaceLookupError (#819): the bridge it used to fall
        back to is another zone's interface, where the rule never matches. With
        firewallType NONE there is no firewall to ask, and the bridge stands.
        """
        if zone.vlan_tag > 0 and not self.is_none_mode:
            iface = self._vlan_interface_for_tag(zone.vlan_tag)
            if iface:
                return iface
            raise InterfaceLookupError(
                f"zone '{zone.name}' (VLAN {zone.vlan_tag}) has no interface on the firewall"
                + (f" — the VLAN map could not be read: {self._vlan_map_error}"
                   if self._vlan_map_error else
                   " — run `module-manager update network` to create it"))
        return zone.bridge.lower()

    def _vlan_interface_for_tag(self, vlan_tag: int) -> str | None:
        """Look up the OPNsense interface identifier (e.g. 'opt5') for a VLAN tag."""
        if self._vlan_iface_cache is None:
            self._vlan_iface_cache = {}
            if not self.is_none_mode:
                try:
                    with VlanManager(self.config) as vlan_mgr:
                        for v in vlan_mgr.get_assigned_vlans():
                            tag_str = str(v.get("vlan_tag", ""))
                            ident = v.get("identifier")
                            if tag_str and ident:
                                try:
                                    self._vlan_iface_cache[int(tag_str)] = ident
                                except ValueError:
                                    continue
                except Exception as exc:
                    self._vlan_map_error = str(exc)
                    self._vlan_iface_cache = None       # retry on the next lookup
                    return None
        return self._vlan_iface_cache.get(vlan_tag)

    # ── Sequence allocation ──────────────────────────────────────────────

    def _assign_sequence(
        self, direction: str, slot: int, rule_index: int
    ) -> int | None:
        """Assign a sequence number; return None if the slot is exhausted."""
        if rule_index >= SLOT_SIZE:
            return None
        base = BAND_INGRESS_BASE if direction == "ingress" else BAND_EGRESS_BASE
        return base + slot * SLOT_SIZE + rule_index

    # ── OPNsense delegations ─────────────────────────────────────────────

    def _to_firewall_rule(self, r: ModuleFirewallRule) -> FirewallRule:
        protocol = Protocol(r.protocol) if r.protocol in [p.value for p in Protocol] else Protocol.TCP
        rule_desc = f"{r.description} | {r.rule_description}" if r.rule_description else r.description
        port_str = _port_to_str(r.port)
        return FirewallRule(
            description=rule_desc,
            action=RuleAction.PASS,
            interface=r.interface,
            direction=RuleDirection.IN,
            ip_protocol=(IpProtocol(r.ip_protocol) if r.ip_protocol
                         else _rule_family(protocol.value, r.source_net, r.destination_net)),
            protocol=protocol,
            source_net=r.source_net,
            destination_net=r.destination_net,
            destination_invert=r.destination_invert,
            destination_port=port_str,
            gateway=r.gateway,
            log=True,
            quick=True,
            enabled=True,
            sequence=r.sequence,
        )

    def _ensure_not_internet_alias(self) -> None:
        """The network alias `to: internet` egress excludes (#817): private and
        special-purpose ranges, and every zone's network (zone-manager's alias,
        nested, so it follows the zones' IPv4 and IPv6 networks)."""
        desc = "TAPPaaS: what a module's egress to the internet may not reach"
        try:
            self._upsert_alias(NOT_INTERNET_ALIAS, "network",
                               NOT_INTERNET_RANGES + [ZONE_NETWORKS_ALIAS], desc)
        except Exception as exc:  # noqa: BLE001 - the zones alias may not exist yet
            warn(f"{NOT_INTERNET_ALIAS}: without {ZONE_NETWORKS_ALIAS} ({exc}) — the zones' "
                 "IPv6 networks are not excluded until the network module has been updated")
            self._upsert_alias(NOT_INTERNET_ALIAS, "network", NOT_INTERNET_RANGES, desc)

    # ── IP blocklists (site.json ipBlocklists) ───────────────────────────
    def ip_blocklists(self, site: dict, zones_raw: dict) -> bool:
        """Bring the IP blocklists to `site.json` `ipBlocklists` (ipbl_plan).

        URL-table aliases, the group that nests them, and the two block rules
        (WAN in, zones out). Absent or empty: all of them are removed. Prints
        `ipbl: …` lines; True when the firewall matches (or would, in check mode).
        """
        from .ipbl_plan import (GROUP_ALIAS, SEQUENCE, WAN_RULE, ZONES_RULE, IpblError, desired,
                                stale_aliases, urltable_item)
        try:
            want = desired(site, zones_raw)
        except IpblError as exc:
            print(f"ERROR: ipbl: {exc}", file=sys.stderr)
            return False
        verb = "would " if self.check_mode else ""
        existing = [r.get("name", "") for r in (self._alias_raw("searchItem") or {}).get("rows") or []
                    if isinstance(r, dict)]
        rules = {r.description: r for r in self.fw.list_rules("tappaas-ipbl:")}
        stale = stale_aliases(existing, want)

        if want is None:
            gone = [d for d in (WAN_RULE, ZONES_RULE) if d in rules]
            if not gone and not stale:
                print("ipbl: no IP blocklists — matches site.json")
                return True
            for d in gone:
                print(f"ipbl: {verb}remove rule '{d}'")
            for a in stale:
                print(f"ipbl: {verb}remove alias {a}")
            if self.check_mode:
                return True
            for d in gone:
                self.fw.delete_rule(d, apply=False)
            self.fw.apply_changes()
            ok = all([self._delete_alias(a) for a in stale])
            self._finish_alias_deletes()
            return ok

        # Each list's alias, then the group, then the rules that name it.
        changed = False
        for name, url in want.aliases().items():
            item = urltable_item(name, url)
            current = self._alias_item(name)
            if current is not None and _alias_matches(current, item):
                continue
            print(f"ipbl: {verb}{'update' if current is not None else 'add'} alias {name} ← {url}")
            changed = True
            if not self.check_mode and not self._alias_item_write(current, item):
                return False
        group = sorted(want.aliases())
        group_now = self._alias_item(GROUP_ALIAS)
        if group_now is None or sorted(_selected_list(group_now.get("content"))) != group:
            print(f"ipbl: {verb}set {GROUP_ALIAS} to {', '.join(group)}")
            changed = True
            if not self.check_mode:
                self._upsert_alias(GROUP_ALIAS, "network", group,
                                   "TAPPaaS: every IP blocklist (site.json ipBlocklists)")

        ifaces: list[str] = []
        for z in want.zones:
            spec = self.zones.get(z)
            try:
                iface = self._zone_to_interface(spec) if spec else None
            except InterfaceLookupError as exc:
                print(f"ipbl: zone '{z}' left out: {exc}")
                continue
            if iface and iface not in ifaces:
                ifaces.append(iface)
        wanted = [
            FirewallRule(description=WAN_RULE, action=RuleAction.BLOCK, interface="wan",
                         direction=RuleDirection.IN, ip_protocol=IpProtocol.BOTH,
                         source_net=GROUP_ALIAS, log=True, quick=True, sequence=SEQUENCE),
            FirewallRule(description=ZONES_RULE, action=RuleAction.BLOCK, interface=sorted(ifaces),
                         direction=RuleDirection.IN, ip_protocol=IpProtocol.BOTH,
                         destination_net=GROUP_ALIAS, log=True, quick=True, sequence=SEQUENCE),
        ]
        put = [r for r in wanted if r.interface and _rule_differs(rules.get(r.description), r)]
        for r in put:
            where = "the WAN" if r.description == WAN_RULE else ", ".join(want.zones)
            print(f"ipbl: {verb}block {'from' if r.description == WAN_RULE else 'to'} the lists on {where}")
        if stale:
            print(f"ipbl: {verb}remove alias(es) {', '.join(stale)}")
        if not changed and not put and not stale:
            print(f"ipbl: {len(want.urls)} list(s), blocked on the WAN and from {len(want.zones)} zone(s) — matches site.json")
            return True
        if self.check_mode:
            return True
        self.reconfigure_aliases()
        for r in put:
            self.fw.create_rule(r, apply=False)
        if put:
            self.fw.apply_changes()
        ok = all([self._delete_alias(a) for a in stale])
        self._finish_alias_deletes()
        return ok

    def _alias_item(self, name: str) -> dict | None:
        """The stored alias `name` (getItem's `alias`, with its uuid), or None."""
        found = self._alias_raw(f"getAliasUUID/{name}")
        uuid = (found or {}).get("uuid")
        if not isinstance(uuid, str) or not uuid:
            return None
        item = (self._alias_raw(f"getItem/{uuid}") or {}).get("alias")
        return {**item, "uuid": uuid} if isinstance(item, dict) else None

    def _alias_item_write(self, current: dict | None, item: dict) -> bool:
        cmd = f"setItem/{current['uuid']}" if current else "addItem"
        res = self._alias_raw(cmd, "post", {"alias": item})
        if not res or res.get("result") != "saved":
            print(f"ERROR: ipbl: alias {item['name']}: {cmd} returned {res}", file=sys.stderr)
            return False
        return True

    def _upsert_alias(
        self, name: str, alias_type: str, addresses: list[str], description: str
    ) -> None:
        """Create or update an OPNsense alias (idempotent — matched by name).

        `reload` stays False deliberately: it triggers a filter reload, which
        rewrites the RULES and does not resolve an alias into its pf table.
        Table population is a separate job (`update_tables.py`, reached through
        the alias reconfigure endpoint) — see `reconfigure_aliases`, which the
        apply pipeline calls once after the whole alias set rather than paying
        for a reload per alias.
        """
        if self.check_mode:
            info(f"[check] +alias {name} ({alias_type}) → {addresses}")
            return
        current = self._alias_current(name)
        if current is not None and current[1] != alias_type:
            # #660: the client module refuses a type change ("delete the current
            # one first"), and a delete is refused while a rule references the
            # alias. OPNsense itself changes the type in place, rules and all.
            self._retype_alias(current[0], name, alias_type, addresses, description)
            info(f"alias {name}: type {current[1]} → {alias_type}, changed in place")
            return
        params = {
            "name": name,
            "type": alias_type,
            "content": list(addresses),
            "description": description,
            "state": "present",
            "reload": False,
        }
        self.fw.client.run_module("alias", params=params)

    def _alias_raw(self, command: str, action: str = "get", data: dict | None = None):
        params: dict = {"module": "firewall", "controller": "alias",
                        "command": command, "action": action}
        if data is not None:
            params["data"] = data
        result = self.fw.client.run_module("raw", params=params)
        if not isinstance(result, dict):
            return None
        response = (result.get("result") or {}).get("response")
        return response if isinstance(response, dict) else None

    def _alias_current(self, name: str) -> tuple[str, str] | None:
        """(uuid, type) of the stored alias `name`, or None (absent or unreadable)."""
        try:
            found = self._alias_raw(f"getAliasUUID/{name}")
            uuid = (found or {}).get("uuid")
            if not isinstance(uuid, str) or not uuid:
                return None
            item = (self._alias_raw(f"getItem/{uuid}") or {}).get("alias") or {}
            types = item.get("type") if isinstance(item, dict) else None
            if not isinstance(types, dict):
                return None
            sel = [k for k, v in types.items() if isinstance(v, dict) and str(v.get("selected")) == "1"]
            return (uuid, sel[0]) if sel else None
        except Exception as exc:  # noqa: BLE001 — fall back to the plain upsert
            debug(f"could not read alias '{name}': {exc}")
            return None

    def _retype_alias(self, uuid: str, name: str, alias_type: str,
                      addresses: list[str], description: str) -> None:
        saved = self._alias_raw(f"setItem/{uuid}", "post", {"alias": {
            "enabled": "1", "name": name, "type": alias_type,
            "content": "\n".join(addresses), "description": description}})
        if not saved or saved.get("result") != "saved":
            raise RuntimeError(f"alias {name}: changing its type to {alias_type} was "
                               f"refused: {saved}")

    def reconfigure_aliases(self) -> None:
        """Resolve stored alias definitions into their pf tables.

        Storing an alias is not the same as applying it. A host alias only
        reaches the pf table its rules match on when the alias configuration is
        reconfigured; a filter reload rewrites rules and leaves the tables
        untouched. Without this call an alias can be correct in config.xml
        while its table is empty, and then every presence check passes — the
        rule is listed, correctly ordered — while the traffic it should permit
        is silently dropped.

        Measured before this was added: 7 module alias tables held zero
        addresses on one site, two of them referenced by live rules, with
        `verify-rules` reporting `missing=0` throughout.
        """
        if self.check_mode:
            info("[check] reconfigure aliases (resolve pf tables)")
            return
        self.fw.client.run_module(
            "raw",
            params={
                "module": "firewall",
                "controller": "alias",
                "command": "reconfigure",
                "action": "post",
            },
        )

    def _delete_alias(self, name: str) -> bool:
        if self.check_mode:
            info(f"[check] -alias {name}")
            return True
        try:
            self.fw.client.run_module(
                "alias",
                params={"name": name, "state": "absent", "reload": False},
            )
        except Exception as exc:
            warn(f"Failed to remove alias '{name}': {exc}")
            return False
        self._deleted_aliases.append(name)
        return True

    def _finish_alias_deletes(self) -> None:
        """Reconfigure the alias set once, then drop the deleted aliases' tables.

        A delete stored with reload=False leaves the alias in OPNsense's generated
        /usr/local/etc/filter_tables.conf, and the periodic table update keeps
        resolving it from there — re-creating the pf table and its file minutes
        after they were removed. Regenerating that list first is what makes the
        drop stick.
        """
        names, self._deleted_aliases = self._deleted_aliases, []
        if not names or self.check_mode:
            return
        try:
            self.reconfigure_aliases()
        except Exception as exc:  # the aliases are deleted; their tables can wait
            debug(f"alias reconfigure after deleting {', '.join(names)} failed: {exc}")
        for name in names:
            self._drop_alias_table(name)

    def _drop_alias_table(self, name: str) -> None:
        """Remove a deleted alias's pf table and its /var/db/aliastables file.

        OPNsense keeps both when an alias is deleted, and an alias recreated under
        the same name — a share declared again, or moved — starts from the stale
        addresses in that file until its next resolution. Waits (up to 30 s) for the
        regenerated filter_tables.conf to stop listing the alias, since a table
        dropped while it is listed is re-created. Best effort: the alias itself is
        already gone, so a failure here is only debug.
        """
        if not all(c.isalnum() or c == "_" for c in name):
            return
        try:
            r = _firewall_ssh(self.config.firewall,
                              f"for i in $(seq 15); do grep -q '<name>{name}</name>' /usr/local/etc/filter_tables.conf || break; sleep 2; done; "
                              f"grep -q '<name>{name}</name>' /usr/local/etc/filter_tables.conf && {{ echo 'still listed in filter_tables.conf' >&2; exit 1; }}; "
                              f"pfctl -t {name} -T kill 2>/dev/null; rm -f /var/db/aliastables/{name}.*\n",
                              timeout=60.0)
            if r.returncode != 0:
                warn(f"could not drop the pf table of deleted alias '{name}': {(r.stderr or '').strip()}")
        except Exception as exc:  # ssh missing, timeout — the alias is deleted regardless
            debug(f"could not drop the table of alias '{name}': {exc}")

    def _alias_is_orphan(self, alias_name: str, exclude_module: str) -> bool:
        """Return True if no rule outside `exclude_module` references `alias_name`.

        Scans both manual rules (``tappaas-module:``) and auto-pinholes
        (``tappaas-svcdep:``).
        """
        exclude_prefixes = tuple(
            f"{p}:{exclude_module}:" for p in MODULE_RULE_PREFIXES
        )
        seen: set[str] = set()
        for prefix in MODULE_RULE_PREFIXES:
            for r in self.fw.list_rules(search_pattern=f"{prefix}:"):
                key = getattr(r, "uuid", None) or r.description
                if key in seen:
                    continue
                seen.add(key)
                if r.description.startswith(exclude_prefixes):
                    continue
                if alias_name in _net_names(r.source_net) | _net_names(r.destination_net):
                    return False
        return True

    def _revert(self, revision) -> None:
        # create_savepoint() returns {"result": {"response": {"revision": "..."}}}
        rev_id = ""
        if isinstance(revision, dict):
            rev_id = (
                revision.get("result", {}).get("response", {}).get("revision")
                or revision.get("revision")
                or ""
            )
        if not rev_id:
            warn("Cannot revert: no revision id in savepoint response")
            return
        try:
            self.fw.client.run_module(
                "raw",
                params={
                    "module": "firewall",
                    "controller": "filter",
                    "command": f"revert/{rev_id}",
                    "action": "post",
                },
            )
        except Exception as exc:
            error(f"Savepoint revert failed: {exc}")

    # ── firewallType: "NONE" fallback ───────────────────────────────────

    def _emit_manual_instructions(self, module: ModuleSpec) -> None:
        info(
            f"network:rules — firewallType is NONE for module '{module.vmname}'. "
            f"Manual firewall configuration required."
        )
        info("")
        if module.ingress:
            info(f"INGRESS to {module.vmname} ({module.vmname}.{module.zone0}.{DEFAULT_DOMAIN_SUFFIX}):")
            for entry in module.ingress:
                src = self._render_peer(entry.get("from", ""))
                proto = _normalize_protocol(entry.get("protocol"))
                ports = ",".join(str(p) for p in entry.get("ports", []))
                info(
                    f"  PASS  {src:30s} → {module.vmname}:{ports}/{proto}   "
                    f"\"{entry.get('description', '')}\""
                )
        if module.egress:
            info("")
            info(f"EGRESS from {module.vmname}:")
            for entry in module.egress:
                dst = self._render_peer(entry.get("to", ""))
                proto = _normalize_protocol(entry.get("protocol"))
                ports = ",".join(str(p) for p in entry.get("ports", []))
                info(
                    f"  PASS  → {dst:30s} :{ports}/{proto}   "
                    f"\"{entry.get('description', '')}\""
                )

        # Auto-pinholes from the declared coordinates + the provider's
        # pinhole.json (#173, #632). Shares _auto_pinhole_candidates with the
        # compile pass, so NONE-mode output cannot drift from what would
        # actually be installed — which is the whole point of this view.
        auto_descriptions: list[str] = []

        def _policy_blocked(dep, origin, provider, provider_zone):
            warn(
                f"{module.vmname}: {origin} '{dep}' would need a pinhole "
                f"from zone '{module.zone0}' into '{provider.zone0}', but "
                f"'{module.zone0}' is not in "
                f"{provider.zone0}.pinhole-allowed-from = "
                f"{provider_zone.pinhole_allowed_from}. Skipped."
            )

        for _dep, _origin, provider, service, port_specs in self._auto_pinhole_candidates(
            module, on_policy_block=_policy_blocked
        ):
            for spec in port_specs:
                port = spec.get("port")
                proto = _normalize_protocol(spec.get("protocol"))
                desc = spec.get("description") or service
                auto_descriptions.append(
                    f"  PASS  {module.vmname:20s} → "
                    f"{provider.vmname:20s}:{port}/{proto}   \"{desc}\""
                )
        if auto_descriptions:
            info("")
            info(f"AUTO-PINHOLES (derived from the declarations) for {module.vmname}:")
            for line in auto_descriptions:
                info(line)
        info("")
        info("No automated changes were made.")

    def _render_peer(self, peer: str) -> str:
        if not peer:
            return ""
        if peer == "internet":
            return "internet (0.0.0.0/0)"
        if peer.startswith("alias:"):
            return f"alias:{peer[len('alias:'):]}"
        if peer in self.zones:
            return f"{peer} ({self.zones[peer].ip_network})"
        return f"{peer} (module)"

    # ── Sequence map artifact ────────────────────────────────────────────

    def _read_sequence_map(self) -> dict:
        """The sequence map (#162), or an empty one when there is none yet."""
        if not self.sequence_map_file or not self.sequence_map_file.exists():
            return {}
        try:
            with open(self.sequence_map_file) as f:
                return json.load(f)
        except (OSError, ValueError) as exc:
            warn(f"Could not read the sequence map {self.sequence_map_file}: {exc}")
            return {}

    def _save_sequence_map(self, modules: dict) -> None:
        # Entries for modules no longer deployed are dropped: a stale entry
        # would report a collision with a module that is gone.
        modules = {n: m for n, m in modules.items()
                   if (self.modules_dir / f"{n}.json").is_file()}
        doc = {
            "version": 1,
            "generated": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            "note": "Written by rules-manager after every add-rules, reconcile and remove-rules; "
                    "regenerated from the module configs, not read back as configuration — "
                    "except `covered`, which a zone change re-checks (recheck-covered).",
            "bands": {
                "ingress": {"start": BAND_INGRESS_BASE,
                            "end": BAND_INGRESS_BASE + SLOT_COUNT * SLOT_SIZE - 1,
                            "slot_size": SLOT_SIZE},
                "egress": {"start": BAND_EGRESS_BASE,
                           "end": BAND_EGRESS_BASE + SLOT_COUNT * SLOT_SIZE - 1,
                           "slot_size": SLOT_SIZE},
            },
            "modules": dict(sorted(modules.items())),
        }
        self.sequence_map_file.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.sequence_map_file.with_suffix(".json.tmp")
        with open(tmp, "w") as f:
            json.dump(doc, f, indent=2)
        tmp.replace(self.sequence_map_file)

    def _write_sequence_map(
        self, module: ModuleSpec, rules: list[ModuleFirewallRule]
    ) -> None:
        if not self.sequence_map_file:
            return
        try:
            modules = dict(self._read_sequence_map().get("modules") or {})
            slot = stable_hash_index(module.vmname)
            # Two modules in one slot share sequence numbers. Their rules are all
            # passes, so nothing is lost — but the map can no longer tell them
            # apart by sequence, and an operator should know.
            sharing = sorted(n for n, m in modules.items()
                             if n != module.vmname and m.get("slot") == slot
                             and (self.modules_dir / f"{n}.json").is_file())
            if sharing:
                warn(f"{module.vmname}: rule slot {slot} is shared with {', '.join(sharing)} — "
                     "their rules use the same sequence numbers (all passes: no rule is lost)")
            modules[module.vmname] = {
                "slot": slot,
                "ingress_range": [BAND_INGRESS_BASE + slot * SLOT_SIZE,
                                  BAND_INGRESS_BASE + slot * SLOT_SIZE + SLOT_SIZE - 1],
                "egress_range": [BAND_EGRESS_BASE + slot * SLOT_SIZE,
                                 BAND_EGRESS_BASE + slot * SLOT_SIZE + SLOT_SIZE - 1],
                "ingress_used": [r.sequence for r in rules if r.direction == "ingress"],
                "egress_used": [r.sequence for r in rules if r.direction == "egress"],
                "covered": list(self._covered),
            }
            self._save_sequence_map(modules)
        except Exception as exc:
            warn(f"Could not update sequence-map artifact: {exc}")

    def _forget_in_sequence_map(self, vmname: str) -> None:
        if not self.sequence_map_file:
            return
        try:
            modules = dict(self._read_sequence_map().get("modules") or {})
            if modules.pop(vmname, None) is not None or modules:
                self._save_sequence_map(modules)
        except Exception as exc:
            warn(f"Could not update sequence-map artifact: {exc}")

    def list_slots(self) -> dict:
        """The sequence map as list-slots shows it: slots, use, sharing, covered rules."""
        doc = self._read_sequence_map()
        modules = doc.get("modules") or {}
        by_slot: dict[int, list[str]] = {}
        for n, m in modules.items():
            by_slot.setdefault(m.get("slot"), []).append(n)
        return {
            "generated": doc.get("generated"),
            "modules": modules,
            "shared": {s: sorted(ns) for s, ns in by_slot.items() if len(ns) > 1},
        }


def _extract_module(description: str) -> str:
    parts = description.split(":")
    return parts[1] if len(parts) >= 2 else ""


def _canonical_part(description: str) -> str:
    """Canonical ``tappaas-…`` identity of a stored rule description.

    ``_to_firewall_rule`` records OPNsense rule descriptions as
    ``"{canonical} | {freetext}"`` (e.g. the human ingress description), but the
    compile step keys rules by the bare canonical form. Comparisons (verify and
    reconcile-prune) must therefore strip the ``" | <freetext>"`` suffix from the
    live description, or every described rule reads as simultaneously missing and
    extra — and reconcile prunes rules it just (re)created (#246).
    """
    return description.split("|", 1)[0].strip()


# ─────────────────────────────────────────────────────────────────────────────
# CLI
# ─────────────────────────────────────────────────────────────────────────────


def _render_effective(authored: Path) -> bool:
    """Ask network-manager to re-render the effective zones next to `authored`.

    Offline (it touches no plane). False when network-manager is not there or
    the render fails, e.g. on an environment link that does not resolve.
    """
    try:
        r = subprocess.run(
            ["network-manager", "render", "--zones", str(authored)],
            capture_output=True, text=True, timeout=60,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return r.returncode == 0


def _find_zones_file(explicit: str | None) -> Path:
    if explicit:
        return Path(explicit)
    # ADR-014 D-C4: zones.json is the AUTHORED document; environment links are
    # resolved into zones.effective.json by network-manager. Pinhole and egress
    # validation must see the RESOLVED graph, or an edge a client zone gets via
    # its environment link would look absent here. Fall back to the authored file on
    # a system that predates ADR-014 (or before the first render).
    #
    # STALENESS GUARD: the effective document is only trustworthy while it is at
    # least as new as the authored one. Anything that writes zones.json WITHOUT
    # going through network-manager leaves it behind — an operator hand-edit, or
    # network/test.sh --deep, which jq-merges its probe zones straight into
    # zones.json. Preferring a stale render there would validate module rules
    # against a zone graph that no longer exists. When it is older we use the
    # authored file: its only loss is the environment-derived edges, which is far
    # safer than a wholesale out-of-date view.
    for eff, authored in (
        (Path("/home/tappaas/config/zones.effective.json"), Path("/home/tappaas/config/zones.json")),
        (Path("zones.effective.json"), Path("zones.json")),
    ):
        if eff.is_file() and authored.is_file():
            if eff.stat().st_mtime >= authored.stat().st_mtime:
                return eff
            # Stale: re-render it rather than lose the environment-derived edges —
            # without them a reconcile prunes the pinholes they allow. Only if
            # that fails is the authored file used (review D13).
            if _render_effective(authored) and eff.stat().st_mtime >= authored.stat().st_mtime:
                print(f"[Info] {eff} was older than {authored} — re-rendered it.",
                      file=sys.stderr)
                return eff
            # STDERR, not warn(): warn() prints to STDOUT, and this function is
            # reached in `--output json` mode too — a warning line prepended to
            # the JSON makes it unparseable. That corrupted the machine-readable
            # output and aborted the deep suite at the first `jq` that read it.
            print(
                f"[Warning] {eff} is older than {authored} — using the authored file. "
                "Run `network-manager reconcile` to re-render it.",
                file=sys.stderr,
            )
            return authored
        if eff.is_file():
            return eff

    candidates = [
        Path("/home/tappaas/config/zones.json"),
        DEFAULT_ZONES_FILE,
        Path("zones.json"),
        Path("src/foundation/tappaas-cicd/manager/network-manager/zones.json"),
    ]
    for c in candidates:
        if c.is_file():
            return c
    error(
        "Could not locate zones.json. Use --zones-file to specify the path."
    )
    sys.exit(2)


def _find_aliases_file(explicit: str | None) -> Path | None:
    if explicit:
        p = Path(explicit)
        return p if p.is_file() else None
    if DEFAULT_GLOBAL_ALIASES_FILE.is_file():
        return DEFAULT_GLOBAL_ALIASES_FILE
    return None


def _build_manager(args: argparse.Namespace) -> RulesManager:
    config_kwargs = {
        "firewall": args.firewall,
        "ssl_verify": not args.no_ssl_verify,
        "debug": args.debug,
    }
    if args.api_port is not None:
        config_kwargs["port"] = args.api_port
    if args.credential_file:
        config_kwargs["credential_file"] = args.credential_file
    config = Config(**config_kwargs)
    zones = load_zones(_find_zones_file(args.zones_file))
    global_aliases = load_global_aliases(_find_aliases_file(args.aliases_file))
    return RulesManager(
        config=config,
        zones=zones,
        modules_dir=Path(args.modules_dir),
        global_aliases=global_aliases,
        check_mode=args.check_mode,
        firewall_type=args.firewall_type,
    )


def _output(payload: dict, args: argparse.Namespace) -> None:
    if args.output == "json":
        json.dump(payload, sys.stdout, indent=2)
        sys.stdout.write("\n")


def main() -> int:
    global_parser = argparse.ArgumentParser(add_help=False)
    global_parser.add_argument("--firewall", default=os.environ.get("OPNSENSE_HOST", "firewall.mgmt.internal"),
                                help="OPNsense firewall hostname (default: firewall.mgmt.internal)")
    global_parser.add_argument("--api-port", type=int, default=None, help="OPNsense API port")
    global_parser.add_argument("--no-ssl-verify", action="store_true", help="Skip TLS verification")
    global_parser.add_argument("--credential-file", help="Path to OPNsense API credential file")
    global_parser.add_argument("--zones-file", help="Path to zones.json")
    global_parser.add_argument("--aliases-file", help="Path to firewall/aliases.json")
    global_parser.add_argument("--modules-dir", default=str(DEFAULT_MODULES_DIR),
                                help="Directory containing <module>.json files")
    global_parser.add_argument("--check-mode", action="store_true",
                                help="Dry-run: report intended changes without applying")
    global_parser.add_argument("--output", choices=["text", "json"], default="text",
                                help="Output format (default: text)")
    global_parser.add_argument("--firewall-type", default="opnsense",
                                choices=["opnsense", "NONE"],
                                help="Firewall type (opnsense applies; NONE prints manual instructions)")
    global_parser.add_argument("--debug", action="store_true", help="Enable debug output")

    parser = StrictArgumentParser(
        prog="rules-manager",
        description="TAPPaaS per-module firewall rules manager",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        parents=[global_parser],
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    p_add = subparsers.add_parser("add-rules", parents=[global_parser],
                                    help="Compile and apply rules for a module")
    p_add.add_argument("module", help="Module name (consumer of network:rules)")

    p_rec = subparsers.add_parser("reconcile", parents=[global_parser],
                                    help="Diff live state against module.json; apply and prune")
    p_rec.add_argument("module", help="Module name")

    p_rm = subparsers.add_parser("remove-rules", parents=[global_parser],
                                   help="Remove all rules and aliases owned by a module")
    p_rm.add_argument("module", help="Module name")

    p_ver = subparsers.add_parser("verify-rules", parents=[global_parser],
                                    help="Verify rules exist in OPNsense")
    p_ver.add_argument("module", help="Module name")
    p_ver.add_argument("--deep", action="store_true",
                        help="Run connectivity probes in addition to rule presence")
    p_ver.add_argument("--detect-overlap", action="store_true",
                        help="Also report rules of this module that are shadowed, redundant or in "
                             "conflict with another rule (warnings only)")
    p_ov = subparsers.add_parser("overlaps", parents=[global_parser],
                                 help="Rules on the firewall that are shadowed, redundant or in conflict "
                                      "(read-only, warnings only)")
    p_ov.add_argument("--module", help="Only findings that involve this module's rules")

    p_ep = subparsers.add_parser("expected-pinholes", parents=[global_parser],
                                   help="Which auto-pinhole rules a consumer should carry, and why any are not")
    p_ep.add_argument("module", help="Consumer module name")
    p_ep.add_argument("--for", dest="coordinate",
                       help="Narrow to one provider:service coordinate (e.g. deconz:zigbee)")

    p_ls = subparsers.add_parser("list-rules", parents=[global_parser],
                                   help="List rules currently in OPNsense")
    p_ls.add_argument("--module", help="Filter by module name")
    p_ls.add_argument("--orphans", action="store_true",
                       help="Only rules whose module no longer exists on disk")

    subparsers.add_parser("list-slots", parents=[global_parser],
                          help="Each module's rule slot and sequences, shared slots, and the rules "
                               "left out because a zone edge covers them (the sequence map)")
    subparsers.add_parser("recheck-covered", parents=[global_parser],
                          help="Reconcile every module whose left-out rules a zone change has "
                               "uncovered (the network update runs this)")

    p_ca = subparsers.add_parser("create-alias", parents=[global_parser],
                                   help="Create or update an OPNsense alias")
    p_ca.add_argument("name", help="Alias name")
    p_ca.add_argument("--type", default="host",
                       choices=["host", "network", "port", "url"],
                       help="Alias type (default: host)")
    p_ca.add_argument("--addresses", required=True,
                       help="Comma-separated alias contents")
    p_ca.add_argument("--description", default="", help="Alias description")

    p_da = subparsers.add_parser("remove-alias", parents=[global_parser],
                                   help="Remove an OPNsense alias")
    p_da.add_argument("name", help="Alias name")

    p_ib = subparsers.add_parser("ip-blocklists", parents=[global_parser],
                                 help="Bring the IP blocklists (URL-table aliases, WAN-in and "
                                      "zones-out block rules) to site.json ipBlocklists")
    p_ib.add_argument("--config-dir", default=str(DEFAULT_MODULES_DIR),
                      help="Directory holding site.json (default: /home/tappaas/config)")

    # Global flags are attached (via parents=[global_parser]) to both the
    # top-level parser and every subparser, so each subparser carries its own
    # copy with the original default. argparse applies the chosen subparser's
    # defaults after the top-level namespace, which silently clobbers any
    # global flag placed *before* the subcommand token. Pre-parse the global
    # flags from anywhere on the command line and make them the authoritative
    # defaults so position no longer matters (#253).
    global_args, _ = global_parser.parse_known_args()
    parser.set_defaults(**vars(global_args))
    args = parser.parse_args()

    try:
        manager = _build_manager(args)
    except Exception as exc:
        error(f"Failed to initialise rules-manager: {exc}")
        return 2

    try:
        with manager:
            return _dispatch(args, manager)
    except FileNotFoundError as exc:
        error(str(exc))
        return 2
    except Exception as exc:
        error(f"Unhandled error: {exc}")
        if args.debug:
            raise
        return 1


def _print_overlaps(rep) -> list[dict]:
    """Print an overlap report (#160) as warnings; return it as JSON-ready dicts."""
    for f in rep.findings:
        (warn if f.kind != "redundant" else info)(f"  {f.kind} on {f.interface}: {f.text()}")
    for d in rep.unresolved:
        debug(f"  not analysed (a name could not be resolved): {d}")
    info(f"overlaps: {rep.analysed} rule(s) analysed, {len(rep.findings)} finding(s)"
         + (f", {len(rep.unresolved)} not analysable" if rep.unresolved else ""))
    return [{"kind": f.kind, "interface": f.interface, "rule": f.rule.description,
             "sequence": f.rule.sequence, "by": f.by.description, "by_sequence": f.by.sequence,
             "text": f.text()} for f in rep.findings]


def _dispatch(args: argparse.Namespace, manager: RulesManager) -> int:
    # When the caller asked for JSON, suppress info() log output so the JSON
    # document is the only thing on stdout (jq-friendly).
    if args.output == "json":
        os.environ["TAPPAAS_SILENT"] = "1"
    cmd = args.command
    if cmd == "ip-blocklists":
        site_file = Path(args.config_dir) / "site.json"
        site = json.loads(site_file.read_text()) if site_file.is_file() else {}
        with open(_find_zones_file(args.zones_file)) as f:
            zones_raw = json.load(f)
        return 0 if manager.ip_blocklists(site, zones_raw) else 1

    if cmd == "add-rules":
        result = manager.add_rules(args.module)
        if result.errors:
            return 1
        info(
            f"{result.module}: applied={result.applied} "
            f"aliases={result.aliases_created}"
        )
        _output({"module": result.module, "applied": result.applied,
                  "aliases_created": result.aliases_created,
                  "errors": [str(e) for e in result.errors]}, args)
        return 0

    if cmd == "reconcile":
        result = manager.reconcile(args.module)
        if result.errors:
            return 1
        # aliases counts upserts, not changes: a run that applied and deleted
        # no rule changed nothing an operator needs to read.
        (info if result.applied or result.deleted else debug)(
            f"{result.module}: applied={result.applied} deleted={result.deleted} "
            f"aliases={result.aliases_created}"
        )
        _output({"module": result.module, "applied": result.applied,
                  "deleted": result.deleted,
                  "aliases_created": result.aliases_created,
                  "errors": [str(e) for e in result.errors]}, args)
        return 0

    if cmd == "remove-rules":
        result = manager.remove_rules(args.module)
        info(
            f"{result.module}: deleted={result.deleted} "
            f"aliases_removed={result.aliases_removed}"
        )
        _output({"module": result.module, "deleted": result.deleted,
                  "aliases_removed": result.aliases_removed}, args)
        return 0

    if cmd == "verify-rules":
        result = manager.verify_rules(args.module, deep=args.deep)
        info(f"{result.module}: desired={result.desired} present={result.present} "
             f"missing={len(result.missing)} extra={len(result.extra)} "
             f"empty_tables={len(result.empty_tables)}")
        for d in result.missing:
            warn(f"  missing: {d}")
        for d in result.extra:
            warn(f"  extra:   {d}")
        for d in result.empty_tables:
            error(f"  empty table: {d} — rule matches on it but pf table has no members")
        overlaps = []
        if args.detect_overlap:
            overlaps = _print_overlaps(manager.detect_overlaps(args.module))
        _output({"module": result.module, "desired": result.desired,
                  "present": result.present, "missing": result.missing,
                  "extra": result.extra, "empty_tables": result.empty_tables,
                  "overlaps": overlaps, "ok": result.ok}, args)
        return 0 if result.ok else 1

    if cmd == "overlaps":
        found = _print_overlaps(manager.detect_overlaps(args.module))
        _output({"findings": found}, args)
        return 0

    if cmd == "expected-pinholes":
        # Read-only: this asks the compile-side predicate and makes no firewall
        # query of its own. What SHOULD exist is a property of the configs and
        # zones.json alone — asking the firewall would only tell us what does.
        expectation = manager.expected_pinholes(args.module, args.coordinate)
        for d in expectation.rules:
            info(f"  expected: {d}")
        for dep, reason in expectation.skipped:
            info(f"  no pinhole for {dep}: {reason}")
        _output({"consumer": expectation.consumer, "rules": expectation.rules,
                  "skipped": [{"coordinate": d, "reason": r}
                              for d, r in expectation.skipped]}, args)
        return 0

    if cmd == "list-rules":
        rules = manager.list_rules(module_name=args.module, orphans=args.orphans)
        for r in rules:
            info(f"  {r.description}  (seq={r.sequence}, iface={r.interface})")
        _output({"count": len(rules),
                  "rules": [{"description": r.description, "sequence": r.sequence,
                              "interface": r.interface, "uuid": r.uuid}
                             for r in rules]}, args)
        return 0

    if cmd == "list-slots":
        slots = manager.list_slots()
        if not slots["modules"]:
            info("no sequence map yet — it is written by the first add-rules or reconcile")
        for name, m in sorted(slots["modules"].items(), key=lambda kv: kv[1].get("slot", 0)):
            used = len(m.get("ingress_used") or []) + len(m.get("egress_used") or [])
            covered = m.get("covered") or []
            info(f"  slot {m.get('slot'):>2}  {name:<20} ingress {m['ingress_range'][0]}-"
                 f"{m['ingress_range'][1]}  egress {m['egress_range'][0]}-{m['egress_range'][1]}  "
                 f"{used} rule(s)" + (f", {len(covered)} covered by a zone edge" if covered else ""))
            for c in covered:
                info(f"           covered: {c['rule']}  ({c['from']} -> {c['to']} by access-to)")
        for slot, names in sorted(slots["shared"].items()):
            warn(f"  slot {slot} is shared by {', '.join(names)}")
        _output(slots, args)
        return 0

    if cmd == "recheck-covered":
        done = manager.recheck_covered()
        (info if done else debug)(
            f"recheck-covered: {len(done)} module(s) "
            f"{'would be ' if args.check_mode else ''}reconciled" + (f": {', '.join(done)}" if done else ""))
        _output({"reconciled": done, "check_mode": bool(args.check_mode)}, args)
        return 0

    if cmd == "create-alias":
        addresses = [s.strip() for s in args.addresses.split(",") if s.strip()]
        manager.create_alias(args.name, args.type, addresses, args.description)
        info(f"alias '{args.name}' upserted ({args.type}: {addresses})")
        return 0

    if cmd == "remove-alias":
        ok = manager.remove_alias(args.name)
        return 0 if ok else 1

    error(f"Unknown command: {cmd}")
    return 2


if __name__ == "__main__":
    sys.exit(main())
