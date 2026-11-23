#!/usr/bin/env bash
# TAPPaaS Module: leantime — Update
#
# The NixOS configuration is built and applied by templates:nixos (update-os.sh)
# before this runs: it brings the container to the pinned image, rebuilds
# Leantime's environment (sign-in, local settings), and leantime-setup installs
# or migrates the database. This waits for Leantime to answer and says where it
# is.
#
# Sourced by install.sh. Usage: ./update.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

VMNAME="$(get_config_value 'vmname' "${1:-leantime}")"
ZONE0NAME="$(get_config_value 'zone0' 'srvWork')"
HOST="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 -o BatchMode=yes)
vm() { ssh "${SSH_OPTS[@]}" "tappaas@${HOST}" "$@"; }

debug "  leantime: waiting for Leantime on ${HOST}"
# A first start pulls the image and installs the schema: give it ten minutes.
for _i in $(seq 1 120); do
    [[ "$(vm "systemctl is-active leantime-setup" 2>/dev/null)" == "active" ]] \
        && vm "curl -sf -o /dev/null --max-time 5 http://localhost/auth/login" 2>/dev/null && break
    [[ ${_i} -eq 120 ]] && { warn "  Leantime is not ready after 10 minutes — journalctl -u podman-leantime -u leantime-setup on the VM"; exit 0; }
    sleep 5
done
info "  ${GN}✓${CL} Leantime answers on ${HOST}"

URL="$(vm "sudo sed -n 's/^LEAN_APP_URL=//p' /run/leantime/env" 2>/dev/null || true)"
if [[ "$(vm "sudo grep -c '^LEAN_OIDC_ENABLE=true' /run/leantime/env" 2>/dev/null)" == 1 ]]; then
    install_note "  Open ${URL:-http://${HOST}} — Sign in with Authentik (owners: leantimeAdmins, after their first sign-in)"
else
    install_note "  Open ${URL:-http://${HOST}} — no Authentik sign-in yet: the local owner leantime-admin@tappaas.invalid (INSTALL.md)"
fi
if [[ "$(vm "test -s /etc/secrets/vikunja-tasks.env && echo yes" 2>/dev/null)" == "yes" ]]; then
    install_note "  The copy from Vikunja runs every ten minutes (journalctl -u vikunja-to-leantime on the VM)"
fi
