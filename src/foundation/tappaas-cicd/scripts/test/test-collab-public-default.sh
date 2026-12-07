#!/usr/bin/env bash
# test-collab-public-default.sh — the productivity (collaboration) stack's web
# modules are reachable from the internet by default: their route's access zones
# resolve to "internet" (no access list), which the browser and Talk clients need.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "${HERE}/../../../.." && pwd)"
ACL="${SRC}/foundation/network/services/proxy/access-list.sh"
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL: $1 (got '$2', want '$3')"; fi; }

info() { :; }; debug() { :; }; warn() { :; }; error() { :; }
BL=""; CL=""; YW=""; GN=""; : "${BL}${CL}${YW}${GN}"
# The module file's network:proxy block, flattened as the installer reads it.
normalize_module_config() { jq '. + (.config["network:proxy"] // {})'; }
# shellcheck source=../../../network/services/proxy/access-list.sh disable=SC1091
. "${ACL}"

echo '{"mgmt":{"ip":"10.0.0.0/24","state":"Manual"},"home":{"ip":"10.3.10.0/24"}}' > "${W}/zones.json"

for m in nextcloud nextcloud-hpb euro-office; do
    f="${SRC}/collaboration/${m}/${m}.json"
    ck "${m}: depends on network:proxy" "$(jq -r '[.dependsOn[] | select(. == "network:proxy")] | length' "${f}")" "1"
    ck "${m}: route open to the internet" "$(proxy_access_zones "${f}" "${W}/zones.json" | paste -sd, -)" "internet"
done

# coturn has no web route: its relay ports are opened by its own firewall rules.
ck "coturn: no web route" "$(jq -r '[.dependsOn[] | select(. == "network:proxy")] | length' "${SRC}/collaboration/coturn/coturn.json")" "0"

echo "collab public default: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
