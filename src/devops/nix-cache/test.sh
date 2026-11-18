#!/usr/bin/env bash
# TAPPaaS Module: nix-cache — Verification Tests
#
# Run from tappaas-cicd as the tappaas user. Usage: ./test.sh [vmname]

set -uo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-nix-cache}" 2>/dev/null || true

VMNAME="$(get_config_value 'vmname' 'nix-cache' 2>/dev/null || echo nix-cache)"
ZONE0NAME="$(get_config_value 'zone0' 'srv' 2>/dev/null || echo srv)"
TARGET="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)
remote() { ssh "${SSH_OPTS[@]}" "tappaas@${TARGET}" "$@" 2>/dev/null; }

PASSED=0; FAILED=0
pass() { info "  ${GN}✓${CL} $1"; PASSED=$((PASSED + 1)); }
fail() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }
skipt() { info "  - $1 (skipped)"; }

info "${BOLD}Nix cache on ${TARGET}${CL}"
remote "exit 0" || { fail "cannot reach tappaas@${TARGET}"; echo "Results: ${PASSED} passed, ${FAILED} failed"; exit 1; }

# 1. Both run.
for u in atticd ncps; do
    [[ "$(remote "systemctl is-active ${u}")" == "active" ]] && pass "${u} is active" || fail "${u} is not active"
done

# 2. ncps: answers, fetches through, keeps cache.nixos.org's signature; no usage reporting.
_c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://${TARGET}:8501/nix-cache-info")"
[[ "${_c}" == 200 ]] && pass "ncps answers from the mothership (http://${TARGET}:8501)" || fail "ncps answers ${_c:-nothing} from the mothership"
_h="$(remote "readlink -f /run/current-system/sw/bin/bash" | sed 's|/nix/store/||; s|-.*||')"
_ni="$(curl -s --max-time 60 "http://${TARGET}:8501/${_h}.narinfo")"
grep -q '^Sig: cache.nixos.org-1:' <<<"${_ni}" && pass "a path comes through ncps with cache.nixos.org's signature (${_h:0:12}…)" || fail "no narinfo with cache.nixos.org's signature for ${_h:-?} (${_ni:0:80})"
[[ "$(remote "sudo journalctl -u ncps --no-pager -b | grep -c otlp.ncps.dev")" == 0 ]] && pass "ncps reports no usage statistics" || fail "ncps talks to otlp.ncps.dev"

# 3. Attic: a throwaway private cache, a push with a token, reads with and without one.
_r="$(remote "sudo bash -s" <<'REMOTE'
set -u
export HOME=$(mktemp -d); cd "$HOME"
A=http://localhost:8080
adm=$(atticd-atticadm make-token --sub tappaas-test --validity 10m --pull 'tappaas-test-*' --push 'tappaas-test-*' --create-cache 'tappaas-test-*' --destroy-cache 'tappaas-test-*' 2>/dev/null)
c=tappaas-test-$$
attic login t $A "$adm" >/dev/null 2>&1
attic cache create t:$c >/dev/null 2>&1 && echo created
p=$(nix-store --add "$(printf 'tappaas test %s' "$c" > f && echo f)" 2>/dev/null)
attic push t:$c "$p" >/dev/null 2>&1 && echo pushed
h=$(basename "$p" | cut -d- -f1)
echo "anon=$(curl -s -o /dev/null -w %{http_code} $A/$c/$h.narinfo)"
echo "token=$(curl -s -o /dev/null -w %{http_code} -H "Authorization: Bearer $adm" $A/$c/$h.narinfo)"
attic cache destroy --no-confirm t:$c >/dev/null 2>&1 && echo destroyed
rm -rf "$HOME"
REMOTE
)"
grep -q created <<<"${_r}" && grep -q pushed <<<"${_r}" && pass "Attic: a cache created and a path pushed with a token" || fail "Attic: create/push failed (${_r//$'\n'/ })"
grep -q 'anon=401' <<<"${_r}" && grep -q 'token=200' <<<"${_r}" && pass "Attic: a private cache refuses an anonymous pull and serves a token" || fail "Attic: private-cache reads wrong (${_r//$'\n'/ })"
grep -q destroyed <<<"${_r}" && pass "Attic: the test cache is removed again" || fail "Attic: the test cache was not removed"

# 4. Published through the firewall's Caddy.
PUB="$(remote "jq -r 'select(.proxyPublished != false) | .config[\"network:proxy\"].proxyDomain // .proxyDomain // empty' /etc/nixos/nix-cache.json")"
FW4="$(getent ahostsv4 firewall.mgmt.internal | awk '{print $1; exit}')"
if [[ -n "${PUB}" && -n "${FW4}" ]]; then
    _c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 --resolve "${PUB}:443:${FW4}" "https://${PUB}/_api/v1/cache-config/none")"
    [[ "${_c}" =~ ^(401|404)$ ]] && pass "https://${PUB}/ reaches Attic through the site's proxy (${_c})" || fail "https://${PUB}/ answers ${_c:-nothing}"
else
    skipt "not published — checked on the VM only"
fi

echo ""
info "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
