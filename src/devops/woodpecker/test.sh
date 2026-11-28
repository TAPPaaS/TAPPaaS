#!/usr/bin/env bash
# TAPPaaS Module: woodpecker — Verification Tests
#
# Run from tappaas-cicd as the tappaas user. Usage: ./test.sh [vmname]

set -uo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-woodpecker}" 2>/dev/null || true

VMNAME="$(get_config_value 'vmname' 'woodpecker' 2>/dev/null || echo woodpecker)"
ZONE0NAME="$(get_config_value 'zone0' 'srv' 2>/dev/null || echo srv)"
TARGET="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)
remote() { ssh "${SSH_OPTS[@]}" "tappaas@${TARGET}" "$@" 2>/dev/null; }

PASSED=0; FAILED=0
pass() { info "  ${GN}✓${CL} $1"; PASSED=$((PASSED + 1)); }
fail() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }
skipt() { info "  - $1 (skipped)"; }

info "${BOLD}Woodpecker on ${TARGET}${CL}"
remote "exit 0" || { fail "cannot reach tappaas@${TARGET}"; echo "Results: ${PASSED} passed, ${FAILED} failed"; exit 1; }

if [[ "$(remote "sudo test -s /etc/secrets/forgejo-oauth.env && echo yes")" != "yes" ]]; then
    fail "no Forgejo client (/etc/secrets/forgejo-oauth.env) — forgejo:oauth has not run"
    echo ""; info "Results: ${PASSED} passed, ${FAILED} failed"; exit 1
fi

# 1. The server, the agent, Docker and the pipelines' fence run.
for u in docker woodpecker-server woodpecker-agent-docker woodpecker-egress; do
    [[ "$(remote "systemctl is-active ${u}")" == "active" ]] && pass "${u} is active" || fail "${u} is not active"
done

# 2. Both answer; the agents' port is the VM's own.
_c="$(remote "curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://localhost:8000/healthz")"
[[ "${_c}" == 2* ]] && pass "the server's /healthz answers ${_c}" || fail "the server's /healthz answers ${_c:-nothing}"
_c="$(remote "curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:3000/healthz")"
[[ "${_c}" == 2* ]] && pass "the agent is healthy (connected to the server)" || fail "the agent's /healthz answers ${_c:-nothing}"
_grpc="$(remote "ss -Hltn 'sport = :9000'" | awk '{print $4}' | sort -u | paste -sd' ' -)"
# woodpeckerRemoteAgents (an image builder on another VM) opens it on the VM's
# address; read from the configuration the VM was built from.
if [[ "$(remote "jq -r '.woodpeckerRemoteAgents // false' /etc/nixos/woodpecker.json")" == true ]]; then
    [[ "${_grpc}" == "*:9000" || "${_grpc}" == "0.0.0.0:9000" || "${_grpc}" == "[::]:9000" ]] \
        && pass "the agents' gRPC port listens on the VM's address (${_grpc}): agents on other VMs may connect" \
        || fail "woodpeckerRemoteAgents is set, but the agents' gRPC port listens on ${_grpc:-nothing}"
else
    [[ "${_grpc}" == "127.0.0.1:9000" ]] && pass "the agents' gRPC port listens on 127.0.0.1 only" \
        || fail "the agents' gRPC port listens on ${_grpc:-nothing}"
fi

# 3. Sign-in goes to Forgejo.
_forge="$(remote "sudo sed -n 's/^FORGEJO_URL=//p' /etc/secrets/forgejo-oauth.env")"
_loc="$(remote "curl -s -o /dev/null -w '%{redirect_url}' --max-time 10 http://localhost:8000/authorize")"
[[ -n "${_forge}" && "${_loc}" == "${_forge}/login/oauth/authorize"* ]] && pass "Login goes to Forgejo (${_forge})" \
    || fail "/authorize does not hand over to Forgejo (${_loc:-no redirect})"

# 4. No plugin may run privileged.
_priv="$(remote "systemctl show -p Environment --value woodpecker-server" | tr ' ' '\n' | sed -n 's/^WOODPECKER_PLUGINS_PRIVILEGED=//p')"
[[ -z "${_priv}" ]] && pass "no plugin may run privileged" || fail "privileged plugins allowed: ${_priv}"

# 5. A pipeline container reaches the internet and Forgejo, not the site's other addresses.
_fhost="${_forge#*://}"; _fhost="${_fhost%%/*}"; _fhost="${_fhost%%:*}"
_fport=443; [[ "${_forge}" == http://* ]] && _fport=80; [[ "${_forge#*://}" =~ ^[^/]+:([0-9]+) ]] && _fport="${BASH_REMATCH[1]}"
# A neighbour the VM itself reaches (Forgejo's VM, SSH, same zone): refused to
# a container only by the fence, not by the firewall.
# The Forgejo of Woodpecker's own environment (forgejo-<env>.json for an
# environment install), else the site's forgejo.json.
_env="$(get_config_value 'environment' '' 2>/dev/null)"
_fjcfg="${CONFIG_DIR:-/home/tappaas/config}/forgejo${_env:+-${_env}}.json"
[[ -f "${_fjcfg}" ]] || _fjcfg="${CONFIG_DIR:-/home/tappaas/config}/forgejo.json"
_fj="$(jq -r '"\(.vmname).\(.zone0).internal"' "${_fjcfg}" 2>/dev/null)"
_fjip="$(getent ahostsv4 "${_fj}" | awk '{print $1; exit}')"
_probe="$(remote "sudo bash -s" <<EOF
net=tappaas-test-\$\$
docker network create "\$net" >/dev/null
timeout 5 bash -c "</dev/tcp/${_fjip}/22" 2>/dev/null && echo vm-site=open || echo vm-site=closed
docker run --rm --network "\$net" docker.io/library/busybox:1.37.0 sh -c "
  nc -z -w 5 1.1.1.1 443 && echo internet=open || echo internet=closed
  nc -z -w 5 ${_fhost} ${_fport} && echo forge=open || echo forge=closed
  nc -z -w 5 ${_fjip} 22 && echo site=open || echo site=closed
" 2>/dev/null
docker network rm "\$net" >/dev/null
EOF
)"
[[ "${_probe}" == *"internet=open"* ]] && pass "a pipeline container reaches the internet" || fail "a pipeline container cannot reach the internet (${_probe//$'\n'/ })"
[[ "${_probe}" == *"forge=open"* ]] && pass "a pipeline container reaches Forgejo (${_fhost}:${_fport}) for the clone" || fail "a pipeline container cannot reach ${_fhost}:${_fport}"
if [[ -z "${_fjip}" || "${_probe}" != *"vm-site=open"* ]]; then
    fail "the VM itself cannot reach ${_fj:-the Forgejo VM}:22, so the fence cannot be checked against it"
elif grep -qx 'site=closed' <<<"${_probe}"; then
    pass "a pipeline container is refused by the site's other addresses (${_fj}:22, which the VM reaches)"
else
    fail "a pipeline container reaches the site's network (${_probe//$'\n'/ })"
fi

# 6. Published through the firewall's Caddy, behind the Authentik gate: an
#    anonymous request ends at Authentik's login, never at Woodpecker.
PUB="$(remote "jq -r 'select(.proxyPublished != false) | .proxyDomain // empty' /etc/nixos/woodpecker.json")"
FW4="$(getent ahostsv4 firewall.mgmt.internal | awk '{print $1; exit}')"
if [[ -n "${PUB}" && -n "${FW4}" ]]; then
    _body="$(curl -sL --max-redirs 8 --max-time 20 --resolve "${PUB}:443:${FW4}" "https://${PUB}/" 2>/dev/null)"
    _c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 --resolve "${PUB}:443:${FW4}" "https://${PUB}/healthz")"
    if grep -qi "authentik" <<<"${_body}"; then
        pass "https://${PUB}/ asks an anonymous visitor to sign in with Authentik"
    elif [[ "${_c}" == 2* ]]; then
        fail "https://${PUB}/ reaches Woodpecker without the Authentik gate (healthz ${_c})"
    else
        fail "https://${PUB}/ neither shows the Authentik login nor answers (healthz ${_c})"
    fi
else
    skipt "not published — checked on the VM only"
fi

echo ""
info "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
