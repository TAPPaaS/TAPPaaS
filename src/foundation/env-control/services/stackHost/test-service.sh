#!/usr/bin/env bash
# test-service.sh <consumer> — the Stack manager's user and directories are on
# env-control, and its credentials are readable by it alone.
. "$(dirname "${BASH_SOURCE[0]}")/_common.sh" "$@"
D="/var/lib/tappaas/stack/${COMPONENT}"
_got="$(vm "id -u '${MGR_USER}' >/dev/null && stat -c '%U %a' '${D}/credentials' && stat -c '%G' '/home/tappaas/config/${STACK}'" 2>/dev/null | paste -sd' ' -)"
if [[ "${_got}" == "${MGR_USER} 700 ${STACK_GROUP}" ]]; then
    info "  ${GN}✓${CL} env-control:stackHost: ${COMPONENT} has its own user, its credentials are its alone"
else
    error "  ✗ env-control:stackHost: ${COMPONENT} on ${HOSTVM}: expected '${MGR_USER} 700 ${STACK_GROUP}', found '${_got:-nothing}' (module-manager reconcile ${CONSUMER} --apply)"
    exit 1
fi
