#!/usr/bin/env bash
# TAPPaaS Module: static-target — Verification Tests
#
# Run from tappaas-cicd as the tappaas user. Usage: ./test.sh [vmname]
# The offline tests are test-follow.sh and test-stack-credential.sh.

set -uo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-static-target}" 2>/dev/null || true

VMNAME="$(get_config_value 'vmname' 'static-target' 2>/dev/null || echo static-target)"
ZONE0NAME="$(get_config_value 'zone0' 'srv' 2>/dev/null || echo srv)"
TARGET="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)
remote() { ssh "${SSH_OPTS[@]}" "tappaas@${TARGET}" "$@" 2>/dev/null; }

PASSED=0; FAILED=0
pass() { info "  ${GN}✓${CL} $1"; PASSED=$((PASSED + 1)); }
fail() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }

info "${BOLD}Static deploy target on ${TARGET}${CL}"
remote "exit 0" || { fail "cannot reach tappaas@${TARGET}"; echo "Results: ${PASSED} passed, ${FAILED} failed"; exit 1; }
[[ "$(remote "systemctl is-active nginx")" == active ]] && pass "nginx is active" || fail "nginx is not active"
[[ "$(remote "systemctl is-active static-target-follow.timer")" == active ]] && pass "the follow timer is active" || fail "the follow timer is not active"
for f in follow configure; do
    [[ "$(remote "stat -c '%U %a' /var/lib/static-target/bin/${f}")" == "root 755" ]] && pass "bin/${f} is root's, 0755" || fail "bin/${f} is missing or not root's"
done
[[ "$(remote "sudo -u stack-target sudo -n -l" | grep -c 'static-target/bin/configure')" -ge 1 ]] \
    && pass "stack-target may run bin/configure through sudo" || fail "stack-target has no sudo rule for bin/configure"
[[ "$(remote "sudo -u static-target-test cat /var/lib/static-target/settings.json 2>/dev/null | wc -c")" == 0 ]] \
    && pass "the tests' user cannot read the settings (the tokens)" || fail "static-target-test reads settings.json"
code="$(remote "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8080/")"
[[ "${code}" =~ ^(200|403|404)$ ]] && pass "the site answers on 8080 (HTTP ${code})" || fail "nothing answers on 8080 (${code:-no answer})"
_st="$(remote "echo '{\"action\":\"show\"}' | sudo /var/lib/static-target/bin/configure")"
if jq -e '.repository' >/dev/null 2>&1 <<<"${_st}"; then
    pass "follows $(jq -r '.repository + " " + .line' <<<"${_st}"): $(jq -r '.state.note // "no pass yet"' <<<"${_st}")"
    [[ "$(jq -r '.artifactToken // .forgeToken // empty' <<<"${_st}")" == "" ]] && pass "show prints no token" || fail "show printed a token"
else
    info "  follows nothing yet (the devops Stack's manager: target add)"
fi

echo ""
info "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
