#!/usr/bin/env bash
# TAPPaaS Module: leantime — Verification Tests
#
# Run from tappaas-cicd as the tappaas user. Usage: ./test.sh [vmname]

set -uo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-leantime}" 2>/dev/null || true

VMNAME="$(get_config_value 'vmname' 'leantime' 2>/dev/null || echo leantime)"
ZONE0NAME="$(get_config_value 'zone0' 'srvWork' 2>/dev/null || echo srvWork)"
TARGET="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)
remote() { ssh "${SSH_OPTS[@]}" "tappaas@${TARGET}" "$@" 2>/dev/null; }

PASSED=0; FAILED=0
pass() { info "  ${GN}✓${CL} $1"; PASSED=$((PASSED + 1)); }
fail() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }
skipt() { info "  - $1 (skipped)"; }

info "${BOLD}Leantime on ${TARGET}${CL}"
remote "exit 0" || { fail "cannot reach tappaas@${TARGET}"; echo "Results: ${PASSED} passed, ${FAILED} failed"; exit 1; }

# 1. The services run.
for u in mysql leantime-env podman-leantime leantime-setup nginx; do
    [[ "$(remote "systemctl is-active ${u}")" == "active" ]] && pass "${u} is active" \
        || fail "${u} is not active (journalctl -u ${u} on the VM)"
done
[[ "$(remote "systemctl is-active leantime-backup.timer")" == "active" ]] && pass "the daily database dump is scheduled" \
    || fail "leantime-backup.timer is not active"

# 2. The pinned image, its kept secrets, MariaDB on loopback.
_pin="$(remote "sed -n 's/^ *leantimeDigest = \"\\(sha256:[0-9a-f]*\\)\";/\\1/p' /etc/nixos/leantime.nix")"
_run="$(remote "sudo podman inspect leantime --format '{{.ImageDigest}}'")"
[[ -n "${_pin}" && "${_run}" == "${_pin}" ]] && pass "Leantime runs the pinned image (${_pin:0:19}…)" \
    || fail "Leantime runs ${_run:-?}, the module pins ${_pin:-?}"
[[ "$(remote "sudo grep -c '^LEAN_SESSION_PASSWORD=.\{32,\}' /run/leantime/env")" == "1" ]] \
    && pass "sessions are signed with a kept secret" || fail "no LEAN_SESSION_PASSWORD in Leantime's environment"
_db="$(remote "sudo ss -Hltn 'sport = :3306'" | awk '{print $4}' | paste -sd' ' -)"
[[ -n "${_db}" && "${_db}" != *"0.0.0.0"* && "${_db}" != *"[::]"* && "${_db}" != *"*"* ]] \
    && pass "MariaDB listens on loopback only (${_db})" || fail "MariaDB listens on ${_db:-nothing}"
[[ "$(remote "sudo mysql -N -B leantime -e 'select count(*) from zp_user'" )" =~ ^[0-9]+$ ]] \
    && pass "the schema is installed" || fail "Leantime's schema is missing (journalctl -u leantime-setup)"

# 3. The way in: the web app answers, the JSON-RPC API and /mcp do not.
[[ "$(remote "curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1/auth/login")" == "200" ]] \
    && pass "the login page answers through the VM's nginx" || fail "http://127.0.0.1/auth/login does not answer 200"
_blocked=1
for p in /api/jsonrpc /API/JsonRpc /%61pi/jsonrpc /api/json%72pc //api//jsonrpc '/api/jsonrpc?method=x' /mcp; do
    _c="$(remote "curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST -H 'Content-Type: application/json' --data-raw '{}' 'http://127.0.0.1${p}'")"
    [[ "${_c}" == "404" ]] || { fail "nginx passes ${p} (HTTP ${_c})"; _blocked=0; }
done
[[ ${_blocked} -eq 1 ]] && pass "nginx refuses /api/jsonrpc in every spelling, and /mcp"
_c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${TARGET}:8080/" 2>/dev/null)"
[[ "${_c}" == "000" ]] && pass "the container's port 8080 is closed to the network" \
    || fail "http://${TARGET}:8080/ answers HTTP ${_c}: the JSON-RPC API is reachable past nginx"

PUB="$(remote "jq -r 'select(.proxyPublished != false) | .config[\"network:proxy\"].proxyDomain // .proxyDomain // empty' /etc/nixos/leantime.json")"
FW4="$(getent ahostsv4 firewall.mgmt.internal | awk '{print $1; exit}')"
if [[ -n "${PUB}" && -n "${FW4}" ]]; then
    _c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --resolve "${PUB}:443:${FW4}" "https://${PUB}/auth/login")"
    [[ "${_c}" == "200" ]] && pass "https://${PUB}/auth/login answers through the proxy" \
        || fail "https://${PUB}/auth/login answers ${_c} through the proxy"
    _c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --resolve "${PUB}:443:${FW4}" -X POST \
        -H 'Content-Type: application/json' --data-raw '{}' "https://${PUB}/api/jsonrpc")"
    [[ "${_c}" == "404" ]] && pass "https://${PUB}/api/jsonrpc is not published" \
        || fail "https://${PUB}/api/jsonrpc answers ${_c} through the proxy"
else
    skipt "not published — checked on the VM only"
fi

# 4. Sign in with Authentik.
if [[ "$(remote "test -s /etc/secrets/leantime.env && echo yes")" != "yes" ]]; then
    skipt "no Authentik client yet (identity:identity has not run): only the local owner can sign in"
else
    [[ "$(remote "sudo grep -c '^LEAN_OIDC_ENABLE=true' /run/leantime/env")" == "1" ]] \
        && pass "Leantime signs in with Authentik" || fail "an Authentik client is on the VM, but LEAN_OIDC_ENABLE is not true"
    [[ "$(remote "sudo grep -c '^LEAN_DISABLE_LOGIN_FORM=true' /run/leantime/env")" == "1" ]] \
        && pass "the local login form is off" || fail "the local login form is on beside Authentik"
    _page="$(remote "curl -s --max-time 10 http://127.0.0.1/auth/login")"
    [[ "${_page}" == *"/oidc/login"* ]] && pass "the login page offers the Authentik sign-in" \
        || fail "the login page has no /oidc/login link"
    _prov="$(remote "sudo sed -n 's/^LEAN_OIDC_PROVIDER_URL=//p' /run/leantime/env" | tail -1)"
    _iss="$(curl -sf --max-time 10 "${_prov%/}/.well-known/openid-configuration" | jq -r '.issuer // empty' 2>/dev/null)"
    [[ -n "${_iss}" && "${_iss%/}" == "${_prov%/}" ]] && pass "Authentik's issuer matches the provider URL (${_iss})" \
        || fail "Authentik's issuer (${_iss:-none}) does not match ${_prov:-?}"
fi

# 5. The copy from Vikunja, when vikunja:tasks has wired it.
if [[ "$(remote "test -s /etc/secrets/vikunja-tasks.env && echo yes")" != "yes" ]]; then
    skipt "no copy from Vikunja (vikunja:tasks not wired: no Vikunja on the site)"
else
    [[ "$(remote "systemctl is-active vikunja-to-leantime.timer")" == "active" ]] && pass "the copy from Vikunja is scheduled" \
        || fail "vikunja-to-leantime.timer is not active"
    _res="$(remote "systemctl show -p Result --value vikunja-to-leantime.service")"
    _last="$(remote "journalctl -u vikunja-to-leantime -o cat -n 50 | grep -E '^vikunja-to-leantime: ' | tail -1")"
    [[ "${_res}" == "success" && "${_last}" == *"Leantime writes"* ]] && pass "the last copy succeeded: ${_last#vikunja-to-leantime: }" \
        || fail "the last copy did not succeed (${_res:-?}): ${_last:-no run yet} — journalctl -u vikunja-to-leantime"
    _rpc="$(remote 'bash -s' <<'EOSH'
k=$(sudo sed -n 's/^LEANTIME_API_KEY=//p' /run/leantime/sync.env)
curl -s --max-time 15 -H 'Content-Type: application/json' -H "x-api-key: $k" \
    --data-raw '{"jsonrpc":"2.0","method":"leantime.rpc.Clients.Clients.getAll","params":{},"id":1}' http://127.0.0.1:8080/api/jsonrpc
EOSH
)"
    [[ "$(jq -r 'has("result")' <<<"${_rpc}" 2>/dev/null)" == "true" ]] && pass "the sync's API key works on 127.0.0.1" \
        || fail "the sync's API key is refused on 127.0.0.1: ${_rpc:0:200}"
fi

echo ""
info "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
