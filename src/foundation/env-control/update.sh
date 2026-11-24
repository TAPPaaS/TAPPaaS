#!/usr/bin/env bash
# update.sh — env-control: check the control plane's directories are there.
# The OS is rebuilt by the nightly run like every NixOS module (ADR-054 D9);
# the Stack managers on it are modules of their own and update themselves.
set -euo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

VMNAME="$(get_config_value 'vmname' "${1:-env-control}")"
ZONE0NAME="$(get_config_value 'zone0' 'srv')"
ENVIRONMENT="$(get_config_value 'environment' '')"
HOST="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 -o BatchMode=yes)
vm() { ssh "${SSH_OPTS[@]}" "tappaas@${HOST}" "$@"; }

for _i in $(seq 1 60); do
    vm "test -d /var/lib/tappaas/stack && test -d /home/tappaas/config" 2>/dev/null && break
    [[ ${_i} -eq 60 ]] && die "  ${VMNAME}: /var/lib/tappaas/stack or ~tappaas/config is missing after 5 minutes — see systemd-tmpfiles on the VM"
    sleep 5
done
info "  ${GN}✓${CL} ${VMNAME} is ready for Stack managers"
install_note "  ${VMNAME} is ${ENVIRONMENT:-the environment}'s control plane: ${HOST}"
