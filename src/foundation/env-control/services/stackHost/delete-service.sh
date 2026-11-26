#!/usr/bin/env bash
# delete-service.sh <consumer> — the Stack manager is gone from env-control: its
# /var/lib/tappaas/stack/<component>/ (credentials included) and its user go, so
# the Environment Console stops offering it (ADR-054 D7). ~tappaas/config/<stack>/
# and the group stack-<stack> stay, so a reinstall finds the desired state it
# left, and the modules keep their configuration (D2).
. "$(dirname "${BASH_SOURCE[0]}")/_common.sh" "$@"
if [[ "${DRY_RUN}" -eq 1 ]]; then
    info "  [dry-run] env-control:stackHost: would remove /var/lib/tappaas/stack/${COMPONENT} and the user ${MGR_USER} on ${HOSTVM}"
    exit 0
fi
vm "sudo rm -rf -- '/var/lib/tappaas/stack/${COMPONENT}'; sudo rm -f '/var/lib/env-cmdb/tokens/${COMPONENT}'; sudo rm -f '/nix/var/nix/gcroots/stack-${COMPONENT}'; ! id -u '${MGR_USER}' >/dev/null 2>&1 || sudo userdel '${MGR_USER}'" \
    || warn "  env-control:stackHost: could not remove ${COMPONENT}'s directory or user on ${HOSTVM} — remove them by hand"
# Its certificate goes too, so no renewal makes it or puts it there again.
if [[ "${COMPONENT}" == "foundation-manager" ]]; then
    "${TAPPAAS_BIN:-/home/tappaas/bin}/ca-manager" cert remove "${PEER_CERT}" >/dev/null \
        || warn "  env-control:stackHost: ${PEER_CERT}'s certificate is still recorded — ca-manager cert remove ${PEER_CERT}"
fi
info "  ${GN}✓${CL} env-control:stackHost: ${COMPONENT} and its user removed from ${HOSTVM}; ~tappaas/config/${STACK} kept"
