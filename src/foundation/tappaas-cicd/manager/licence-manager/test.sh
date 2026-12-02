#!/usr/bin/env bash
# test.sh — licence-manager offline test suite.
#
# Compiles the sources and unit tests, runs the unit suite (the licence rules,
# the signatures, the per-repository helper), then drives the compiled CLI
# against a fake home on 127.0.0.1 with a temp secrets dir, config dir and git
# config: register, sync, tokens tested and acknowledged, check, revocation,
# home out of reach. Never the live secrets or home.
set -uo pipefail
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/licence-manager-test.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi
export TAPPAAS_CMDB=off
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ok()   { echo "  ok: $1"; pass=$((pass + 1)); }
bad()  { echo "  FAIL: $1" >&2; fail=$((fail + 1)); }

mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
for f in "${HERE}"/*.sh; do bash -n "$f" && ok "$(basename "$f") parses" || bad "$(basename "$f") syntax"; done

run_ts() {
    if command -v tsc >/dev/null 2>&1 && command -v node >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 && command -v git >/dev/null 2>&1; then bash -c "$1"
    elif command -v nix-shell >/dev/null 2>&1; then nix-shell -p typescript nodejs_22 curl git --run "$1"
    else return 127; fi
}
DIST="${HERE}/dist-test"
rm -rf -- "${DIST}"
run_ts "tsc --noEmit -p '${HERE}/tsconfig.json'" >/dev/null 2>&1 && ok "tsc --noEmit clean (src)" || bad "tsc --noEmit reported type errors (src)"
if run_ts "tsc -p '${HERE}/test/unit/tsconfig.json'" >/dev/null 2>&1; then ok "sources + unit tests compile"
else bad "unit tests do not compile"; echo "licence-manager test: ${pass} passed, ${fail} failed"; exit 1; fi
for unit in $(cd "${HERE}/test/unit" && ls *.test.ts | sed 's/\.test\.ts$//'); do
    run_ts "node '${DIST}/manager/licence-manager/test/unit/${unit}.test.js'" >/dev/null 2>&1 \
        && ok "unit: ${unit}" || bad "unit: ${unit} (rerun: node ${DIST}/manager/licence-manager/test/unit/${unit}.test.js)"
done

# ── the CLI against a fake home ──────────────────────────────────────
FIX="$(mktemp -d "${TMPDIR:-/tmp}/lic-fix.XXXXXX")"
HOMEPID=""
trap '[[ -n "${HOMEPID}" ]] && kill "${HOMEPID}" 2>/dev/null; rm -rf "${FIX}" "${DIST}"' EXIT
mkdir -p "${FIX}/cfg" "${FIX}/home" "${FIX}/bin" "${FIX}/user"
echo '{"name":"acme","repositories":[{"name":"TAPPaaS","url":"https://github.com/TAPPaaS/TAPPaaS","branch":"stable","path":"'"${FIX}"'/nowhere"}]}' > "${FIX}/cfg/site.json"
printf '#!/bin/sh\necho "$*" >> "%s/site-manager.log"\n' "${FIX}" > "${FIX}/bin/site-manager"; chmod +x "${FIX}/bin/site-manager"
ctl() { echo "$1" > "${FIX}/home/control.json"; }
ctl '{"state":"pending"}'
node "${HERE}/test/fakehome.js" "${DIST}/manager/licence-manager/src/sigs.js" "${FIX}/home" >/dev/null 2>&1 &
HOMEPID=$!
for _ in $(seq 1 100); do [[ -s "${FIX}/home/port" ]] && break; sleep 0.1; done
PORT="$(cat "${FIX}/home/port" 2>/dev/null)"
[[ -n "${PORT}" ]] && ok "fake home answers on 127.0.0.1:${PORT}" || { bad "fake home did not start"; echo "licence-manager test: ${pass} passed, ${fail} failed"; exit 1; }
HOMEKEY="$(cat "${FIX}/home/home.pub")"
LM() {
    HOME="${FIX}/user" GIT_CONFIG_NOSYSTEM=1 TAPPAAS_SECRETS_DIR="${FIX}/secrets" TAPPAAS_CONFIG="${FIX}/cfg" CONFIG_DIR="${FIX}/cfg" \
    TAPPAAS_LICENCE_HOME_URL="http://127.0.0.1:${PORT}/api/licence/v1/" TAPPAAS_LICENCE_HOME_KEYS="${HOMEKEY}" TAPPAAS_LICENCE_TEST_HTTP=1 \
    TAPPAAS_LICENCE_SIGNERS_TAPPAASBIZ_TAPPAASBIZ="SHA256:signer" SITE_MANAGER_BIN="${FIX}/bin/site-manager" LICENCE_MANAGER_BIN="licence-manager" \
    TAPPAAS_LICENCE_CLUSTER_ID=test-cluster run_ts "node '${DIST}/manager/licence-manager/src/main.js' $*"
}
calls() { grep -c . "${FIX}/home/calls.log" 2>/dev/null || echo 0; }
mkdir -p "${FIX}/lmbin"
cat > "${FIX}/lmbin/licence-manager" <<WRAP
#!/usr/bin/env bash
TAPPAAS_SECRETS_DIR="${FIX}/secrets" TAPPAAS_CONFIG="${FIX}/cfg" TAPPAAS_LICENCE_HOME_KEYS="\${HOMEKEY_W}" TAPPAAS_LICENCE_TEST_HTTP=1 exec node "${DIST}/manager/licence-manager/src/main.js" "\$@"
WRAP
chmod +x "${FIX}/lmbin/licence-manager"
export HOMEKEY_W="${HOMEKEY}"
st() { LM show --json 2>/dev/null | jq -r "$1"; }

LM --help --json 2>/dev/null | jq -e '.name == "licence-manager"' >/dev/null && ok "--help --json is the manifest" || bad "--help --json"
LM sync --nightly >/dev/null 2>&1 && [[ "$(calls)" == "0" ]] && ok "sync --nightly on a site that never registered: exit 0, no call" || bad "unregistered nightly sync"
LM sync >/dev/null 2>&1 && bad "sync unregistered refused" || ok "sync on an unregistered site is refused"
out="$(LM check tool 2>&1)"; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'register' <<<"${out}" && [[ "$(calls)" == "0" ]] && ok "check: an unregistered site is refused install, told to register, no call" || bad "check unregistered (rc ${rc}): ${out}"
LM check tool --for update >/dev/null 2>&1 && ok "check --for update: no licence does not stop updates" || bad "check update unregistered"

LM register --name taken >/dev/null 2>&1 && bad "register taken name" || ok "register: a taken name is refused"
LM register --name Bad_Name >/dev/null 2>&1 && bad "register bad name" || ok "register: a malformed name is refused before any call"
out="$(LM register --name acme 2>&1)"
grep -q 'SHA256:' <<<"${out}" && [[ "$(st .state)" == "pending" ]] && ok "register: pending, the fingerprint shown" || bad "register: ${out}"
[[ "$(mode "${FIX}/secrets/licence")" == "700" && "$(mode "${FIX}/secrets/licence/site-key.pem")" == "600" ]] && ok "the key dir is 0700, the key 0600" || bad "key modes $(mode "${FIX}/secrets/licence") $(mode "${FIX}/secrets/licence/site-key.pem")"
tail -1 "${FIX}/home/calls.log" | jq -e '.signed and (.body.publicKey|length) > 40' >/dev/null && ok "…the call is signed and sends the public key" || bad "register call"
grep -q 'PRIVATE' "${FIX}/home/calls.log" && bad "the private key went home" || ok "…the private key never leaves"
LM sync >/dev/null 2>&1 && [[ "$(st .state)" == "pending" ]] && ok "sync while pending: waiting for TAPPaaS" || bad "sync pending"

ctl '{"products":["tool"],"issue":"good"}'
out="$(LM sync 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(st .state)" == "licensed" && "$(st .tokens.forge.name)" == "tok-1" ]] && ok "sync: licence stored, the forge token stored" || bad "sync licensed (rc ${rc}): ${out}"
grep -q '"call":"ack".*"tok-1"' "${FIX}/home/calls.log" && ok "…the token tested, then acknowledged" || bad "…no ack"
grep -q 'good-1' <<<"${out}" && bad "a token value printed" || ok "…no token value printed"
[[ "$(LM show --json 2>/dev/null | grep -c 'good-1')" != "0" ]] && bad "show prints a token" || ok "show --json never prints a token"
LM show --last-call --json 2>/dev/null | jq -e '.call == "ack"' >/dev/null && ok "show --last-call says what was sent" || bad "show --last-call"
tail -3 "${FIX}/home/calls.log" | grep '"call":"sync"' | jq -e '.body.cluster and (.body.tokens|length)==0 and .body.site=="acme"' >/dev/null && ok "sync sends the site, the cluster and the held token names" || bad "sync body"
grep -q 'repository add http://127.0.0.1:'"${PORT}"'/TAPPaaSBiz/TAPPaaSBiz --branch stable --catalog module-catalog.json --signer SHA256:signer' "${FIX}/site-manager.log" 2>/dev/null && ok "sync registers the paid repository with its pinned signer" || bad "repository add: $(cat "${FIX}/site-manager.log" 2>/dev/null)"
helper="$(HOME="${FIX}/user" git config --global --get-all "credential.http://127.0.0.1:${PORT}/TAPPaaSBiz/TAPPaaSBiz.helper" | paste -sd'|' -)"
[[ "${helper}" == "|!licence-manager credential" && "$(HOME="${FIX}/user" git config --global --get "credential.http://127.0.0.1:${PORT}/TAPPaaSBiz/TAPPaaSBiz.git.useHttpPath")" == "true" ]] && ok "the credential helper is set per repository, with the path, after a reset" || bad "helper: ${helper}"
HOME="${FIX}/user" git config --global --get-regexp '^credential\.http://127\.0\.0\.1:[0-9]+\.helper$' >/dev/null && bad "a host-wide helper was set" || ok "…never host-wide"
HOME="${FIX}/user" git config --global --get-all "credential.http://127.0.0.1:${PORT}/TAPPaaSBiz/TAPPaaS.helper" >/dev/null && bad "the platform line's helper taken" || ok "…and not for the platform's own line (the subscription's)"
grep -q 'TAPPaaSBiz/TAPPaaS ' "${FIX}/site-manager.log" && bad "the platform line registered" || ok "…which sync never registers"
HOME="${FIX}/user" git config --global credential."http://127.0.0.1:${PORT}".helper '!f() { echo username=hostwide; echo password=hostwide; }; f'
filled="$(cd "${FIX}" && printf 'protocol=http\nhost=127.0.0.1:%s\npath=TAPPaaSBiz/TAPPaaSBiz.git\n\n' "${PORT}" | HOME="${FIX}/user" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 PATH="${FIX}/lmbin:${PATH}" git -c credential.useHttpPath=true credential fill 2>/dev/null)"
grep -q '^username=site-acme$' <<<"${filled}" && ! grep -q hostwide <<<"${filled}" && ok "git credential fill: the licence's repository gets the site's token, not an older host-wide helper's" || bad "credential fill: ${filled}"
HOME="${FIX}/user" git config --global --unset-all credential."http://127.0.0.1:${PORT}".helper
cred="$(printf 'protocol=http\nhost=127.0.0.1:%s\npath=TAPPaaSBiz/TAPPaaSBiz.git\n\n' "${PORT}" | LM credential get 2>/dev/null)"
grep -q '^username=site-acme$' <<<"${cred}" && grep -q '^password=good-1$' <<<"${cred}" && ok "credential get: answered for the licensed repository" || bad "credential get"
cred="$(printf 'protocol=http\nhost=127.0.0.1:%s\npath=TAPPaaSBiz/Other.git\n\n' "${PORT}" | LM credential get 2>/dev/null)"
[[ -z "${cred}" ]] && ok "credential get: nothing for another repository on the forge" || bad "credential get other repo"

LM check tool >/dev/null 2>&1 && ok "check: a licensed module installs" || bad "check licensed"
out="$(LM check other 2>&1)"; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'no subscription for other' <<<"${out}" && ok "check: a module without a subscription is refused, said plainly" || bad "check other: ${out}"
LM check other --for update >/dev/null 2>&1 && bad "update of an unlicensed module" || ok "check --for update: a module the licence leaves out is kept at its version"

ctl '{"products":["tool"],"issue":"bad"}'
LM sync >/dev/null 2>&1; [[ "$(st .tokens.forge.name)" == "tok-1" ]] && ! grep -q '"call":"ack".*"tok-2"' "${FIX}/home/calls.log" && ok "a new token that does not work is not acknowledged; the old one is kept" || bad "bad token"
ctl '{"products":["tool"],"issue":"good"}'
LM sync >/dev/null 2>&1; [[ "$(st .tokens.forge.name)" == "tok-3" ]] && ok "…the next sync takes a working one" || bad "token replaced: $(st .tokens.forge.name)"
tail -4 "${FIX}/home/calls.log" | grep '"call":"sync"' | jq -e '[.body.tokens[].name] == ["tok-1"]' >/dev/null && ok "…the token that did not work is not reported (home deletes it)" || bad "held names: $(tail -4 "${FIX}/home/calls.log" | grep '"call":"sync"')"
grep -q '"call":"ack".*"tok-2"' "${FIX}/home/calls.log" && bad "the broken token was acknowledged" || ok "…and never acknowledged"
ctl '{"products":["tool"],"issue":"good","ackFail":true}'
LM sync >/dev/null 2>&1; [[ "$(st .tokens.forge.name)" == "tok-4" && "$(st '.tokens.pending | join(",")')" == "forge" ]] && ok "a lost acknowledgement: the tested token is used and stays pending" || bad "lost ack: $(st .tokens)"
ctl '{"products":["tool"]}'
LM sync >/dev/null 2>&1
[[ "$(grep -c '"call":"ack".*"tok-4"' "${FIX}/home/calls.log")" == "2" && "$(st '.tokens.pending | length')" == "0" ]] && ok "…the next sync sends the acknowledgement again" || bad "ack resent"
grep '"call":"sync"' "${FIX}/home/calls.log" | tail -1 | jq -e '[.body.tokens[].name] == ["tok-4"]' >/dev/null && ok "…and reports the token once" || bad "reported twice"

ctl '{"products":["tool"],"forgeKey":true}'
LM sync >/dev/null 2>&1 && bad "licence for another key taken" || ok "a licence for another site key is refused"
[[ "$(st .state)" == "licensed" ]] && ok "…the licence held stays" || bad "…licence replaced"

ctl '{"down":true}'
LM sync --nightly >/dev/null 2>&1 && ok "home out of reach: the nightly sync passes" || bad "nightly sync with home down"
LM check tool >/dev/null 2>&1 && ok "…and an install of a licensed module still passes on the held licence" || bad "check with home down"
LM sync >/dev/null 2>&1 && bad "sync home down" || ok "…a sync by hand says it failed"

ctl '{"products":["tool"],"ageDays":30}'
out="$(LM check tool --no-sync 2>&1)"
LM sync >/dev/null 2>&1; out="$(LM check tool --no-sync 2>&1)"; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'ran out' <<<"${out}" && ok "an expired licence refuses an install" || bad "expired install: ${out}"
LM check tool --for update --no-sync >/dev/null 2>&1 && ok "…but not an update" || bad "expired update"

echo '{"licence":"tappaas","moduleName":"spare","version":"1.2.0"}' > "${FIX}/cfg/spare.json"
ctl '{"products":["tool"]}'
LM sync >/dev/null 2>&1
[[ "$(st '.unlicensed | join(",")')" == "spare" ]] && ok "show: an installed paid module the licence leaves out is unlicensed" || bad "unlicensed: $(st .unlicensed)"
tail -1 "${FIX}/home/calls.log" | jq -e '.body.modules[0] == {"name":"spare","module":"spare","version":"1.2.0"}' >/dev/null && ok "…and sync reports it home with its version" || bad "modules reported"

ctl '{"revoked":true}'
LM sync --nightly >/dev/null 2>&1 && [[ "$(st .state)" == "revoked" && "$(st .revoked.reason)" == "stolen" ]] && ok "a revoked key: the signed notice stored, the night passes" || bad "revoked: $(st .state)"
n="$(calls)"; LM sync --nightly >/dev/null 2>&1; [[ "$(calls)" == "${n}" ]] && ok "…no more calls home" || bad "…calls after revocation"
LM check tool >/dev/null 2>&1 && bad "install with revoked key" || ok "…install refused"
LM check tool --for update >/dev/null 2>&1 && bad "update with revoked key" || ok "…update refused"
cred="$(printf 'protocol=http\nhost=127.0.0.1:%s\npath=TAPPaaSBiz/TAPPaaSBiz\n\n' "${PORT}" | LM credential get 2>/dev/null)"
[[ -z "${cred}" ]] && ok "…and git gets no credential" || bad "credential after revocation"

LM leave >/dev/null 2>&1 && bad "leave without --confirm" || ok "leave needs --confirm"
LM leave --confirm >/dev/null 2>&1
[[ ! -e "${FIX}/secrets/licence/site-key.pem" && "$(st .state)" == "not-registered" ]] && ok "leave: the key and the licence forgotten" || bad "leave"
HOME="${FIX}/user" git config --global --get-regexp '^credential\.' >/dev/null && bad "leave left a helper" || ok "…and the credential helpers removed"

ctl '{"state":"pending"}'
LM register --name acme >/dev/null 2>&1
fp1="$(st .fingerprint)"
LM rotate-key >/dev/null 2>&1; fp2="$(st .fingerprint)"
[[ -n "${fp1}" && "${fp1}" != "${fp2}" ]] && tail -1 "${FIX}/home/calls.log" | jq -e --arg o "${fp1}" '.call == "rotate-key" and .fp == $o and (.body.proof|length) > 40' >/dev/null \
    && ok "rotate-key: a new key, the call signed by the old one with the new one's proof" || bad "rotate-key"
LM show --last-call --json 2>/dev/null | jq -e '.sent.proof == null' >/dev/null && ok "…the proof is not kept in the last call" || bad "proof kept"

# A release with no key of home's (before home's licence key exists), on a
# site that never registered, with a paid module installed from TAPPaaSBiz —
# as hrossen runs devops-manager today: the nightly sync is a quiet no-op, the
# module's update is not refused (its new install is).
LM0() {
    HOME="${FIX}/user0" GIT_CONFIG_NOSYSTEM=1 TAPPAAS_SECRETS_DIR="${FIX}/secrets0" TAPPAAS_CONFIG="${FIX}/cfg0" CONFIG_DIR="${FIX}/cfg0" \
    TAPPAAS_LICENCE_HOME_URL="http://127.0.0.1:${PORT}/api/licence/v1/" TAPPAAS_LICENCE_HOME_KEYS="" run_ts "node '${DIST}/manager/licence-manager/src/main.js' $*"
}
mkdir -p "${FIX}/cfg0" "${FIX}/user0" "${FIX}/biz/managers/devops-manager"
echo '{"version":"0.1.1"}' > "${FIX}/biz/managers/devops-manager/devops-manager.json"
printf '{"name":"hr","repositories":[{"name":"TAPPaaSBiz","url":"https://forgejo.tappaas.org/TAPPaaSBiz/TAPPaaSBiz","branch":"main","path":"%s/biz"}]}\n' "${FIX}" > "${FIX}/cfg0/site.json"
printf '{"moduleSource":"%s/biz/managers/devops-manager","version":"0.1.1"}\n' "${FIX}" > "${FIX}/cfg0/devops-manager-tappaas.json"
n="$(calls)"; out="$(LM0 sync --nightly 2>&1)"; rc=$?
[[ ${rc} -eq 0 && -z "${out}" && "$(calls)" == "${n}" && ! -e "${FIX}/secrets0/licence" ]] && ok "no home key in the release: sync --nightly is silent, calls nothing, writes nothing" || bad "placeholder nightly (rc ${rc}): ${out}"
out="$(LM0 sync 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(calls)" == "${n}" ]] && grep -q 'no licence service' <<<"${out}" && ok "…a sync by hand says so, exit 0" || bad "placeholder sync (rc ${rc}): ${out}"
LM0 register --name hr >/dev/null 2>&1 && bad "register without a home key" || ok "…register refuses, plainly"
[[ "$(calls)" == "${n}" ]] && ok "…and still nothing called home" || bad "placeholder called home"
cat > "${FIX}/bin/lm0" <<WRAP
#!/usr/bin/env bash
HOME="${FIX}/user0" TAPPAAS_SECRETS_DIR="${FIX}/secrets0" TAPPAAS_CONFIG="${FIX}/cfg0" TAPPAAS_LICENCE_HOME_URL="http://127.0.0.1:${PORT}/api/licence/v1/" TAPPAAS_LICENCE_HOME_KEYS="" exec node "${DIST}/manager/licence-manager/src/main.js" "\$@"
WRAP
chmod +x "${FIX}/bin/lm0"
gate() { CONFIG_DIR="${FIX}/cfg0" TAPPAAS_LICENCE_CMD="${FIX}/bin/lm0" bash -c '. "$1/../../lib/common-install-routines.sh" >/dev/null 2>&1; licence_gate "$2" devops-manager "$3" "$4"' _ "${HERE}" "${FIX}/cfg0/devops-manager-tappaas.json" "$1" "${FIX}/biz/managers/devops-manager" 2>&1; }
CONFIG_DIR="${FIX}/cfg0" bash -c '. "$1/../../lib/common-install-routines.sh" >/dev/null 2>&1; module_is_paid "$2" "$3"' _ "${HERE}" "${FIX}/cfg0/devops-manager-tappaas.json" "${FIX}/biz/managers/devops-manager" && ok "devops-manager from TAPPaaSBiz/TAPPaaSBiz counts as paid" || bad "devops-manager not paid"
out="$(gate update)"; rc=$?
[[ ${rc} -eq 0 && "$(calls)" == "${n}" ]] && ok "…its nightly update is not refused on a site with no licence (and nothing called home)" || bad "devops-manager update refused (rc ${rc}): ${out}"
out="$(gate install)"; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'paid module' <<<"${out}" && ok "…a new install of it is refused until the site has a licence" || bad "devops-manager install (rc ${rc}): ${out}"

n="$(calls)"; out="$(TAPPAAS_SIMULATE=1 LM sync 2>&1)"
[[ "$(calls)" == "${n}" ]] && grep -q 'simulate' <<<"${out}" && ok "simulated, sync says it and does not call home" || bad "simulated sync called home"

kill "${HOMEPID}" 2>/dev/null; HOMEPID=""
echo ""
echo "licence-manager test: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
