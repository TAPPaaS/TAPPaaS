#!/usr/bin/env bash
# test-service.sh <consumer> — the Stack manager's directories are on env-control.
. "$(dirname "${BASH_SOURCE[0]}")/_common.sh" "$@"
if vm "test -d /var/lib/tappaas/stack/${COMPONENT} && test -d /home/tappaas/config/${STACK}" 2>/dev/null; then
    info "  ${GN}✓${CL} env-control:stackHost: ${COMPONENT}'s directories are on ${HOSTVM}"
else
    error "  ✗ env-control:stackHost: ${COMPONENT}'s directories are missing on ${HOSTVM} (module-manager reconcile ${CONSUMER} --apply)"
    exit 1
fi
