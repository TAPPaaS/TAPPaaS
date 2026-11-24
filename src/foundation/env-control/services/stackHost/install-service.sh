#!/usr/bin/env bash
# install-service.sh <consumer> — give a Stack manager its place on env-control:
# /var/lib/tappaas/stack/<component>/ for its executables and descriptor
# (ADR-054 D7), and ~tappaas/config/<stack>/ for its config and desired state
# (D12). The manager's own install puts its files there.
. "$(dirname "${BASH_SOURCE[0]}")/_common.sh" "$@"
if [[ "${DRY_RUN}" -eq 1 ]]; then
    info "  [dry-run] env-control:stackHost: would make /var/lib/tappaas/stack/${COMPONENT} and ~tappaas/config/${STACK} on ${HOSTVM}"
    exit 0
fi
vm "install -d -m 0755 /var/lib/tappaas/stack/${COMPONENT} && install -d -m 0750 /home/tappaas/config/${STACK}" \
    || die "env-control:stackHost: could not make ${COMPONENT}'s directories on ${HOSTVM}"
info "  ${GN}✓${CL} env-control:stackHost: ${COMPONENT} has /var/lib/tappaas/stack/${COMPONENT} and ~tappaas/config/${STACK} on ${HOSTVM}"
