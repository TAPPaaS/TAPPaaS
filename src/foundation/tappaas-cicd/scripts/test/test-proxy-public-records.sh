#!/usr/bin/env bash
# test-proxy-public-records.sh — network:proxy asks ca-manager for a module's
# public records (experimental): under per-service only, for the primary name,
# its proxyRoutes and proxyAliases; a new record is waited for; no provider is
# quiet (debug); ca-manager's warnings stay warnings; delete removes them.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACL="${HERE}/../../../network/services/proxy/access-list.sh"
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL: $1 (got '$2', want '$3')"; fi; }

info() { echo "INFO: $*"; }; warn() { echo "WARN: $*"; }; error() { echo "ERR: $*"; }; die() { echo "DIE: $*"; exit 1; }
debug() { echo "DEBUG: $*"; }
BL=""; CL=""; YW=""; GN=""; : "${BL}${CL}${YW}${GN}"
mkdir -p "${W}/bin"
cat > "${W}/bin/ca-manager" <<STUB
#!/usr/bin/env bash
[[ "\$*" == *--help* ]] && exit 0
echo "\$*" >> "${W}/calls"
cat "${W}/out" 2>/dev/null
exit \$(cat "${W}/rc" 2>/dev/null || echo 0)
STUB
chmod +x "${W}/bin/ca-manager"; export PATH="${W}/bin:${PATH}"
# shellcheck source=../../../network/services/proxy/access-list.sh disable=SC1091
. "${ACL}"
sleep() { echo slept >> "${W}/sleeps"; }
public_a_record_everywhere() { [[ -e "${W}/resolves" ]] || { touch "${W}/resolves"; return 1; }; return 0; }
reset() { rm -f "${W}/calls" "${W}/out" "${W}/rc" "${W}/sleeps" "${W}/resolves"; }

JSON='{"proxyRoutes":[{"name":"admin","port":9090}],"proxyAliases":["WWW.Example.org"]}'
reset; out="$(proxy_public_records vw vw.example.org example.org wildcard 2>&1)"
ck "wildcard: ca-manager is not asked" "$(cat "${W}/calls" 2>/dev/null)" ""

reset; printf '  \033[32m✓\033[0m public vw.example.org A 203.0.113.10\n[Warning]   public www.example.org A: a hand-made CNAME (example.org) is there — left as it is\n' > "${W}/out"
out="$(proxy_public_records vw vw.example.org example.org per-service 2>&1)"
ck "per-service: one converge with the module's names" "$(cat "${W}/calls")" "record converge --owner vw vw.example.org admin.example.org www.example.org"
ck "…a made record reported as Info" "$(grep -c '^INFO: .*public vw.example.org A 203.0.113.10' <<<"${out}")" "1"
ck "…a ca-manager warning stays a warning, tag not doubled" "$(grep -c '^WARN:   public www.example.org A: a hand-made CNAME' <<<"${out}")" "1"
ck "…the new record is waited for at every authoritative server" "$(grep -c slept "${W}/sleeps")" "1"

# A new route beside a hand-made primary: the route's name is waited for.
reset; printf '  \033[32m✓\033[0m public admin.example.org A 203.0.113.10\n  \033[32m✓\033[0m public admin.example.org AAAA 2001:db8::2\n' > "${W}/out"
public_a_record_everywhere() { echo "$1" >> "${W}/asked"; [[ -e "${W}/resolves" ]] || { touch "${W}/resolves"; return 1; }; return 0; }
rm -f "${W}/asked"; JSON='{"proxyRoutes":[{"name":"admin","port":9090}]}'
out="$(proxy_public_records vw vw.example.org example.org per-service 2>&1)"
ck "a new route's record is waited for, though the primary is not new" "$(sort -u "${W}/asked" | tr '\n' ' ')" "admin.example.org "
ck "…until it answers" "$(grep -c slept "${W}/sleeps")" "1"
reset; printf '  ✓ public vw.example.org A 203.0.113.10\n' > "${W}/out"; rm -f "${W}/asked"
public_a_record_everywhere() { echo "$1" >> "${W}/asked"; return 1; }
out="$(proxy_public_records vw vw.example.org example.org per-service 2>&1)"
ck "a record that never answers: one warning naming it" "$(grep -c '^WARN: .*do not answer the new record of vw.example.org' <<<"${out}")" "1"
public_a_record_everywhere() { [[ -e "${W}/resolves" ]] || { touch "${W}/resolves"; return 1; }; return 0; }

reset; echo "  public DNS for vw.example.org is made by hand at its DNS host (no DNS provider …)" > "${W}/out"; echo 3 > "${W}/rc"
out="$(proxy_public_records vw vw.example.org example.org per-service 2>&1)"
ck "no provider (exit 3): no Info, no warning" "$(grep -c '^INFO:\|^WARN:' <<<"${out}")" "0"
ck "…the detail at debug" "$(grep -c '^DEBUG: .*made by hand' <<<"${out}")" "1"
ck "…and no wait" "$(cat "${W}/sleeps" 2>/dev/null)" ""

reset; echo "x" > "${W}/out"; echo 1 > "${W}/rc"
out="$(proxy_public_records vw vw.example.org example.org per-service 2>&1)"; rc=$?
ck "a provider error never fails the module" "${rc}" "0"
ck "…it warns" "$(grep -c '^WARN: .*not fully written' <<<"${out}")" "1"

reset; JSON=''; proxy_public_records vw vw.example.org example.org per-service >/dev/null 2>&1
ck "no module config: the primary name only" "$(cat "${W}/calls")" "record converge --owner vw vw.example.org"

reset; out="$(proxy_public_records_remove vw 2>&1)"
ck "delete: converge with no names" "$(cat "${W}/calls")" "record converge --owner vw"

echo "test-proxy-public-records: ${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
