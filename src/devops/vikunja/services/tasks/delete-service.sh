#!/usr/bin/env bash
#
# TAPPaaS Vikunja Tasks Service — Delete
#
# Removes what install-service.sh made for the consumer: its team file on the
# Vikunja VM and /etc/secrets/vikunja-tasks.env on its VM. The user
# tasks-reader, its token and its team memberships stay: other consumers share
# them (remove a membership in Vikunja's team settings if no one needs it).
#
# Usage: delete-service.sh <consuming-module-name> [--dry-run]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
# shellcheck source=../../service-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../service-lib.sh"

DRY_RUN=0
CONSUMING_MODULE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --force) shift ;;
        -*) die "unknown option: $1" ;;
        *) CONSUMING_MODULE="$1"; shift ;;
    esac
done
[[ -n "${CONSUMING_MODULE}" ]] || die "Usage: $0 <consuming-module-name> [--dry-run]"

vsvc_init "${CONSUMING_MODULE}"

info "${BOLD}vikunja:tasks delete-service${CL}: unwiring ${BL}${CONSUMING_MODULE}${CL}"
if [[ "${DRY_RUN}" -eq 1 ]]; then
    info "  ${YW}[dry-run]${CL} would remove /etc/vikunja-tasks/teams/${CONSUMING_VMNAME} on ${VIKUNJA_HOST} and /etc/secrets/vikunja-tasks.env on ${CONSUMING_HOST}"
    exit 0
fi

vikunja_run <<<"sudo rm -f /etc/vikunja-tasks/teams/'${CONSUMING_VMNAME}'" >/dev/null 2>&1 \
    && info "  ${GN}✓${CL} team file of ${CONSUMING_VMNAME} removed on ${VIKUNJA_HOST}" \
    || warn "  ${VIKUNJA_HOST} unreachable — /etc/vikunja-tasks/teams/${CONSUMING_VMNAME} stays"
consumer_run <<<'sudo rm -f /etc/secrets/vikunja-tasks.env' >/dev/null 2>&1 \
    && info "  ${GN}✓${CL} /etc/secrets/vikunja-tasks.env removed on ${CONSUMING_HOST}" \
    || warn "  ${CONSUMING_HOST} unreachable — its /etc/secrets/vikunja-tasks.env goes with the VM"
