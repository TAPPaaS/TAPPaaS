#!/usr/bin/env bash
# test.sh — env-control: reachable, its directories there, and only its own
# Environment's Stack managers on it.
set -uo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-env-control}" 2>/dev/null || true

VMNAME="$(get_config_value 'vmname' 'env-control' 2>/dev/null || echo env-control)"
ZONE0NAME="$(get_config_value 'zone0' 'srv' 2>/dev/null || echo srv)"
ENVIRONMENT="$(get_config_value 'environment' '' 2>/dev/null || true)"
TARGET="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)
remote() { ssh "${SSH_OPTS[@]}" "tappaas@${TARGET}" "$@" 2>/dev/null; }

PASSED=0; FAILED=0
pass() { info "  ${GN}✓${CL} $1"; PASSED=$((PASSED + 1)); }
fail() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }

info "${BOLD}env-control on ${TARGET}${CL}"
remote "exit 0" || { fail "cannot reach tappaas@${TARGET}"; echo "Results: ${PASSED} passed, ${FAILED} failed"; exit 1; }
[[ "$(remote "stat -c %U /var/lib/tappaas/stack")" == "tappaas" ]] \
    && pass "/var/lib/tappaas/stack belongs to tappaas" || fail "/var/lib/tappaas/stack is missing or not tappaas's"
[[ "$(remote "stat -c %a /home/tappaas/config")" == "711" ]] \
    && pass "~tappaas/config is there, mode 711 (passed through, not listed)" || fail "~tappaas/config is missing or not mode 711"
# No Stack manager runs as tappaas, which has sudo (ADR-054 D5).
_astappaas="$(remote "ps -o args= -u tappaas" | grep -F /var/lib/tappaas/stack/ || true)"
[[ -z "${_astappaas}" ]] && pass "no Stack manager runs as tappaas" || fail "a Stack manager runs as tappaas: ${_astappaas}"

# Every Stack manager on it belongs to this Environment (ADR-054 D4).
_others=""
for f in "${CONFIG_DIR:-/home/tappaas/config}"/*.json; do
    [[ -f "${f}" ]] || continue
    [[ "$(jq -r '.kind // ""' "${f}" 2>/dev/null)" == "application" ]] || continue
    [[ "$(jq -r '.node // ""' "${f}" 2>/dev/null)" == "${VMNAME}" ]] || continue
    [[ "$(jq -r '.environment // ""' "${f}" 2>/dev/null)" == "${ENVIRONMENT}" ]] || _others+=" $(basename "${f}" .json)"
done
[[ -z "${_others}" ]] && pass "every Stack manager on ${VMNAME} belongs to ${ENVIRONMENT:-its environment}" \
    || fail "Stack managers of another environment are placed on ${VMNAME}:${_others}"

# The Environment Console (ADR-054 D7): running as env-console, when deployed.
if [[ "$(remote "test -e /var/lib/tappaas/env-console/current && echo yes")" == "yes" ]]; then
    [[ "$(remote "systemctl is-active tappaas-env-console")" == "active" ]] \
        && pass "the Environment Console runs" || fail "the Environment Console is not running (journalctl -u tappaas-env-console)"
    [[ "$(remote "systemctl show -p User --value tappaas-env-console")" == "env-console" ]] \
        && pass "the Environment Console runs as env-console" || fail "the Environment Console does not run as env-console"
fi

echo "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
