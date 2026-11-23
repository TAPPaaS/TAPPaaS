#!/usr/bin/env bash
#
# test-nat-inside-name.sh — a module's natDomain resolves inside the site to the
# module's own address, so the public name of a non-HTTP service works from
# inside and outside. The record carries the module's description, moves with
# natDomain, goes when natDomain is unset or the module is deleted, and is never
# written for the name the module's reverse proxy serves.
#
# unbound-manager is stubbed; no firewall, no cluster.
# shellcheck disable=SC2034  # the globals are read by the sourced library
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${HERE}/../../lib/common-install-routines.sh"
NC="${HERE}/../../../network/services/nat/nat-common.sh"
[[ -f "${LIB}" && -f "${NC}" ]] || { echo "nat sources not found — cannot run here."; exit 77; }
command -v jq >/dev/null || { echo "jq not found — cannot run here."; exit 77; }

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$3', got '$2')"; FAIL=$((FAIL+1)); fi; }

W="$(mktemp -d "${TMPDIR:-/tmp}/natname.XXXXXX")"
trap 'rm -rf "${W}"' EXIT INT TERM
mkdir -p "${W}/bin"
# list from $FIX (host<TAB>zone<TAB>description); log add/delete/retire-wildcard.
cat > "${W}/bin/unbound-manager" <<'STUB'
#!/usr/bin/env bash
a=(); for x in "$@"; do [ "$x" = "--no-ssl-verify" ] || a+=("$x"); done
case "${a[0]}" in
    list) echo "HOST DOMAIN TYPE VALUE DESCRIPTION"
          [ -f "${FIX}" ] && while IFS=$'\t' read -r h z d; do [ -n "$h" ] && echo "$h $z A 10.6.0.9 $d"; done < "${FIX}" ;;
    add) echo "add ${a[1]} ${a[2]} ${a[3]} ${a[5]}" >> "${LOG}" ;;
    delete) echo "delete ${a[1]} ${a[2]}" >> "${LOG}" ;;
    retire-wildcard) echo "retire ${a[1]}" >> "${LOG}"
          awk -F'\t' -v d="${a[1]}" '!($1 == "*" && $2 == d)' "${FIX}" > "${FIX}.n"; mv "${FIX}.n" "${FIX}"
          echo "Retired *.${a[1]}" ;;
esac
STUB
chmod +x "${W}/bin/unbound-manager"
export PATH="${W}/bin:${PATH}" LOG="${W}/log" FIX="${W}/fix"

# shellcheck source=../../lib/common-install-routines.sh disable=SC1091
. "${LIB}"
# shellcheck source=../../../network/services/nat/nat-common.sh disable=SC1091
. "${NC}"
info() { :; }; debug() { :; }; warn() { echo "WARN: $*" >> "${W}/warn"; }
get_variant_config() { echo '{"domain":"example.org"}'; }
FIREWALL_JSON="${W}/network.json"; echo '{"firewallType":"opnsense"}' > "${FIREWALL_JSON}"
reset() { : > "${LOG}"; : > "${FIX}"; rm -f "${W}/warn"; }
log() { tr '\n' '|' < "${LOG}"; }

# ── a natDomain gets its own record at the module's address ──────────
reset
JSON='{"vmname":"mailserver","natDomain":"Mail.Example.org.","natRules":[{"externalPort":993}]}'
nat_inside_name mailserver 10.6.0.20
ck "natDomain resolves inside to the module's address" "$(log)" "add mail example.org 10.6.0.20 TAPPaaS: mailserver natDomain|"

# ── a changed natDomain moves the record ─────────────────────────────
reset; printf 'smtp\texample.org\tTAPPaaS: mailserver natDomain\n' > "${FIX}"
nat_inside_name mailserver 10.6.0.20
ck "the old name's record goes, the new one is written" "$(log)" \
   "delete smtp example.org|add mail example.org 10.6.0.20 TAPPaaS: mailserver natDomain|"

# ── unset: its record goes, another module's stays ───────────────────
reset; printf 'mail\texample.org\tTAPPaaS: mailserver natDomain\nturn\texample.org\tTAPPaaS: coturn natDomain\n' > "${FIX}"
JSON='{"vmname":"mailserver","natRules":[{"externalPort":993}]}'
nat_inside_name mailserver 10.6.0.20
ck "without natDomain only this module's record is removed" "$(log)" "delete mail example.org|"

# ── delete ───────────────────────────────────────────────────────────
reset; printf 'mail\texample.org\tTAPPaaS: mailserver natDomain\n' > "${FIX}"
nat_prune_inside_name mailserver
ck "delete removes the module's record" "$(log)" "delete mail example.org|"

# ── the reverse proxy's own name is refused ──────────────────────────
reset
JSON='{"vmname":"mail","natDomain":"mail.example.org","dependsOn":["network:proxy","network:nat"],"natRules":[{"externalPort":993}]}'
nat_inside_name mail 10.6.0.20
ck "the name the proxy serves gets no natDomain record" "$(log)" ""
ck "…and the operator is told why" "$(grep -c 'also its reverse-proxy name' "${W}/warn")" "1"

# ── a leftover wildcard is retired first ─────────────────────────────
reset; printf '*\texample.org\tTAPPaaS: wildcard\n' > "${FIX}"
JSON='{"vmname":"mailserver","natDomain":"mail.example.org","natRules":[{"externalPort":993}]}'
nat_inside_name mailserver 10.6.0.20
ck "a leftover wildcard is retired before the record is written" "$(log)" \
   "retire example.org|add mail example.org 10.6.0.20 TAPPaaS: mailserver natDomain|"

# ── no OPNsense: nothing written, the operator told ──────────────────
reset; echo '{"firewallType":"NONE"}' > "${FIREWALL_JSON}"
nat_inside_name mailserver 10.6.0.20
ck "firewallType NONE writes nothing" "$(log)" ""
ck "…and says what to do" "$(grep -c 'in your inside DNS yourself' "${W}/warn")" "1"

echo "── ${PASS} passed, ${FAIL} failed ──"
[[ "${FAIL}" -eq 0 ]]
