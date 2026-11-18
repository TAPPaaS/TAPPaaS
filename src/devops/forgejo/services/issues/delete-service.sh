#!/usr/bin/env bash
#
# TAPPaaS Forgejo Issues Service — Delete
#
# Removes what install-service.sh made for the consumer: the webhooks on its
# organisations, its read token in Forgejo, the kept secret on tappaas-cicd and
# /etc/secrets/forgejo-issues.env on its VM. The organisations stay, and so do
# the tasks already mirrored in the consumer.
#
# Forgejo's API deletes a token only with a password, so the read token is
# removed from Forgejo's database on its VM.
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

fsvc_init "${CONSUMING_MODULE}"
STORE="/home/tappaas/secrets/forgejo-issues-${CONSUMING_VMNAME}.env"
TOKEN_NAME="tappaas-issues-${CONSUMING_VMNAME}"
HOOK_URL="http://${CONSUMING_HOST}:3457/forgejo"

info "${BOLD}forgejo:issues delete-service${CL}: unwiring ${BL}${CONSUMING_MODULE}${CL}"
if [[ "${DRY_RUN}" -eq 1 ]]; then
    info "  ${YW}[dry-run]${CL} would remove the webhooks to ${HOOK_URL}, the token ${TOKEN_NAME}, ${STORE} and /etc/secrets/forgejo-issues.env on ${CONSUMING_HOST}"
    exit 0
fi

ORGS=()
[[ -r "${STORE}" ]] && read -ra ORGS <<<"$(sed -n 's/^HOOK_ORGS=//p' "${STORE}" | tail -1)"
if [[ ${#ORGS[@]} -gt 0 && -s "${FSVC_TOKEN_FILE}" ]]; then
    # shellcheck disable=SC2034  # read by fsvc_api
    TOKEN="$(cat "${FSVC_TOKEN_FILE}")"
    for org in "${ORGS[@]}"; do
        for id in $(fsvc_api GET "/orgs/${org}/hooks?limit=50" 2>/dev/null \
                    | jq -r --arg u "${HOOK_URL}" '.[] | select(.config.url == $u) | .id' 2>/dev/null); do
            fsvc_api DELETE "/orgs/${org}/hooks/${id}" >/dev/null \
                && info "  ${GN}✓${CL} webhook on ${org} removed" || warn "  could not remove the webhook ${id} on ${org}"
        done
    done
fi

if forgejo_run <<EOSH >/dev/null 2>&1
set -euo pipefail
db=/var/lib/forgejo/data/forgejo.db
[ -f "\$db" ] || exit 0
sudo sqlite3 "\$db" "delete from access_token where name like '${TOKEN_NAME}-%'"
EOSH
then
    info "  ${GN}✓${CL} read token ${TOKEN_NAME} removed from Forgejo"
else
    warn "  ${FORGEJO_HOST} unreachable — the read token ${TOKEN_NAME} stays in Forgejo"
fi

rm -f "${STORE}"
ssh "${FSVC_SSH_OPTS[@]}" "tappaas@${CONSUMING_HOST}" 'sudo rm -f /etc/secrets/forgejo-issues.env' \
    && info "  ${GN}✓${CL} /etc/secrets/forgejo-issues.env removed on ${CONSUMING_HOST}" \
    || warn "  ${CONSUMING_HOST} unreachable — its /etc/secrets/forgejo-issues.env goes with the VM"
