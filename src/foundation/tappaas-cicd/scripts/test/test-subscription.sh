#!/usr/bin/env bash
#
# test-subscription.sh — the site's subscription token and its git credential
# helper, offline: stored once with this account's permissions only, handed to
# git for the exact repositories it reads and no other (ADR-002 D7), never
# printed, removed by clear. Real git is asked who it hands each URL to.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUB="${HERE}/../../manager/site-manager/subscription.sh"
command -v jq >/dev/null || { echo "jq not found — cannot run here."; exit 77; }
PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/sub.XXXXXX")"; trap 'rm -rf "${TMP}"' EXIT
export HOME="${TMP}/home" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 TAPPAAS_SECRETS_DIR="${TMP}/secrets" TAPPAAS_BIN_DIR="${TMP}/bin"
mkdir -p "${HOME}" "${TMP}/bin"; unset GIT_CONFIG_GLOBAL XDG_CONFIG_HOME GIT_ASKPASS SSH_ASKPASS
ln -s "$(cd "$(dirname "${SUB}")" && pwd)/subscription.sh" "${TMP}/bin/subscription.sh"
HC="${TMP}/bin/subscription.sh credential"
# Who does git hand this URL to? "<user>" or "none".
who() { local o; o="$(printf 'url=%s\n\n' "$1" | git credential fill 2>/dev/null)" && sed -n 's/^username=//p' <<<"${o}" || echo none; }
helpers() { git config --global --get-all "credential.$1.helper" | paste -sd'|' -; }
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
git config --global --get-all credential.https://forge.example.helper >/dev/null && bad "a helper is registered for the whole host" || ok "no helper for the whole host"
[[ "$(helpers https://forge.example/TAPPaaSBiz/TAPPaaS.git)" == "|${HC}" && "$(helpers https://forge.example/TAPPaaSBiz/TAPPaaS)" == "|${HC}" ]] \
    && ok "the helper is registered for the line's URLs, after a reset" || bad "per-repository helper: $(helpers https://forge.example/TAPPaaSBiz/TAPPaaS.git)"
[[ "$(git config --global --get credential.https://forge.example/TAPPaaSBiz/TAPPaaS.git.usehttppath)" == true ]] && ok "…with useHttpPath" || bad "no useHttpPath"
[[ "$(who https://forge.example/TAPPaaSBiz/TAPPaaS.git)" == site-hr ]] && ok "git hands the line's URL the token" || bad "git: $(who https://forge.example/TAPPaaSBiz/TAPPaaS.git)"
[[ "$(who https://forge.example/TAPPaaSBiz/Other.git)" == none ]] && ok "…and another repository on the forge nothing" || bad "another repository was answered"
[[ "${out}" != *tok-secret* ]] && ok "set never prints the token" || bad "set printed the token"
grep -q "repository modify TAPPaaS --url https://forge.example/TAPPaaSBiz/TAPPaaS" <<<"${out}" && ok "set says how to switch" || bad "no switch hint"

ans="$(printf 'protocol=https\nhost=forge.example\npath=TAPPaaSBiz/TAPPaaS.git\n\n' | "${SUB}" credential get)"
[[ "${ans}" == $'username=site-hr\npassword=tok-secret-1234' ]] && ok "the helper answers for the line" || bad "helper answer: ${ans}"
ans="$(printf 'protocol=https\nhost=forge.example\npath=TAPPaaSBiz/Other.git\n\n' | "${SUB}" credential get)"
[[ -z "${ans}" ]] && ok "the helper itself says nothing for another repository there" || bad "helper answered another repository"
ans="$(printf 'protocol=https\nhost=forge.example\n\n' | "${SUB}" credential get)"
[[ -z "${ans}" ]] && ok "…nor without a path" || bad "helper answered without a path"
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
[[ "$(helpers https://forge.example/TAPPaaSBiz/TAPPaaS.git)" == "|${HC}" ]] && ok "the helper is registered once" || bad "helper duplicated: $(helpers https://forge.example/TAPPaaSBiz/TAPPaaS.git)"

"${SUB}" clear --switch >/dev/null 2>&1
[[ ! -e "${TAPPAAS_SECRETS_DIR}/subscription.json" ]] && ok "clear removes the token" || bad "token left behind"
git config --global --get-regexp '^credential\..*\.helper$' | grep -cF "${HC}" >/dev/null && bad "helper left registered" || ok "clear unregisters the helper"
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
git config --global --get-regexp '^credential\..*\.helper$' | grep -cF "${HC}" >/dev/null && bad "the helper stayed registered for a refused token" || ok "…and no helper"
echo "good-token" | SUBSCRIPTION_CHECK_BIN=true "${SUB}" set --user site-hr --host forge.example >/dev/null 2>&1
out="$(echo "bad-token" | SUBSCRIPTION_CHECK_BIN=false "${SUB}" set --host forge.example 2>&1)"
[[ $? == 1 ]] && grep -q "stored before is kept" <<<"${out}" && ok "a refused renewal fails" || bad "refused renewal: ${out}"
[[ "$(jq -r .token "${TAPPAAS_SECRETS_DIR}/subscription.json")" == good-token ]] && ok "…and the working token is kept" || bad "the working token was overwritten"
[[ "$(who https://forge.example/TAPPaaSBiz/TAPPaaS.git)" == site-hr ]] && ok "…with its helper" || bad "the helper was dropped"
ls -A "${TAPPAAS_SECRETS_DIR}" | grep -v '^subscription.json$' | grep . >/dev/null && bad "a temporary file was left in secrets: $(ls -A "${TAPPAAS_SECRETS_DIR}")" || ok "no temporary file is left"
cat > "${TMP}/down" <<'DOWN'
#!/usr/bin/env bash
exit 3
DOWN
chmod +x "${TMP}/down"
echo "later-token" | SUBSCRIPTION_CHECK_BIN="${TMP}/down" "${SUB}" set --host forge.example >/dev/null 2>&1
[[ "$(jq -r .token "${TAPPAAS_SECRETS_DIR}/subscription.json")" == later-token ]] && ok "an unreachable forge still stores the token" || bad "outage dropped the token"


# ── Three repositories on one forge, each with its own account; a fourth with none ──
"${SUB}" clear >/dev/null 2>&1; rm -f "${HOME}/.gitconfig"
echo "tok-ci" | "${SUB}" set --user tappaas-ci --host forge.example --repo tappaas/TAPPaaS --branch main --no-check >/dev/null 2>&1
# An operator's own `store` for one repository, as hrossen has for TAPPaaSAdm/subscriptions.
printf 'https://adm-reader:tok-adm@forge.example/TAPPaaSAdm/subscriptions.git\n' > "${TMP}/store"
git config --global --add credential.https://forge.example/TAPPaaSAdm/subscriptions.git.helper ""
git config --global --add credential.https://forge.example/TAPPaaSAdm/subscriptions.git.helper "store --file=${TMP}/store"
git config --global credential.https://forge.example/TAPPaaSAdm/subscriptions.git.useHttpPath true
out="$(echo "tok-biz" | "${SUB}" repo-token set TAPPaaSBiz/TAPPaaSBiz --user biz-reader --no-check 2>&1)"
[[ $? == 0 && "${out}" != *tok-biz* ]] && ok "repo-token set stores a repository's own token, unprinted" || bad "repo-token set: ${out}"
perm="$(stat -c %a "${TAPPAAS_SECRETS_DIR}/repo-tokens.json" 2>/dev/null || stat -f %Lp "${TAPPAAS_SECRETS_DIR}/repo-tokens.json")"
[[ "${perm}" == 600 ]] && ok "…in a 600 file" || bad "repo-tokens mode ${perm}"
r1="$(who https://forge.example/tappaas/TAPPaaS.git) $(who https://forge.example/TAPPaaSAdm/subscriptions.git) $(who https://forge.example/TAPPaaSBiz/TAPPaaSBiz.git)"
[[ "${r1}" == "tappaas-ci adm-reader biz-reader" ]] && ok "three repositories, three accounts" || bad "accounts: ${r1}"
[[ "$(who https://forge.example/TAPPaaSBiz/TAPPaaSBiz)" == biz-reader ]] && ok "…either URL spelling" || bad "spelling without .git"
[[ "$(who https://forge.example/someone/fourth.git)" == none && "$(who https://forge.example/someone/fourth)" == none ]] \
    && ok "a fourth repository on the host: no helper answers" || bad "the fourth repository was answered: $(who https://forge.example/someone/fourth.git)"
out="$(echo "tok-ci2" | "${SUB}" set --host forge.example --no-check 2>&1)"
r2="$(who https://forge.example/tappaas/TAPPaaS.git) $(who https://forge.example/TAPPaaSAdm/subscriptions.git) $(who https://forge.example/TAPPaaSBiz/TAPPaaSBiz.git) $(who https://forge.example/someone/fourth.git)"
[[ "${r2}" == "tappaas-ci adm-reader biz-reader none" ]] && ok "renewing the subscription leaves the others as they are" || bad "after renewal: ${r2}"
out="$("${SUB}" show --offline 2>&1)"
grep -q "forge.example/TAPPaaSBiz/TAPPaaSBiz: read as biz-reader" <<<"${out}" && [[ "${out}" != *tok-biz* ]] && ok "show names a repository's own account, not its token" || bad "show: ${out}"
"${SUB}" repo add TAPPaaSBiz/devops-manager >/dev/null 2>&1
[[ "$(who https://forge.example/TAPPaaSBiz/devops-manager.git)" == tappaas-ci ]] && ok "repo add: the subscription token reads one more" || bad "repo add"
"${SUB}" repo remove TAPPaaSBiz/devops-manager >/dev/null 2>&1
[[ "$(who https://forge.example/TAPPaaSBiz/devops-manager.git)" == none ]] && ok "repo remove: and no longer" || bad "repo remove"
"${SUB}" repo add TAPPaaSBiz/TAPPaaSBiz >/dev/null 2>&1; "${SUB}" repo remove TAPPaaSBiz/TAPPaaSBiz >/dev/null 2>&1
[[ "$(who https://forge.example/TAPPaaSBiz/TAPPaaSBiz.git)" == biz-reader ]] && ok "repo remove keeps a repository that has its own token" || bad "repo remove dropped a repo-token repository"
"${SUB}" repo remove tappaas/TAPPaaS >/dev/null 2>&1 && bad "removed the line itself" || ok "the line itself cannot be removed"
"${SUB}" repo-token clear TAPPaaSBiz/TAPPaaSBiz >/dev/null 2>&1
[[ "$(who https://forge.example/TAPPaaSBiz/TAPPaaSBiz.git)" == none ]] && ok "repo-token clear: nothing answers it" || bad "repo-token clear"
out="$(echo "tok-x" | SUBSCRIPTION_CHECK_BIN=false "${SUB}" repo-token set TAPPaaSBiz/TAPPaaSBiz --user biz-reader 2>&1)"
[[ $? == 1 && "$(who https://forge.example/TAPPaaSBiz/TAPPaaSBiz.git)" == none ]] && ok "a refused repository token is not stored" || bad "refused repo-token: ${out}"

# The licence's repositories: licence-manager owns their entries once the site
# has a licence, and this script neither writes nor stores a token for them.
for u in https://forge.example/TAPPaaSBiz/TAPPaaSBiz https://forge.example/TAPPaaSBiz/TAPPaaSBiz.git; do
    git config --global --unset-all "credential.${u}.helper" 2>/dev/null
    git config --global --add "credential.${u}.helper" ""
    git config --global --add "credential.${u}.helper" "/home/tappaas/bin/licence-manager credential"
    git config --global "credential.${u}.useHttpPath" true
done
lm_entry() { git config --global --get-all credential.https://forge.example/TAPPaaSBiz/TAPPaaSBiz.git.helper | paste -sd'|' -; }
out="$(echo "tok-biz" | "${SUB}" repo-token set TAPPaaSBiz/TAPPaaSBiz --user biz-reader --no-check 2>&1)"; rc=$?
[[ ${rc} == 1 ]] && grep -q "licence" <<<"${out}" && [[ "$(lm_entry)" == "|/home/tappaas/bin/licence-manager credential" ]] && [[ -z "$(jq -r '."forge.example/TAPPaaSBiz/TAPPaaSBiz" // empty' "${TAPPAAS_SECRETS_DIR}/repo-tokens.json" 2>/dev/null)" ]] \
    && ok "repo-token set refuses a repository of the licence; its entry stays licence-manager's" || bad "repo-token set on a licence repository (rc ${rc}): ${out} / $(lm_entry)"
out="$("${SUB}" repo add TAPPaaSBiz/TAPPaaSBiz 2>&1)"; rc=$?
[[ ${rc} == 1 && "$(lm_entry)" == "|/home/tappaas/bin/licence-manager credential" ]] && ok "repo add refuses it too" || bad "repo add on a licence repository (rc ${rc}): ${out}"
out="$(echo "tok-ci3" | "${SUB}" set --host forge.example --no-check 2>&1)"
[[ "$(lm_entry)" == "|/home/tappaas/bin/licence-manager credential" ]] && ok "renewing the subscription leaves the licence's entry alone" || bad "set overwrote the licence's entry: $(lm_entry)"
out="$("${SUB}" show --offline 2>&1)"; grep -q "not registered" <<<"${out}" && bad "show warns about the licence's repository" || ok "show does not ask to re-register it"

echo; echo "${PASS} passed, ${FAIL} failed"; (( FAIL == 0 ))
