#!/usr/bin/env bash
# test-cluster-vm-resolve-once.sh — cluster:vm's update resolves the module once
# and hands the result to auto-grow, instead of starting three manager
# processes per guest. Structural: both scripts hard-code /home/tappaas/config.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VM="${HERE}/../../../cluster/services/vm"
pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"; else fail=$((fail+1)); echo "  FAIL: $1 (want '$2', got '$3')"; fi; }

code() { grep -v '^[[:space:]]*#' "$1"; }
ck "update-service resolves the module once" "1" "$(code "${VM}/update-service.sh" | grep -c 'module-manager module resolve')"
ck "zone0 comes from that result" "yes" "$(code "${VM}/update-service.sh" | grep -q 'ZONE0=.*RESOLVED' && echo yes || echo no)"
ck "rebootOk comes from that result" "yes" "$(code "${VM}/update-service.sh" | grep -q 'REBOOT_OK=.*RESOLVED' && echo yes || echo no)"
ck "auto-grow is handed the result" "yes" "$(code "${VM}/update-service.sh" | grep -q 'TAPPAAS_RESOLVED_JSON="${RESOLVED}" "${SCRIPT_DIR}/auto-grow.sh"' && echo yes || echo no)"
ck "auto-grow uses it before resolving itself" "yes" \
   "$(code "${VM}/auto-grow.sh" | grep -A1 'resolved="${TAPPAAS_RESOLVED_JSON:-}"' | grep -q 'module-manager module resolve' && echo yes || echo no)"

# An empty or failed resolve still gives the old defaults.
RESOLVED=""
ck "no result → zone0 mgmt" "mgmt" "$(jq -r '(.fields.zone0.value) // "mgmt"' <<<"${RESOLVED:-null}" 2>/dev/null || echo mgmt)"
ck "no result → rebootOk false" "false" "$(jq -r '(.fields.rebootOk.value) // "false"' <<<"${RESOLVED:-null}" 2>/dev/null || echo false)"
RESOLVED='{"fields":{"zone0":{"value":"srv"},"rebootOk":{"value":true}}}'
ck "result → its zone0" "srv" "$(jq -r '(.fields.zone0.value) // "mgmt"' <<<"${RESOLVED:-null}")"
ck "result → its rebootOk" "true" "$(jq -r '(.fields.rebootOk.value) // "false"' <<<"${RESOLVED:-null}")"

echo "── ${pass} passed, ${fail} failed ──"
(( fail == 0 ))
