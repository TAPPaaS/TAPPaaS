#!/usr/bin/env bash
#
# test-bootstrap-join.sh — unit test for bootstrap-tappaas.sh's join_plan and
# net_fetch_cmd: a second rented server's name and vSwitch addresses, and the
# network scripts fetched on both servers. Lifted out of the script.
#
# Usage: ./test-bootstrap-join.sh   (exit 0 = all passed)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${SCRIPT_DIR}/../bootstrap-tappaas.sh"
PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

for f in is_ipv4 join_plan net_fetch_cmd; do
  FN="$(sed -n "/^${f}() {/,/^}/p" "${SRC}")"
  [[ "${FN}" == *"${f}() {"* && "${FN}" == *"}"* ]] || FN="$(grep -m1 "^${f}() {" "${SRC}")"
  [[ -n "${FN}" ]] || { echo "FAIL: ${f} not found in ${SRC}"; exit 1; }
  eval "${FN}"
done
eval "$(grep -m1 '^NET_FILES=' "${SRC}")"

plan() { NODE_NAME="$1" VS_VLAN="${2:-4000}" VS_NET="${3:-172.31.1.0/24}" VS_ROUTE="${4:-}" QDEVICE="${5:-}"; join_plan 2>/dev/null; }
plan ""; ck "default: tappaas2" "tappaas2 tappaas2.mgmt.internal" "${NODE_NAME} ${FQDN}"
ck "default: the first server .11, the new one .12" "172.31.1.11 172.31.1.12 24" "${JOIN_VS} ${NEW_VS} ${VS_PREFIX}"
plan tappaas3; ck "a third server: .13" "172.31.1.13" "${NEW_VS}"
plan tappaas2 4001 192.168.100.0/24; ck "another range and VLAN" "192.168.100.11 192.168.100.12" "${JOIN_VS} ${NEW_VS}"
plan tappaas1; ck "tappaas1 is the first server: refused" 1 "$?"
plan node2; ck "not tappaasN: refused" 1 "$?"
plan tappaas2 100; ck "a VLAN outside 4000-4091: refused" 1 "$?"
plan tappaas2 4000 10.10.0.0/24; ck "a range inside 10/8: refused" 1 "$?"
plan tappaas2 4000 172.31.1.5/24; ck "a range not ending in .0: refused" 1 "$?"
plan tappaas2 4000 172.31.1.0/28; ck "a prefix past /24: refused" 1 "$?"
plan tappaas2 4000 172.31.1.0/24 172.31.0.0/16; ck "a Cloud Network route" 0 "$?"
plan tappaas2 4000 172.31.1.0/24 nonsense; ck "a route that is no network: refused" 1 "$?"
plan tappaas2 4000 172.31.1.0/24 "" 1.2.3; ck "a QDevice that is no address: refused" 1 "$?"

INSTALL_REPO="https://example.org/raw/" BRANCH=main
cmd="$(net_fetch_cmd)"
ck "fetches the three network scripts" 3 "$(grep -o 'curl -fsSL' <<<"$cmd" | wc -l | tr -d ' ')"
ck "the vSwitch lib among them" 1 "$(grep -c 'src/foundation/cluster/lib/vswitch-lib.sh' <<<"$cmd")"
ck "replaced only when fetched whole" 3 "$(grep -o '\.new && mv' <<<"$cmd" | wc -l | tr -d ' ')"

echo "Results: ${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
