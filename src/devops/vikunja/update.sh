#!/usr/bin/env bash
# TAPPaaS Module: vikunja — Update
#
# The NixOS configuration is built and applied by templates:nixos (update-os.sh)
# on every install and update, before this runs: it brings Vikunja to the
# pinned package and rebuilds its environment (sign-in, local settings). This
# waits for Vikunja to answer and says where it is.
#
# Sourced by install.sh. Usage: ./update.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

VMNAME="$(get_config_value 'vmname' "${1:-vikunja}")"
ZONE0NAME="$(get_config_value 'zone0' 'srvWork')"
HOST="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 -o BatchMode=yes)
vm() { ssh "${SSH_OPTS[@]}" "tappaas@${HOST}" "$@"; }

debug "  vikunja: waiting for the API on ${HOST}"
# A first start creates the database schema: give it two minutes.
for _i in $(seq 1 24); do
    vm "curl -sf --max-time 5 http://localhost:3456/api/v1/info >/dev/null" 2>/dev/null && break
    [[ ${_i} -eq 24 ]] && { warn "  Vikunja did not answer within 2 minutes — see journalctl -u vikunja on the VM"; exit 0; }
    sleep 5
done
VERSION="$(vm "curl -sf --max-time 5 http://localhost:3456/api/v1/info | jq -r '.version // empty'" 2>/dev/null || true)"
info "  ${GN}✓${CL} Vikunja ${VERSION#v} answers on ${HOST}"

URL="$(vm "jq -r 'select(.proxyPublished != false) | .proxyDomain // empty' /etc/nixos/vikunja.json" 2>/dev/null || true)"
if [[ -n "${URL}" ]]; then URL="https://${URL}"; else URL="http://${HOST}:3456"; fi
install_note "  Open ${URL} — Sign in with Authentik"
