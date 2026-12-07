#!/usr/bin/env bash
# shellcheck shell=bash
#
# reboot-node-lib.sh — shared per-node Proxmox reboot routine (issue #275).
#
# Sourced by both reboot-node.sh (HITL single node) and reboot-cluster.sh
# (automated multi-node orchestrator) so the controlled-reboot sequence lives in
# exactly one place:
#
#   quorum check -> HA maintenance enable -> wait for VM drain -> reboot ->
#   wait for node return -> verify kernel -> HA maintenance disable.
#
# Sourced AFTER common-install-routines.sh (needs info/warn/die + colours).
# Every function is node-parameterised (no global node state) so a caller can
# iterate over several nodes in one process.

MGMT_SUFFIX=".mgmt.internal"

# Directory holding this library, so sibling module scripts (../cloudinit-orphans.sh)
# resolve regardless of the caller's cwd.
RN_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The one `ha-manager status` parser (#434). This file grew two of its own — a
# sed for the settle check and a grep|grep|awk for the per-node list — alongside
# copies in snapshot-vm and migrate-vm that disagreed with both. Falls back to
# the repo copy on a system that has not re-run pre-update.sh since it landed.
if [[ -r /home/tappaas/bin/ha-vm-lib.sh ]]; then
    # shellcheck source=../../tappaas-cicd/lib/ha-vm-lib.sh disable=SC1091
    . /home/tappaas/bin/ha-vm-lib.sh
else
    # shellcheck source=../../tappaas-cicd/lib/ha-vm-lib.sh disable=SC1091
    . "${RN_LIB_DIR}/../../tappaas-cicd/lib/ha-vm-lib.sh"
fi

# FQDN of a node on the management network.
rn_node_fqdn() { echo "${1}${MGMT_SUFFIX}"; }

# Run a command on a node over SSH (batch mode, short connect timeout).
# -n: never read local stdin — these are command-only calls, and consuming stdin
# would steal a caller's interactive confirmation (e.g. reboot-node.sh's prompt).
rn_node_ssh() {
    local node="$1"; shift
    ssh -n -o BatchMode=yes -o ConnectTimeout=10 "root@$(rn_node_fqdn "$node")" "$@"
}

# Block until a node answers SSH again, returning non-zero after <max> seconds.
# Default max is RN_WAIT_MAX (600s in production; lowered by tests). A server
# can spend two minutes in firmware before its kernel starts; the wait polls, so
# a fast node still returns as soon as it is back.
#
# With <old-boot-id>, the node counts as back only once it reports a DIFFERENT
# boot id. A node that has been told to reboot but has not finished shutting
# down yet still answers SSH, so without this check the first probe succeeds and
# the caller declares the node back — then reads the PRE-reboot kernel and warns
# about the boot loader while the node is only just going down. Omitting the
# argument keeps the old behaviour (any SSH answer means back).
rn_wait_for_node() {
    local node="$1" max="${2:-${RN_WAIT_MAX:-600}}" old_boot_id="${3:-}" n=0 boot_id
    info "  Waiting for ${node} to return..."
    while :; do
        boot_id=$(ssh -n -o BatchMode=yes -o ConnectTimeout=5 "root@$(rn_node_fqdn "$node")" \
            "cat /proc/sys/kernel/random/boot_id" 2>/dev/null || true)
        if [[ -n "$boot_id" && "$boot_id" != "$old_boot_id" ]]; then
            return 0
        fi
        sleep 5; (( n+=5 ))
        [[ $n -lt $max ]] || return 1
    done
}

# True once <node> is a functioning CLUSTER MEMBER again, not merely reachable.
#
# rn_wait_for_node returns as soon as sshd answers with a new boot id, but sshd
# starts early in boot while pve-cluster (pmxcfs), corosync and pve-ha-lrm come
# up seconds later. `ha-manager` reads cluster state from /etc/pve, so any call
# made in that window fails with:
#
#   no such cluster node '<node>'
#
# which is precisely how tappaas1 was left in maintenance mode for 13 hours on
# 2026-08-25: the disable fired 3.4s before the node rejoined corosync, the
# failure was only warned about, and the run reported reboot=ok. Same class as
# #468 (sshd answering treated as readiness) one layer up, at node scope.
#
# The node's own LRM appearing in `ha-manager status` is the precondition for
# the very command we are about to run, so it is what we test.
rn_node_is_cluster_member() {
    local node="$1"
    rn_node_ssh "$node" "ha-manager status 2>/dev/null" 2>/dev/null \
        | grep -qE "^lrm ${node} "
}

# True while <node>'s LRM reports maintenance mode.
rn_node_in_maintenance() {
    local node="$1"
    rn_node_ssh "$node" "ha-manager status 2>/dev/null" 2>/dev/null \
        | grep -qE "^lrm ${node} \(maintenance"
}

# Block until <node> is a cluster member again. Non-zero on timeout.
rn_wait_cluster_member() {
    local node="$1" max="${2:-${RN_CLUSTER_WAIT_MAX:-300}}" n=0
    info "  Waiting for ${node} to rejoin the cluster..."
    while :; do
        rn_node_is_cluster_member "$node" && return 0
        [[ $n -lt $max ]] || return 1
        sleep 5; (( n+=5 ))
    done
}

# Clear maintenance mode and CONFIRM it actually cleared.
#
# Two failure modes are covered. The command can be rejected outright (the race
# above), and it can be accepted while the CRM has not yet applied it — the flag
# clears a cycle or two later, so a bare exit status proves nothing. Re-issue
# the command up to <tries> times, polling the flag between attempts.
rn_disable_maintenance() {
    local node="$1" tries="${2:-${RN_MAINT_DISABLE_TRIES:-3}}" i n out
    for (( i=1; i<=tries; i++ )); do
        out="$(rn_node_ssh "$node" "ha-manager crm-command node-maintenance disable ${node}" 2>&1)" || true
        [[ -n "${out}" ]] && debug "    disable attempt ${i}/${tries}: ${out}"
        for (( n=0; n<4; n++ )); do
            rn_node_in_maintenance "$node" || return 0
            sleep 5
        done
    done
    return 1
}

# Currently-running kernel on a node.
rn_running_kernel() { rn_node_ssh "$1" "uname -r" 2>/dev/null || true; }

# Newest installed kernel on a node, in `uname -r` form (e.g. 7.0.14-12-pve).
#
# Read from the installed kernel PACKAGE NAMES, not their version fields:
#   - the package prefix changed from pve-kernel-* to proxmox-kernel-*, so both
#     are matched; querying only the old prefix returned nothing and silently
#     disabled the whole reboot pass.
#   - proxmox-kernel-helper carries an unrelated version (9.2.0), so the version
#     column cannot be sorted on.
#   - the -signed suffix is stripped so the result compares directly to uname -r.
rn_latest_kernel() {
    rn_node_ssh "$1" \
        "dpkg -l 'proxmox-kernel-*' 'pve-kernel-*' 2>/dev/null | awk '/^ii/ && \$2 ~ /^(proxmox|pve)-kernel-[0-9]/ {v=\$2; sub(/^(proxmox|pve)-kernel-/, \"\", v); sub(/-signed\$/, \"\", v); print v}' | sort -V | tail -1" \
        2>/dev/null || true
}

# Return 0 when a node is running an older kernel than the newest installed one.
rn_kernel_gap() {
    local node="$1" running latest
    running=$(rn_running_kernel "$node")
    latest=$(rn_latest_kernel "$node")
    # Both values are in uname -r form, so compare them exactly.
    [[ -n "$running" && -n "$latest" && "$running" != "$latest" ]]
}

# Number of cluster nodes whose HA local resource manager is ALIVE — i.e. LRM
# state 'active' (currently managing services) OR 'idle' (up, but no HA services
# assigned to it right now). Both mean the node is online and quorate; only
# dead/stale LRMs are excluded. Used as the quorum guard: >=2 alive nodes means
# dropping one still leaves the cluster quorate.
#
# NB: counting only '(active' false-negatives a perfectly healthy cluster — a
# node with no HA services shows '(idle', so on a cluster where all guests
# happen to sit on one node the others read as "not active" and a reboot is
# wrongly refused. (Surfaced while validating #275/#308.)
rn_ha_active_count() {
    local node="$1"
    rn_node_ssh "$node" "ha-manager status 2>/dev/null" 2>/dev/null \
        | grep -cE "lrm .* \((active|idle)" || true
}

# Names of HA-managed VMs currently on a node.
#
# Restricted to `vm:` service ids, as it always has been — HA-managed containers
# (`ct:`) are not listed here, and reboot-node.sh's impact preview accounts for
# them under its separate `pct list` section.
rn_ha_vms_on_node() {
    local node="$1"
    havm_ha_services_on_node "$(rn_node_fqdn "$node")" "$node" 2>/dev/null \
        | awk '$1 ~ /^vm:/ { print $1 }' || true
}

# Free cloud-init volumes stranded on a node that has just rebooted (#146).
#
# A completed migration removes its own source copy, so the drain at the start
# of reboot_one_node leaves nothing behind. But if the node was fenced — or the
# drain aborted partway — a `vm-<id>-cloudinit` volume survives here, and it
# will abort every failback attempt with "volume already exists", leaving the
# CRM to retry every ~10s indefinitely. Sweep before leaving maintenance mode,
# while no HA service is trying to move onto this node yet.
#
# Non-fatal: a failed sweep must not abort an otherwise healthy reboot.
rn_sweep_cloudinit_orphans() {
    local node="$1"
    local sweep="${RN_LIB_DIR}/../cloudinit-orphans.sh"

    if [[ ! -x "$sweep" ]]; then
        debug "  cloudinit-orphans.sh not found — skipping stale-volume sweep"
        return 0
    fi

    info "  Sweeping stale cloud-init volumes on ${node}..."
    # --quiet keeps routine "nothing found" chatter out of the reboot log; any
    # volume actually freed is still reported by the sweep itself.
    if "$sweep" --execute --quiet "$node"; then
        info "  ${GN}✓${CL} Cloud-init sweep clean on ${node}"
    else
        # rc 1 = sweep error, rc 2 cannot occur with --execute.
        warn "  Stale cloud-init sweep on ${node} reported problems — check before relying on failback"
    fi
    return 0
}

# Block until no HA service is in a transitional state, or <max> seconds pass.
# Returns non-zero on timeout, echoing the offending services.
#
# The steady-state list and the parsing both live in ha-vm-lib now
# (HAVM_STEADY_STATES / havm_ha_unsettled); this is the retry loop around them.
rn_wait_ha_settled() {
    local node="$1" max="${2:-${RN_HA_SETTLE_MAX:-180}}" n=0 stuck
    while :; do
        stuck=$(havm_ha_unsettled "$(rn_node_fqdn "$node")" 2>/dev/null || true)
        [[ -n "$stuck" ]] || return 0
        [[ $n -lt $max ]] || { echo "$stuck"; return 1; }
        sleep 5; (( n+=5 ))
    done
}

# HA services still on <node> that a reboot would kill: every state except the
# ones with nothing running. `migrate` and `relocate` count — the guest is still
# here until the CRM moves the service's node field (2026-10-08: draining on
# `started` alone rebooted tappaas1 mid-migration and killed five live guests).
rn_ha_left_on_node() {
    local node="$1"
    havm_ha_services_on_node "$(rn_node_fqdn "$node")" "$node" 2>/dev/null \
        | awk '$1 != "" && $3 !~ /^(stopped|disabled|ignored|error)$/'
}

# Where the CRM would put <sid> when <node> drains (#827): the highest-priority
# other node of its node-affinity rule that is online, else every other online
# node. Pure. Args: <node> <sid> <rules-json> <online-nodes, space-separated>
rn_drain_targets() {
    local node="$1" sid="$2" rules="$3" online="$4"
    jq -r --arg n "${node}" --arg s "${sid}" --arg on " ${online} " '
        [ .[] | select((.type // "node-affinity") == "node-affinity")
              | select(((.resources // "") | split(",")) | index($s)) ][0] as $r
        | ($on | split(" ") | map(select(. != "" and . != $n))) as $others
        | if $r == null then $others[]
          else
            [ ($r.nodes // "") | split(",")[] | select(. != "")
              | split(":") | {node: .[0], prio: ((.[1] // "0") | tonumber)}
              | . as $e | select($e.node != $n and ($others | index($e.node) != null)) ] as $c
            | if ($c | length) == 0 then empty
              else ($c | max_by(.prio).prio) as $top | $c[] | select(.prio == $top) | .node end
          end' <<< "${rules}"
}

# ── the firewall's WAN ──────────────────────────────────────────────
# The firewall is the guest with a NIC on the wan bridge. A drain that sends it
# to a node whose wan bridge has no physical port with a link takes the internet
# down until it is back — what HA maintenance on hrossen's tappaas1 did when
# tappaas3's wan bridge had lost its port.

# Run on a node: does its wan bridge carry a physical port with a link?
# Prints "ready <port>", "noport" or "nocarrier <port>…".
rn_wan_probe_script() {
    cat <<'PROBE'
cls="${RN_SYSFS_NET:-/sys/class/net}"; ports=""; up=""
for p in "$cls"/wan/brif/*; do
    [ -e "$p" ] || continue; n="${p##*/}"; ms=""
    if [ -d "$cls/$n/bonding" ]; then ms="$(cat "$cls/$n/bonding/slaves" 2>/dev/null)"
    elif [ -e "$cls/$n/device" ]; then ms="$n"; fi
    for m in $ms; do
        ports="$ports $m"
        [ -z "$up" ] && [ "$(cat "$cls/$m/carrier" 2>/dev/null)" = 1 ] && up="$m"
    done
done
if [ -n "$up" ]; then echo "ready $up"; elif [ -z "$ports" ]; then echo noport; else echo "nocarrier$ports"; fi
PROBE
}

# The probe's answer in words: empty when the node carries the WAN, else why
# not. Pure. Args: <probe output>
rn_wan_why() {
    local a="${1:-}" ports
    case "${a}" in
        ready\ *)    echo "" ;;
        noport)      echo "its WAN bridge has no port" ;;
        nocarrier*)  ports="$(xargs <<< "${a#nocarrier}")"; echo "no cable with a link on ${ports// /, }" ;;
        *)           echo "it did not say whether it has a WAN cable" ;;
    esac
}

# Does a guest config have a NIC on the wan bridge (its current section only,
# not a snapshot's)? Pure. Args: <guest config text>
rn_on_wan() {
    sed '/^\[/,$d' <<< "${1:-}" | grep -qE '^net[0-9]+:.*bridge=wan([,[:space:]]|$)'
}

# Is anyone at a terminal to type a confirmation?
rn_can_ask() { [[ -t 0 ]] && { : </dev/tty; } 2>/dev/null; }

# Before a drain of <node> moves anything: the firewall, if it runs there, must
# land on a node that carries the WAN. Otherwise the drain stops (3, nothing
# moved), unless the operator types the confirmation at a terminal or
# RN_WAN_DOWN_OK=1 says the internet may be down. 0: go on.
rn_wan_guard() {
    local node="$1" res rules online sid vmid name t why ans
    res="$(rn_node_ssh "$node" "pvesh get /cluster/resources --output-format json" 2>/dev/null)" || return 0
    jq -e 'type == "array"' <<< "${res}" >/dev/null 2>&1 || return 0
    rules="$(rn_node_ssh "$node" "pvesh get /cluster/ha/rules --output-format json" 2>/dev/null)" || rules="[]"
    jq -e 'type == "array"' <<< "${rules}" >/dev/null 2>&1 || rules="[]"
    online="$(jq -r '[.[] | select(.type == "node" and .status == "online") | .node] | join(" ")' <<< "${res}")"
    for sid in $(rn_ha_vms_on_node "$node"); do
        vmid="${sid#*:}"
        rn_on_wan "$(rn_node_ssh "$node" "cat /etc/pve/nodes/*/qemu-server/${vmid}.conf /etc/pve/nodes/*/lxc/${vmid}.conf 2>/dev/null" 2>/dev/null)" || continue
        name="$(jq -r --argjson v "${vmid}" '[.[] | select(.vmid == $v) | .name][0] // empty' <<< "${res}")"
        name="${name:-${sid}}"
        t="$(rn_drain_targets "$node" "$sid" "$rules" "$online" | head -1)"
        [[ -n "${t}" ]] || continue
        why="$(rn_wan_why "$(rn_node_ssh "$t" "$(rn_wan_probe_script)" 2>/dev/null)")"
        if [[ -z "${why}" ]]; then
            info "  ${GN}✓${CL} ${name} (the firewall) can move to ${t}: it has a WAN cable with a link"
            continue
        fi
        warn "${name} (the firewall) would move to ${t}, but ${why}:"
        warn "  the internet will be down until ${name} is back on ${node}."
        if [[ "${RN_WAN_DOWN_OK:-0}" == 1 ]]; then
            warn "  Going on: the internet may be down (RN_WAN_DOWN_OK=1)."
            continue
        fi
        if rn_can_ask; then
            read -rp "  Type 'internet down' to drain ${node} anyway (anything else stops): " ans </dev/tty || ans=""
            [[ "${ans}" == "internet down" ]] && continue
        fi
        warn "DEFERRED: ${node} not ${RN_DRAIN_FOR:-rebooted} — nothing was moved. Give ${t} its WAN cable first"
        warn "  (site-manager node network show ${t}), or run this at a terminal and confirm."
        return 3
    done
    return 0
}

# A guest's haCpu, from its module config (named after the VM); common when
# undeclared. A `host` guest is moved by stop and start, never live (#827).
rn_ha_cpu_mode() {
    jq -r '[.. | objects | select(has("haCpu")) | .haCpu][0] // "common"' \
        "${CONFIG_DIR:-/home/tappaas/config}/$1.json" 2>/dev/null || echo common
}

# Does guest <name> move from <a> to <b> by stop and start? haCpu host always;
# any guest when the two nodes' CPUs are of different vendors: a Linux guest
# patches itself for the vendor it booted on, so no move between them is live.
# Vendors the CPU inventory does not record are not judged.
rn_moves_cold() {
    [[ "$(rn_ha_cpu_mode "$1")" == host ]] && return 0
    local inv="${RN_CPU_INVENTORY:-${CONFIG_DIR:-/home/tappaas/config}/cluster-cpu.json}"
    [[ -s "${inv}" ]] || return 1
    jq -e --arg a "$2" --arg b "$3" '
        [ .nodes[]? | select(.node == $a or .node == $b) | .vendor // "" | select(. != "") ]
        | length == 2 and (unique | length) == 2' "${inv}" >/dev/null 2>&1
}

# Running HA guests on <node> that go to their target by stop and start (haCpu
# host, or a target of another vendor), and where: "<sid> <name> <target>".
rn_host_guests() {
    local node="$1" res rules online sid vmid name status t
    res="$(rn_node_ssh "$node" "pvesh get /cluster/resources --output-format json" 2>/dev/null)" || return 1
    jq -e 'type == "array"' <<< "${res}" >/dev/null 2>&1 || return 1
    rules="$(rn_node_ssh "$node" "pvesh get /cluster/ha/rules --output-format json" 2>/dev/null)" || rules="[]"
    jq -e 'type == "array"' <<< "${rules}" >/dev/null 2>&1 || rules="[]"
    online="$(jq -r '[.[] | select(.type == "node" and .status == "online") | .node] | join(" ")' <<< "${res}")"
    for sid in $(rn_ha_vms_on_node "$node"); do
        vmid="${sid#vm:}"
        read -r name status < <(jq -r --argjson v "${vmid}" \
            '.[] | select(.type == "qemu" and .vmid == $v) | "\(.name) \(.status)"' <<< "${res}") || true
        [[ "${status:-}" == "running" ]] || continue
        t="$(rn_drain_targets "$node" "$sid" "$rules" "$online" | head -1)"
        if [[ -n "${t}" ]] && rn_moves_cold "${name}" "${node}" "${t}"; then echo "${sid} ${name} ${t}"; fi
    done
}

# "<node> <status>" of <sid>'s guest, as <via> sees the cluster; empty when
# <via> could not answer. Args: <via> <sid>
rn_guest_row() {
    rn_node_ssh "$1" "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
        | jq -r --argjson v "${2#vm:}" '.[] | select(.vmid == $v) | "\(.node) \(.status)"' 2>/dev/null || true
}

# <sid>'s HA state ("relocate", "started", ...), empty when unreadable.
rn_ha_state_of() {
    havm_ha_services "$(rn_node_fqdn "$1")" 2>/dev/null | awk -v s="$2" '$1 == s { print $3; exit }' || true
}

# Wait until <sid>'s guest row matches the extended regex <want>.
# Args: <via> <sid> <want-regex> <max-seconds>; rc 1 on timeout.
rn_wait_guest() {
    local via="$1" sid="$2" want="$3" max="$4" n=0
    while :; do
        [[ "$(rn_guest_row "$via" "$sid")" =~ ^${want}$ ]] && return 0
        [[ ${n} -ge ${max} ]] && return 1
        sleep 5; (( n+=5 ))
    done
}

# Move <sid> to <target> by stop, move, start (HA relocate) and wait until it
# runs there. Args: <any-node> <sid> <target>
# rc 0 moved; 2 refused (a strict node-affinity rule allows only its
# highest-priority available node, and the CRM says so at once or never starts
# the move); 1 failed or timed out (RN_DRAIN_MAX).
rn_relocate() {
    local via="$1" sid="$2" target="$3" waited=0 row out rc=0 started=0
    out="$(rn_node_ssh "$via" "ha-manager crm-command relocate ${sid} ${target}" 2>&1)" || rc=$?
    if grep -qiE "not allowed|cannot|refus" <<< "${out}"; then
        debug "    relocate ${sid} ${target}: ${out}"
        return 2
    fi
    [[ ${rc} -eq 0 ]] || return 1
    while :; do
        row="$(rn_guest_row "$target" "$sid")"
        [[ "${row}" == "${target} running" ]] && return 0
        # A refused relocate is accepted by crm-command and then dropped by the
        # CRM: the service never leaves `started` where it is. A real one shows
        # `relocate` within a CRM round (~10s), so a grace period tells them apart.
        if [[ ${started} -eq 0 ]]; then
            if [[ "$(rn_ha_state_of "$via" "$sid")" != started || "${row%% *}" == "${target}" ]]; then
                started=1
            elif [[ ${waited} -ge ${RN_RELOCATE_GRACE:-30} ]]; then
                return 2
            fi
        fi
        [[ ${waited} -ge ${RN_DRAIN_MAX:-600} ]] && return 1
        sleep 5; (( waited+=5 ))
    done
}

# Move guests off <node> that must not move live — by stop, move, start — and
# leave <node> in HA maintenance. Lines on stdin: "<sid> <name> <target>".
#
# A plain relocate cannot do this when the guest has a strict node-affinity rule
# (cluster:ha makes them strict): the CRM then allows only the highest-priority
# available node, which is <node> itself, and refuses the move. Two ways round:
#   - relax the rule for the move and restore it after: the guest is then off its
#     preferred node with failback on (haCpu common), so the CRM migrates it
#     straight back LIVE — the very move that is unsafe — and a crash between
#     relax and restore leaves the rule loose for good.
#   - stop the guest, put <node> in maintenance (no longer available, so the
#     rule allows the next node), relocate the stopped guest, start it there.
# The second is taken: it changes no stored config, and the drain enables
# maintenance next anyway. Whatever fails, every guest stopped here is asked to
# run again, so none is left down; the caller restores maintenance.
# rc 0 all moved and running; 1 otherwise (maintenance may be enabled).
rn_cold_move_off() {
    local node="$1" sid name target rc=0 stopped=() s
    local -a moves=()
    while read -r sid name target; do
        [[ -n "${sid}" ]] && moves+=("${sid} ${name} ${target}")
    done
    [[ ${#moves[@]} -gt 0 ]] || return 0

    for s in "${moves[@]}"; do
        read -r sid name target <<< "${s}"
        info "  Stopping ${name}..."
        stopped+=("${sid}")
        if ! rn_node_ssh "$node" "ha-manager set ${sid} --state stopped" >/dev/null 2>&1 \
            || ! rn_wait_guest "$node" "$sid" "${node} stopped" "${RN_STOP_MAX:-300}"; then
            error "${name} did not stop on ${node}"; rc=1; break
        fi
    done

    if [[ ${rc} -eq 0 ]]; then
        info "  Enabling HA maintenance mode..."
        rn_node_ssh "$node" "ha-manager crm-command node-maintenance enable ${node}" \
            || { error "Failed to enable HA maintenance mode on ${node}"; rc=1; }
    fi

    if [[ ${rc} -eq 0 ]]; then
        for s in "${moves[@]}"; do
            read -r sid name target <<< "${s}"
            info "  Moving ${name} to ${target} and starting it there..."
            # The CRM may already have moved the stopped guest off the node.
            if [[ "$(rn_guest_row "$node" "$sid")" != "${target} "* ]]; then
                rn_node_ssh "$node" "ha-manager crm-command relocate ${sid} ${target}" >/dev/null 2>&1 || true
            fi
            rn_wait_guest "$node" "$sid" "${target} [a-z]+" "${RN_DRAIN_MAX:-600}" \
                || { error "${name} did not move to ${target}"; rc=1; break; }
            rn_node_ssh "$node" "ha-manager set ${sid} --state started" >/dev/null 2>&1 || true
            rn_wait_guest "$node" "$sid" "${target} running" "${RN_DRAIN_MAX:-600}" \
                || { error "${name} did not start on ${target}"; rc=1; break; }
        done
    fi

    # Never leave a guest down: ask every stopped one to run again (a no-op for
    # those already started). After a failure it starts where HA places it.
    for sid in "${stopped[@]}"; do
        rn_node_ssh "$node" "ha-manager set ${sid} --state started" >/dev/null 2>&1 \
            || warn "  Could not start ${sid} again — run: ha-manager set ${sid} --state started"
    done
    return ${rc}
}

# Running HA guests on <node> that a drain would move LIVE to a node whose CPU
# lacks features they may be using (#827) — the CRM's maintenance drain does not
# ask, so this asks for it: `proxmox-controller live-ok`, per guest, per target.
# Prints "<sid> <name> → <target>" for each; "cannot tell" counts as unsafe.
# rc 1 when the cluster's guests cannot be read at all.
rn_live_unsafe_guests() {
    local node="$1" res rules online sid vmid name status t
    res="$(rn_node_ssh "$node" "pvesh get /cluster/resources --output-format json" 2>/dev/null)" || res=""
    jq -e 'type == "array"' <<< "${res}" >/dev/null 2>&1 || return 1
    rules="$(rn_node_ssh "$node" "pvesh get /cluster/ha/rules --output-format json" 2>/dev/null)" || rules=""
    jq -e 'type == "array"' <<< "${rules}" >/dev/null 2>&1 || rules="[]"
    online="$(jq -r '[.[] | select(.type == "node" and .status == "online") | .node] | join(" ")' <<< "${res}")"
    for sid in $(rn_ha_vms_on_node "$node"); do
        vmid="${sid#vm:}"
        read -r name status < <(jq -r --argjson v "${vmid}" \
            '.[] | select(.type == "qemu" and .vmid == $v) | "\(.name) \(.status)"' <<< "${res}") || true
        [[ "${status:-}" == "running" ]] || continue
        # haCpu host, or a first target of another vendor: relocated (stop/start)
        # before the drain, never moved live.
        [[ "$(rn_ha_cpu_mode "${name}")" == "host" ]] && continue
        t="$(rn_drain_targets "$node" "$sid" "$rules" "$online" | head -1)"
        [[ -n "${t}" ]] && rn_moves_cold "${name}" "${node}" "${t}" && continue
        for t in $(rn_drain_targets "$node" "$sid" "$rules" "$online"); do
            "${RN_LIVEOK_BIN:-proxmox-controller}" live-ok "$name" "$t" >/dev/null 2>&1 && continue
            echo "${sid} ${name} → ${t}"
        done
    done
}

# Perform a controlled reboot of a single node. Returns 0 on success, 3 when
# the node was left alone because draining it is not live-safe (#827: nothing
# moved, nothing to undo), other non-zero on any failure (caller decides whether
# to abort the run). Assumes the caller has already confirmed/authorised the
# action.
#
# Arguments: <node>
# Empty <node> of its HA guests, as a reboot does (#40 shares it with the lan
# uplink change): quorum check, the #827 live-safety guard, haCpu host guests
# relocated by stop/start, HA maintenance mode, wait for the drain. Leaves the
# node in maintenance on success; rn_undrain_node brings it back. Sets RN_MOVED
# (the relocated host guests, for rn_undrain_node). RN_DRAIN_FOR names what the
# drain is for in its refusal ("rebooted").
# Returns 0 drained, 1 failed (maintenance restored), 3 unsafe (nothing moved).
rn_drain_node() {
    local node="$1" active local_wait=0
    # Reachability.
    rn_node_ssh "$node" "true" 2>/dev/null || { error "Cannot reach ${node}"; return 1; }

    # Quorum: need >=2 active HA nodes so the cluster stays quorate and VMs can
    # migrate off this one.
    active=$(rn_ha_active_count "$node")
    if [[ "${active:-0}" -lt 2 ]]; then
        error "Quorum check failed for ${node}: only ${active:-0} alive cluster node(s) (need >=2)"
        return 1
    fi
    # Alive is not enough: two nodes are both alive, yet the one left behind
    # has half the votes. Without quorum it fences itself when it runs HA
    # guests, so nothing is moved and the node waits for a third vote.
    if ! rn_quorate_without "$node"; then
        warn "  ${node}: the cluster would lose quorum while it is away — left as it is (a third vote, a QDevice, makes it safe)"
        return 3
    fi
    info "  ${GN}✓${CL} HA quorum OK (${active} alive)"

    # The firewall must land where the WAN is, or the internet goes down.
    local wrc=0
    rn_wan_guard "$node" || wrc=$?
    [[ ${wrc} -eq 0 ]] || return "${wrc}"

    # #827: maintenance moves every HA guest LIVE, and the CRM does not check
    # that the target can run what the guest may be using. Refuse the drain —
    # before anything moves — when a guest would land on a CPU missing features.
    local unsafe=""
    if ! unsafe="$(rn_live_unsafe_guests "$node")"; then
        unsafe="(could not read the cluster's guests — not draining blind)"
    fi
    # In the update window (RN_COLD_MOVE_OK=1: automaticReboot, the scheduled
    # run) such a guest is moved the way it can be: stop, move, start — which
    # also brings up a CPU change its update saved for the next restart. Not the
    # controller's own VM: it cannot stop itself mid-run, so the node is left
    # alone before anything moves.
    local cold=""
    if [[ -n "${unsafe}" && "${RN_COLD_MOVE_OK:-0}" == 1 && "${unsafe}" != "("* ]]; then
        local _seen=" " _cs _cn _ct _arrow _cicd=""
        while read -r _cs _cn _arrow _ct; do
            [[ -n "${_cs}" && "${_seen}" != *" ${_cs} "* ]] || continue
            _seen+="${_cs} "
            if [[ -n "${RN_CICD_VMID:-}" && "${_cs}" == "vm:${RN_CICD_VMID}" ]]; then
                _cicd="${_cn} ${_ct}"; continue
            fi
            cold+="${_cs} ${_cn} ${_ct}"$'\n'
        done <<< "${unsafe}"
        if [[ -n "${_cicd}" ]]; then
            warn "DEFERRED: ${node} not ${RN_DRAIN_FOR:-rebooted} — the controller's own VM ${_cicd% *} cannot move live to ${_cicd#* },"
            warn "  and it cannot stop itself. Move it once from a node's shell (it is down for a minute):"
            warn "    ha-manager crm-command relocate vm:${RN_CICD_VMID} ${_cicd#* }"
            warn "  Nothing was moved. The next run then reboots ${node}."
            return 3
        fi
        unsafe=""
    fi
    if [[ -n "${unsafe}" ]]; then
        warn "DEFERRED: ${node} not ${RN_DRAIN_FOR:-rebooted} — draining it would move HA guests LIVE to a CPU lacking features they may use:"
        while IFS= read -r _l; do warn "    ${_l}"; done <<< "${unsafe}"
        warn "  Nothing was moved. Their cluster:ha update sets a CPU model both nodes run (haCpu: common,"
        warn "  the default) — in effect once each guest restarts — or haCpu: host moves them by stop/start."
        warn "  Until then: move them offline (module-manager migrate <module> --force), then try again"
        return 3
    fi

    # haCpu host guests (#827): off this node by stop and start, before the
    # drain could move them live; back the same way once the node is back.
    RN_MOVED=""; local _sid _name _to
    if ! RN_MOVED="$(rn_host_guests "$node")"; then
        error "Could not read ${node}'s HA guests — not draining it"
        return 1
    fi
    while read -r _sid _name _to; do
        [[ -n "${_sid}" ]] || continue
        if [[ "$(rn_ha_cpu_mode "${_name}")" == host ]]; then
            info "  ${_name} (haCpu host) goes to ${_to} by stop, move, start"
        else
            info "  ${_name} goes to ${_to} by stop, move, start (its CPU there is of another vendor)"
        fi
        cold+="${_sid} ${_name} ${_to}"$'\n'
    done <<< "${RN_MOVED}"
    while read -r _sid _name _to; do
        [[ -n "${_sid}" && "${RN_MOVED}" != *"${_sid} "* ]] || continue
        info "  ${_name} goes to ${_to} by stop, move, start (it cannot move live)"
    done <<< "${cold}"

    # The cold moves enable maintenance themselves (see rn_cold_move_off).
    if [[ -n "${cold}" ]]; then
        if ! rn_cold_move_off "$node" <<< "${cold}"; then
            error "Moving guests off ${node} by stop, move, start failed — ${node} not drained"
            info "  Disabling HA maintenance mode (nothing else done)..."
            rn_node_ssh "$node" "ha-manager crm-command node-maintenance disable ${node}" \
                || warn "  Could not disable maintenance mode on ${node} — run manually: ha-manager crm-command node-maintenance disable ${node}"
            return 1
        fi
    fi

    # HA maintenance mode → migrate managed VMs off this node.
    if [[ -z "${cold}" ]]; then
        info "  Enabling HA maintenance mode..."
        rn_node_ssh "$node" "ha-manager crm-command node-maintenance enable ${node}" \
            || { error "Failed to enable HA maintenance mode on ${node}"; return 1; }
    fi

    # Drain: wait until no live HA service is left on this node, migrating ones
    # included (rn_ha_left_on_node). A 16 GiB guest took 86s alongside four
    # others, so the budget is RN_DRAIN_MAX (600s), not the old 120s.
    while [[ -n "$(rn_ha_left_on_node "$node" || true)" ]]; do
        sleep 5; (( local_wait+=5 ))
        if [[ $local_wait -ge ${RN_DRAIN_MAX:-600} ]]; then
            error "HA migration timeout on ${node} after ${local_wait}s (raise RN_DRAIN_MAX): $(rn_ha_left_on_node "$node" | awk '{printf "%s=%s ", $1, $3}')"
            # #507: the reboot has NOT happened yet, so the VMs are still on this
            # node — restore the pre-attempt HA state rather than stranding it in
            # maintenance. Leaving it on here is how a CPU-heterogeneous cluster
            # (guests pinned to cputype host, HA unable to live-migrate) accrues a
            # stuck maintenance flag on every reboot attempt. Unlike the
            # post-reboot-unreachable path below, keeping maintenance here buys
            # nothing: the node never went down.
            info "  Disabling HA maintenance mode (drain timed out; nothing else done)..."
            rn_node_ssh "$node" "ha-manager crm-command node-maintenance disable ${node}" \
                || warn "  Could not disable maintenance mode on ${node} — run manually: ha-manager crm-command node-maintenance disable ${node}"
            return 1
        fi
    done
    info "  ${GN}✓${CL} HA VMs migrated off ${node}"
    return 0
}

# Bring a drained <node> back into HA placement: sweep stranded cloud-init
# volumes, clear maintenance (confirmed), wait for the failback to settle, and
# move the haCpu host guests in RN_MOVED back. Non-zero only when maintenance
# could not be cleared.
rn_undrain_node() {
    local node="$1" stuck _sid _name _to
    # Clear any cloud-init volume stranded here, so failback cannot wedge (#146).
    rn_sweep_cloudinit_orphans "$node"

    # Leave maintenance mode → HA migrates VMs back.
    #
    # This used to warn and continue, so a node that never left maintenance was
    # reported as a successful reboot and silently sat out of the cluster — 13
    # hours, in the case that prompted this. A node short of HA placement is a
    # failed reboot, so say so and return non-zero.
    info "  Disabling HA maintenance mode..."
    if ! rn_disable_maintenance "$node"; then
        error "Could not clear maintenance mode on ${node} — it is still excluded from HA placement."
        error "  The cluster is running one node short. Clear it with:"
        error "    ha-manager crm-command node-maintenance disable ${node}"
        return 1
    fi
    info "  ${GN}✓${CL} maintenance mode cleared"

    # Verify the failback actually converged. Without this the reboot reports
    # success while the CRM retries a failing migration forever (#146) — which
    # is exactly how a 27-hour retry loop went unnoticed.
    info "  Waiting for HA to settle..."
    if stuck=$(rn_wait_ha_settled "$node"); then
        info "  ${GN}✓${CL} HA settled — no services in transition"
    else
        warn "  HA did not settle after ${RN_HA_SETTLE_MAX:-180}s (raise RN_HA_SETTLE_MAX); still in transition:"
        while IFS= read -r _svc; do
            [[ -n "$_svc" ]] && warn "      ${_svc}"
        done <<< "${stuck}"
        warn "  Check for a stale cloud-init volume blocking migration:"
        warn "    ${RN_LIB_DIR}/../cloudinit-orphans.sh"
    fi

    # The haCpu host guests come back as they left: stop, move, start. Their
    # failback is off, so the CRM leaves them where they are.
    while read -r _sid _name _to; do
        [[ -n "${_sid}" ]] || continue
        info "  Relocating ${_name} back to ${node}..."
        local _rrc=0
        rn_relocate "$node" "$_sid" "$node" || _rrc=$?
        case ${_rrc} in
            0) ;;
            # Its rule prefers the node it is on now, so it stays there.
            2) info "  ${_name} stays on ${_to}: its HA rule does not allow ${node} while ${_to} is up" ;;
            *) warn "  ${_name} did not return to ${node} — it runs on ${_to}; move it with: ha-manager crm-command relocate ${_sid} ${node}" ;;
        esac
    done <<< "${RN_MOVED}"

    return 0
}

reboot_one_node() {
    local node="$1"
    local latest new_running old_boot_id

    info "${BOLD}Rebooting ${node}${CL}"

    latest=$(rn_latest_kernel "$node")

    local _drc=0
    rn_drain_node "$node" || _drc=$?
    [[ ${_drc} -eq 0 ]] || return "${_drc}"

    # Reboot — the SSH connection drops, which is expected. Remember the boot id
    # first, so the wait can tell a node that has really rebooted from one that
    # is merely slow to go down and still answering SSH.
    old_boot_id=$(rn_node_ssh "$node" "cat /proc/sys/kernel/random/boot_id" 2>/dev/null || true)
    info "  Issuing reboot..."
    rn_node_ssh "$node" "reboot" || true
    sleep 15
    if ! rn_wait_for_node "$node" "" "$old_boot_id"; then
        error "Node ${node} did not return within ${RN_WAIT_MAX:-600}s after its reboot (raise RN_WAIT_MAX; left in maintenance mode so HA keeps its VMs elsewhere)"
        return 1
    fi
    info "  ${GN}✓${CL} ${node} is back online"

    # "Answers SSH" is not "is a cluster member" — see rn_node_is_cluster_member.
    # Everything below this point talks to the HA stack, so gate on membership
    # rather than reachability, or the maintenance-disable races the boot.
    if ! rn_wait_cluster_member "$node"; then
        error "${node} rebooted but did not rejoin the cluster within ${RN_CLUSTER_WAIT_MAX:-300}s (raise RN_CLUSTER_WAIT_MAX)"
        error "  It is STILL IN MAINTENANCE MODE and excluded from HA placement. Investigate, then clear with:"
        error "    ha-manager crm-command node-maintenance disable ${node}"
        return 1
    fi
    info "  ${GN}✓${CL} ${node} rejoined the cluster"

    # Verify the new kernel is the one actually running.
    new_running=$(rn_running_kernel "$node")
    if [[ -z "$latest" ]]; then
        info "  ${GN}✓${CL} Running kernel: ${new_running} (no newer kernel pending)"
    elif [[ "$new_running" == "$latest" ]]; then
        info "  ${GN}✓${CL} New kernel active: ${new_running}"
    else
        warn "  ${node} running ${new_running} (expected ${latest}) — check grub default"
    fi

    rn_undrain_node "$node" || return 1

    info "  ${GN}✓${CL} ${node} reboot complete"
    return 0
}

# True when the cluster keeps quorum with <node>'s votes gone, read from
# corosync on <node> itself. Counting alive LRMs is not enough here: on a
# two-node cluster both are alive, yet the survivor of a reboot is 1 vote of 2,
# not quorate, and HA fences it (#835). A QDevice's vote counts, as it should.
rn_quorate_without() {
    local node="$1"
    rn_node_ssh "$node" "pvecm status 2>/dev/null" 2>/dev/null | awk '
        /^Total votes:/ { t = $3 }
        /^Quorum:/      { q = $2 }
        /^ *0x[0-9a-f]+ +[0-9]+ .*\(local\)/ { v = $2 }
        END { exit !(t != "" && q != "" && t - (v == "" ? 1 : v) >= q) }'
}

# A node that has just joined (site-manager node add): the first dist-upgrade
# installed a newer kernel than the installer's, and its drivers are stale until
# it boots that one. It carries no guests yet and is still in HA maintenance, so
# there is nothing to drain: reboot it as it is and leave maintenance alone —
# node add lifts it once the rest of the join is done.
# rc 0: rebooted, or no newer kernel; 2: refused (guests on it, or the cluster
# would lose quorum), nothing done; 1: rebooted but not back as a member.
reboot_new_node() {
    local node="$1" latest new_running old_boot_id guests

    if ! rn_kernel_gap "$node"; then
        info "  ${GN}✓${CL} ${node} runs its newest kernel ($(rn_running_kernel "$node")) — no reboot"
        return 0
    fi
    latest=$(rn_latest_kernel "$node")

    guests=$(rn_node_ssh "$node" "{ qm list 2>/dev/null; pct list 2>/dev/null; } | awk 'NR>1 && \$1 ~ /^[0-9]+\$/' | wc -l" || echo "?")
    if [[ "${guests}" != "0" ]]; then
        warn "  ${node} carries guests (${guests}) — not a new node's reboot; use reboot-node.sh --execute ${node}"
        return 2
    fi
    if ! rn_quorate_without "$node"; then
        warn "  the cluster would lose quorum while ${node} reboots — not rebooted (a third vote, a QDevice, makes it safe)"
        return 2
    fi

    info "  Rebooting ${node} into kernel ${latest}..."
    old_boot_id=$(rn_node_ssh "$node" "cat /proc/sys/kernel/random/boot_id" 2>/dev/null || true)
    rn_node_ssh "$node" "reboot" || true
    sleep 15
    if ! rn_wait_for_node "$node" "" "$old_boot_id"; then
        error "${node} did not return within ${RN_WAIT_MAX:-600}s after its reboot (raise RN_WAIT_MAX)"
        return 1
    fi
    if ! rn_wait_cluster_member "$node"; then
        error "${node} rebooted but did not rejoin the cluster within ${RN_CLUSTER_WAIT_MAX:-300}s"
        return 1
    fi
    new_running=$(rn_running_kernel "$node")
    if [[ "$new_running" == "$latest" ]]; then
        info "  ${GN}✓${CL} ${node} is back in the cluster on kernel ${new_running}"
    else
        warn "  ${node} is back but runs ${new_running} (expected ${latest}) — check its boot loader default"
    fi
    return 0
}
