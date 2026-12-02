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

# 8. Paths only: from outside the site, the VM serves reads of the internet
#    paths and nothing else. The VM's own address stands in for the proxy's hop
#    (it is in the VM's zone, a trusted hop); the caller is in X-Forwarded-For.
_env="$(remote "sudo cat /var/lib/artifact-keeper/caddy.env")"
_trusted="$(sed -n 's/^AK_TRUSTED_PROXIES=//p' <<<"${_env}")"; _site="$(sed -n 's/^AK_SITE_NETWORKS=//p' <<<"${_env}")"
[[ -n "${_trusted}" && -n "${_site}" ]] && pass "the VM knows the proxy's hop (${_trusted}) and the site (${_site:0:80})" \
    || fail "caddy.env lacks the proxy's hop or the site's networks (the module's update writes them)"
[[ "$(remote "sudo grep -c '^AK_GUEST_ACCESS_ENABLED=true' /run/artifact-keeper/backend.env")" -ge 1 ]] \
    && pass "guest access is on (a public repository is readable without signing in)" || fail "guest access is not pinned on"
VMIP="$(remote "hostname -I" | awk '{print $1}')"
OUTSIDE=(-H 'X-Forwarded-For: 203.0.113.9')
vcode() { remote "curl -s -o /dev/null -w '%{http_code}' --max-time 10 $*"; }
if [[ "${_site}" == "0.0.0.0/0 ::/0" ]]; then
    skipt "outside callers: not published, whoever reaches the VM is the site"
elif [[ -n "${VMIP}" ]]; then
    for p in / /api/v1/repositories /v2/; do
        _c="$(vcode "${OUTSIDE[*]@Q}" "http://${VMIP}${p}")"
        [[ "${_c}" == 403 ]] && pass "outside: ${p} answers 403 on the VM" || fail "outside: ${p} answers ${_c:-nothing} on the VM"
    done
    _c="$(vcode -X POST "${OUTSIDE[*]@Q}" "http://${VMIP}/api/v1/auth/login")"
    [[ "${_c}" == 403 ]] && pass "outside: the password sign-in answers 403 on the VM" || fail "outside: the password sign-in answers ${_c:-nothing}"
    mapfile -t IPATHS < <(remote "jq -r '(.config[\"network:proxy\"].proxyAccess // .proxyAccess // [])[] | select((.zones // []) | index(\"internet\")) | .paths[]' /etc/nixos/artifact-keeper.json")
    for p in "${IPATHS[@]+"${IPATHS[@]}"}"; do
        _probe="${p%\*}tappaas-test-absent"
        _c="$(vcode "${OUTSIDE[*]@Q}" "http://${VMIP}${_probe}")"
        [[ "${_c}" != 403 ]] && pass "outside: a read of ${p} reaches Artifact Keeper (${_c})" || fail "outside: a read of ${p} is refused on the VM"
        _c="$(vcode -X DELETE "${OUTSIDE[*]@Q}" "http://${VMIP}${_probe}")"
        [[ "${_c}" == 403 ]] && pass "outside: a write on ${p} answers 403" || fail "outside: a write on ${p} answers ${_c:-nothing}"
    done
fi
if [[ -n "${VMIP}" ]]; then
    # A wrong password: answered by the VM's Caddy, so it never counts towards
    # locking the account.
    _c="$(vcode -u admin:tappaas-test-wrong "http://${VMIP}/general/tappaas-test/x")"
    [[ "${_c}" == 403 ]] && pass "the built-in admin's password is refused on package paths (${_c})" || fail "the admin's password on a package path answers ${_c:-nothing}"
fi

# 9. Declared repositories, end to end. A canary file in the first public and
#    the first private repository; a read token scoped to the private one,
#    valid one day; both removed at the end.
REPOS="$(remote "jq -c '.artifactKeeperRepositories // []' /etc/nixos/artifact-keeper.json")"
# akapi <method> <path> [<json body>] — the API on the VM as the built-in admin.
akapi() {
    remote "sudo bash -s" -- "$1" "$2" "$(base64 -w0 <<<"${3:-}")" <<'REMOTE'
# One admin sign-in per run: Artifact Keeper limits sign-ins per account, and a
# sign-in per call ran into it (then every later call went out without a token).
f=/run/tappaas-ak-test.jwt
if [ -s "$f" ] && [ $(( $(date +%s) - $(stat -c %Y "$f") )) -lt 300 ]; then t=$(cat "$f"); else
  p=$(cat /var/lib/artifact-keeper/secrets/admin)
  t=$(curl -sf -H 'content-type: application/json' -d "{\"username\":\"admin\",\"password\":\"$p\"}" http://localhost/api/v1/auth/login | jq -r .access_token)
  (umask 077; printf '%s' "$t" > "$f")
fi
b="$(base64 -d <<<"$3")"
if [ -n "$b" ]; then
  curl -s -w '\n%{http_code}' -X "$1" -H "Authorization: Bearer $t" -H 'content-type: application/json' --data-binary "$b" "http://localhost$2"
else
  curl -s -w '\n%{http_code}' -X "$1" -H "Authorization: Bearer $t" "http://localhost$2"
fi
REMOTE
}
while read -r _k _v; do
    [[ -n "${_k}" ]] || continue
    _r="$(akapi GET "/api/v1/repositories/${_k}")"
    if [[ "${_r##*$'\n'}" == 200 && "$(jq -r .visibility <<<"${_r%$'\n'*}")" == "${_v}" ]]; then
        pass "repository ${_k} exists, ${_v}"
    else
        fail "repository ${_k}: HTTP ${_r##*$'\n'}, visibility $(jq -r '.visibility // "?"' <<<"${_r%$'\n'*}" 2>/dev/null) (declared ${_v})"
    fi
done < <(jq -r '.[] | "\(.key) \(.visibility // "private")"' <<<"${REPOS}")

PUBREPO="$(jq -r '[.[] | select(.visibility == "public")][0].key // empty' <<<"${REPOS}")"
# The private side writes a canary and makes a token: only in a declared private
# repository whose name ends in -test (or the one TAPPAAS_AK_TEST_PRIVATE names),
# never in a live one, which may carry grants of its own that refuse the token.
PRIVREPO="${TAPPAAS_AK_TEST_PRIVATE:-$(jq -r '[.[] | select((.visibility // "private") == "private" and (.key | endswith("-test")))][0].key // empty' <<<"${REPOS}")}"
if [[ -n "${PUB}" && -n "${FW4}" && -n "${PUBREPO}" ]]; then
    CANARY="tappaas-canary-$$.txt"
    CREPOS=("${PUBREPO}"); [[ -n "${PRIVREPO}" ]] && CREPOS+=("${PRIVREPO}")
    _body="TAPPaaS canary $(date -u +%FT%TZ)"
    _sha="$(printf '%s' "${_body}" | sha256sum | awk '{print $1}')"
    for _k in "${CREPOS[@]}"; do
        _c="$(remote "sudo bash -s" -- "${_k}" "${CANARY}" "$(base64 -w0 <<<"${_body}")" <<'REMOTE'
# One admin sign-in per run: Artifact Keeper limits sign-ins per account, and a
# sign-in per call ran into it (then every later call went out without a token).
f=/run/tappaas-ak-test.jwt
if [ -s "$f" ] && [ $(( $(date +%s) - $(stat -c %Y "$f") )) -lt 300 ]; then t=$(cat "$f"); else
  p=$(cat /var/lib/artifact-keeper/secrets/admin)
  t=$(curl -sf -H 'content-type: application/json' -d "{\"username\":\"admin\",\"password\":\"$p\"}" http://localhost/api/v1/auth/login | jq -r .access_token)
  (umask 077; printf '%s' "$t" > "$f")
fi
printf '%s' "$(base64 -d <<<"$3")" | curl -s -o /dev/null -w '%{http_code}' -X PUT -H "Authorization: Bearer $t" --data-binary @- "http://localhost/api/v1/repositories/$1/artifacts/$2"
REMOTE
)"
        [[ "${_c}" == 2* ]] && pass "canary uploaded to ${_k} from inside (${_c})" || fail "canary upload to ${_k} answers ${_c:-nothing}"
    done
    pcurl() { curl -s -o /dev/null -w '%{http_code}' --max-time 15 --resolve "${PUB}:443:${FW4}" "$@"; }
    _c="$(pcurl "https://${PUB}/general/${PUBREPO}/${CANARY}")"
    [[ "${_c}" == 200 ]] && pass "anonymous download from ${PUBREPO} through the proxy (200)" || fail "anonymous download from ${PUBREPO} answers ${_c:-nothing}"
    TOKEN=""; TOKEN_ID=""
    if [[ -z "${PRIVREPO}" ]]; then
        skipt "private repository and scoped token: no private *-test repository declared (TAPPAAS_AK_TEST_PRIVATE names one)"
    else
    _c="$(pcurl "https://${PUB}/general/${PRIVREPO}/${CANARY}")"
    [[ "${_c}" == 401 || "${_c}" == 403 || "${_c}" == 404 ]] && pass "anonymous download from ${PRIVREPO} is refused (HTTP ${_c})" \
        || fail "anonymous download from ${PRIVREPO} answers ${_c:-nothing}"
    _rid="$(akapi GET "/api/v1/repositories/${PRIVREPO}" | sed '$d' | jq -r .id)"
    _t="$(akapi POST /api/v1/auth/tokens "{\"name\":\"tappaas-test-$$\",\"scopes\":[\"read:artifacts\"],\"expires_in_days\":1,\"repo_selector\":{\"match_repos\":[\"${_rid}\"]}}" | sed '$d')"
    TOKEN="$(jq -r '.token // empty' <<<"${_t}")"; TOKEN_ID="$(jq -r '.id // empty' <<<"${_t}")"
    if [[ -n "${TOKEN}" ]]; then
        _c="$(pcurl -H "Authorization: Bearer ${TOKEN}" "https://${PUB}/general/${PRIVREPO}/${CANARY}")"
        [[ "${_c}" == 200 ]] && pass "token download from ${PRIVREPO} through the proxy (200)" || fail "token download from ${PRIVREPO} answers ${_c:-nothing}"
        _c="$(pcurl -H "Authorization: Bearer ${TOKEN}" "https://${PUB}/general/${PUBREPO}/${CANARY}")"
        [[ "${_c}" == 200 ]] && pass "the scoped token still reads the public repository (200)" || fail "the scoped token on ${PUBREPO} answers ${_c:-nothing}"
    else
        fail "no scoped read token could be made: ${_t:0:120}"
    fi
    fi
    # From outside, when an outside host is named: TAPPAAS_OUTSIDE_PROBE=<ssh destination>.
    if [[ -n "${TAPPAAS_OUTSIDE_PROBE:-}" && -n "${PRIVREPO}" ]]; then
        info "  From outside (${TAPPAAS_OUTSIDE_PROBE}):"
        HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        _o="$({ printf 'AK_TOKEN=%q\n' "${TOKEN}"; cat "${HERE}/test-public.sh"; } \
              | ssh -o BatchMode=yes -o ConnectTimeout=15 "${TAPPAAS_OUTSIDE_PROBE}" bash -s -- \
                  "https://${PUB}" "/general/${PUBREPO}/${CANARY}" "/general/${PRIVREPO}/${CANARY}" "${_sha}" 2>&1)"
        sed 's/^/  /' <<<"${_o}"
        _p="$(sed -n 's/^Results: \([0-9]*\) passed, \([0-9]*\) failed$/\1 \2/p' <<<"${_o}")"
        if [[ -n "${_p}" && "${_p#* }" == 0 ]]; then pass "from outside: ${_p% *} checks passed"
        else fail "from outside: ${_p#* } failed (or the probe did not run)"; fi
    else
        skipt "from outside: set TAPPAAS_OUTSIDE_PROBE=<ssh destination outside the site> and declare a private *-test repository (test-public.sh runs there)"
    fi
    # Teardown: the token and the canaries.
    [[ -n "${TOKEN_ID}" ]] && { [[ "$(akapi DELETE "/api/v1/auth/tokens/${TOKEN_ID}" | tail -1)" == 2* ]] \
        && pass "the test token is revoked" || fail "the test token ${TOKEN_ID} could not be revoked"; }
    for _k in "${CREPOS[@]}"; do
        [[ "$(akapi DELETE "/api/v1/repositories/${_k}/artifacts/${CANARY}" | tail -1)" == 2* ]] \
            && pass "canary removed from ${_k}" || fail "canary ${CANARY} could not be removed from ${_k}"
    done
else
    skipt "canary download: needs a published name and a public repository in artifactKeeperRepositories"
fi
remote "sudo rm -f /run/tappaas-ak-test.jwt" >/dev/null 2>&1 || true

echo ""
info "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
