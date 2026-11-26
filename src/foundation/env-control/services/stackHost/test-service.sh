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
# Its Environment CMDB token (ADR-054 D13), once the OS has the CMDB: the
# CMDB's copy and its own the same.
if vm "id -u env-cmdb >/dev/null 2>&1" 2>/dev/null; then
    if vm "sudo test -s '/var/lib/env-cmdb/tokens/${COMPONENT}' && sudo cmp -s '/var/lib/env-cmdb/tokens/${COMPONENT}' '${D}/credentials/cmdb-token'" 2>/dev/null; then
        info "  ${GN}✓${CL} env-control:stackHost: ${COMPONENT} holds its Environment CMDB token"
    else
        error "  ✗ env-control:stackHost: ${COMPONENT} has no Environment CMDB token, or two that differ (module-manager reconcile ${CONSUMER} --apply)"
        exit 1
    fi
fi
# The foundation-manager's certificate for the peer: there, and not readable by tappaas.
if [[ "${COMPONENT}" == "foundation-manager" ]]; then
    if vm "sudo test -s '${PEER_DIR}/peer.pem' && sudo test -s '${PEER_DIR}/peer.key' && ! test -r '${PEER_DIR}/peer.key'" 2>/dev/null; then
        info "  ${GN}✓${CL} env-control:stackHost: ${COMPONENT} holds its certificate for the foundation peer, its key not readable by tappaas"
    else
        error "  ✗ env-control:stackHost: ${COMPONENT} has no certificate for the foundation peer, or its key is readable by tappaas (module-manager reconcile ${CONSUMER} --apply)"
        exit 1
    fi
fi
