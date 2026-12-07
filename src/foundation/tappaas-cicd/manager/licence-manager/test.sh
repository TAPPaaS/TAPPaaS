#!/usr/bin/env bash
# test.sh — licence-manager offline test suite.
#
# Compiles the sources and unit tests, runs the unit suite (the licence rules,
# the signatures, the per-repository helper), then drives the compiled CLI
# against a fake home on 127.0.0.1 with a temp secrets dir, config dir and git
# config: register, sync, tokens tested and acknowledged, check, revocation,
# home out of reach. Never the live secrets or home.
set -uo pipefail
# The test makes its own git config under a temp HOME; a caller's override
# (the release train runs with GIT_CONFIG_GLOBAL) must not reach it.
unset GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM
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
# The fake home and the CLI run outside run_ts, so they need node on PATH or
# the one nix-shell would give (the mothership has node only in the managers).
NODE="$(command -v node || run_ts 'command -v node' 2>/dev/null | tail -1)"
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
"${NODE}" "${HERE}/test/fakehome.js" "${DIST}/manager/licence-manager/src/sigs.js" "${FIX}/home" >/dev/null 2>&1 &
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
TAPPAAS_SECRETS_DIR="${FIX}/secrets" TAPPAAS_CONFIG="${FIX}/cfg" TAPPAAS_LICENCE_HOME_KEYS="\${HOMEKEY_W}" TAPPAAS_LICENCE_TEST_HTTP=1 exec ${NODE} "${DIST}/manager/licence-manager/src/main.js" "\$@"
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
# the name check: unsigned, free or taken; a home without it says so
out="$(LM name-available acme --json 2>/dev/null)"
jq -e '.name == "acme" and .available == true' <<<"${out}" >/dev/null && tail -1 "${FIX}/home/calls.log" | jq -e '.call == "name-available" and (.signed | not) and .body == {name: "acme"}' >/dev/null \
    && ok "name-available: free, asked unsigned with the name only" || bad "name-available free: ${out}"
LM name-available site-Taken --json 2>/dev/null | jq -e '.name == "taken" and .available == false' >/dev/null && ok "…taken, the name normalised as home does" || bad "name-available taken"
out="$(LM name-available taken 2>&1 | sed 's/\x1b\[[0-9;]*m//g')"
[[ "${out}" == *"taken: taken (pick another)"* ]] && ok "…in words: taken once, then what to do" || bad "name-available taken words: ${out}"
LM name-available Bad_Name --json 2>/dev/null | jq -e '.available == false and (.why | test("not a site name"))' >/dev/null && ok "…a malformed name is not free, no call" || bad "name-available malformed"
ctl '{"state":"pending","noNameCheck":true}'
LM name-available acme --json 2>/dev/null | jq -e '.available == null and (.why | test("cannot check names yet"))' >/dev/null && ok "…an older home: unknown, and it says the request will tell" || bad "name-available old home"
ctl '{"state":"pending"}'
st '.request.name + " " + (.request.email // "none")' | grep -cx 'acme none' >/dev/null && ok "show --json: the request starts from the site's name (no owner e-mail in site.json)" || bad "request defaults: $(st .request)"
LM register --name acme --email 'not-an-address' >/dev/null 2>&1 && bad "register bad email" || ok "register: a malformed e-mail is refused before any call"
out="$(LM register --name acme --email ops@acme.example 2>&1)"
tail -1 "${FIX}/home/calls.log" | jq -e '.call == "register" and .body.email == "ops@acme.example"' >/dev/null && ok "register --email: the contact e-mail is sent home" || bad "register email: $(tail -1 "${FIX}/home/calls.log")"
[[ "$(st .request.email)" == "ops@acme.example" ]] && ok "…and kept as the request's e-mail" || bad "request email kept: $(st .request)"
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

out="$(LM show 2>&1)"
grep -q '^licence: paid until ' <<<"${out}" && grep -q 'tool .*active, paid until ' <<<"${out}" && grep -q 'signed copy renewed nightly.*needed again by .*works offline until then' <<<"${out}" && ! grep -q 'valid until' <<<"${out}" && ok "show: the licence is the paid-until; the 21 days are the signed copy's renewal" || bad "show wording: ${out}"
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
[[ ${rc} -ne 0 ]] && grep -q 'not renewed' <<<"${out}" && ok "a signed copy not renewed refuses an install" || bad "expired install: ${out}"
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
HOME="${FIX}/user0" TAPPAAS_SECRETS_DIR="${FIX}/secrets0" TAPPAAS_CONFIG="${FIX}/cfg0" TAPPAAS_LICENCE_HOME_URL="http://127.0.0.1:${PORT}/api/licence/v1/" TAPPAAS_LICENCE_HOME_KEYS="" exec ${NODE} "${DIST}/manager/licence-manager/src/main.js" "\$@"
WRAP
chmod +x "${FIX}/bin/lm0"
gate() { CONFIG_DIR="${FIX}/cfg0" TAPPAAS_LICENCE_CMD="${FIX}/bin/lm0" bash -c '. "$1/../../lib/common-install-routines.sh" >/dev/null 2>&1; licence_gate "$2" devops-manager "$3" "$4"' _ "${HERE}" "${FIX}/cfg0/devops-manager-tappaas.json" "$1" "${FIX}/biz/managers/devops-manager" 2>&1; }
CONFIG_DIR="${FIX}/cfg0" bash -c '. "$1/../../lib/common-install-routines.sh" >/dev/null 2>&1; module_is_paid "$2" "$3"' _ "${HERE}" "${FIX}/cfg0/devops-manager-tappaas.json" "${FIX}/biz/managers/devops-manager" && ok "devops-manager from TAPPaaSBiz/TAPPaaSBiz counts as paid" || bad "devops-manager not paid"
out="$(gate update)"; rc=$?
[[ ${rc} -eq 0 && "$(calls)" == "${n}" ]] && ok "…its nightly update is not refused on a site with no licence (and nothing called home)" || bad "devops-manager update refused (rc ${rc}): ${out}"
out="$(gate install)"; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'paid module' <<<"${out}" && ok "…a new install of it is refused until the site has a licence" || bad "devops-manager install (rc ${rc}): ${out}"

# ── the move off Codeberg main ───────────────────────────────────────
# A site whose TAPPaaS repository follows Codeberg main registers under its own
# site name, waits for approval, and is pointed at the platform's repository on
# the forge. stable/staging and other repositories are never touched.
msite() { # <dir> <name> <url> <branch>
    mkdir -p "${FIX}/$1/cfg" "${FIX}/$1/user"
    printf '{"name":"%s","repositories":[{"name":"TAPPaaS","url":"%s","branch":"%s","path":"%s/%s/TAPPaaS"}]}\n' "$2" "$3" "$4" "${FIX}" "$1" > "${FIX}/$1/cfg/site.json"
    # site-manager stand-in: logs, and does what repository modify does to site.json.
    cat > "${FIX}/$1/site-manager" <<SM
#!/usr/bin/env bash
echo "\$*" >> "${FIX}/$1/site-manager.log"
[[ -f "${FIX}/$1/modify-fails" ]] && { printf '\\033[01;31m[ERROR]\\033[m   Module %s not found in new repository\\n' "'env-control'" >&2; exit 1; }
[[ -f "${FIX}/$1/modify-fails-\$3" ]] && { printf '\\033[01;31m[ERROR]\\033[m Cannot reach repository: https://%s\\n' "\$5" >&2; exit 1; }
if [[ "\$1 \$2" == "repository modify" ]]; then
    jq --arg n "\$3" --arg u "\$5" --arg b "\$7" '.repositories |= map(if .name == \$n then .url = \$u | .branch = \$b else . end)' "${FIX}/$1/cfg/site.json" > "${FIX}/$1/s.tmp" && mv "${FIX}/$1/s.tmp" "${FIX}/$1/cfg/site.json"
fi
SM
    chmod +x "${FIX}/$1/site-manager"
}
MV() { # <dir> <args…>
    local d="$1"; shift
    HOME="${FIX}/${d}/user" GIT_CONFIG_NOSYSTEM=1 TAPPAAS_SECRETS_DIR="${FIX}/${d}/secrets" TAPPAAS_CONFIG="${FIX}/${d}/cfg" CONFIG_DIR="${FIX}/${d}/cfg" \
    TAPPAAS_LICENCE_HOME_URL="http://127.0.0.1:${PORT}/api/licence/v1/" TAPPAAS_LICENCE_HOME_KEYS="${HOMEKEY}" TAPPAAS_LICENCE_TEST_HTTP=1 \
    SITE_MANAGER_BIN="${FIX}/${d}/site-manager" LICENCE_MANAGER_BIN="licence-manager" TAPPAAS_LICENCE_CLUSTER_ID="cl-${d}" \
    run_ts "node '${DIST}/manager/licence-manager/src/main.js' $*"
}
mstate() { jq -r "$2" "${FIX}/$1/cfg/platform-move.json" 2>/dev/null; }
mcalls() { grep -c "\"fp\":\"$(MV "$1" show --json 2>/dev/null | jq -r '.fingerprint // "none"')\"" "${FIX}/home/calls.log" 2>/dev/null || echo 0; }
siteurl() { jq -r '.repositories[0].url + " " + .repositories[0].branch' "${FIX}/$1/cfg/site.json"; }

# stable and staging, on Codeberg or elsewhere: no call, no file, nothing moved.
msite stab acme-stable "codeberg.org/TAPPaaS/TAPPaaS" stable
msite stag acme-staging "https://codeberg.org/TAPPaaS/TAPPaaS.git" staging
msite fork acme-fork "codeberg.org/AndreasJe/TAPPaaS" main
ctl '{"state":"pending"}'
n="$(calls)"
for d in stab stag fork; do MV "${d}" sync --nightly >/dev/null 2>&1 || bad "${d}: nightly sync failed"; done
[[ "$(calls)" == "${n}" && ! -e "${FIX}/stab/cfg/platform-move.json" && ! -e "${FIX}/stag/cfg/platform-move.json" && ! -e "${FIX}/fork/cfg/platform-move.json" && ! -e "${FIX}/stab/secrets" ]] \
    && ok "move: a stable, a staging and a fork's main site make no call and write nothing" || bad "move: stable/staging touched ($(calls) vs ${n})"
[[ "$(siteurl stab)" == "codeberg.org/TAPPaaS/TAPPaaS stable" && "$(siteurl stag)" == "https://codeberg.org/TAPPaaS/TAPPaaS.git staging" ]] && ok "…their repositories are as they were" || bad "stable/staging url changed"

# register, pending
msite erik erik-dev "codeberg.org/TAPPaaS/TAPPaaS" main
out="$(MV erik sync --nightly 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(mstate erik .state)" == "pending" && "$(mstate erik .site)" == "erik-dev" ]] && ok "move: a Codeberg-main site registers under its own site name, pending" || bad "move register (rc ${rc}): ${out}"
grep '"call":"register"' "${FIX}/home/calls.log" | tail -1 | jq -e '.body.name == "erik-dev" and .signed' >/dev/null && ok "…the registration is a signed call with the site's name" || bad "move register call"
grep -q 'Warning' <<<"${out}" && bad "…pending logs a warning: ${out}" || ok "…logged at Info"
MV erik sync --nightly >/dev/null 2>&1; [[ "$(mstate erik .state)" == "pending" && "$(grep -c '"call":"register"' "${FIX}/home/calls.log")" -ge 1 ]] && ok "…the next night syncs, still pending, no second registration" || bad "pending again"
[[ "$(grep -c '"body":{"name":"erik-dev"' "${FIX}/home/calls.log")" == "1" ]] && ok "…registered once" || bad "registered twice"
grep -q 'waits for approval' <<<"$(mstate erik .message)" && ok "…the notice says it waits for approval" || bad "pending words: $(mstate erik .message)"
[[ -z "$(cat "${FIX}/erik/site-manager.log" 2>/dev/null)" && "$(siteurl erik)" == "codeberg.org/TAPPaaS/TAPPaaS main" ]] && ok "…and the site stays on Codeberg main" || bad "pending moved the site"

# approved, without the platform's repository yet
ctl '{"products":[],"issue":"good","platformOnly":true}'
MV erik sync --nightly >/dev/null 2>&1
[[ "$(mstate erik .state)" == "waiting-platform" && "$(siteurl erik)" == "codeberg.org/TAPPaaS/TAPPaaS main" ]] && ok "move: approved, no platform repository in the licence: waits, stays" || bad "waiting-platform: $(mstate erik .state)"

# approved with the platform line, --no-switch (the migration's run)
ctl '{"products":[],"issue":"good","platformOnly":true,"platform":true}'
out="$(MV erik sync --nightly --no-switch 2>&1)"
[[ -z "$(cat "${FIX}/erik/site-manager.log" 2>/dev/null)" && "$(siteurl erik)" == "codeberg.org/TAPPaaS/TAPPaaS main" ]] && grep -q 'next nightly update' <<<"${out}" && [[ "$(mstate erik .state)" == "approved" ]] && ok "move: --no-switch syncs the licence, says approved, and leaves the repository for the next night" || bad "no-switch: ${out}"

# switch
out="$(MV erik sync --nightly 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(siteurl erik)" == "127.0.0.1:${PORT}/tappaas/TAPPaaS main" && "$(mstate erik .state)" == "moved" ]] && ok "move: approved with the platform line: TAPPaaS points at the forge's tappaas/TAPPaaS main" || bad "switch (rc ${rc}): ${out} / $(siteurl erik)"
grep -qx "repository modify TAPPaaS --url 127.0.0.1:${PORT}/tappaas/TAPPaaS --branch main" "${FIX}/erik/site-manager.log" && ok "…through site-manager repository modify, once" || bad "modify call: $(cat "${FIX}/erik/site-manager.log")"
helper="$(HOME="${FIX}/erik/user" git config --global --get-all "credential.http://127.0.0.1:${PORT}/tappaas/TAPPaaS.helper" | paste -sd'|' -)"
[[ "${helper}" == "|!licence-manager credential" ]] && ok "…with this manager as its credential helper, for that repository only" || bad "platform helper: ${helper}"
cred="$(printf 'protocol=http\nhost=127.0.0.1:%s\npath=tappaas/TAPPaaS.git\n\n' "${PORT}" | MV erik credential get 2>/dev/null)"
grep -q '^username=site-acme$' <<<"${cred}" && ok "…and git gets the site's token for it" || bad "platform credential: ${cred}"
MV erik sync --nightly >/dev/null 2>&1
[[ "$(grep -c 'repository modify' "${FIX}/erik/site-manager.log")" == "1" && -n "$(HOME="${FIX}/erik/user" git config --global --get-all "credential.http://127.0.0.1:${PORT}/tappaas/TAPPaaS.helper")" ]] && ok "…the next sync moves nothing again and keeps the helper" || bad "after move"
grep -q 'repository add' "${FIX}/erik/site-manager.log" && bad "…the platform repository was added as a repository" || ok "…and never adds it as a second repository"

# name taken, then registered by hand under another name
msite tk taken "codeberg.org/TAPPaaS/TAPPaaS" main
ctl '{"state":"pending"}'
MV tk sync --nightly >/dev/null 2>&1 && [[ "$(mstate tk .state)" == "name-taken" ]] && grep -q 'register --name' <<<"$(mstate tk .message)" && ok "move: a taken name: exit 0, a notice that says how to pick another" || bad "name-taken: $(mstate tk .state)"
MV tk show --json 2>/dev/null | jq -e '.registered == false' >/dev/null && ok "…not registered" || bad "taken registered"
MV tk register --name taken-2 >/dev/null 2>&1 && [[ "$(mstate tk .state)" == "pending" && "$(mstate tk .site)" == "taken-2" ]] && ok "…register --name by hand: pending under the new name" || bad "register by hand: $(mstate tk .state)"

# a name that cannot be a site name
msite bn "Erik's Site" "codeberg.org/TAPPaaS/TAPPaaS" main
n="$(calls)"; MV bn sync --nightly >/dev/null 2>&1 && [[ "$(mstate bn .state)" == "bad-name" && "$(calls)" == "${n}" ]] && ok "move: a site name that cannot be used: a notice, no call" || bad "bad-name: $(mstate bn .state)"

# refused: revoked, and a registration home no longer knows
msite rv qualiware-dev "codeberg.org/TAPPaaS/TAPPaaS" main
MV rv sync --nightly >/dev/null 2>&1
ctl '{"revoked":true}'
MV rv sync --nightly >/dev/null 2>&1 && [[ "$(mstate rv .state)" == "refused" && "$(siteurl rv)" == "codeberg.org/TAPPaaS/TAPPaaS main" ]] && ok "move: refused (revoked): exit 0, a notice, the site stays" || bad "refused: $(mstate rv .state)"
grep -q 'did not approve' <<<"$(mstate rv .message)" && ok "…in plain words" || bad "refused words"
msite uk lapsed-dev "codeberg.org/TAPPaaS/TAPPaaS" main
ctl '{"state":"pending"}'; MV uk sync --nightly >/dev/null 2>&1
ctl '{"unknownKey":true}'
MV uk sync --nightly >/dev/null 2>&1 && [[ "$(mstate uk .state)" == "refused" ]] && grep -q '30 days' <<<"$(mstate uk .message)" && ok "move: a registration that lapsed at home: refused, said why" || bad "unknown key: $(mstate uk .state)"

# home out of reach while registering
msite dn down-dev "codeberg.org/TAPPaaS/TAPPaaS" main
ctl '{"down":true}'
MV dn sync --nightly >/dev/null 2>&1 && [[ "$(mstate dn .state)" == "unreachable" ]] && ok "move: home out of reach: exit 0, the next night tries again" || bad "unreachable: $(mstate dn .state)"
ctl '{"state":"pending"}'
MV dn sync --nightly >/dev/null 2>&1 && [[ "$(mstate dn .state)" == "pending" ]] && ok "…and does" || bad "unreachable retry: $(mstate dn .state)"

# auto-approved at registration, and a switch that fails
msite af auto-dev "codeberg.org/TAPPaaS/TAPPaaS" main
touch "${FIX}/af/modify-fails"
ctl '{"attachOnRegister":true,"products":[],"issue":"good","platformOnly":true,"platform":true}'
MV af sync --nightly >/dev/null 2>&1; rc=$?
[[ ${rc} -eq 0 && "$(mstate af .state)" == "switch-failed" && "$(siteurl af)" == "codeberg.org/TAPPaaS/TAPPaaS main" ]] && ok "move: registered and approved in one night; a failed switch: exit 0, a notice, stays"
[[ "$(mstate af .message)" == *"(Module 'env-control' not found in new repository)"* ]] && ok "…the notice gives site-manager's reason" || bad "switch-failed reason: $(mstate af .message)" || bad "switch-failed (rc ${rc}): $(mstate af .state)"
rm -f "${FIX}/af/modify-fails"
MV af sync --nightly >/dev/null 2>&1 && [[ "$(mstate af .state)" == "moved" && "$(siteurl af)" == "127.0.0.1:${PORT}/tappaas/TAPPaaS main" ]] && ok "…the next night moves it" || bad "retry switch: $(mstate af .state)"

# a site already on the forge (hrossen): the platform line in its licence changes nothing
msite hr hr-site "forgejo.tappaas.org/tappaas/TAPPaaS" main
ctl '{"attachOnRegister":true,"products":["tool"],"issue":"good","platform":true}'
MV hr register --name hr-site >/dev/null 2>&1; MV hr sync --nightly >/dev/null 2>&1
[[ ! -e "${FIX}/hr/cfg/platform-move.json" ]] && ! grep -q 'modify' "${FIX}/hr/site-manager.log" 2>/dev/null && [[ -z "$(HOME="${FIX}/hr/user" git config --global --get-all "credential.http://127.0.0.1:${PORT}/tappaas/TAPPaaS.helper")" ]] \
    && ok "move: a site already on the forge: no move, no file, the platform's credential left to the subscription" || bad "forge site touched"

# a repository the licence stops naming, added to site.json by hand: helper gone, said every night until removed
msite dr dr-site "forgejo.tappaas.org/tappaas/TAPPaaS" main
OLD="http://127.0.0.1:${PORT}/TAPPaaSBiz/old-mgr"
jq --arg u "${OLD#http://}" '.repositories += [{name: "old-mgr", url: $u, branch: "stable", path: "/x/old-mgr"}]' "${FIX}/dr/cfg/site.json" > "${FIX}/dr/s.tmp" && mv "${FIX}/dr/s.tmp" "${FIX}/dr/cfg/site.json"
drhelper() { HOME="${FIX}/dr/user" git config --global --get-all "credential.${OLD}.helper"; }
ctl '{"attachOnRegister":true,"products":["tool"],"issue":"good","extraRepo":"TAPPaaSBiz/old-mgr"}'
MV dr register --name dr-site >/dev/null 2>&1; MV dr sync --nightly >/dev/null 2>&1
[[ -n "$(drhelper)" ]] && ok "dropped: a licensed repository gets its helper" || bad "dropped: no helper for the licensed repository"
ctl '{"attachOnRegister":true,"products":["tool"],"issue":"good"}'
out="$(MV dr sync --nightly 2>&1)"
[[ -z "$(drhelper)" ]] && grep -q 'old-mgr: no longer licensed.*site-manager repository delete old-mgr' <<<"${out}" && ok "…once the licence drops it: helper removed, a warning names the fix" || bad "dropped: $(drhelper) / ${out}"
grep -q 'repository delete' "${FIX}/dr/site-manager.log" 2>/dev/null && bad "dropped: a hand-added repository was deleted" || ok "…and the hand-added entry is left to its operator"
out="$(MV dr sync --nightly 2>&1)"
grep -q 'old-mgr: no longer licensed' <<<"${out}" && ok "…said again the next night" || bad "dropped: not repeated: ${out}"
jq '.repositories |= map(select(.name != "old-mgr"))' "${FIX}/dr/cfg/site.json" > "${FIX}/dr/s.tmp" && mv "${FIX}/dr/s.tmp" "${FIX}/dr/cfg/site.json"
out="$(MV dr sync --nightly 2>&1)"
! grep -q 'no longer licensed' <<<"${out}" && [[ "$(MV dr show --json 2>/dev/null | jq -r '.state' )" == licensed ]] && ok "…and quiet once it is removed" || bad "dropped: still warned after removal: ${out}"

# check never moves a repository
msite ck check-dev "codeberg.org/TAPPaaS/TAPPaaS" main
ctl '{"attachOnRegister":true,"products":["tool"],"issue":"good","platform":true,"ageDays":2}'
MV ck register --name check-dev >/dev/null 2>&1
MV ck check tool >/dev/null 2>&1
[[ "$(siteurl ck)" == "codeberg.org/TAPPaaS/TAPPaaS main" ]] && ! grep -q 'modify' "${FIX}/ck/site-manager.log" 2>/dev/null && ok "move: check's own sync never moves the repository" || bad "check moved the site"

# ── subscribe: the licence, and the repositories TAPPaaS controls onto it ──
addrepo() { # <dir> <name> <url> <branch>
    jq --arg n "$2" --arg u "$3" --arg b "$4" --arg p "${FIX}/$1/$2" '.repositories += [{name: $n, url: $u, branch: $b, path: $p}]' "${FIX}/$1/cfg/site.json" > "${FIX}/$1/s.tmp" && mv "${FIX}/$1/s.tmp" "${FIX}/$1/cfg/site.json"
}
repo() { jq -r --arg n "$2" '.repositories[] | select(.name == $n) | .url + " " + .branch' "${FIX}/$1/cfg/site.json"; }
substate() { jq -r '.subscribe // false' "${FIX}/$1/secrets/licence/state.json" 2>/dev/null || echo none; }
F="127.0.0.1:${PORT}"

# the console's request: subscribe --apply with the owner's e-mail by default; a new address sent while pending
msite se sub-email "codeberg.org/TAPPaaS/TAPPaaS" main
jq '.email = "owner@sub-email.example"' "${FIX}/se/cfg/site.json" > "${FIX}/se/s.tmp" && mv "${FIX}/se/s.tmp" "${FIX}/se/cfg/site.json"
ctl '{"state":"pending"}'
MV se show --json 2>/dev/null | jq -e '.request == {name: "sub-email", email: "owner@sub-email.example"} and (.plan | map(.name) | index("TAPPaaS")) != null' >/dev/null \
    && ok "show --json: the request's defaults from site.json, and the plan of what moves" || bad "se show: $(MV se show --json 2>/dev/null | jq -c '{request, plan}')"
MV se subscribe --apply >/dev/null 2>&1
grep '"call":"register"' "${FIX}/home/calls.log" | tail -1 | jq -e '.body.name == "sub-email" and .body.email == "owner@sub-email.example"' >/dev/null && ok "subscribe --apply: registers with the owner's e-mail" || bad "subscribe email default"
n="$(grep -c '"call":"register"' "${FIX}/home/calls.log")"
MV se subscribe --apply --email it@sub-email.example >/dev/null 2>&1
[[ "$(grep -c '"call":"register"' "${FIX}/home/calls.log")" == "$((n + 1))" ]] && grep '"call":"register"' "${FIX}/home/calls.log" | tail -1 | jq -e '.body.email == "it@sub-email.example"' >/dev/null \
    && ok "…a new e-mail while pending is sent home again under the same name" || bad "subscribe new email"
MV se subscribe --apply --email it@sub-email.example >/dev/null 2>&1
[[ "$(grep -c '"call":"register"' "${FIX}/home/calls.log")" == "$((n + 1))" ]] && ok "…the same e-mail again is not sent twice" || bad "subscribe email resent"

# an unstable site on Codeberg main, with Community and a repository of its own
msite su sub-dev "codeberg.org/TAPPaaS/TAPPaaS" main
addrepo su Community "codeberg.org/TAPPaaS/Community" main
addrepo su mine "github.com/someone/mine" main
addrepo su elsewhere "codeberg.org/someone/TAPPaaS" main
ctl '{"state":"pending"}'
n="$(calls)"; out="$(MV su subscribe 2>&1)"; rc=$?
[[ ${rc} -eq 2 && "$(calls)" == "${n}" ]] && grep -q 'Not registered: apply registers this site with TAPPaaS as sub-dev' <<<"${out}" \
    && grep -q 'mine: stays at github.com/someone/mine (main) (not a repository of TAPPaaS)' <<<"${out}" && grep -q 'elsewhere: stays at' <<<"${out}" \
    && ok "subscribe: the preview calls nobody, exit 2, names the registration and what stays" || bad "subscribe preview (rc ${rc}): ${out}"
ctl '{"attachOnRegister":true,"products":[],"issue":"good","platformOnly":true,"platform":true}'
out="$(MV su subscribe --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(repo su TAPPaaS)" == "${F}/tappaas/TAPPaaS main" && "$(repo su Community)" == "${F}/tappaas/Community main" ]] \
    && ok "subscribe --apply (unstable): registered, approved, TAPPaaS to tappaas/TAPPaaS main, Community to tappaas/Community" || bad "subscribe unstable (rc ${rc}): $(repo su TAPPaaS) / $(repo su Community)
${out}"
[[ "$(repo su mine)" == "github.com/someone/mine main" && "$(repo su elsewhere)" == "codeberg.org/someone/TAPPaaS main" ]] && ! grep -q 'modify mine\|modify elsewhere' "${FIX}/su/site-manager.log" \
    && ok "…the operator's repository and another organisation's on Codeberg are untouched" || bad "subscribe touched others: $(cat "${FIX}/su/site-manager.log")"
[[ "$(mstate su .state)" == moved && "$(substate su)" == false && -n "$(HOME="${FIX}/su/user" git config --global --get-all "credential.http://${F}/tappaas/TAPPaaS.helper")" ]] \
    && ok "…the move recorded for Health, the licence's credential for the platform, the request done" || bad "subscribe state: $(mstate su .state) $(substate su)"
out="$(MV su subscribe 2>&1)"; rc=$?
[[ ${rc} -eq 0 ]] && grep -q 'TAPPaaS: stays at .*(already follows the licence)' <<<"${out}" && ok "…and the preview then has nothing to do (exit 0)" || bad "subscribe after (rc ${rc}): ${out}"

# a production site on Codeberg stable with the platform subscription: TAPPaaSBiz/TAPPaaS production
msite sp sub-prod "codeberg.org/TAPPaaS/TAPPaaS" stable
addrepo sp Community "codeberg.org/TAPPaaS/Community" stable
ctl '{"attachOnRegister":true,"products":["tool"],"issue":"good","line":"production"}'
out="$(MV sp subscribe --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(repo sp TAPPaaS)" == "${F}/TAPPaaSBiz/TAPPaaS production" && "$(repo sp Community)" == "${F}/tappaas/Community stable" ]] \
    && ok "subscribe --apply (production): TAPPaaS to TAPPaaSBiz/TAPPaaS production; Community keeps its branch" || bad "subscribe production (rc ${rc}): $(repo sp TAPPaaS)
${out}"
[[ -n "$(HOME="${FIX}/sp/user" git config --global --get-all "credential.http://${F}/TAPPaaSBiz/TAPPaaS.helper")" ]] && ok "…read with the licence's credential, no hand token" || bad "subscribe production: no helper for TAPPaaSBiz/TAPPaaS"
MV sp sync --nightly >/dev/null 2>&1
[[ -n "$(HOME="${FIX}/sp/user" git config --global --get-all "credential.http://${F}/TAPPaaSBiz/TAPPaaS.helper")" ]] && ok "…and the nightly sync keeps that credential" || bad "nightly dropped the platform helper"

# a staging site already on the forge's tappaas/TAPPaaS: to TAPPaaSBiz/TAPPaaS staging
msite ss sub-stag "${F}/tappaas/TAPPaaS" staging
ctl '{"attachOnRegister":true,"products":["tool"],"issue":"good","line":"staging"}'
MV ss register --name sub-stag >/dev/null 2>&1; MV ss sync >/dev/null 2>&1
out="$(MV ss subscribe 2>&1)"; rc=$?
[[ ${rc} -eq 2 ]] && grep -q "TAPPaaS: ${F}/tappaas/TAPPaaS (staging) → ${F}/TAPPaaSBiz/TAPPaaS (staging)" <<<"${out}" && ok "subscribe (staging): the preview lists the move" || bad "subscribe staging preview (rc ${rc}): ${out}"
MV ss subscribe --apply >/dev/null 2>&1; rc=$?
[[ ${rc} -eq 0 && "$(repo ss TAPPaaS)" == "${F}/TAPPaaSBiz/TAPPaaS staging" ]] && ok "…and apply makes it" || bad "subscribe staging (rc ${rc}): $(repo ss TAPPaaS)"

# pending: nothing moves; the nightly finishes once approved
msite sw sub-wait "codeberg.org/TAPPaaS/TAPPaaS" stable
ctl '{"state":"pending"}'
out="$(MV sw subscribe --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(repo sw TAPPaaS)" == "codeberg.org/TAPPaaS/TAPPaaS stable" && "$(substate sw)" == true ]] && grep -q 'Waiting for TAPPaaS' <<<"${out}" \
    && ok "subscribe pending: says so, nothing moves, the request kept" || bad "subscribe pending (rc ${rc}): ${out}"
ctl '{"products":["tool"],"issue":"good","line":"production"}'
MV sw sync --nightly >/dev/null 2>&1
[[ "$(repo sw TAPPaaS)" == "${F}/TAPPaaSBiz/TAPPaaS production" && "$(substate sw)" == false ]] && ok "…the nightly sync after approval moves it" || bad "pending then nightly: $(repo sw TAPPaaS) $(substate sw)"

# a site that never asked: the nightly never moves a stable site
msite sn sub-none "codeberg.org/TAPPaaS/TAPPaaS" stable
MV sn register --name sub-none >/dev/null 2>&1; MV sn sync --nightly >/dev/null 2>&1
[[ "$(repo sn TAPPaaS)" == "codeberg.org/TAPPaaS/TAPPaaS stable" ]] && ok "a stable site that never subscribed is not moved by the nightly" || bad "nightly moved an unasked site"

# a move that fails: exit 1, named, the rest still moves, the request kept
msite sf sub-fail "codeberg.org/TAPPaaS/TAPPaaS" stable
addrepo sf Community "codeberg.org/TAPPaaS/Community" stable
touch "${FIX}/sf/modify-fails-Community"
out="$(MV sf subscribe --apply 2>&1)"; rc=$?
[[ ${rc} -eq 1 && "$(repo sf TAPPaaS)" == "${F}/TAPPaaSBiz/TAPPaaS production" && "$(repo sf Community)" == "codeberg.org/TAPPaaS/Community stable" && "$(substate sf)" == true ]] \
    && grep -q 'moving Community to .* failed (Cannot reach repository' <<<"${out}" && ok "subscribe: a repository that cannot move is named, exit 1, the rest moved" || bad "subscribe fail (rc ${rc}): ${out}"

# refused, and a name that cannot be used
msite sr sub-ref "codeberg.org/TAPPaaS/TAPPaaS" stable
ctl '{"revoked":true}'
out="$(MV sr subscribe --apply 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "$(repo sr TAPPaaS)" == "codeberg.org/TAPPaaS/TAPPaaS stable" ]] && grep -q 'not registered' <<<"${out}" && ok "subscribe refused: exit ${rc}, nothing moved" || bad "subscribe refused (rc ${rc}): ${out}"
msite sb "Bad Name!" "codeberg.org/TAPPaaS/TAPPaaS" stable
out="$(MV sb subscribe 2>&1)"; rc=$?
[[ ${rc} -ne 0 && ${rc} -ne 2 ]] && grep -q 'cannot be a TAPPaaS site name.*--name' <<<"${out}" && ok "subscribe: an unusable site name asks for --name" || bad "subscribe bad name (rc ${rc}): ${out}"
ctl '{"state":"pending"}'
out="$(MV sb subscribe --name taken --apply 2>&1)"; rc=$?
[[ ${rc} -ne 0 ]] && grep -q 'taken at TAPPaaS: give another with --name' <<<"${out}" && ok "…a taken name asks for another" || bad "subscribe taken (rc ${rc}): ${out}"
MV sb subscribe --name sub-good --apply >/dev/null 2>&1; rc=$?
[[ ${rc} -eq 0 && "$(MV sb show --json 2>/dev/null | jq -r .name)" == sub-good ]] && ok "…and --name registers under the given name" || bad "subscribe --name (rc ${rc})"
out="$(TAPPAAS_SIMULATE=1 MV sb subscribe --apply 2>&1)"
grep -q 'simulate' <<<"${out}" && ok "subscribe --apply simulated: said, not run" || bad "subscribe simulated: ${out}"

n="$(calls)"; out="$(TAPPAAS_SIMULATE=1 LM sync 2>&1)"
[[ "$(calls)" == "${n}" ]] && grep -q 'simulate' <<<"${out}" && ok "simulated, sync says it and does not call home" || bad "simulated sync called home"

kill "${HOMEPID}" 2>/dev/null; HOMEPID=""
echo ""
echo "licence-manager test: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
