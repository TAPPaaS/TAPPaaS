#!/usr/bin/env bash
# test-migration-0032-platform-move.sh — the fixture test for migration 0032.
#
# A site whose TAPPaaS repository follows Codeberg main asks licence-manager to
# register it (sync --nightly --no-switch: never the repository switch here).
# Stable, staging, a fork's main and a site already on the forge: no call.
# Never fails: no site.json, licence-manager missing or failing, all exit 0.
# --check calls nothing.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
M="${HERE}/../../migrations/0032-platform-moves-to-forge.sh"
command -v jq >/dev/null || { echo "jq not found — cannot run here."; exit 77; }

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ✓ $1"; pass=$((pass+1)); else echo "  ✗ $1 (expected '$2', got '$3')"; fail=$((fail+1)); fi; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/mig0032.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT INT TERM
CFG="${TMP}/config"; LOG="${TMP}/lm.log"; LM="${TMP}/licence-manager"
cat > "${LM}" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "${LOG}"
[[ -f "${TMP}/lm-fails" ]] && exit 1
echo '{"v":1,"state":"pending"}' > "${CFG}/platform-move.json"
STUB
chmod +x "${LM}"

site() { rm -rf "${CFG}" "${LOG}"; mkdir -p "${CFG}"; printf '{"name":"%s","repositories":[{"name":"TAPPaaS","url":"%s","branch":"%s","path":"/x"}]}\n' "$1" "$2" "$3" > "${CFG}/site.json"; }
run() { CONFIG_DIR="${CFG}" TAPPAAS_LICENCE_CMD="${LM}" bash "${M}" "$@" >"${TMP}/out" 2>&1; echo $?; }
calls() { [[ -f "${LOG}" ]] && cat "${LOG}" || echo none; }

echo "0032: a Codeberg-main site registers, nothing else is touched"
site Erik-Dev codeberg.org/TAPPaaS/TAPPaaS main
ck "Codeberg main: exit 0"                         0 "$(run)"
ck "…licence-manager syncs, without the switch"    "sync --nightly --no-switch" "$(calls)"
ck "…says it registers under the site's name"   yes "$(grep -q 'as erik-dev' "${TMP}/out" && echo yes || echo no)"
ck "…at Info, no warning or error"               no "$(grep -q 'Warning\|Error' "${TMP}/out" && echo yes || echo no)"
site erik-dev "https://codeberg.org/TAPPaaS/TAPPaaS.git/" main
ck "the URL with a scheme, .git and a slash: still Codeberg main" "sync --nightly --no-switch" "$(run >/dev/null; calls)"
site erik-dev "CODEBERG.org/TAPPaaS/TAPPaaS" main
ck "the host in capitals: still Codeberg main"     "sync --nightly --no-switch" "$(run >/dev/null; calls)"

for c in "codeberg.org/TAPPaaS/TAPPaaS stable" "codeberg.org/TAPPaaS/TAPPaaS staging" "codeberg.org/AndreasJe/TAPPaaS main" "forgejo.tappaas.org/tappaas/TAPPaaS main" "github.com/TAPPaaS/TAPPaaS main"; do
    read -r u b <<<"${c}"; site s "${u}" "${b}"
    ck "${c}: exit 0"        0 "$(run)"
    ck "…no call"            none "$(calls)"
    ck "…no file written"    no "$([[ -e "${CFG}/platform-move.json" ]] && echo yes || echo no)"
done

site erik-dev codeberg.org/TAPPaaS/TAPPaaS main
ck "--check: exit 0"       0 "$(run --check)"
ck "…calls nothing"        none "$(calls)"
touch "${TMP}/lm-fails"
ck "licence-manager fails: still exit 0" 0 "$(run)"
rm -f "${TMP}/lm-fails"
CONFIG_DIR="${CFG}" TAPPAAS_LICENCE_CMD="${TMP}/missing" bash "${M}" >/dev/null 2>&1
ck "licence-manager not built: exit 0" 0 "$?"
rm -f "${CFG}/site.json"
ck "no site.json: exit 0"  0 "$(run)"
rm -f "${LOG}"; echo '{broken' > "${CFG}/site.json"
ck "a broken site.json: exit 0, no call" "0 none" "$(run) $(calls)"

echo ""
echo "0032: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
