#!/usr/bin/env bash
#
# TAPPaaS satellite module decommission (ADR-010 §8.4.5)
#
# Run only by `module-manager module delete <instance> --decommission`; a plain
# `delete` unregisters a machine and never calls this. Takes the Site's side of
# the satellite down — the OPNsense peer and tunnel server, and the edge rules
# when no other satellite needs them. The machine itself is never touched:
# destroying it is the operator's, in the provider's console.
#
# Works without the instance's config too (a failed install removed it): the
# Site's side is found by the satellite's name — the instance's, or the one
# given — and taken down; a name OPNsense has nothing under takes nothing down.
#
# Usage: ./delete.sh <instance> [name]
#
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
. "${HERE}/lib/satellite-lib.sh"

sat_load_or_name "${1:?usage: ./delete.sh <instance> [name]}" "${2:-}"
sat_decommission
