#!/usr/bin/env bash
#
# TAPPaaS Vikunja Tasks Service — Test
#
# The consumer's file, a token Vikunja accepts for reading and refuses for
# writing, reachable from the consumer's own VM.
#
# Usage: test-service.sh <consuming-module-name>

set -uo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
# shellcheck source=../../service-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../service-lib.sh"

[[ -n "${1:-}" ]] || die "Usage: $0 <consuming-module-name>"
vsvc_init "$1"
FAILED=0
ok()  { info "  ${GN}✓${CL} $1"; }
bad() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }

info "${BOLD}vikunja:tasks for ${CONSUMING_MODULE}${CL}"
ENVF="$(consumer_run <<<'sudo cat /etc/secrets/vikunja-tasks.env' 2>/dev/null)"
[[ -n "${ENVF}" ]] || { bad "/etc/secrets/vikunja-tasks.env missing on ${CONSUMING_HOST}"; exit 1; }
envvar() { sed -n "s/^$1=//p" <<<"${ENVF}" | tail -1; }
_tok="$(envvar VIKUNJA_TOKEN)"
_url="$(envvar VIKUNJA_URL)"
[[ "${_url}" == "http://${VIKUNJA_HOST}:3456" ]] && ok "the consumer reads ${_url}" || bad "VIKUNJA_URL is ${_url:-unset}, not http://${VIKUNJA_HOST}:3456"

_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H "Authorization: Bearer ${_tok}" "${VIKUNJA_API}/projects?per_page=1")"
[[ "${_code}" == "200" ]] && ok "Vikunja accepts the token for reading" || bad "Vikunja refuses the token for reading (HTTP ${_code})"
# A write with the read-only token must be refused (401/403), and makes nothing.
_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X PUT -H "Authorization: Bearer ${_tok}" \
    -H 'Content-Type: application/json' --data-raw '{"title":"vikunja-tasks write check"}' "${VIKUNJA_API}/projects")"
[[ "${_code}" == "401" || "${_code}" == "403" ]] && ok "the token may not write (HTTP ${_code})" || bad "a write with the read-only token answered HTTP ${_code}"

# The consumer's own VM reaches Vikunja (the path the consumer reads on).
consumer_run <<<"curl -s -o /dev/null -w '%{http_code}' --max-time 10 ${_url}/api/v1/info" 2>/dev/null | grep -c '^200$' >/dev/null \
    && ok "${CONSUMING_HOST} reaches Vikunja" \
    || bad "${CONSUMING_HOST} cannot reach ${_url} (different zones need the pinhole)"

[[ ${FAILED} -eq 0 ]]
