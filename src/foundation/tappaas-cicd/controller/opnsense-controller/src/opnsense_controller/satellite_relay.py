"""Which satellite relays a module's mail (ADR-010 §8.4.11, #953).

A satellite with the `mail-relay` role names the modules it carries in
`mailRelay.modules`. For such a module the firewall takes its port forwards on
the satellite tunnel's own interface (network:nat, reply-to its gateway) and
policy-routes its outbound SMTP to that gateway (network:rules). The satellite
module owns the interface and the gateway; this derives their names exactly as
it does (satellite/lib/satellite-lib.sh: sat_tunnel_ifdescr, sat_tunnel_gw).

TAPPAAS_RELAY_EXCLUDE lists satellite instances to ignore — one being taken down.

A relayed module never falls back to the WAN: it is relayed when its natVia is
"satellite" (the satellite sets it on the modules it names) or a satellite's
config names it. While no satellite carries it, it is HELD (`held_reason`): no
forwards (network:nat) and no outbound SMTP rule (network:rules) at all.
"""

from __future__ import annotations

import json
import os
import re
from dataclasses import dataclass
from pathlib import Path

RELAY_ROLE = "mail-relay"
# The TCP ports a relayed module sends out through the satellite.
MAIL_OUT_PORTS = frozenset({25})
# The OPNsense end of a satellite tunnel (satellite/lib/provision.sh SAT_HOME_ADDR).
DEFAULT_HOME_ADDR = "10.255.0.1"


@dataclass(frozen=True)
class Relay:
    """The satellite carrying a module's mail, as the firewall knows it."""

    instance: str       # config/<instance>.json
    name: str           # the name OPNsense knows it by (tappaas-edge-<name>)
    interface: str      # the tunnel's interface description, SAT_<NAME>
    gateway: str        # the tunnel's gateway, SAT_<NAME>_GW
    home_addr: str      # the tunnel's home address, where forwards arrive


def tunnel_ifdescr(name: str) -> str:
    """SAT_<NAME>: upper case, anything but A-Z0-9 as '_', the name cut at 24."""
    return "SAT_" + re.sub(r"[^A-Z0-9]", "_", name.upper())[:24]


def tunnel_gateway(name: str) -> str:
    return tunnel_ifdescr(name) + "_GW"


def _excluded() -> set[str]:
    return set((os.environ.get("TAPPAAS_RELAY_EXCLUDE") or "").split())


class RelayConflict(ValueError):
    """Two satellites claim the same module."""


def relaying_satellite(config_dir: Path, module: str) -> Relay | None:
    """The satellite whose mail-relay names `module`, or None.

    Raises RelayConflict when more than one does: the module's mail would have
    two ways out and its forwards two places to be.
    """
    found: list[Relay] = []
    excluded = _excluded()
    for path in sorted(Path(config_dir).glob("*.json")):
        try:
            data = json.loads(path.read_text())
        except (OSError, ValueError):
            continue
        if not isinstance(data, dict):
            continue
        if RELAY_ROLE not in (data.get("roles") or []):
            continue
        if module not in ((data.get("mailRelay") or {}).get("modules") or []):
            continue
        if path.stem in excluded:
            continue
        name = data.get("name") or path.stem
        found.append(Relay(instance=path.stem, name=name, interface=tunnel_ifdescr(name),
                           gateway=tunnel_gateway(name),
                           home_addr=os.environ.get("SAT_HOME_ADDR") or DEFAULT_HOME_ADDR))
    if len(found) > 1:
        raise RelayConflict(
            f"{module} is relayed by more than one satellite "
            f"({', '.join(r.instance for r in found)}) — name it in one mailRelay.modules only")
    return found[0] if found else None


def nat_via(data: dict) -> str:
    """The module's natVia ("wan" by default): top-level, or in its network:nat block."""
    v = data.get("natVia") or ((data.get("config") or {}).get("network:nat") or {}).get("natVia")
    return v if isinstance(v, str) and v else "wan"


def naming_satellites(config_dir: Path, module: str) -> list[str]:
    """Every satellite instance whose mail-relay names `module`, an excluded one too."""
    out: list[str] = []
    for path in sorted(Path(config_dir).glob("*.json")):
        try:
            data = json.loads(path.read_text())
        except (OSError, ValueError):
            continue
        if (isinstance(data, dict) and RELAY_ROLE in (data.get("roles") or [])
                and module in ((data.get("mailRelay") or {}).get("modules") or [])):
            out.append(path.stem)
    return out


def held_reason(config_dir: Path, module: str, data: dict) -> str:
    """Why a relayed module's mail is held — no satellite carries it — or "".

    "" also when a satellite does relay it: whether its tunnel is wired is for
    the caller to ask the firewall.
    """
    if relaying_satellite(config_dir, module):
        return ""
    named = naming_satellites(config_dir, module)
    if named:
        return f"satellite {', '.join(named)} is being taken down"
    if nat_via(data) == "satellite":
        return "its natVia is satellite, and no satellite relays it"
    return ""
