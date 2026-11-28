#!/usr/bin/env bash
#
# test-subscription.sh — the site's subscription token and its git credential
# helper, offline: stored once with this account's permissions only, handed to
# git for the forge's host and no other, never printed, removed by clear.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUB="${HERE}/../../manager/site-manager/subscription.sh"
command -v jq >/dev/null || { echo "jq not found — cannot run here."; exit 77; }
PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/sub.XXXXXX")"; trap 'rm -rf "${TMP}"' EXIT
export HOME="${TMP}/home" GIT_CONFIG_NOSYSTEM=1 TAPPAAS_SECRETS_DIR="${TMP}/secrets" TAPPAAS_BIN_DIR="${TMP}/bin"
mkdir -p "${HOME}"; unset GIT_CONFIG_GLOBAL
cat > "${TMP}/site-manager" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${TMP_LOG}"
STUB
chmod +x "${TMP}/site-manager"; export SITE_MANAGER_BIN="${TMP}/site-manager" TMP_LOG="${TMP}/sm.log"

out="$(echo "tok-secret-1234" | "${SUB}" set 2>&1)"; [[ $? == 2 ]] && ok "the first set needs --user" || bad "set without --user: ${out}"
out="$(echo "  tok-secret-1234  " | "${SUB}" set --user site-hr --host forge.example --no-check 2>&1)"
[[ $? == 0 ]] && ok "set stores the token" || bad "set: ${out}"
[[ "$(jq -r .token "${TAPPAAS_SECRETS_DIR}/subscription.json")" == tok-secret-1234 ]] && ok "whitespace stripped" || bad "token stored wrong"
perm="$(stat -c %a "${TAPPAAS_SECRETS_DIR}/subscription.json" 2>/dev/null || stat -f %Lp "${TAPPAAS_SECRETS_DIR}/subscription.json")"
[[ "${perm}" == 600 ]] && ok "the token file is 600" || bad "mode ${perm}"
[[ "$(git config --global --get credential.https://forge.example.helper)" == "${TMP}/bin/subscription.sh credential" ]] \
    && ok "the helper is registered for the forge's host" || bad "helper not registered"
[[ "${out}" != *tok-secret* ]] && ok "set never prints the token" || bad "set printed the token"
grep -q "repository modify TAPPaaS --url https://forge.example/TAPPaaSBiz/TAPPaaS" <<<"${out}" && ok "set says how to switch" || bad "no switch hint"

ans="$(printf 'protocol=https\nhost=forge.example\n\n' | "${SUB}" credential get)"
[[ "${ans}" == $'username=site-hr\npassword=tok-secret-1234' ]] && ok "the helper answers for the forge" || bad "helper answer: ${ans}"
ans="$(printf 'protocol=https\nhost=codeberg.org\n\n' | "${SUB}" credential get)"
[[ -z "${ans}" ]] && ok "the helper says nothing for another host" || bad "helper leaked to codeberg"
ans="$(printf 'protocol=http\nhost=forge.example\n\n' | "${SUB}" credential get)"
[[ -z "${ans}" ]] && ok "nor over plain http" || bad "helper answered over http"

out="$("${SUB}" show --offline 2>&1)"
grep -q "site-hr@forge.example" <<<"${out}" && grep -q "…1234" <<<"${out}" && [[ "${out}" != *tok-secret* ]] \
    && ok "show names the account and the last 4 only" || bad "show: ${out}"

echo "tok-2" | "${SUB}" set --host forge.example --no-check --switch >/dev/null 2>&1
[[ "$(jq -r .user "${TAPPAAS_SECRETS_DIR}/subscription.json")" == site-hr ]] && ok "a renewal keeps the account" || bad "renewal lost the user"
grep -q "repository modify TAPPaaS --url https://forge.example/TAPPaaSBiz/TAPPaaS --branch production" "${TMP_LOG}" \
    && ok "--switch points TAPPaaS at the subscriber line" || bad "switch: $(cat "${TMP_LOG}")"
[[ "$(git config --global --get-all credential.https://forge.example.helper | wc -l | tr -d ' ')" == 1 ]] && ok "the helper is registered once" || bad "helper duplicated"

"${SUB}" clear --switch >/dev/null 2>&1
[[ ! -e "${TAPPAAS_SECRETS_DIR}/subscription.json" ]] && ok "clear removes the token" || bad "token left behind"
git config --global --get credential.https://forge.example.helper >/dev/null && bad "helper left registered" || ok "clear unregisters the helper"
grep -q "codeberg.org/TAPPaaS/TAPPaaS --branch stable" "${TMP_LOG}" && ok "clear --switch returns to the public line" || bad "no switch back"
out="$("${SUB}" show 2>&1)"; grep -q "No subscription" <<<"${out}" && ok "show without a subscription" || bad "show: ${out}"

echo "tok-staging" | "${SUB}" set --user site-mf --host forge.example --repo TAPPaaS/TAPPaaS --branch staging --no-check --switch >/dev/null 2>&1
grep -q "repository modify TAPPaaS --url https://forge.example/TAPPaaS/TAPPaaS --branch staging" "${TMP_LOG}" \
    && ok "a staging site reads TAPPaaS/TAPPaaS staging with its token" || bad "staging switch: $(tail -1 "${TMP_LOG}")"
out="$("${SUB}" show --offline 2>&1)"; grep -q "reads: https://forge.example/TAPPaaS/TAPPaaS (staging)" <<<"${out}" && ok "show names what it reads" || bad "show staging: ${out}"
out="$(echo t | "${SUB}" set --repo 'bad repo' --no-check 2>&1)"; [[ $? != 0 ]] && ok "a malformed --repo is refused" || bad "bad repo accepted"

# A token the forge refuses changes nothing.
"${SUB}" clear >/dev/null 2>&1
out="$(echo "bad-token" | SUBSCRIPTION_CHECK_BIN=false "${SUB}" set --user site-hr --host forge.example 2>&1)"
[[ $? == 1 ]] && grep -q "nothing was stored" <<<"${out}" && ok "a refused first token fails" || bad "refused first set: ${out}"
[[ ! -e "${TAPPAAS_SECRETS_DIR}/subscription.json" ]] && ok "…and leaves no token file" || bad "a refused token was stored"
git config --global --get credential.https://forge.example.helper >/dev/null && bad "the helper stayed registered for a refused token" || ok "…and no helper"
echo "good-token" | SUBSCRIPTION_CHECK_BIN=true "${SUB}" set --user site-hr --host forge.example >/dev/null 2>&1
out="$(echo "bad-token" | SUBSCRIPTION_CHECK_BIN=false "${SUB}" set --host forge.example 2>&1)"
[[ $? == 1 ]] && grep -q "stored before is kept" <<<"${out}" && ok "a refused renewal fails" || bad "refused renewal: ${out}"
[[ "$(jq -r .token "${TAPPAAS_SECRETS_DIR}/subscription.json")" == good-token ]] && ok "…and the working token is kept" || bad "the working token was overwritten"
git config --global --get credential.https://forge.example.helper >/dev/null && ok "…with its helper" || bad "the helper was dropped"
ls -A "${TAPPAAS_SECRETS_DIR}" | grep -v '^subscription.json$' | grep . >/dev/null && bad "a temporary file was left in secrets: $(ls -A "${TAPPAAS_SECRETS_DIR}")" || ok "no temporary file is left"
cat > "${TMP}/down" <<'DOWN'
#!/usr/bin/env bash
exit 3
DOWN
chmod +x "${TMP}/down"
echo "later-token" | SUBSCRIPTION_CHECK_BIN="${TMP}/down" "${SUB}" set --host forge.example >/dev/null 2>&1
[[ "$(jq -r .token "${TAPPAAS_SECRETS_DIR}/subscription.json")" == later-token ]] && ok "an unreachable forge still stores the token" || bad "outage dropped the token"

echo; echo "${PASS} passed, ${FAIL} failed"; (( FAIL == 0 ))
