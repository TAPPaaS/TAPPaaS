#!/usr/bin/env bash
#
# test-artifact-keeper-update-nets.sh — artifact-keeper's update reads the
# networks of the VM's own interface (the proxy's trusted hop) from `ip -j addr`:
# an entry without an address (lifetimes only) is skipped, Docker's bridges are
# left out, IPv4 and IPv6 networks both come out. A parse error must not end in
# an empty list silently: the snippet is run as update.sh has it.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UPD="${HERE}/../../../../devops/artifact-keeper/update.sh"
[[ -f "${UPD}" ]] || { echo "artifact-keeper/update.sh not found — cannot run here."; exit 77; }
command -v python3 >/dev/null 2>&1 || { echo "python3 not found — cannot run here."; exit 77; }

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

snippet="$(awk '/^trusted="\$\(vm/{f=1} f{print} /print\(" ".join\(nets\)\)/{if(f) exit}' "${UPD}")"
[[ -n "${snippet}" ]] || { echo "  FAIL: the trusted-networks snippet is not in update.sh"; exit 1; }
nets() { local IPJ="$1"; vm() { printf '%s' "${IPJ}"; }; eval "${snippet}"; printf '%s' "${trusted}"; }

ck "IPv4 and IPv6 of the VM's interface; no-address entry and Docker bridge left out" \
   "10.2.98.0/24 2a13:e747:a210:2::/64" \
   "$(nets '[{"ifname":"ens18","addr_info":[{"family":"inet","local":"10.2.98.108","prefixlen":24},{"family":"inet6","local":"2a13:e747:a210:2:ea:48ff:febf:4fdc","prefixlen":64},{"valid_life_time":0}]},{"ifname":"docker0","addr_info":[{"local":"172.17.0.1","prefixlen":16}]},{"ifname":"br-1a2b","addr_info":[{"local":"172.18.0.1","prefixlen":16}]}]')"
ck "one network listed once" "10.2.98.0/24" \
   "$(nets '[{"ifname":"ens18","addr_info":[{"local":"10.2.98.108","prefixlen":24},{"local":"10.2.98.109","prefixlen":24}]}]')"
ck "no answer from the VM: empty (update.sh then warns)" "" "$(nets '')"

echo ""
echo "artifact-keeper update networks: ${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
