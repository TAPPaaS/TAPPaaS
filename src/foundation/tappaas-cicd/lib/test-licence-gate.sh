#!/usr/bin/env bash
#
# test-licence-gate.sh — hermetic tests for module_is_paid and licence_gate in
# common-install-routines.sh: which modules are paid, and what install and
# update do with the licence manager's answer. A stub stands in for it.
#
set -uo pipefail
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/lib-test-licence-gate.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
export CONFIG_DIR="${T}/config"
mkdir -p "${CONFIG_DIR}" "${T}/biz/solutions/tool" "${T}/plat/foundation/logging" "${T}/comm/apps/wiki"
# shellcheck source=common-install-routines.sh disable=SC1091
. "${HERE}/common-install-routines.sh" >/dev/null 2>&1

pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }

cat > "${CONFIG_DIR}/site.json" <<JSON
{"repositories":[
 {"name":"TAPPaaSBiz","url":"https://forgejo.tappaas.org/TAPPaaSBiz/TAPPaaSBiz.git","path":"${T}/biz"},
 {"name":"TAPPaaS","url":"https://forgejo.tappaas.org/TAPPaaSBiz/TAPPaaS","path":"${T}/plat"},
 {"name":"Community","url":"https://github.com/TAPPaaS/Community","path":"${T}/comm"}]}
JSON
echo '{}' > "${T}/biz/solutions/tool/tool.json"
echo '{}' > "${T}/plat/foundation/logging/logging.json"
echo '{"licence":"tappaas"}' > "${T}/plat/foundation/logging/marked.json"
echo '{}' > "${T}/comm/apps/wiki/wiki.json"

echo "module_is_paid:"
module_is_paid "${T}/biz/solutions/tool/tool.json" "${T}/biz/solutions/tool" && ok "a module of TAPPaaSBiz/TAPPaaSBiz is paid" || bad "TAPPaaSBiz module"
module_is_paid "${T}/plat/foundation/logging/logging.json" "${T}/plat/foundation/logging" && bad "platform module paid" || ok "a module of the platform line (TAPPaaSBiz/TAPPaaS) is not"
module_is_paid "${T}/plat/foundation/logging/marked.json" "${T}/plat/foundation/logging" && ok "…unless its JSON says licence: tappaas" || bad "marker"
module_is_paid "${T}/comm/apps/wiki/wiki.json" "${T}/comm/apps/wiki" && bad "community paid" || ok "a community module is not"
module_is_paid "${T}/comm/apps/wiki/wiki.json" && bad "no dir paid" || ok "with no source directory, only the marker counts"

echo "licence_gate:"
cat > "${T}/lm" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${LM_SEEN}"
[[ "${LM_RC:-0}" == 0 ]] && { echo "tool: active"; exit 0; }
echo "[refused] this site has no subscription for $2" >&2; exit 1
STUB
chmod +x "${T}/lm"
export TAPPAAS_LICENCE_CMD="${T}/lm" LM_SEEN="${T}/seen"
licence_gate "${T}/comm/apps/wiki/wiki.json" wiki install "${T}/comm/apps/wiki" && [[ ! -e "${T}/seen" ]] && ok "a free module: the licence manager is not asked" || bad "free module asked"
licence_gate "${T}/biz/solutions/tool/tool.json" tool install "${T}/biz/solutions/tool" >/dev/null 2>&1 && [[ "$(cat "${T}/seen")" == "check tool --for install" ]] && ok "a licensed paid module installs (check tool --for install)" || bad "licensed install"
out="$(LM_RC=1 licence_gate "${T}/biz/solutions/tool/tool.json" tool install "${T}/biz/solutions/tool" 2>&1)" && bad "refused install passed" || ok "a refused install is refused"
grep -q 'no subscription for tool' <<<"${out}" && ! grep -q '\[refused\]' <<<"${out}" && ok "…with the licence manager's reason" || bad "reason: ${out}"
out="$(LM_RC=1 licence_gate "${T}/plat/foundation/logging/marked.json" env-control install 2>&1)"
grep -q 'Stack managers come with the platform subscription' <<<"${out}" && ok "env-control refused: stack managers come with the platform" || bad "env-control hint: ${out}"
LM_RC=1 licence_gate "${T}/biz/solutions/tool/tool.json" tool update "${T}/biz/solutions/tool" >/dev/null 2>&1 && bad "refused update passed" || ok "a refused update is refused (the caller keeps the version)"
[[ "$(tail -1 "${T}/seen")" == "check tool --for update" ]] && ok "…asked --for update" || bad "update verb"
TAPPAAS_LICENCE_CMD="" PATH="/usr/bin:/bin" licence_gate "${T}/biz/solutions/tool/tool.json" tool install "${T}/biz/solutions/tool" >/dev/null 2>&1 && bad "install without lm" || ok "no licence manager: a paid install is refused"
TAPPAAS_LICENCE_CMD="" PATH="/usr/bin:/bin" licence_gate "${T}/biz/solutions/tool/tool.json" tool update "${T}/biz/solutions/tool" >/dev/null 2>&1 && ok "…an update goes on" || bad "update without lm"

rm -rf "${T}"
echo ""
echo "licence gate: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
