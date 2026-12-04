#!/usr/bin/env bash
# test.sh — itsm-manager offline test suite.
#
# Compiles the sources and unit tests, runs the unit suite (the checks of the
# request queue), then drives the compiled CLI over a temp config dir with a
# site catalogue and a fake module-manager: a request recorded, refused,
# approved and installed, a failed install. Never the live config.
set -uo pipefail
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/itsm-manager-test.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi
export TAPPAAS_CMDB=off
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ok()   { echo "  ok: $1"; pass=$((pass + 1)); }
bad()  { echo "  FAIL: $1" >&2; fail=$((fail + 1)); }
for f in "${HERE}"/*.sh; do bash -n "$f" && ok "$(basename "$f") parses" || bad "$(basename "$f") syntax"; done

run_ts() {
    if command -v tsc >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then bash -c "$1"
    elif command -v nix-shell >/dev/null 2>&1; then nix-shell -p typescript nodejs_22 --run "$1"
    else return 127; fi
}
# The checks below read JSON with a bare node, which the mothership has only in
# the managers: take the one nix-shell gives when it is not on PATH.
if ! command -v node >/dev/null 2>&1; then
    NODE="$(run_ts 'command -v node' 2>/dev/null | tail -1)"
    node() { "${NODE}" "$@"; }
fi
DIST="${HERE}/dist-test"
rm -rf -- "${DIST}"
trap 'rm -rf "${DIST}"' EXIT
run_ts "tsc --noEmit -p '${HERE}/tsconfig.json'" >/dev/null 2>&1 && ok "tsc --noEmit clean (src)" || bad "tsc --noEmit reported type errors (src)"
if run_ts "tsc -p '${HERE}/test/unit/tsconfig.json'" >/dev/null 2>&1; then ok "sources + unit tests compile"
else bad "unit tests do not compile"; echo "itsm-manager test: ${pass} passed, ${fail} failed"; exit 1; fi
run_ts "node '${DIST}/manager/itsm-manager/test/unit/requests.test.js'" >/dev/null 2>&1 \
    && ok "unit: requests" || bad "unit: requests (rerun: node ${DIST}/manager/itsm-manager/test/unit/requests.test.js)"

# ── the CLI over a temp config ───────────────────────────────────────
FIX="${_TAPPAAS_TEST_TMP}/fix"
mkdir -p "${FIX}/cfg" "${FIX}/repo/src/devops/static-target" "${FIX}/bin"
echo '{"name":"acme","repositories":[{"name":"TAPPaaS","path":"'"${FIX}"'/repo"}]}' > "${FIX}/cfg/site.json"
echo '{"modules":[{"moduleName":"static-target","moduleJson":"src/devops/static-target/static-target.json"}]}' > "${FIX}/repo/src/module-catalog.json"
echo '{"kind":"vm","environmentMayRequest":{"fields":["staticTargetSite"],"most":2}}' > "${FIX}/repo/src/devops/static-target/static-target.json"
# A fake module-manager: logs its argv; makes the instance's config unless told to fail.
cat > "${FIX}/bin/module-manager" <<FAKE
#!/usr/bin/env bash
echo "\$*" >> "${FIX}/mm.log"
[[ -f "${FIX}/mm.fail" ]] && exit 3
inst=""; while [[ \$# -gt 0 ]]; do [[ "\$1" == "--instance" ]] && inst="\$2"; shift; done
echo '{"kind":"vm"}' > "${FIX}/cfg/\${inst}.json"
FAKE
chmod +x "${FIX}/bin/module-manager"
IM() { CONFIG_DIR="${FIX}/cfg" MODULE_MANAGER_BIN="${FIX}/bin/module-manager" TAPPAAS_ACTOR="${ACTOR:-siteadmin}" run_ts "node '${DIST}/manager/itsm-manager/src/main.js' $*"; }

IM --help --json 2>/dev/null | grep -c '"request approve' >/dev/null && ok "the verb manifest lists request approve" || bad "no verb manifest"
out="$(IM request add static-target --environment dev --name dev-app-staging --set staticTargetSite=app --why "\"to try the app\"" 2>&1)"; rc=$?
[[ ${rc} -eq 2 && "${out}" == *"Would record"* && ! -d "${FIX}/cfg/requests" ]] && ok "request add previews (exit 2) and writes nothing" || bad "request add preview: rc=${rc} ${out}"
ACTOR=lars IM request add static-target --environment dev --name dev-app-staging --set staticTargetSite=app --why "\"to try the app\"" --by lars --apply >/dev/null 2>&1 \
    && ok "request add --apply records it" || bad "request add --apply"
id="$(IM request list --json 2>/dev/null | node -e 'const d=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log(d.requests[0]?.id??"")')"
state() { IM request list --json 2>/dev/null | node -e "const d=JSON.parse(require('fs').readFileSync(0,'utf8'));console.log((d.requests.find(r=>r.id==='$1')||{}).state)"; }
[[ "$(state "${id}")" == "waiting" ]] && ok "the request waits (${id})" || bad "the request is not waiting"
out="$(IM request add static-target --environment dev --name dev-app-staging --why x --apply 2>&1)"
[[ "${out}" == *"asked for already"* ]] && ok "the same instance asked twice is refused" || bad "asked twice: ${out}"
out="$(IM request add made-up --environment dev --name dev-x --why x --apply 2>&1)"
[[ "${out}" == *"no such module"* ]] && ok "a made-up module is refused" || bad "made-up: ${out}"
out="$(IM request add static-target --environment dev --name dev-x --set vmid=100 --why x --apply 2>&1)"
[[ "${out}" == *"not a field an Environment may set"* ]] && ok "a field the module does not list is refused" || bad "field: ${out}"
out="$(IM request approve "${id}" 2>&1)"; rc=$?
[[ ${rc} -eq 2 && "${out}" == *"--environment dev --instance dev-app-staging --staticTargetSite app"* && ! -f "${FIX}/mm.log" ]] && ok "approve previews the install and runs nothing" || bad "approve preview: rc=${rc} ${out}"
IM request approve "${id}" --apply >/dev/null 2>&1 && ok "approve --apply installs" || bad "approve --apply"
grep -q "^add static-target --environment dev --instance dev-app-staging --staticTargetSite app$" "${FIX}/mm.log" && ok "module-manager add ran with the fields set" || bad "module-manager argv: $(cat "${FIX}/mm.log")"
[[ "$(state "${id}")" == "installed" ]] && ok "the request is installed" || bad "not installed"
IM request show "${id}" --json 2>/dev/null | grep -c '"decidedBy": "siteadmin"' >/dev/null && ok "who approved is recorded" || bad "decidedBy"
out="$(IM request approve "${id}" --apply 2>&1)"
[[ "${out}" == *"not waiting"* ]] && ok "an installed request is not approved again" || bad "re-approve: ${out}"
IM request add static-target --environment dev --name dev-two --why "\"a second\"" --apply >/dev/null 2>&1
out="$(IM request add static-target --environment dev --name dev-three --why "\"a third\"" --apply 2>&1)"
[[ "${out}" == *"the most the site allows"* ]] && ok "the site's limit per Environment holds" || bad "most: ${out}"
id2="$(IM request list --environment dev --json 2>/dev/null | node -e 'const d=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log(d.requests.find(r=>r.state==="waiting")?.id??"")')"
IM request refuse "${id2}" --why "\"no room this month\"" --apply >/dev/null 2>&1 && [[ "$(state "${id2}")" == "refused" ]] && ok "refuse records the reason" || bad "refuse"
IM request add static-target --environment dev --name dev-four --why "\"a fourth\"" --apply >/dev/null 2>&1
id4="$(IM request list --json 2>/dev/null | node -e 'const d=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log(d.requests.find(r=>r.instance==="dev-four")?.id??"")')"
touch "${FIX}/mm.fail"
IM request approve "${id4}" --apply >/dev/null 2>&1; rc=$?
[[ ${rc} -ne 0 && "$(state "${id4}")" == "failed" ]] && ok "a failed install marks the request failed" || bad "failed install: rc=${rc} $(state "${id4}")"
IM request list --environment other --json 2>/dev/null | grep -c '"requests": \[\]' >/dev/null && ok "list --environment shows one Environment's only" || bad "list filter"

# A crash during approve: the request stays approved; once its process is gone it may be decided again.
rm -f "${FIX}/mm.fail"
ACTOR=lars IM request add static-target --environment other --name other-web --why "\"to try\"" --apply >/dev/null 2>&1
id5="$(IM request list --environment other --json 2>/dev/null | node -e 'const d=JSON.parse(require("fs").readFileSync(0,"utf8"));console.log(d.requests[0]?.id??"")')"
f5="${FIX}/cfg/requests/${id5}.json"
node -e "const f='${f5}',r=JSON.parse(require('fs').readFileSync(f));r.state='approved';r.installer=$$;require('fs').writeFileSync(f,JSON.stringify(r))"
out="$(IM request approve "${id5}" --apply 2>&1)"
[[ "${out}" == *"being installed now"* ]] && ok "a request whose install is running is not approved twice" || bad "running install: ${out}"
node -e "const f='${f5}',r=JSON.parse(require('fs').readFileSync(f));r.installer=4206969;require('fs').writeFileSync(f,JSON.stringify(r))"
IM request approve "${id5}" --apply >/dev/null 2>&1 && [[ "$(state "${id5}")" == "installed" ]] && ok "a request stuck approved after a crash is approved again" || bad "stuck approve: $(state "${id5}")"
grep -q '"installer": null' "${f5}" && ok "the installed record keeps no process" || bad "installer left: $(cat "${f5}")"

out="$(IM request add static-target --environment other --name other-x --set staticTargetSite=--vmid=1 --why x --apply 2>&1)"
[[ "${out}" == *"does not start with '-'"* ]] && ok "a value that would read as an option is refused" || bad "leading dash: ${out}"
mkdir -p "${FIX}/cfg/environments"; echo '{}' > "${FIX}/cfg/environments/dev.json"; echo '{}' > "${FIX}/cfg/environments/dev-a.json"
out="$(IM request add static-target --environment dev --name dev-a-web --why x --apply 2>&1)"
[[ "${out}" == *"a name of the Environment dev-a"* ]] && ok "dev may not take a name of the Environment dev-a" || bad "owner: ${out}"

# dev holds dev-app-staging (installed); removing that instance frees its place.
IM request add static-target --environment dev --name dev-five --why "\"a fifth\"" --apply >/dev/null 2>&1
out="$(IM request add static-target --environment dev --name dev-six --why "\"a sixth\"" --apply 2>&1)"
[[ "${out}" == *"the most the site allows"* ]] && ok "an installed instance counts toward the limit" || bad "most with installed: ${out}"
rm -f "${FIX}/cfg/dev-app-staging.json"
IM request add static-target --environment dev --name dev-six --why "\"a sixth\"" --apply >/dev/null 2>&1 \
    && ok "an installed instance removed since frees its place" || bad "removed instance still counts"

: > "${FIX}/cfg/requests/.lock"
out="$(IM request add static-target --environment other --name other-y --why x --apply 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"busy"* ]] && ok "a change waits for the queue lock, then says busy" || bad "lock: rc=${rc} ${out}"
touch -t 202601010000 "${FIX}/cfg/requests/.lock"
IM request add static-target --environment other --name other-y --why "\"a y\"" --apply >/dev/null 2>&1 && [[ ! -e "${FIX}/cfg/requests/.lock" ]] \
    && ok "a lock left long ago is taken over and released" || bad "stale lock"

echo "itsm-manager test: ${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
