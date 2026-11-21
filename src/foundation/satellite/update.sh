#!/usr/bin/env bash
#
# TAPPaaS satellite module update (ADR-010 §8.4.2)
#
# A managed satellite (the default) is a Debian machine the sweep patches like
# any other: its OPNsense edge rules and DNS entry are re-ensured, the nodes'
# path to it opened exactly while it is the Site's PBS Host (§8.4.3), the SSH
# passthrough to the mothership open exactly while `sshPort` is set (§4.4.2),
# the relayed modules' mail carried exactly while `mail-relay` is (§8.4.11),
# then the debianhost update runs against it (apt full-upgrade; a reboot only
# when authorized, else DEFERRED). A locked-down satellite (`management: unmanaged`, §8.4.4) patches
# itself and admits no login from home: there is nothing to do, and the sweep
# does not call this for it.
#
# Usage: ./update.sh <instance>
#
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
. "${HERE}/lib/satellite-lib.sh"

sat_load "${1:?usage: ./update.sh <instance>}"
if [[ "${SAT_MGMT}" == unmanaged ]]; then
    info "${INSTANCE} is locked down (unmanaged): it patches itself; nothing to update from here"
    exit 0
fi
[[ -n "$(jq -r '.address // empty' "${SAT_CFG}")" ]] \
    || die "${INSTANCE} records no 'address' — a satellite set up before satellites recorded their address is converted by hand first (satellite/INSTALL.md, 'Converting an existing satellite')"
sat_edge_rules_ensure || warn "  OPNsense edge rules for ${SAT_ROLES} could not be ensured"
sat_dns_ensure || warn "  ${SAT_NAME}.${SAT_DNS_ZONE}.internal could not be registered at the tunnel end"
# The Site's PBS on it (ADR-010 §8.4.3): the nodes' path open exactly while it is.
if sat_is_pbs_host; then sat_pbs_path open; else sat_pbs_path close; fi
# The paths through it into the Site — SSH to the mothership (sshPort, ADR-010
# §4.4.2) and a module's mail (mail-relay, §8.4.11): open exactly while configured.
sat_paths_converge || die "  the paths through the satellite could not be converged (see above)"
# It watches the home site from outside (ADR-031 P3).
sat_pulse_ensure || warn "  the satellite does not watch the home site (see above)"
exec "${HERE}/../debianhost/update.sh" "${INSTANCE}"
