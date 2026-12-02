#!/usr/bin/env bash
# test-migration-0030-subscription-credentials.sh — the fixture test for migration 0030 (ADR-002 D7, P2).
#
# hrossen's shape before the migration (read from its cicd, values redacted): the
# subscription helper registered for the whole forge host, with useHttpPath; an
# operator's `store` helper for TAPPaaSAdm/subscriptions behind an empty reset,
# on the same host and on the old one. After it, real git asks: the line and
# every repository the site reads there are answered by the subscription token,
# subscriptions by its own account, an unknown fourth repository by nothing.
# --check writes nothing; a second run is a no-op; a broken subscription.json stops it.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CICD="$(cd "${HERE}/../.." && pwd)"
M="${CICD}/migrations/0030-subscription-credentials-per-repository.sh"
SUB="${CICD}/manager/site-manager/subscription.sh"
command -v jq >/dev/null && command -v git >/dev/null || { echo "jq or git not found — cannot run here."; exit 77; }

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ✓ $1"; pass=$((pass+1)); else echo "  ✗ $1 (expected '$2', got '$3')"; fail=$((fail+1)); fi; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/mig0030.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT INT TERM
export HOME="${TMP}/home" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 TAPPAAS_SECRETS_DIR="${TMP}/home/secrets"
unset GIT_CONFIG_GLOBAL XDG_CONFIG_HOME GIT_ASKPASS SSH_ASKPASS
CFG="${TMP}/config"; S="${TAPPAAS_SECRETS_DIR}"; BIN="${TMP}/bin"; export TAPPAAS_BIN_DIR="${BIN}"
H=forgejo.tappaas.org

reset() {
    rm -rf "${HOME}" "${CFG}" "${BIN}"; mkdir -p "${HOME}" "${S}" "${CFG}" "${BIN}"
    ln -s "${SUB}" "${BIN}/subscription.sh"
    jq -n '{host:"forgejo.tappaas.org",user:"tappaas-ci",token:"tok-ci",since:"2026-12-01",repo:"tappaas/TAPPaaS",branch:"main"}' > "${S}/subscription.json"
    chmod 600 "${S}/subscription.json"
    printf '%s\n' "https://adm-reader:tok-adm@${H}/TAPPaaSAdm/subscriptions.git" "https://adm-reader:tok-adm@${H}/TAPPaaSAdm/subscriptions" \
        "https://old-reader:tok-old@forgejo.tappaas.hrossen.dk/TAPPaaSAdm/subscriptions" > "${S}/git-credentials-subscriptions"
    local st="store --file=${S}/git-credentials-subscriptions" o=forgejo.tappaas.hrossen.dk
    git config --global "credential.https://${o}.usehttppath" true
    git config --global --add "credential.https://${o}/TAPPaaSAdm/subscriptions.git.helper" "${st}"
    git config --global --add "credential.https://${o}/TAPPaaSAdm/subscriptions.helper" "${st}"
    git config --global "credential.https://${H}.usehttppath" true
    git config --global "credential.https://${H}.helper" "${BIN}/subscription.sh credential"
    local u; for u in "https://${H}/TAPPaaSAdm/subscriptions.git" "https://${H}/TAPPaaSAdm/subscriptions"; do
        git config --global --add "credential.${u}.helper" ""
        git config --global --add "credential.${u}.helper" "${st}"
    done
    jq -n '{repositories: [
        {name:"TAPPaaS", url:"forgejo.tappaas.org/tappaas/TAPPaaS"},
        {name:"Community", url:"forgejo.tappaas.org/tappaas/Community"},
        {name:"subscriptions", url:"forgejo.tappaas.org/TAPPaaSAdm/subscriptions"},
        {name:"devops-manager", url:"https://forgejo.tappaas.org/TAPPaaSBiz/devops-manager.git"},
        {name:"elsewhere", url:"codeberg.org/TAPPaaS/TAPPaaS"}]}' > "${CFG}/site.json"
}
run() { CONFIG_DIR="${CFG}" TAPPAAS_MIGRATION_BACKUP_DIR="${CFG}/.migrations/backup/0030" TAPPAAS_BIN_DIR="${BIN}" bash "${M}" "$@" 2>&1; }
# Who does git hand this URL to? "<user>" or "none".
who() { local o; o="$(printf 'url=%s\n\n' "$1" | git credential fill 2>/dev/null)" && sed -n 's/^username=//p' <<<"${o}" || echo none; }
sum() { cat "${HOME}/.gitconfig" "${S}/subscription.json" | cksum; }

reset
ck "before: an unknown repository on the host is answered (the bug)" "tappaas-ci" "$(who "https://${H}/someone/else.git")"
before="$(sum)"
out="$(run --check)"; ck "--check succeeds" 0 $?
ck "--check writes nothing" "${before}" "$(sum)"
ck "--check says what it would do" "yes" "$([[ "${out}" == *"would remove the helper registered for all of https://${H}"* ]] && echo yes || echo no)"

out="$(run)"; ck "applies" 0 $?
ck "the host-wide helper is gone" "" "$(git config --global --get-all "credential.https://${H}.helper")"
ck "the host's useHttpPath is left as it was" "true" "$(git config --global --get "credential.https://${H}.usehttppath")"
ck "tappaas/TAPPaaS: the subscription account" "tappaas-ci" "$(who "https://${H}/tappaas/TAPPaaS.git")"
ck "tappaas/TAPPaaS without .git: the same" "tappaas-ci" "$(who "https://${H}/tappaas/TAPPaaS")"
ck "TAPPaaSAdm/subscriptions: its own account" "adm-reader" "$(who "https://${H}/TAPPaaSAdm/subscriptions.git")"
ck "TAPPaaSAdm/subscriptions without .git: the same" "adm-reader" "$(who "https://${H}/TAPPaaSAdm/subscriptions")"
ck "a repository the site reads there keeps its credential" "tappaas-ci" "$(who "https://${H}/TAPPaaSBiz/devops-manager.git")"
ck "…and another" "tappaas-ci" "$(who "https://${H}/tappaas/Community.git")"
ck "a fourth repository on the host: no helper answers" "none" "$(who "https://${H}/someone/else.git")"
ck "…nor on the old host" "none" "$(who "https://forgejo.tappaas.hrossen.dk/someone/else.git")"
ck "the old host's own entry is untouched" "old-reader" "$(who "https://forgejo.tappaas.hrossen.dk/TAPPaaSAdm/subscriptions")"
ck "the token reads the repositories it answered for, by name" '["TAPPaaSBiz/devops-manager","tappaas/Community"]' "$(jq -c .repos "${S}/subscription.json")"
ck "the token itself is kept" "tok-ci" "$(jq -r .token "${S}/subscription.json")"
ck "subscription.json stays 600" "600" "$(stat -c %a "${S}/subscription.json" 2>/dev/null || stat -f %Lp "${S}/subscription.json")"
ck "the git config is backed up first" "yes" "$(grep -q "credential \"https://${H}\"" "${CFG}/.migrations/backup/0030/gitconfig" 2>/dev/null && echo yes || echo no)"
ck "…and subscription.json, beside it in secrets" "yes" "$([[ -f "${S}/.subscription.json.pre-0030" && "$(jq -r .repos "${S}/.subscription.json.pre-0030")" == null ]] && echo yes || echo no)"
ck "no backup holds a token outside secrets" "no" "$(grep -rq 'tok-' "${CFG}" && echo yes || echo no)"
ck "show finds every repository registered" "yes" "$(TAPPAAS_BIN_DIR="${BIN}" bash "${SUB}" show --offline 2>&1 | grep -c 'registered for these repositories only' >/dev/null && echo yes || echo no)"

after="$(sum)"
out="$(run)"; ck "a second run succeeds" 0 $?
ck "…and is a no-op" "yes" "$([[ "${out}" == *"nothing to migrate"* && "$(sum)" == "${after}" ]] && echo yes || echo no)"

# A site with no subscription file: the helper answered nothing; it is just removed.
reset; rm -f "${S}/subscription.json"
run >/dev/null; ck "no subscription: applies" 0 $?
ck "…and only the host-wide helper is removed" "|none|adm-reader" \
    "$(git config --global --get-all "credential.https://${H}.helper")|$(who "https://${H}/tappaas/TAPPaaS.git")|$(who "https://${H}/TAPPaaSAdm/subscriptions")"

reset; echo '{not json' > "${S}/subscription.json"; before="$(cksum < "${HOME}/.gitconfig")"
run >/dev/null; ck "a broken subscription.json stops it" 1 $?
ck "…before anything is written" "${before}" "$(cksum < "${HOME}/.gitconfig")"

echo; echo "${pass} passed, ${fail} failed"
(( fail == 0 ))
