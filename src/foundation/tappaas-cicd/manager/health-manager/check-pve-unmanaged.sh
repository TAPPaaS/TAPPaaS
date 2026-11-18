#!/usr/bin/env bash
#
# check-pve-unmanaged.sh — a VM or container on the cluster that TAPPaaS did
# not make (ADR-050 P4: Proxmox's work against TAPPaaS's records).
#
# Every 10 minutes: the cluster's guests against the VMIDs config/ declares.
# One that no instance declares, is not a template, and has been there for 15
# minutes (an install writes its config before it clones) is logged once as
#   tappaas-pve-unmanaged: node=<node> vmid=<id> name=<name> type=<qemu|lxc> made=<how>
# which logging's HandMadeGuest rule raises on its node. `made` is the
# Proxmox task that created it (qmcreate, qmrestore, vzcreate, vzrestore, by
# whom), or "unknown" (a clone names its template, not the new guest). The
# nightly sweep also lists it, as drift; this says it within minutes, as a
# threat.
#
# Usage: check-pve-unmanaged.sh [--dry-run]
#   TAPPAAS_PVE_STATE  the state file (default /var/lib/tappaas/pve-unmanaged.json)
set -uo pipefail

DRY=0; [[ "${1:-}" == "--dry-run" ]] && DRY=1
BIN="${TAPPAAS_BIN:-/home/tappaas/bin}"
# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${BIN}/common-install-routines.sh"
# shellcheck source=../../lib/log-shipping.sh
. "${LOG_SHIPPING_LIB:-${BIN}/log-shipping.sh}"

STATE="${TAPPAAS_PVE_STATE:-/var/lib/tappaas/pve-unmanaged.json}"
GRACE="${TAPPAAS_PVE_GRACE:-900}"
PVE_SSH="${PVE_SSH:-ssh -n -o BatchMode=yes -o ConnectTimeout=8}"

# Every VMID an instance's config declares, as " 110 130 … ".
pve_declared() {
    local ids
    ids="$(jq -r 'select(type == "object") | .. | objects | .vmid? // empty' "$(_ls_config_dir)"/*.json 2>/dev/null \
        | grep -E '^[0-9]+$' | sort -u | tr '\n' ' ')"
    printf ' %s' "${ids}"
}

# The first node that answers: the cluster's guests and its recent tasks.
pve_ask() {
    local n
    for n in $(get_all_node_hostnames 2>/dev/null); do
        ${PVE_SSH} "root@${n}.mgmt.internal" "pvesh get $1 --output-format json" 2>/dev/null && return 0
    done
    return 1
}

# Pure: the guests to tell now, and the state after this run.
#   pve_compare <state> <resources> <tasks> <declared> <now epoch> → {"tell": [...], "state": {...}}
pve_compare() {
    jq -nc --argjson st "$1" --argjson res "$2" --argjson tasks "$3" --arg dec "$4" --argjson now "$5" --argjson grace "${GRACE}" '
        [$res[] | select((.template // 0) != 1) | (.vmid | tostring) as $v
         | select(($dec | contains(" " + $v + " ")) | not)
         | {vmid: $v, name: (.name // ""), node: (.node // ""), type: (.type // "")}] as $stray
        | ($stray | map({(.vmid): (($st.seen // {})[.vmid] // {first: $now, told: false})}) | add // {}) as $seen
        | {tell: [$stray[] | . as $g | select(($seen[$g.vmid].told | not) and ($now - $seen[$g.vmid].first >= $grace))
                  | . + {made: ([$tasks[] | select((.id // "" | tostring) == $g.vmid and ((.type // "") | test("^(qmcreate|qmrestore|vzcreate|vzrestore)$")))
                                | "\(.type) by \(.user // "?")"] | first // "unknown")}]}
        | ([.tell[].vmid]) as $told
        | .state = {version: 1, seen: ($seen | with_entries(.key as $k | if ($told | index($k)) != null then .value.told = true else . end))}'
}

main() {
    if [[ "$(security_monitoring)" != on ]]; then
        rm -f "${STATE}"
        return 0
    fi
    local res tasks st out
    res="$(pve_ask "/cluster/resources --type vm")" || { echo "unmanaged guests: no node answered" >&2; return 1; }
    tasks="$(pve_ask "/cluster/tasks")" || tasks='[]'
    st="$(cat "${STATE}" 2>/dev/null || echo '{}')"; jq -e 'type == "object"' <<<"${st}" >/dev/null 2>&1 || st='{}'
    out="$(pve_compare "${st}" "${res}" "${tasks}" "$(pve_declared) " "$(date +%s)")" || return 1
    jq -r '.tell[] | "tappaas-pve-unmanaged: node=\(.node) vmid=\(.vmid) name=\(.name) type=\(.type) made=\(.made | gsub(" "; "_"))"' <<<"${out}"
    [[ "${DRY}" -eq 1 ]] && return 0
    jq -c '.state' <<<"${out}" > "${STATE}.tmp" && mv -f "${STATE}.tmp" "${STATE}"
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] && main "$@"
