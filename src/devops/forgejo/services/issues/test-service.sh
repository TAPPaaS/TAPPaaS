#!/usr/bin/env bash
#
# TAPPaaS Forgejo Issues Service — Test
#
# The consumer's file, a webhook to its relay on every linked organisation, a
# read token Forgejo accepts, and the relay answering a signed check (which
# also proves its Vikunja token).
#
# Usage: test-service.sh <consuming-module-name>

set -uo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
# shellcheck source=../../service-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../service-lib.sh"

[[ -n "${1:-}" ]] || die "Usage: $0 <consuming-module-name>"
fsvc_init "$1"
HOOK_URL="http://${CONSUMING_HOST}:3457/forgejo"
FAILED=0
ok()  { info "  ${GN}✓${CL} $1"; }
bad() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }

info "${BOLD}forgejo:issues for ${CONSUMING_MODULE}${CL}"
ENVF="$(consumer_run <<<'sudo cat /etc/secrets/forgejo-issues.env' 2>/dev/null)"
if [[ -z "${ENVF}" ]]; then
    if [[ "$(normalize_module_config < "${CONSUMING_JSON}" | jq -r '.issueOrgs // [] | length')" == "0" ]]; then
        ok "no organisation named (issueOrgs) — nothing to link"; exit 0
    fi
    bad "/etc/secrets/forgejo-issues.env missing on ${CONSUMING_HOST}"; exit 1
fi
envvar() { sed -n "s/^$1=//p" <<<"${ENVF}" | tail -1; }
read -ra ORGS <<<"$(envvar FORGEJO_ORGS)"
[[ ${#ORGS[@]} -gt 0 ]] && ok "${CONSUMING_HOST} follows ${ORGS[*]}" || bad "no organisation is linked"

# shellcheck disable=SC2034  # read by fsvc_api
TOKEN="$(cat "${FSVC_TOKEN_FILE}" 2>/dev/null)"
for org in "${ORGS[@]}"; do
    _h="$(fsvc_api GET "/orgs/${org}/hooks?limit=50" 2>/dev/null \
          | jq -c --arg u "${HOOK_URL}" '[.[] | select(.config.url == $u)] | first // empty' 2>/dev/null)"
    [[ -n "${_h}" && "$(jq -r .active <<<"${_h}")" == "true" ]] \
        && ok "${org}: webhook to the relay ($(jq -r '.events | join(", ")' <<<"${_h}"))" \
        || bad "${org}: no active webhook to ${HOOK_URL}"
done

_rt="$(envvar FORGEJO_TOKEN)"
curl -sf --max-time 10 -H "Authorization: token ${_rt}" "${API}/user" >/dev/null \
    && ok "Forgejo accepts the read token" || bad "Forgejo refuses the read token on ${CONSUMING_HOST}"

_check="$(consumer_run <<'EOSH' 2>/dev/null
s=$(sudo sed -n 's/^FORGEJO_WEBHOOK_SECRET=//p' /etc/secrets/forgejo-issues.env)
b='{}'
sig=$(printf '%s' "$b" | openssl dgst -sha256 -hmac "$s" | sed 's/^.*= //')
curl -s --max-time 15 -H 'X-Forgejo-Event: forgejo-link-check' -H "X-Forgejo-Signature: $sig" \
    -H 'Content-Type: application/json' --data-raw "$b" http://127.0.0.1:3457/forgejo
EOSH
)"
[[ "$(jq -r '.ok // false' <<<"${_check}" 2>/dev/null)" == "true" ]] \
    && ok "the relay takes a signed event and reaches Vikunja with its token" \
    || bad "the relay did not answer a signed check (${_check:-no answer}) — journalctl -u forgejo-link on ${CONSUMING_HOST}"

# Forgejo's own VM reaches the relay (the webhook's path).
forgejo_run <<<"curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://${CONSUMING_HOST}:3457/health" 2>/dev/null | grep -q '^200$' \
    && ok "Forgejo's VM reaches the relay at ${CONSUMING_HOST}:3457" \
    || bad "Forgejo's VM cannot reach ${CONSUMING_HOST}:3457 (different zones need a rule from Forgejo to the relay)"

[[ ${FAILED} -eq 0 ]]
