#!/usr/bin/env bash
#
# TAPPaaS Vikunja Tasks Service — Install
#
# Lets a consuming module read Vikunja's projects, views, tasks, labels and
# comments (the Leantime trial's sync, ADR-053 D12):
#
#   - the read-only Vikunja user tasks-reader and its API token exist (the
#     vikunja module makes them: vikunja-reader-setup);
#   - tasks-reader joins the Vikunja team made from the consumer's tasksTeam,
#     so it sees the projects shared with that team. The team exists once a
#     member has signed in; the Vikunja VM looks again every ten minutes;
#   - /etc/secrets/vikunja-tasks.env on the consumer's VM: VIKUNJA_URL
#     (Vikunja's own address, http://<vikunja>:3456), VIKUNJA_TOKEN (the
#     read-only token) and VIKUNJA_TEAM.
#
# The token is read on the Vikunja VM each time; nothing is kept on
# tappaas-cicd. Idempotent. Called by install-module.sh / update-module.sh for
# a module that lists vikunja:tasks in integratesWith (only when the site has
# Vikunja).
#
# Usage: install-service.sh <consuming-module-name> [--dry-run]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
# shellcheck source=../../service-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../service-lib.sh"

usage() { echo "Usage: $0 <consuming-module-name> [--dry-run]"; }

DRY_RUN=0
CONSUMING_MODULE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --force) shift ;;   # ADR-020 D8: nothing here needs downtime
        -h|--help) usage; exit 0 ;;
        -*) die "unknown option: $1" ;;
        *) if [[ -z "${CONSUMING_MODULE}" ]]; then CONSUMING_MODULE="$1"; shift
           else die "unexpected argument: $1"; fi ;;
    esac
done
[[ -n "${CONSUMING_MODULE}" ]] || { usage; exit 1; }

vsvc_init "${CONSUMING_MODULE}"
# The field sits at the top or under config["vikunja:tasks"] (both layouts).
TEAM="$(normalize_module_config < "${CONSUMING_JSON}" | jq -r '.tasksTeam // "devops"')"
[[ "${TEAM}" =~ ^[A-Za-z0-9_-]+$ ]] || die "tasksTeam: '${TEAM}' is not a group name"

debug "vikunja:tasks install-service: wiring ${CONSUMING_MODULE}"
debug "  Vikunja: ${VIKUNJA_HOST}   team: ${TEAM}"

if [[ "${DRY_RUN}" -eq 1 ]]; then
    info "  ${YW}[dry-run]${CL} would add ${VSVC_USER} to the team of ${TEAM} on ${VIKUNJA_HOST} and write /etc/secrets/vikunja-tasks.env on ${CONSUMING_HOST}"
    exit 0
fi

# ── The Vikunja side: the reader's token, and its team ───────────────────────
TOKEN="$(vikunja_run <<EOSH
set -euo pipefail
# The reader is made on every boot and update; a Vikunja VM updated before
# this service existed gets it now.
sudo systemctl start vikunja-reader-setup.service
sudo install -d -m 0755 /etc/vikunja-tasks/teams
printf '%s\n' '${TEAM}' | sudo tee /etc/vikunja-tasks/teams/'${CONSUMING_VMNAME}' >/dev/null
sudo systemctl start vikunja-reader-team.service || true
sudo cat /var/lib/vikunja-reader-secrets/token
EOSH
)" || die "could not read the token of ${VSVC_USER} on ${VIKUNJA_HOST} (is the vikunja module updated to a version that provides vikunja:tasks?)"
[[ "${TOKEN}" == tk_* ]] || die "${VIKUNJA_HOST} returned no token for ${VSVC_USER}"

vsvc_wait
_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H "Authorization: Bearer ${TOKEN}" "${VIKUNJA_API}/projects?per_page=1")" || _code=000
[[ "${_code}" == "200" ]] || die "Vikunja refuses the token of ${VSVC_USER} (HTTP ${_code}) — journalctl -u vikunja-reader-setup on ${VIKUNJA_HOST}"

# ── What the consumer needs ──────────────────────────────────────────────────
consumer_run <<EOSH || die "could not write /etc/secrets/vikunja-tasks.env on ${CONSUMING_HOST}"
set -euo pipefail
[ -d /etc/secrets ] || sudo install -d -m 700 /etc/secrets
t=\$(sudo mktemp /etc/secrets/.vikunja-tasks.XXXXXX)
printf 'VIKUNJA_URL=%s\nVIKUNJA_TOKEN=%s\nVIKUNJA_TEAM=%s\n' \
    'http://${VIKUNJA_HOST}:3456' '${TOKEN}' '${TEAM}' | sudo tee "\$t" >/dev/null
sudo chmod 600 "\$t"
if sudo cmp -s "\$t" /etc/secrets/vikunja-tasks.env; then sudo rm -f "\$t"; else sudo mv -f "\$t" /etc/secrets/vikunja-tasks.env; fi
EOSH

info "  ${GN}✓${CL} vikunja:tasks wired for ${CONSUMING_MODULE}: read-only token of ${VSVC_USER}, team of ${TEAM}"
