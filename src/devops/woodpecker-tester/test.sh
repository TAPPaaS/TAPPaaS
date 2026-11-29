#!/usr/bin/env bash
# TAPPaaS Module: woodpecker-tester — Verification Tests
#
# Run from tappaas-cicd as the tappaas user. Usage: ./test.sh [vmname]

set -uo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-woodpecker-tester}" 2>/dev/null || true

VMNAME="$(get_config_value 'vmname' 'woodpecker-tester' 2>/dev/null || echo woodpecker-tester)"
ZONE0NAME="$(get_config_value 'zone0' 'srv' 2>/dev/null || echo srv)"
REPO="$(get_config_value 'woodpeckerTesterRepo' 'tappaas/TAPPaaS' 2>/dev/null || echo tappaas/TAPPaaS)"
TARGET="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)
remote() { ssh "${SSH_OPTS[@]}" "tappaas@${TARGET}" "$@" 2>/dev/null; }

PASSED=0; FAILED=0
pass() { info "  ${GN}✓${CL} $1"; PASSED=$((PASSED + 1)); }
fail() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }

info "${BOLD}Woodpecker test runner on ${TARGET}${CL}"
remote "exit 0" || { fail "cannot reach tappaas@${TARGET}"; echo "Results: ${PASSED} passed, ${FAILED} failed"; exit 1; }

# 1. The units run.
for u in docker woodpecker-tester-egress woodpecker-agent-tester; do
    [[ "$(remote "systemctl is-active ${u}")" == "active" ]] && pass "${u} is active" || fail "${u} is not active"
done

# 2. The agent answers, takes only the test pipelines of its repository.
[[ "$(remote "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:3000/healthz")" == 200 ]] \
    && pass "the agent answers its health check" || fail "the agent's health check does not answer"
# systemd quotes a value with special characters: "WOODPECKER_AGENT_LABELS=…".
_labels="$(remote "systemctl show -p Environment --value woodpecker-agent-tester" | tr ' ' '\n' | tr -d '"' | sed -n 's/^WOODPECKER_AGENT_LABELS=//p')"
[[ "${_labels}" == *"repo=${REPO}"* && "${_labels}" == *'!ci-test=true'* ]] \
    && pass "the agent takes only ${REPO}'s workflows labelled ci-test (${_labels})" || fail "the agent's labels are ${_labels:-unset}"
[[ "$(remote "sudo grep -c '^WOODPECKER_SERVER=.*:9000$' /var/lib/woodpecker-tester/agent.env")" == 1 ]] \
    && pass "the agent knows its server" || fail "agent.env names no server (the module's update writes it)"
[[ "$(remote "sudo grep -c -i -E 'token|password|secret' /var/lib/woodpecker-tester/agent.env")" == 1 ]] \
    && pass "the agent's own secret is the only one on the VM's config" || fail "agent.env holds more than the agent secret"

# 3. The containers: fenced, no IPv6, not privileged.
[[ "$(remote "sudo cat /etc/docker/daemon.json" | jq -r '.ipv6')" == false ]] \
    && pass "Docker gives containers no IPv6" || fail "Docker's ipv6 setting is not false"
_allow="$(remote "sudo sed -n 's/^ALLOW=//p' /var/lib/woodpecker-tester/egress.env")"
srv_host="$(remote "sudo sed -n 's/^WOODPECKER_SERVER=//p' /var/lib/woodpecker-tester/agent.env")"; srv_host="${srv_host%:*}"
vmip="$(remote "hostname -I" | awk '{print $1}')"
# One throwaway container, as a pipeline step gets one (busybox: wget, nc).
crun() { remote "sudo timeout 60 docker run --rm --pull missing docker.io/library/busybox:1.37 sh -c $(printf '%q' "$1")"; }
_c="$(crun "wget -q -T 8 -O /dev/null http://${srv_host}:8000/healthz && echo reached || echo refused")"
[[ "${_c}" == refused ]] && pass "a container cannot reach the server's web port (${srv_host}:8000)" || fail "a container reaches ${srv_host}:8000 (${_c:-no answer})"
_c="$(crun "nc -w 5 ${vmip} 22 </dev/null >/dev/null 2>&1 && echo reached || echo refused")"
[[ "${_c}" == refused ]] && pass "a container cannot reach the VM's own sshd" || fail "a container reaches the VM's sshd (${_c:-no answer})"
_c="$(crun "wget -q -T 10 -O /dev/null https://cache.nixos.org/nix-cache-info && echo reached || echo refused")"
[[ "${_c}" == reached ]] && pass "a container reaches the internet (cache.nixos.org)" || fail "a container cannot reach the internet (${_c:-no answer})"
if [[ -n "${_allow}" ]]; then
    fh="${_allow%:*}"; fp="${_allow##*:}"
    _c="$(crun "nc -w 5 ${fh} ${fp} </dev/null >/dev/null 2>&1 && echo reached || echo refused")"
    [[ "${_c}" == reached ]] && pass "a container reaches the forge for the clone (${_allow})" || fail "a container cannot reach the forge ${_allow} (${_c:-no answer})"
fi
_c="$(crun "ip -6 addr show scope global 2>/dev/null | grep -c inet6 || true")"
[[ "${_c:-0}" == 0 ]] && pass "a container has no global IPv6 address" || fail "a container has ${_c} global IPv6 address(es)"

echo ""
info "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
