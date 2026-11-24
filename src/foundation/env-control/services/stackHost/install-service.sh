#!/usr/bin/env bash
# install-service.sh <consumer> — give a Stack manager its place on env-control:
#   a user of its own (<component>), never tappaas, in the group stack-<stack>
#   and in stack-managers, the users the Environment Console may run verbs as;
#   /var/lib/tappaas/stack/<component>/ for its executables and descriptor
#   (ADR-054 D7), with credentials/ readable by its user alone (D5);
#   ~tappaas/config/<stack>/ for its config and desired state (D12), shared by
#   the Stack's managers through stack-<stack>.
# The manager's own install puts its files there. Idempotent.
. "$(dirname "${BASH_SOURCE[0]}")/_common.sh" "$@"
if [[ "${DRY_RUN}" -eq 1 ]]; then
    info "  [dry-run] env-control:stackHost: would make the user ${MGR_USER} and its directories on ${HOSTVM}"
    exit 0
fi
D="/var/lib/tappaas/stack/${COMPONENT}"
vm "set -e
getent group '${STACK_GROUP}' >/dev/null || sudo groupadd --system '${STACK_GROUP}'
getent group stack-managers >/dev/null || sudo groupadd --system stack-managers
if ! id -u '${MGR_USER}' >/dev/null 2>&1; then
    sudo useradd --system --user-group --no-create-home --home-dir '${D}' \\
        --shell /run/current-system/sw/bin/nologin --groups '${STACK_GROUP},stack-managers' '${MGR_USER}'
else
    sudo usermod -a -G '${STACK_GROUP},stack-managers' '${MGR_USER}'
fi
sudo install -d -m 0755 -o tappaas -g users '${D}'
sudo install -d -m 0700 -o '${MGR_USER}' -g '${MGR_USER}' '${D}/credentials'
sudo install -d -m 2770 -o tappaas -g '${STACK_GROUP}' '/home/tappaas/config/${STACK}'" \
    || die "env-control:stackHost: could not make ${COMPONENT}'s user and directories on ${HOSTVM}"
info "  ${GN}✓${CL} env-control:stackHost: ${COMPONENT} runs as its own user on ${HOSTVM}, with ${D} and ~tappaas/config/${STACK}"
