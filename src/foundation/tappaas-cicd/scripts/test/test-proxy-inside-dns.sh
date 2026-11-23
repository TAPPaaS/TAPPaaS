#!/usr/bin/env bash
# test-proxy-inside-dns.sh — every name network:proxy publishes gets its own
# inside Unbound record, pointing at the DMZ gateway, whatever the environment's
# dnsMode: the primary name, each proxyRoutes name, and each alias below the
# environment's domain (an alias elsewhere gets none). A name the resolver calls
# unpublished (rc 3) has its record removed. A leftover '*' record is replaced
# with per-name records before the first name is written.
#
# network-manager and unbound-manager are stubbed; no firewall, no cluster.
# shellcheck disable=SC2034  # the globals are read by the sourced library
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${HERE}/../../lib/common-install-routines.sh"
ACL="${HERE}/../../../network/services/proxy/access-list.sh"
[[ -f "${LIB}" && -f "${ACL}" ]] || { echo "proxy sources not found — cannot run here."; exit 77; }
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL: $1 (got '$2', want '$3')"; fi; }

mkdir -p "${W}/bin"
# network-manager split-horizon-target <name>: 10.6.0.1, or rc 3 for a name in UNPUB.
cat > "${W}/bin/network-manager" <<'STUB'
#!/usr/bin/env bash
[ "$1" = "split-horizon-target" ] || exit 1
case " ${UNPUB:-} " in *" $2 "*) echo "[Warning] unpublished" >&2; exit 3 ;; esac
echo "10.6.0.1"
STUB
# unbound-manager: list from $FIX (host<TAB>zone), log add/delete/retire-wildcard.
cat > "${W}/bin/unbound-manager" <<'STUB'
#!/usr/bin/env bash
a=(); for x in "$@"; do [ "$x" = "--no-ssl-verify" ] || a+=("$x"); done
case "${a[0]}" in
    list) echo "HOST DOMAIN TYPE VALUE DESCRIPTION"
          [ -f "${FIX}" ] && while IFS=$'\t' read -r h z; do [ -n "$h" ] && echo "$h $z A 10.6.0.1 stub"; done < "${FIX}" ;;
    add) echo "add ${a[1]} ${a[2]} ${a[3]} ${a[5]}" >> "${LOG}" ;;
    delete) echo "delete ${a[1]} ${a[2]}" >> "${LOG}" ;;
    retire-wildcard) echo "retire ${a[*]:1}" >> "${LOG}"
          grep -v "^\*	${a[1]}\$" "${FIX}" > "${FIX}.n"; mv "${FIX}.n" "${FIX}"
          echo "Retired *.${a[1]}" ;;
esac
STUB
cat > "${W}/bin/caddy-manager" <<'STUB'
#!/usr/bin/env bash
[ "${2:-}" = "--help" ] && exit 0
exit 0
STUB
chmod +x "${W}/bin/"*
export PATH="${W}/bin:${PATH}" LOG="${W}/log" FIX="${W}/fix"

# shellcheck source=../../lib/common-install-routines.sh disable=SC1091
. "${LIB}"
# shellcheck source=../../../network/services/proxy/access-list.sh disable=SC1091
. "${ACL}"
info() { :; }; debug() { :; }; warn() { echo "WARN: $*" >> "${W}/warn"; }
die() { echo "DIE: $*" >> "${W}/warn"; exit 1; }
run_caddy() { :; }
get_config_value() { echo "${2:-}"; }
normalize_module_config() { cat; }
proxy_prune_domains() { :; }
public_a_record() { return 0; }
cert_refid_for_env() { echo "REF"; }
reset() { : > "${LOG}"; : > "${FIX}"; rm -f "${W}/warn"; }

# ── the primary name ───────────────────────────────────────────────────
reset
proxy_register_dns "cloud.example.org" "TAPPaaS: nextcloud"; rc=$?
ck "a published name: rc 0"                          "${rc}" "0"
ck "…and its own record at the DMZ gateway"          "$(cat "${LOG}")" "add cloud example.org 10.6.0.1 TAPPaaS: nextcloud"

reset; printf 'cloud\texample.org\n' > "${FIX}"
UNPUB="cloud.example.org" proxy_register_dns "cloud.example.org" "TAPPaaS: nextcloud"; rc=$?
ck "an unpublished name: rc 3"                       "${rc}" "3"
ck "…and its record removed"                         "$(cat "${LOG}")" "delete cloud example.org"

reset; printf '*\texample.org\nauth\texample.org\n' > "${FIX}"
proxy_register_dns "cloud.example.org" "TAPPaaS: nextcloud" >/dev/null
ck "a leftover wildcard is retired, then the name written" "$(tr '\n' '|' < "${LOG}")" \
   "retire example.org --from-caddy --name cloud.example.org|add cloud example.org 10.6.0.1 TAPPaaS: nextcloud|"
ck "…and the wildcard row is gone"                   "$(grep -c '^\*' "${FIX}")" "0"

# ── proxyRoutes: a record each, in a wildcard environment too ──────────
reset
MODULE=demo; ZONES_FILE="${W}/zones.json"; echo '{}' > "${ZONES_FILE}"; PROXY_PORT=80
ACL_ARGS=(); CADDY_DOMAIN_ARGS=(--custom-certificate REF)
JSON='{"proxyRoutes":[{"name":"admin","port":9090},{"name":"hooks","port":8123}]}'
( proxy_add_routes "TAPPaaS: demo" example.org demo.srv.internal wildcard )
ck "each route gets its own record under dnsMode wildcard" "$(grep '^add' "${LOG}" | tr '\n' '|')" \
   "add admin example.org 10.6.0.1 TAPPaaS: demo#admin|add hooks example.org 10.6.0.1 TAPPaaS: demo#hooks|"

# ── aliases: below the environment's domain only ───────────────────────
reset
VCFG='{"tlsCertRefid":"REF"}'; ENVIRONMENT=""
JSON='{"proxyAliases":["www.example.org","example.org","cloud.example.com"]}'
( proxy_add_aliases "TAPPaaS: web" "web.example.org" "example.org" wildcard )
ck "an alias below the domain gets its own record; the bare domain and another domain none" \
   "$(grep '^add' "${LOG}" | tr '\n' '|')" "add www example.org 10.6.0.1 TAPPaaS: web@www.example.org|"

ck "no warnings" "$(cat "${W}/warn" 2>/dev/null)" ""

echo "test-proxy-inside-dns: ${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
