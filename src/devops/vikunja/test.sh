#!/usr/bin/env bash
# TAPPaaS Module: vikunja — Verification Tests
#
# Run from tappaas-cicd as the tappaas user. Usage: ./test.sh [vmname]

set -uo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-vikunja}" 2>/dev/null || true

VMNAME="$(get_config_value 'vmname' 'vikunja' 2>/dev/null || echo vikunja)"
ZONE0NAME="$(get_config_value 'zone0' 'srvWork' 2>/dev/null || echo srvWork)"
TARGET="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)
remote() { ssh "${SSH_OPTS[@]}" "tappaas@${TARGET}" "$@" 2>/dev/null; }

PASSED=0; FAILED=0
pass() { info "  ${GN}✓${CL} $1"; PASSED=$((PASSED + 1)); }
fail() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }
skipt() { info "  - $1 (skipped)"; }

info "${BOLD}Vikunja on ${TARGET}${CL}"
remote "exit 0" || { fail "cannot reach tappaas@${TARGET}"; echo "Results: ${PASSED} passed, ${FAILED} failed"; exit 1; }

# 1. The services run.
for u in postgresql vikunja-env vikunja; do
    [[ "$(remote "systemctl is-active ${u}")" == "active" ]] && pass "${u} is active" \
        || fail "${u} is not active (journalctl -u ${u} on the VM)"
done
[[ "$(remote "systemctl is-active vikunja-backup.timer")" == "active" ]] && pass "the daily database dump is scheduled" \
    || fail "vikunja-backup.timer is not active"

# 2. It answers, on the version this build installed, with its kept secret.
# Vikunja comes from the release's nixpkgs, so its version moves with the pin:
# what runs must be the package the service starts; appVersion only records it.
INFO="$(remote "curl -sf --max-time 10 http://localhost:3456/api/v1/info")"
[[ -n "${INFO}" ]] && pass "/api/v1/info answers" || fail "/api/v1/info does not answer"
_running="$(jq -r '.version // empty' <<<"${INFO}" 2>/dev/null)"; _running="${_running#v}"
_built="$(remote "systemctl show -p ExecStart --value vikunja" \
    | grep -o '/nix/store/[a-z0-9]*-vikunja-[0-9][^/ ]*' | head -1 | sed 's|.*-vikunja-||')"
[[ -n "${_running}" && "${_running}" == "${_built}" ]] && pass "Vikunja ${_running}, the version this build installed" \
    || fail "Vikunja runs ${_running:-?}, the build installed ${_built:-?} (restart vikunja on the VM)"
_pinned="$(remote "jq -r '.appVersion // empty' /etc/nixos/vikunja.json")"
[[ -z "${_running}" || "${_pinned}" == "${_running}" ]] \
    || warn "  the module records Vikunja ${_pinned:-no version}, the release ships ${_running} — update appVersion in vikunja.json"
[[ "$(remote "sudo grep -c '^VIKUNJA_SERVICE_SECRET=.\{32,\}' /run/vikunja-env/env")" == "1" ]] \
    && pass "Vikunja signs with a kept secret (a restart signs nobody out)" || fail "no VIKUNJA_SERVICE_SECRET in Vikunja's environment"
[[ "$(jq -r '.auth.local.registration_enabled' <<<"${INFO}" 2>/dev/null)" == "false" ]] \
    && pass "registration through Vikunja's own form is closed" || fail "Vikunja's registration form is open"
# Postgres listens on the VM only; the firewall does not open 5432 either.
_pg="$(remote "sudo ss -Hltn 'sport = :5432'" | awk '{print $4}' | paste -sd' ' -)"
[[ -n "${_pg}" && "${_pg}" != *"0.0.0.0"* && "${_pg}" != *"[::]"* ]] \
    && pass "Postgres listens on loopback only (${_pg})" || fail "Postgres listens on ${_pg:-nothing}"

# 3. Sign in with Authentik.
PUB="$(remote "jq -r 'select(.proxyPublished != false) | .proxyDomain // empty' /etc/nixos/vikunja.json")"
FW4="$(getent ahostsv4 firewall.mgmt.internal | awk '{print $1; exit}')"
_local="$(jq -r '.auth.local.enabled' <<<"${INFO}" 2>/dev/null)"
_oidc="$(jq -r '.auth.openid_connect.enabled' <<<"${INFO}" 2>/dev/null)"
if [[ "$(remote "test -s /etc/secrets/vikunja.env && echo yes")" != "yes" ]]; then
    [[ "${_oidc}" == "false" ]] \
        && pass "no Authentik sign-in yet (identity:identity has not run); registration is closed, so nobody can sign in" \
        || fail "no Authentik client on the VM, but Vikunja offers OpenID sign-in"
else
    [[ "${_local}" == "false" ]] && pass "local login is off" || fail "local login is on beside Authentik"
    _prov="$(jq -r '.auth.openid_connect.providers[]? | "\(.key) \(.auth_url) \(.scope)"' <<<"${INFO}" 2>/dev/null | head -1)"
    read -r _pkey _purl _pscope <<<"${_prov}"
    [[ "${_oidc}" == "true" && "${_pkey}" == "authentik" && "${_purl}" == https://*/application/o/* ]] \
        && pass "Vikunja signs in with Authentik (${_purl})" || fail "the Authentik provider is not offered (${_prov:-none})"
    [[ "${_prov}" == *vikunja_scope* ]] && pass "Vikunja asks for the team scope (vikunja_scope)" \
        || fail "Vikunja does not ask for vikunja_scope: the devops team is never filled"
    # The issuer Authentik registered must answer: Vikunja reads it at start.
    _duri="$(remote "sudo sed -n 's/^OIDC_DISCOVERY_URI=//p' /etc/secrets/vikunja.env" | tail -1)"
    _iss="$(curl -sf --max-time 10 "${_duri}" | jq -r '.issuer // empty' 2>/dev/null)"
    [[ -n "${_iss}" ]] && pass "Authentik's discovery document answers (${_iss})" \
        || fail "Authentik's discovery document does not answer at ${_duri:-?}"
    _scopes="$(curl -sf --max-time 10 "${_duri}" | jq -r '.scopes_supported // [] | join(" ")' 2>/dev/null)"
    [[ " ${_scopes} " == *" vikunja_scope "* ]] && pass "Authentik offers vikunja_scope (the devops team claim)" \
        || fail "Authentik does not offer vikunja_scope (${_scopes:-no scopes})"
fi

# 4. Through the published name.
if [[ -n "${PUB}" && -n "${FW4}" ]]; then
    _code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --resolve "${PUB}:443:${FW4}" "https://${PUB}/api/v1/info")"
    [[ "${_code}" == "200" ]] && pass "https://${PUB}/api/v1/info answers through the proxy" \
        || fail "https://${PUB}/api/v1/info answers ${_code} through the proxy"
    _front="$(curl -s --max-time 10 --resolve "${PUB}:443:${FW4}" "https://${PUB}/api/v1/info" | jq -r '.frontend_url // empty' 2>/dev/null)"
    [[ "${_front}" == "https://${PUB}/" ]] && pass "Vikunja builds its links from https://${PUB}/" \
        || fail "Vikunja's public URL is ${_front:-unset}, not https://${PUB}/"
else
    skipt "not published — checked on the VM only"
fi

# 5. The Forgejo link, when forgejo:issues has wired it.
if [[ "$(remote "test -s /etc/secrets/forgejo-issues.env && echo yes")" != "yes" ]]; then
    skipt "no Forgejo link (forgejo:issues not wired: no Forgejo, or no issueOrgs)"
else
    for u in forgejo-link-setup forgejo-link; do
        [[ "$(remote "systemctl is-active ${u}")" == "active" ]] && pass "${u} is active" \
            || fail "${u} is not active (journalctl -u ${u} on the VM)"
    done
    _h="$(remote "curl -sf --max-time 10 http://127.0.0.1:3457/health")"
    [[ "$(jq -r '.ok // false' <<<"${_h}" 2>/dev/null)" == "true" ]] \
        && pass "the relay follows $(jq -r '.orgs | join(", ")' <<<"${_h}") ($(jq -r .tasks <<<"${_h}") issues mirrored)" \
        || fail "the relay does not answer /health"
    [[ "$(jq -r '.team // empty' <<<"${_h}" 2>/dev/null)" =~ ^[0-9]+$ ]] \
        && pass "the linked projects are shared with team $(jq -r .team <<<"${_h}")" \
        || skipt "the team is not in Vikunja yet (a member of LINK_TEAM has not signed in)"
    _c="$(remote 'bash -s' <<'EOSH'
s=$(sudo sed -n 's/^FORGEJO_WEBHOOK_SECRET=//p' /etc/secrets/forgejo-issues.env)
sig=$(printf '{}' | openssl dgst -sha256 -hmac "$s" | sed 's/^.*= //')
curl -s --max-time 15 -H 'X-Forgejo-Event: forgejo-link-check' -H "X-Forgejo-Signature: $sig" --data-raw '{}' http://127.0.0.1:3457/forgejo
EOSH
)"
    [[ "$(jq -r '.ok // false' <<<"${_c}" 2>/dev/null)" == "true" ]] \
        && pass "the relay checks signatures and its Vikunja token works" || fail "signed check refused: ${_c:-no answer}"
    [[ "$(remote "curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H 'X-Forgejo-Event: issues' --data-raw '{}' http://127.0.0.1:3457/forgejo")" == "401" ]] \
        && pass "an unsigned event is refused" || fail "the relay takes an unsigned event"
fi

# 6. The read-only user for vikunja:tasks consumers: always made, and its token
#    may read but not write (checked on every update, so a Vikunja upgrade that
#    changes the token table is caught).
[[ "$(remote "systemctl is-active vikunja-reader-setup")" == "active" ]] && pass "vikunja-reader-setup is active" \
    || fail "vikunja-reader-setup is not active (journalctl -u vikunja-reader-setup on the VM)"
_rc="$(remote 'bash -s' <<'EOSH'
t=$(sudo cat /var/lib/vikunja-reader-secrets/token 2>/dev/null)
r=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H "Authorization: Bearer $t" 'http://127.0.0.1:3456/api/v1/projects?per_page=1')
w=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X PUT -H "Authorization: Bearer $t" -H 'Content-Type: application/json' \
    --data-raw '{"title":"tasks-reader write check"}' http://127.0.0.1:3456/api/v1/projects)
echo "$r $w"
EOSH
)"
read -r _rr _rw <<<"${_rc}"
[[ "${_rr}" == "200" ]] && pass "the read-only token of tasks-reader reads projects" \
    || fail "Vikunja refuses the read-only token of tasks-reader (HTTP ${_rr:-?})"
[[ "${_rw}" == "401" || "${_rw}" == "403" ]] && pass "the read-only token may not write (HTTP ${_rw})" \
    || fail "a write with the read-only token answered HTTP ${_rw:-?}"
_teams="$(remote "ls /etc/vikunja-tasks/teams 2>/dev/null | paste -sd' ' -")"
[[ -n "${_teams}" ]] && pass "vikunja:tasks consumers: ${_teams}" || skipt "no vikunja:tasks consumer wired"

# 7. The roadmap writer (ADR-053 D11): always made; its token may change labels,
#    may not delete a project, and is on the mothership for the release scripts.
#    The write check updates one label of its own (made once), so a test run
#    leaves nothing behind; the delete check names a project id that does not
#    exist, so a token that wrongly could would still delete nothing (Vikunja
#    checks a token's rights before it looks the project up: 401, else 404).
[[ "$(remote "systemctl is-active vikunja-roadmap-setup")" == "active" ]] && pass "vikunja-roadmap-setup is active" \
    || fail "vikunja-roadmap-setup is not active (journalctl -u vikunja-roadmap-setup on the VM)"
_wc="$(remote 'bash -s' <<'EOSH'
t=$(sudo cat /var/lib/vikunja-roadmap-secrets/token 2>/dev/null)
A="Authorization: Bearer $t"; J='Content-Type: application/json'; V=http://127.0.0.1:3456/api/v1
name='tappaas: roadmap-writer check'
id=$(curl -s --max-time 10 -H "$A" "$V/labels?per_page=50&s=roadmap-writer" | jq -r --arg n "$name" '.[]? | select(.title == $n) | .id' | head -1)
if [ -z "$id" ]; then
    id=$(curl -s --max-time 10 -X PUT -H "$A" -H "$J" --data-raw "{\"title\":\"$name\"}" "$V/labels" | jq -r '.id // empty')
fi
u=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST -H "$A" -H "$J" \
    --data-raw "{\"title\":\"$name\",\"description\":\"checked $(date -u +%F)\"}" "$V/labels/${id:-0}")
d=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X DELETE -H "$A" "$V/projects/2147480000")
echo "${id:-none} $u $d"
EOSH
)"
read -r _wid _wu _wd <<<"${_wc}"
[[ "${_wu}" == "200" ]] && pass "the roadmap writer may change labels (label ${_wid})" \
    || fail "the roadmap writer could not change its own label (HTTP ${_wu:-?}, label ${_wid:-?})"
[[ "${_wd}" == "401" || "${_wd}" == "403" ]] && pass "the roadmap writer may not delete projects (HTTP ${_wd})" \
    || fail "a project delete with the roadmap writer's token answered HTTP ${_wd:-?}"
_wf="${TAPPAAS_SECRETS_DIR:-/home/tappaas/secrets}/vikunja-roadmap.${VMNAME}.token"
[[ -s "${_wf}" && "$(stat -c %a "${_wf}" 2>/dev/null)" == "600" ]] && pass "the writer's token is on this mothership (${_wf})" \
    || fail "no ${_wf} (0600) on this mothership: run the vikunja update"

echo ""
info "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
