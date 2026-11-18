#!/usr/bin/env bash
# TAPPaaS Module: nix-cache — Update
#
# The NixOS configuration is built and applied by templates:nixos (update-os.sh)
# before this runs. This waits for Attic and ncps and says where they are.
#
# Sourced by install.sh. Usage: ./update.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

VMNAME="$(get_config_value 'vmname' "${1:-nix-cache}")"
ZONE0NAME="$(get_config_value 'zone0' 'srv')"
HOST="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 -o BatchMode=yes)
vm() { ssh "${SSH_OPTS[@]}" "tappaas@${HOST}" "$@"; }

for _i in $(seq 1 36); do
    vm "curl -sf --max-time 5 -o /dev/null http://localhost:8501/nix-cache-info && curl -s --max-time 5 -o /dev/null http://localhost:8080/" 2>/dev/null && break
    [[ ${_i} -eq 36 ]] && { warn "  Attic or ncps did not answer within 3 minutes — journalctl -u atticd -u ncps on the VM"; exit 0; }
    sleep 5
done
info "  ${GN}✓${CL} Attic and ncps answer on ${HOST}"

PUB="$(vm "jq -r 'select(.proxyPublished != false) | .config[\"network:proxy\"].proxyDomain // .proxyDomain // empty' /etc/nixos/nix-cache.json" 2>/dev/null || true)"
URL="${PUB:+https://${PUB}/}"
install_note "  Attic: ${URL:-http://${HOST}:8080/} (tokens: sudo atticd-atticadm make-token on the VM); ncps: http://${HOST}:8501"
