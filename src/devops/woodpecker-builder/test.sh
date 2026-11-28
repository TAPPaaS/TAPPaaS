#!/usr/bin/env bash
# TAPPaaS Module: woodpecker-builder — Verification Tests
#
# Run from tappaas-cicd as the tappaas user. Usage: ./test.sh [vmname]

set -uo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-woodpecker-builder}" 2>/dev/null || true

VMNAME="$(get_config_value 'vmname' 'woodpecker-builder' 2>/dev/null || echo woodpecker-builder)"
ZONE0NAME="$(get_config_value 'zone0' 'srv' 2>/dev/null || echo srv)"
REPO="$(get_config_value 'woodpeckerBuilderRepo' 'tappaas/TAPPaaS' 2>/dev/null || echo tappaas/TAPPaaS)"
TARGET="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)
remote() { ssh "${SSH_OPTS[@]}" "tappaas@${TARGET}" "$@" 2>/dev/null; }

PASSED=0; FAILED=0
pass() { info "  ${GN}✓${CL} $1"; PASSED=$((PASSED + 1)); }
fail() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }

info "${BOLD}Woodpecker image builder on ${TARGET}${CL}"
remote "exit 0" || { fail "cannot reach tappaas@${TARGET}"; echo "Results: ${PASSED} passed, ${FAILED} failed"; exit 1; }

# 1. The units run.
# nix-daemon is socket-activated: its socket is what must be up.
for u in woodpecker-builder-egress woodpecker-builder-agent nix-daemon.socket; do
    [[ "$(remote "systemctl is-active ${u}")" == "active" ]] && pass "${u} is active" || fail "${u} is not active"
done

# 2. The agent answers, takes only the image pipelines of its repository.
[[ "$(remote "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:3000/healthz")" == 200 ]] \
    && pass "the agent answers its health check" || fail "the agent's health check does not answer"
# systemd quotes a value with special characters: "WOODPECKER_AGENT_LABELS=…".
_labels="$(remote "systemctl show -p Environment --value woodpecker-builder-agent" | tr ' ' '\n' | tr -d '"' | sed -n 's/^WOODPECKER_AGENT_LABELS=//p')"
[[ "${_labels}" == *"repo=${REPO}"* && "${_labels}" == *'!image-builder=true'* ]] \
    && pass "the agent takes only ${REPO}'s workflows labelled image-builder (${_labels})" || fail "the agent's labels are ${_labels:-unset}"
[[ "$(remote "sudo grep -c '^WOODPECKER_SERVER=.*:9000$' /var/lib/woodpecker-builder/agent.env")" == 1 ]] \
    && pass "the agent knows its server" || fail "agent.env names no server (the module's update writes it)"

# 3. KVM, for the agent and for nix builds.
[[ "$(remote "test -c /dev/kvm && sudo -u woodpecker-builder test -r /dev/kvm -a -w /dev/kvm && echo yes")" == yes ]] \
    && pass "/dev/kvm is there and the builder may use it" || fail "no usable /dev/kvm (cputype host, nested virtualisation on the node)"
_feat="$(remote "nix config show system-features 2>/dev/null || nix show-config 2>/dev/null | sed -n 's/^system-features = //p'")"
[[ "${_feat}" == *kvm* ]] && pass "nix offers the kvm system feature (${_feat})" || fail "nix system-features: ${_feat:-unknown}"
# A derivation that requires kvm, built through the daemon as the builder user.
_k="$(remote "sudo -u woodpecker-builder env HOME=/var/lib/woodpecker-builder nix-build --no-out-link -E 'derivation { name = \"tappaas-kvm-check-\${toString builtins.currentTime}\"; system = \"x86_64-linux\"; builder = \"/bin/sh\"; args = [ \"-c\" \"test -c /dev/kvm && echo ok > \$out\" ]; requiredSystemFeatures = [ \"kvm\" ]; }' 2>&1 | tail -1")"
[[ "${_k}" == /nix/store/*tappaas-kvm-check* ]] && pass "a nix build that requires kvm runs" || fail "a kvm build failed: ${_k:0:160}"

# 4. The fence: the builder reaches what egress.env names, not the site's other services.
_allow="$(remote "sudo sed -n 's/^ALLOW=//p' /var/lib/woodpecker-builder/egress.env")"
[[ -n "${_allow}" ]] && pass "the builder may reach: ${_allow}" || fail "egress.env lists nothing (the module's update writes it)"
_srv="${_allow%% *}"; _srvh="${_srv%:*}"
for v in 4 6; do
    _c="$(remote "sudo -u woodpecker-builder curl -${v} -s -o /dev/null -w '%{http_code}' --max-time 5 http://${_srvh}:8000/healthz")"
    [[ "${_c}" == 000 ]] && pass "over IPv${v}, the server's web port (not in the list) is refused to the builder" \
        || fail "over IPv${v}, the builder reaches ${_srvh}:8000 (${_c})"
done
_c="$(remote "sudo -u woodpecker-builder curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://${_srvh}:8000/healthz")"
[[ "${_c}" == 000 ]] && pass "without a preference, too (IPv6 refused, IPv4 fenced)" || fail "without a preference, the builder reaches ${_srvh}:8000 (${_c})"
_c="$(remote "sudo -u woodpecker-builder curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://cache.nixos.org/nix-cache-info")"
[[ "${_c}" == 200 ]] && pass "the internet is reachable (cache.nixos.org)" || fail "cache.nixos.org answers ${_c:-nothing}"

echo ""
info "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
