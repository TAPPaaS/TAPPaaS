#!/usr/bin/env bash
# TAPPaaS Module: static-target — Update
#
# The NixOS configuration is built and applied by templates:nixos (update-os.sh)
# before this runs. This puts follow.sh and configure.sh on the VM as
# /var/lib/static-target/bin/follow and bin/configure (root's, 0755: the Stack
# manager's key may run configure through sudo and nothing else), and checks
# that the web server answers. What it follows is the Stack manager's to say
# (target add); until then it serves nothing and says so.
#
# Sourced by install.sh. Usage: ./update.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VMNAME="$(get_config_value 'vmname' "${1:-static-target}")"
ZONE0NAME="$(get_config_value 'zone0' 'srv')"
HOST="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 -o BatchMode=yes)
vm() { ssh "${SSH_OPTS[@]}" "tappaas@${HOST}" "$@"; }

for f in follow configure; do
    vm "sudo install -m 0755 -o root -g root /dev/stdin /var/lib/static-target/bin/${f}" < "${HERE}/${f}.sh" \
        || { error "could not put ${f} on ${HOST}"; exit 1; }
done
info "  ${GN}✓${CL} follow and configure are on ${HOST}"

for _i in $(seq 1 12); do
    code="$(vm "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8080/" 2>/dev/null || true)"
    [[ "${code}" =~ ^(200|403|404)$ ]] && break
    [[ ${_i} -eq 12 ]] && { warn "  the web server on ${HOST}:8080 did not answer: journalctl -u nginx on ${HOST}"; exit 0; }
    sleep 5
done
if vm "sudo test -s /var/lib/static-target/settings.json" 2>/dev/null; then
    info "  ${GN}✓${CL} ${HOST} follows $(vm "sudo jq -r '.repository + \" \" + .line' /var/lib/static-target/settings.json" 2>/dev/null)"
else
    info "  ${HOST} answers on 8080 and follows nothing yet: the devops Stack's manager tells it what to follow (target add)"
fi
