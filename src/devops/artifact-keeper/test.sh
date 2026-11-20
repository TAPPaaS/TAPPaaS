#!/usr/bin/env bash
# TAPPaaS Module: artifact-keeper — Verification Tests
#
# Run from tappaas-cicd as the tappaas user. Usage: ./test.sh [vmname]

set -uo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-artifact-keeper}" 2>/dev/null || true

VMNAME="$(get_config_value 'vmname' 'artifact-keeper' 2>/dev/null || echo artifact-keeper)"
ZONE0NAME="$(get_config_value 'zone0' 'srv' 2>/dev/null || echo srv)"
TARGET="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)
remote() { ssh "${SSH_OPTS[@]}" "tappaas@${TARGET}" "$@" 2>/dev/null; }

PASSED=0; FAILED=0
pass() { info "  ${GN}✓${CL} $1"; PASSED=$((PASSED + 1)); }
fail() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }
skipt() { info "  - $1 (skipped)"; }

info "${BOLD}Artifact Keeper on ${TARGET}${CL}"
remote "exit 0" || { fail "cannot reach tappaas@${TARGET}"; echo "Results: ${PASSED} passed, ${FAILED} failed"; exit 1; }

# 1. The units run.
for u in postgresql artifact-keeper docker-artifact-keeper-backend docker-artifact-keeper-web caddy; do
    [[ "$(remote "systemctl is-active ${u}")" == "active" ]] && pass "${u} is active" || fail "${u} is not active"
done

# 2. Healthy: database and storage, at the pinned version.
_h="$(remote "curl -s --max-time 10 http://localhost/health")"
_pin="$(remote "sudo docker inspect -f '{{.Config.Image}}' artifact-keeper-backend" | sed 's/.*://')"
[[ "$(jq -r .status <<<"${_h}" 2>/dev/null)" == "healthy" ]] && pass "healthy: database and storage (${_h:0:120})" || fail "not healthy: ${_h:-no answer}"
[[ -n "${_pin}" && "$(jq -r .version <<<"${_h}" 2>/dev/null)" == "${_pin}" ]] && pass "runs the pinned version ${_pin}" || fail "version $(jq -r .version <<<"${_h}" 2>/dev/null) is not the pinned ${_pin:-?}"

# 3. Only Caddy listens beyond the VM; backend (HTTP, gRPC), UI and PostgreSQL on 127.0.0.1.
for p in 8080 9090 3000 5432; do
    _l="$(remote "ss -Hltn 'sport = :${p}'" | awk '{print $4}' | sort -u | paste -sd' ' -)"
    [[ -n "${_l}" && "${_l}" != *"0.0.0.0"* && "${_l}" != *"[::]"* && "${_l}" != *"*:"* ]] && pass "port ${p} listens on loopback only (${_l})" || fail "port ${p} listens on ${_l:-nothing}"
done

# 4. The UI and the OCI registry answer through Caddy.
_c="$(remote "curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://localhost/")"
[[ "${_c}" == 2* || "${_c}" == 3* ]] && pass "the web UI answers through Caddy (${_c})" || fail "the web UI answers ${_c:-nothing}"
_c="$(remote "curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://localhost/v2/")"
[[ "${_c}" == 200 || "${_c}" == 401 ]] && pass "the OCI registry (/v2/) answers through Caddy (${_c})" || fail "/v2/ answers ${_c:-nothing}"

# 5. Sign-in goes to Authentik. Without a published name there is no redirect
#    URI, so identity:identity registers nothing, by design.
PUB="$(remote "jq -r 'select(.proxyPublished != false) | .config[\"network:proxy\"].proxyDomain // .proxyDomain // empty' /etc/nixos/artifact-keeper.json")"
if [[ -z "${PUB}" ]]; then
    skipt "sign-in with Authentik: not published, so no OIDC client (the built-in admin only)"
elif [[ "$(remote "sudo test -s /etc/secrets/artifact-keeper.env && echo yes")" == "yes" ]]; then
    _iss="$(remote "sudo sed -n 's/^OIDC_ISSUER=//p' /run/artifact-keeper/backend.env")"
    [[ -n "${_iss}" ]] && pass "Authentik is configured (issuer ${_iss})" || fail "the Authentik client is written but the backend has no OIDC_ISSUER"
    # The issuer must be Authentik's own, byte for byte (its trailing slash
    # included): the ID token's iss is checked against it.
    _real="$(remote "d=\$(sudo sed -n 's/^OIDC_DISCOVERY_URI=//p' /etc/secrets/artifact-keeper.env); curl -s --max-time 10 \"\$d\" | jq -r .issuer")"
    if [[ -n "${_real}" && "${_real}" != null ]]; then
        [[ "${_iss}" == "${_real}" ]] && pass "the issuer matches Authentik's (${_real})" \
            || fail "the issuer ${_iss} is not Authentik's ${_real}: sign-in fails with InvalidIssuer"
    fi
    _prov="$(remote "curl -s --max-time 10 http://localhost/api/v1/auth/sso/providers")"
    [[ "${_prov}" == *"oidc"* || "${_prov}" == *"OIDC"* ]] && pass "the login page offers single sign-on" || skipt "SSO provider list not readable (${_prov:0:80})"
    # The sign-in round trip: the provider's login URL sends the browser to
    # Authentik with a return address that is a real route here. One that is
    # not (an old callback path) answers 401 with a Basic challenge, and the
    # browser opens its own login dialog instead of finishing the sign-in.
    _lu="$(jq -r '.[0].login_url // empty' <<<"${_prov}" 2>/dev/null)"
    if [[ -n "${_lu}" ]]; then
        _loc="$(remote "curl -s -o /dev/null -D - --max-time 10 http://localhost${_lu}" | tr -d '\r' | sed -n 's/^[Ll]ocation: //p')"
        _ru="$(python3 -c 'import sys,urllib.parse as u;print(u.parse_qs(u.urlparse(sys.argv[1]).query).get("redirect_uri",[""])[0])' "${_loc}" 2>/dev/null)"
        _rp="/${_ru#*://*/}"
        _ch="$(remote "curl -s -o /dev/null -D - --max-time 10 -H 'Sec-Fetch-Dest: document' 'http://localhost${_rp}?code=x&state=y'" | tr -d '\r' | grep -ci '^www-authenticate: basic')"
        if [[ "${_ru}" == "https://${PUB}/"* && "${_ch}" == 0 ]]; then
            pass "single sign-on returns to ${_rp}, a route that finishes the sign-in"
        else
            fail "single sign-on returns to ${_ru:-nothing}: ${_rp} is no sign-in route here (a browser login dialog instead of the sign-in)"
        fi
    fi
else
    fail "no Authentik client (/etc/secrets/artifact-keeper.env) — identity:identity has not run"
fi

# 6. The administrator's secret is the VM's own; anonymous writes are refused.
_c="$(remote "curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST -H 'content-type: application/json' -d '{\"key\":\"t\",\"name\":\"t\",\"format\":\"generic\",\"repo_type\":\"local\"}' http://localhost/api/v1/repositories")"
[[ "${_c}" == 401 || "${_c}" == 403 ]] && pass "creating a repository without credentials is refused (${_c})" || fail "an anonymous repository create answers ${_c:-nothing}"

# 7. Published through the firewall's Caddy.
FW4="$(getent ahostsv4 firewall.mgmt.internal | awk '{print $1; exit}')"
if [[ -n "${PUB}" && -n "${FW4}" ]]; then
    _c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 --resolve "${PUB}:443:${FW4}" "https://${PUB}/health")"
    [[ "${_c}" == 200 ]] && pass "https://${PUB}/health answers through the site's proxy" || fail "https://${PUB}/health answers ${_c:-nothing}"
    _c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 --resolve "${PUB}:443:${FW4}" "https://${PUB}/v2/")"
    [[ "${_c}" == 200 || "${_c}" == 401 ]] && pass "https://${PUB}/v2/ answers (${_c}): docker clients can use it" || fail "https://${PUB}/v2/ answers ${_c:-nothing}"
else
    skipt "not published — checked on the VM only"
fi

echo ""
info "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
