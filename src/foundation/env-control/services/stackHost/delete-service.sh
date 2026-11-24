#!/usr/bin/env bash
# delete-service.sh <consumer> — the Stack manager is gone from env-control: its
# /var/lib/tappaas/stack/<component>/ goes, so the Environment Console stops
# offering it (ADR-054 D7). ~tappaas/config/<stack>/ stays, so a reinstall finds
# the desired state it left, and the modules keep their configuration (D2).
. "$(dirname "${BASH_SOURCE[0]}")/_common.sh" "$@"
if [[ "${DRY_RUN}" -eq 1 ]]; then
    info "  [dry-run] env-control:stackHost: would remove /var/lib/tappaas/stack/${COMPONENT} on ${HOSTVM}"
    exit 0
fi
vm "rm -rf -- /var/lib/tappaas/stack/${COMPONENT}" \
    || warn "  env-control:stackHost: could not remove /var/lib/tappaas/stack/${COMPONENT} on ${HOSTVM} — remove it by hand"
info "  ${GN}✓${CL} env-control:stackHost: ${COMPONENT} removed from ${HOSTVM}; ~tappaas/config/${STACK} kept"
