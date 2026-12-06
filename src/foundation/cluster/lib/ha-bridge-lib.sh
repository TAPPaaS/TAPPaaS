#!/usr/bin/env bash
# ha-bridge-lib.sh — can a node carry an HA guest's network? (#836)
#
# A guest's NICs attach to Proxmox bridges by name (bridge0, bridge1: `lan`,
# `wan`, …). A node without one of them cannot start the guest: HA's failover
# there fails, and for the firewall that is the site offline. Nodes are added
# with `--no-wan`, so "every node has every bridge" is not a given.
#
#   habr_guest_bridges              the bridges the module's config declares
#                                   (get_config_value: bridge0, default lan; bridge1)
#   habr_node_bridges <node>        the bridges a node has, one per line;
#                                   rc 1 when the node does not answer
#   habr_missing <node> <bridge>... the ones the node lacks, one per line;
#                                   rc 1 when the node does not answer
#   habr_first_capable <primary> <bridge>...
#                                   the first other node with them all — and,
#                                   with HABR_STORAGE set, with the guest's
#                                   storage (replication needs the same storage
#                                   on both nodes; a one-disk node has only
#                                   local-zfs, ADR-037 D1) — or ""
#   habr_has_storage <node> <storage>  rc 0 when the node has it active
#   habr_guest_wan_macs <vmid> <node>  the MACs of the guest's NICs on `wan`, as
#                                   the node's `qm config` has them, lower case
#   habr_node_wan_macs <node>       the MACs the node's uplink accepts besides its
#                                   own (/etc/tappaas/wan-macs: a rented server's
#                                   virtual MAC for the firewall); none at home
#   habr_takes_wan_macs <node> <mac>...  rc 0 when the node lists them all
#                                   (no MACs: rc 0)
#   habr_move_leftovers <vmid> < zfs-list   what an earlier move left of the guest
#                                   on a node: its @__migration__ snapshots and a
#                                   cloud-init volume (never replicated, so stale)
#
# With HABR_WAN_MACS set (the guest's NICs on `wan`, habr_guest_wan_macs) and
# its primary node listing them, habr_first_capable takes only a node that lists
# them too: a provider's switch accepts a virtual MAC on one server only, so the
# firewall cannot run anywhere else. At home no node lists a MAC: no change.
#
# HABR_NODE_BRIDGES_CMD / HABR_NODE_STORAGE_CMD / HABR_NODE_WAN_MACS_CMD (tests)
# replace the probes: `cmd <node>` prints names (MACs). HABR_GUEST_NICS_CMD:
# `cmd <node> <vmid>` prints the guest's `qm config`.

habr_guest_bridges() {
    local b0 b1
    b0="$(get_config_value 'bridge0' 'lan')"; [[ -z "${b0}" || "${b0}" == "null" ]] && b0="lan"
    b1="$(get_config_value 'bridge1' 'NONE')"
    printf '%s\n' "${b0}"
    [[ -n "${b1}" && "${b1}" != "NONE" && "${b1}" != "null" && "${b1}" != "${b0}" ]] && printf '%s\n' "${b1}"
    return 0
}

habr_node_bridges() {
    local node="$1"
    if [[ -n "${HABR_NODE_BRIDGES_CMD:-}" ]]; then
        ${HABR_NODE_BRIDGES_CMD} "${node}"
        return
    fi
    ssh -n -o BatchMode=yes -o ConnectTimeout=10 "root@${node}.${MGMT:-mgmt}.internal" \
        "ip -br link show type bridge" 2>/dev/null | awk '{print $1}'
    return "${PIPESTATUS[0]}"
}

habr_missing() {
    local node="$1" have b; shift
    have="$(habr_node_bridges "${node}")" || return 1
    [[ -n "${have}" ]] || return 1
    for b in "$@"; do
        grep -qx -- "${b}" <<< "${have}" || printf '%s\n' "${b}"
    done
    return 0
}

habr_node_storages() {
    local node="$1"
    if [[ -n "${HABR_NODE_STORAGE_CMD:-}" ]]; then
        ${HABR_NODE_STORAGE_CMD} "${node}"
        return
    fi
    ssh -n -o BatchMode=yes -o ConnectTimeout=10 "root@${node}.${MGMT:-mgmt}.internal" \
        "pvesm status 2>/dev/null | awk 'NR > 1 && \$3 == \"active\" {print \$1}'" 2>/dev/null
}

habr_has_storage() {
    habr_node_storages "$1" | grep -qx -- "$2"
}

habr_guest_wan_macs() {
    local vmid="$1" node="$2" conf
    if [[ -n "${HABR_GUEST_NICS_CMD:-}" ]]; then
        conf="$(${HABR_GUEST_NICS_CMD} "${node}" "${vmid}")" || return 1
    else
        conf="$(ssh -n -o BatchMode=yes -o ConnectTimeout=10 "root@${node}.${MGMT:-mgmt}.internal" \
            "qm config ${vmid}" 2>/dev/null)" || return 1
    fi
    awk '/^net[0-9]+:/ && /bridge=wan(,|$)/ {
            if (match($0, /([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}/)) print tolower(substr($0, RSTART, RLENGTH))
         }' <<< "${conf}"
}

habr_node_wan_macs() {
    local node="$1"
    if [[ -n "${HABR_NODE_WAN_MACS_CMD:-}" ]]; then
        ${HABR_NODE_WAN_MACS_CMD} "${node}" | tr 'A-F' 'a-f'
        return 0
    fi
    ssh -n -o BatchMode=yes -o ConnectTimeout=10 "root@${node}.${MGMT:-mgmt}.internal" \
        "cat /etc/tappaas/wan-macs 2>/dev/null" 2>/dev/null | tr 'A-F' 'a-f' | awk 'NF {print $1}'
    return 0
}

habr_takes_wan_macs() {
    local node="$1" have m; shift
    [[ $# -gt 0 ]] || return 0
    have="$(habr_node_wan_macs "${node}")"
    for m in "$@"; do
        grep -qxi -- "${m}" <<< "${have}" || return 1
    done
    return 0
}

habr_first_capable() {
    local primary="$1" n miss pinned=0; shift
    local -a macs=()
    read -r -a macs <<< "${HABR_WAN_MACS:-}"
    if [[ ${#macs[@]} -gt 0 ]] && habr_takes_wan_macs "${primary}" "${macs[@]}"; then pinned=1; fi
    for n in $(get_all_node_hostnames); do
        [[ "${n}" == "${primary}" ]] && continue
        miss="$(habr_missing "${n}" "$@")" || continue
        [[ -z "${miss}" ]] || continue
        if [[ ${pinned} -eq 1 ]] && ! habr_takes_wan_macs "${n}" "${macs[@]}"; then continue; fi
        if [[ -n "${HABR_STORAGE:-}" ]] && ! habr_has_storage "${n}" "${HABR_STORAGE}"; then continue; fi
        printf '%s' "${n}"; return 0
    done
    return 0
}

# A move to a node that still holds a dataset of the guest's own name fails in
# its first phase — the cloud-init volume is sent whole and cannot be renamed, a
# leftover @__migration__ snapshot is refused — and the CRM retries it every
# few seconds. Pure: `zfs list -H -t all -o name` of the node in, those names out.
habr_move_leftovers() {
    local vmid="$1"
    [[ "${vmid}" =~ ^[0-9]+$ ]] || return 0
    awk -v id="${vmid}" '
        $1 ~ ("/vm-" id "-[^/@]*@__migration__$") { print; next }
        $1 ~ ("/vm-" id "-cloudinit$") { print }'
}
