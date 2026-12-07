#!/usr/bin/env bash
#
# TAPPaaS Cluster HA Service - Update (drift reconciler)
#
# Reconciles a module's live Proxmox HA configuration with its desired state.
# Called by update-module.sh for any module that dependsOn cluster:ha, and the
# sibling of the cluster:vm reconciler (issue #192). Resolves issue #193.
#
# Desired state : /home/tappaas/config/<module>.json
#                   node               -> HA primary node (priority 2)
#                   HANode             -> HA failover node (priority 1)
#                   replicationSchedule-> ZFS replication interval (default */15)
#                   storage            -> pool that must exist on the failover node
# Current state : live cluster HA config on the VM's actual node
#                   /cluster/ha/resources    (membership + state)
#                   /cluster/ha/rules        (node-affinity nodes/priorities)
#                   /cluster/replication     (job target + schedule)
#
# Detected and reconciled:
#   ha resource absent / not 'started'        -> ha-manager add/set
#   node-affinity rule missing or nodes drift -> ha-manager rules add/set
#       (covers "primary node moved" and "HA node moved" in config)
#   replication target drift (HANode moved)   -> delete + recreate job
#   replication schedule drift                -> pvesr update
#   replication job missing                   -> create job
#   placement drift (VM not on primary)       -> ha-manager crm-command migrate
#       (the HA-aware equivalent of the node move that cluster:vm defers here)
#       a move that is not live-safe (without --allow-disruption), or that
#       leftovers of an earlier move on the primary would fail, is deferred:
#       until the guest is on its primary, failback is off and the rule does
#       not prefer the primary, so the CRM does not make that move either
#
# Skipped gracefully:
#   single-node cluster / no distinct HANode  -> nothing to do
#   placement migrate when primary is offline -> reported, not forced
#
# Apply order is load-bearing: HA membership/rule, then placement, then
# replication. `pvesr create-local-job` is LOCAL — it takes its source from
# whichever node the guest is on at that moment — and Proxmox rejects a job
# whose source and target are the same node. A guest that has drifted onto its
# own failover node is exactly that case, so the migrate that resolves it has
# to run first. See the Apply section.
#
# Usage: update-service.sh [--check] <module-name>
#   --check   Report drift without applying (also via TAPPAAS_CHECK=1)
#
# Exit codes:
#   0  In sync, or all detected drift applied successfully
#   1  Drift detected but could not be safely applied (fatal)
#

# Remote ha-manager/pvesh/pvesr commands intentionally embed locally-computed
# values (VMID, nodes, schedule) that expand client-side before the ssh send.
# shellcheck disable=SC2029
set -euo pipefail

readonly CONFIG_DIR="/home/tappaas/config"
readonly MGMT="mgmt"

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/ha-cpu-lib.sh disable=SC1091
. "${SCRIPT_DIR}/../../lib/ha-cpu-lib.sh"
# shellcheck source=../../lib/ha-bridge-lib.sh disable=SC1091
. "${SCRIPT_DIR}/../../lib/ha-bridge-lib.sh"

SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new
          -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes)

# Bound on the wait for an HA migrate to actually land. Generous on purpose: a
# guest on local ZFS whose replication job is missing — the case that makes the
# migrate necessary in the first place — moves its whole disk, so minutes are
# normal rather than a symptom. Overridable for tests and for very large guests.
MIGRATE_TIMEOUT="${TAPPAAS_MIGRATE_TIMEOUT:-1800}"
MIGRATE_POLL="${TAPPAAS_MIGRATE_POLL:-5}"

# ── Arguments ────────────────────────────────────────────────────────

CHECK_MODE="${TAPPAAS_CHECK:-0}"
ALLOW_DISRUPTION="${TAPPAAS_ALLOW_DISRUPTION:-0}"
MODULE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --check)   CHECK_MODE=1 ;;
        # ADR-020 D8: --force is DISRUPTION AUTHORIZATION, forwarded verbatim to
        # every provider by `module-manager reconcile --force` so the decision is
        # made once. HA registration reboots nothing, so this service accepts it
        # and does nothing with it — but it MUST accept it: the catch-all below
        # used to swallow it as the module name, so `update-service.sh <mod>
        # --force` set MODULE=--force and died on config/--force.json, failing
        # every module that dependsOn cluster:ha.
        --force)   ;;
        # The other lever: authorization to stop and start the guest, needed to
        # move one live-unsafe guest (haCpu, #827). Also TAPPAAS_ALLOW_DISRUPTION.
        --allow-disruption) ALLOW_DISRUPTION=1 ;;
        -h|--help) echo "Usage: $0 [--check] [--force] <module-name>"; exit 0 ;;
        # Never let an unknown flag become the module name again. A loud refusal
        # is recoverable; a silently misparsed positional is what cost a sweep.
        -*)        echo "update-service.sh: unknown option '$1'" >&2; exit 1 ;;
        *)         MODULE="$1" ;;
    esac
    shift
done

if [[ -z "${MODULE}" ]]; then
    echo "Usage: $0 [--check] <module-name>"
    exit 1
fi

check_json "${CONFIG_DIR}/${MODULE}.json" || exit 1

# Load the module config into $JSON for get_config_value. The library's
# source-time auto-loader keys off the script's first arg, which may be a flag
# (e.g. --check), so set it explicitly now that the module name is known.
# Normalize Pattern-A configs (nested under .config."<module>:<service>") to flat form.
JSON="$(normalize_module_config < "${CONFIG_DIR}/${MODULE}.json")"

# get_config_value exits when a required (empty-default) key is missing, so all
# optional reads pass an explicit default.
cfg() { get_config_value "$1" "$2"; }

# ── Desired state (from module.json + configuration.json) ────────────

VMID="$(get_config_value 'vmid')"

DESIRED_PRIMARY="$(cfg 'node' "$(get_node_hostname 0)")"
[[ "${DESIRED_PRIMARY}" == "null" || -z "${DESIRED_PRIMARY}" ]] && DESIRED_PRIMARY="$(get_node_hostname 0)"

# The failover node must carry the guest's network: every bridge its NICs use
# (#836). A declared HANode without one is refused; without a declared one, the
# first node that has them all is chosen.
mapfile -t GUEST_BRIDGES < <(habr_guest_bridges)
# The failover node must also have the guest's storage: replication writes to
# the same storage name there (a one-disk node has only local-zfs, ADR-037 D1).
HABR_STORAGE="$(cfg 'storage' 'tanka1')"
# A NIC on `wan` with a MAC its primary node's uplink alone accepts (a rented
# server's virtual MAC) pins the guest: only a node that takes it too may run it.
HABR_WAN_MACS=""
if printf '%s\n' "${GUEST_BRIDGES[@]}" | grep -qx wan; then
    HABR_WAN_MACS="$(habr_guest_wan_macs "${VMID}" "${DESIRED_PRIMARY}" 2>/dev/null | paste -sd' ' -)" || HABR_WAN_MACS=""
    read -r -a _wmacs <<< "${HABR_WAN_MACS}"
    if [[ ${#_wmacs[@]} -eq 0 ]] || ! habr_takes_wan_macs "${DESIRED_PRIMARY}" "${_wmacs[@]}"; then HABR_WAN_MACS=""; fi
fi
export HABR_WAN_MACS
HANODE="$(cfg 'HANode' '')"
[[ "${HANODE}" == "null" ]] && HANODE=""
# shellcheck disable=SC2086  # the MACs, one word each
if [[ -n "${HANODE}" && -n "${HABR_WAN_MACS}" ]] && ! habr_takes_wan_macs "${HANODE}" ${HABR_WAN_MACS}; then
    error "  ${MODULE}: HANode ${HANODE} does not take the WAN MAC ${HABR_WAN_MACS} — the provider accepts it on ${DESIRED_PRIMARY} only"
    error "    remove the HANode: module-manager module modify ${MODULE} --set HANode="
    exit 1
fi
if [[ -n "${HANODE}" ]]; then
    if _missing="$(habr_missing "${HANODE}" "${GUEST_BRIDGES[@]}")"; then
        if [[ -n "${_missing}" ]]; then
            error "  ${MODULE}: HANode ${HANODE} has no bridge $(paste -sd, - <<< "${_missing}") — a failover there could not start the guest"
            error "    choose a node that has $(printf '%s ' "${GUEST_BRIDGES[@]}")— module-manager module modify ${MODULE} --set HANode=<node>"
            exit 1
        fi
    else
        warn "  ${HANODE} did not answer — its bridges are not checked"
    fi
else
    HANODE="$(habr_first_capable "${DESIRED_PRIMARY}" "${GUEST_BRIDGES[@]}")"
    if [[ -z "${HANODE}" && -n "${HABR_WAN_MACS}" ]]; then
        info "  ${MODULE}: its WAN MAC is accepted on ${DESIRED_PRIMARY} only — no other node can run it; not made HA"
        exit 0
    fi
    if [[ -z "${HANODE}" ]]; then
        HANODE="$(get_default_ha_node "${DESIRED_PRIMARY}")"
        if [[ -n "${HANODE}" ]] && _missing="$(habr_missing "${HANODE}" "${GUEST_BRIDGES[@]}")" && [[ -n "${_missing}" ]]; then
            warn "  ${MODULE}: no other node has bridge(s) $(printf '%s ' "${GUEST_BRIDGES[@]}")— nowhere to fail over to; not made HA"
            exit 0
        fi
        if [[ -n "${HANODE}" ]] && habr_node_storages "${HANODE}" >/dev/null 2>&1 && ! habr_has_storage "${HANODE}" "${HABR_STORAGE}"; then
            warn "  ${MODULE}: no other node has storage ${HABR_STORAGE} — replication has nowhere to go; not made HA"
            exit 0
        fi
    fi
fi
if [[ -n "${HANODE}" ]] && habr_node_storages "${HANODE}" >/dev/null 2>&1 && ! habr_has_storage "${HANODE}" "${HABR_STORAGE}"; then
    warn "  ${MODULE}: HANode ${HANODE} has no storage ${HABR_STORAGE} — replication to it fails (a one-disk node has local-zfs only)"
fi

REPL_SCHEDULE="$(cfg 'replicationSchedule' '*/15')"
STORAGE="$(cfg 'storage' 'tanka1')"

readonly HA_RULE_NAME="ha-${MODULE}"

# ── The CPU model the guest runs (haCpu, #827) ───────────────────────
# common: the richest x86-64 level primary and failover node both offer, so
# every move between them is live-safe — unless their vendors differ, when the
# guest moves as for host. host: the node's own CPU, and moves between unlike
# CPUs stop and start the guest instead (failback off).
HACPU="$(cfg 'haCpu' 'common')"
[[ "${HACPU}" == "host" || "${HACPU}" == "common" ]] || die "haCpu '${HACPU}': use common or host"
DECLARED_CPU="$(cfg 'cputype' 'host')"
VMNAME="$(cfg 'vmname' "${MODULE}")"
CPU_INVENTORY="${TAPPAAS_CPU_INVENTORY:-${CONFIG_DIR}/cluster-cpu.json}"
DESIRED_CPU="${DECLARED_CPU}"
DESIRED_FAILBACK=1
if [[ "${HACPU}" == "host" ]]; then
    DESIRED_CPU="host"
    DESIRED_FAILBACK=0
elif [[ -n "${HANODE}" && "${HANODE}" != "${DESIRED_PRIMARY}" ]]; then
    inv="$(cat "${CPU_INVENTORY}" 2>/dev/null || true)"
    common_lvl=""
    [[ -n "${inv}" ]] && common_lvl="$(hacpu_common "${inv}" "${DESIRED_PRIMARY}" "${HANODE}")"
    if [[ -z "${common_lvl}" ]]; then
        warn "  haCpu common: no CPU inventory for ${DESIRED_PRIMARY} + ${HANODE} — cputype left at ${DECLARED_CPU}"
        warn "    run: proxmox-controller cpu-inventory --apply"
    elif hacpu_alike "${inv}" "${DESIRED_PRIMARY}" "${HANODE}"; then
        # Moves are live-safe both ways (same CPU features): what the two share
        # is the whole CPU, so nothing is given up.
        DESIRED_CPU="host"
    else
        DESIRED_CPU="${common_lvl}"
        # Another vendor: the guest runs the common level wherever it starts,
        # but it can never move live — a Linux guest patches itself for the
        # vendor it booted on. As for haCpu host: failback off, and a node
        # reboot moves it by stop and start.
        if ! hacpu_same_vendor "${inv}" "${DESIRED_PRIMARY}" "${HANODE}"; then
            DESIRED_FAILBACK=0
            debug "  ${MODULE}: ${DESIRED_PRIMARY} and ${HANODE} have CPUs of different vendors — moves stop and start the guest (failback off)"
        fi
        primary_lvl="$(hacpu_level "${inv}" "${DESIRED_PRIMARY}")"
        if [[ "$(hacpu_rank "${inv}" "${common_lvl}")" -lt "$(hacpu_rank "${inv}" "${primary_lvl}")" ]]; then
            better="$(hacpu_matching "${inv}" "${primary_lvl}" "${DESIRED_PRIMARY}" "${HANODE}")"
            warn "  ${MODULE}: HA pair ${DESIRED_PRIMARY} (${primary_lvl}) + ${HANODE} ($(hacpu_level "${inv}" "${HANODE}")) runs it at ${common_lvl} — ${DESIRED_PRIMARY}'s extra instructions go unused"
            if [[ -n "${better}" ]]; then
                warn "    to keep ${primary_lvl}: HANode ${better// / or }, or haCpu: host (moves then stop and start the guest)"
            else
                warn "    to keep ${primary_lvl}: haCpu: host (moves then stop and start the guest); no other node offers it"
            fi
        fi
    fi
fi

debug "${BOLD}cluster:ha update-service: reconciling ${BL}${MODULE}${CL} (VMID ${VMID})"
[[ "${CHECK_MODE}" == "1" ]] && warn "  CHECK MODE — drift will be reported, not applied"

# In --check mode the drift verdict IS the output (reporting is the whole
# point of check mode), so emit it at info level; in apply mode keep it at
# debug so the normal update-tappaas console stays compact.
report_verdict() { if [[ "${CHECK_MODE}" == "1" ]]; then info "$@"; else debug "$@"; fi; }

# ── Single-node / no-failover guard ──────────────────────────────────

if [[ -z "${HANODE}" ]]; then
    warn "  single-node cluster — HA not applicable, skipping (no failover node)"
    exit 0
fi
if [[ "${HANODE}" == "${DESIRED_PRIMARY}" ]]; then
    error "  HANode (${HANODE}) equals primary node (${DESIRED_PRIMARY}) — HA requires two distinct nodes"
    exit 1
fi

debug "  Desired: primary=${BL}${DESIRED_PRIMARY}${CL}, failover=${BL}${HANODE}${CL}, schedule=${REPL_SCHEDULE}"

# ── Locate the VM's actual node + status (cluster-wide) ──────────────

# Where is VM ${VMID} right now, per one node's view of the cluster? Echoes
# "<node> <status>", empty when that node could not answer. One reader, because
# the answer is needed twice: to find the guest, and again after a migrate to
# confirm it landed — and those two must not be allowed to disagree.
# Args: <node_fqdn>
vm_placement() {
    ssh "${SSH_OPTS[@]}" "root@$1" \
        "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
        | jq -r --argjson id "${VMID}" \
            '.[] | select(.vmid == $id and .type == "qemu") | "\(.node) \(.status)"' 2>/dev/null || true
}

actual_node=""
vm_status=""
# shellcheck disable=SC2046  # word-splitting of hostnames is intended
for cand in "${DESIRED_PRIMARY}" $(get_all_node_hostnames); do
    row=$(vm_placement "${cand}.${MGMT}.internal")
    if [[ -n "${row}" ]]; then
        actual_node="${row%% *}"
        vm_status="${row##* }"
        break
    fi
done

[[ -z "${actual_node}" ]] && die "VM ${VMID} (${MODULE}) not found on the cluster — is it installed?"
NODE_FQDN="${actual_node}.${MGMT}.internal"
debug "  VM ${VMID} is on node ${BL}${actual_node}${CL} (status: ${vm_status})"

# ── Read live HA / replication state ─────────────────────────────────

live_ha_row="$(ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
    "pvesh get /cluster/ha/resources --output-format json" 2>/dev/null \
    | jq -r --arg sid "vm:${VMID}" '.[] | select(.sid == $sid) | "\(.state // "") \(.failback // 1)"' 2>/dev/null)" || true
live_ha_state="${live_ha_row%% *}"
live_failback="${live_ha_row##* }"

live_rule_row="$(ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
    "pvesh get /cluster/ha/rules --output-format json" 2>/dev/null \
    | jq -r --arg res "vm:${VMID}" '.[] | select(.resources == $res) | select(.nodes) | "\(.nodes) \(.strict // 0)"' 2>/dev/null \
    | head -1)" || true
live_rule_nodes="${live_rule_row%% *}"
live_rule_strict="${live_rule_row##* }"

repl_line="$(ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
    "pvesh get /cluster/replication --output-format json" 2>/dev/null \
    | jq -r --argjson id "${VMID}" \
        '.[] | select(.guest == $id) | "\(.id)\t\(.target)\t\(.schedule)"' 2>/dev/null | head -1)" || true
live_repl_id="${repl_line%%$'\t'*}"
live_repl_rest="${repl_line#*$'\t'}"
live_repl_target="${live_repl_rest%%$'\t'*}"
live_repl_sched="${live_repl_rest##*$'\t'}"
[[ "${live_repl_id}" == "${repl_line}" ]] && { live_repl_id=""; live_repl_target=""; live_repl_sched=""; }

# Two votes and no tie-breaker: once a guest is HA, either node stopping makes
# the other lose quorum and fence itself, the firewall with it. A guest that is
# not HA yet stays so until a QDevice (or a third node) gives the third vote;
# one already HA is left as it is.
if [[ -z "${live_ha_state}" ]]; then
    exp_votes="$(ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" "corosync-quorumtool -s" 2>/dev/null \
        | awk '/^Expected votes:/ {print $3; exit}')" || exp_votes=""
    if [[ "${exp_votes}" == "2" ]]; then
        warn "  ${MODULE}: not made HA — the cluster has two votes, so one node stopping would stop the other too. Add a third vote: qdevice.sh add <host>"
        exit 0
    fi
fi

# Desired node-affinity: primary outranks failover, and strict — the guest runs
# on its node or its HANode and nowhere else. Without strict, HA places it on any
# node when both are down: a firewall on a node without WAN, a guest on a node
# that cannot carry it. Placement beyond the pair is a later design.
readonly DESIRED_NODES="${DESIRED_PRIMARY}:2,${HANODE}:1"
readonly DESIRED_STRICT=1

# Proxmox may store the nodes list in any order; compare as a sorted set.
normalize_nodes() { tr ', ' '\n' <<< "$1" | sed '/^$/d' | sort | paste -sd',' -; }

# ── Placement, decided before anything is applied ────────────────────
#
# The resource, its failback and its rule all depend on whether the guest may
# move to its primary now. Failback on, or a rule that prefers the primary, is
# the CRM moving the guest by itself — live, whatever this script decided. So a
# move that is deferred, or that is to be a stop/start (relocate), is decided
# first, and until the guest is on its primary the CRM gets failback off and a
# rule that does not prefer the primary (none at all while the guest runs
# outside the pair: a strict rule would move it).
NEED_MOVE=0
if [[ "${actual_node}" != "${DESIRED_PRIMARY}" ]]; then
    if ssh "${SSH_OPTS[@]}" "root@${DESIRED_PRIMARY}.${MGMT}.internal" "true" &>/dev/null; then
        NEED_MOVE=1
    else
        warn "  placement drift (${actual_node}→${DESIRED_PRIMARY}) — primary offline, not migrating"
    fi
fi
MOVE_CMD="migrate"
PLACEMENT_DEFERRED=0
DEFER_REASON=""
LEFTOVERS=""
if [[ ${NEED_MOVE} -eq 1 ]]; then
    # What an earlier move left on the primary makes this one fail, and the CRM
    # retry it every few seconds. Found here, reported, never deleted silently.
    LEFTOVERS="$(ssh "${SSH_OPTS[@]}" "root@${DESIRED_PRIMARY}.${MGMT}.internal" \
        "zfs list -H -t all -o name 2>/dev/null" 2>/dev/null | habr_move_leftovers "${VMID}")" || LEFTOVERS=""
    if [[ -n "${LEFTOVERS}" ]]; then
        PLACEMENT_DEFERRED=1; DEFER_REASON=leftovers
    elif [[ "${vm_status}" == "running" ]] \
         && ! proxmox-controller live-ok "${VMNAME}" "${DESIRED_PRIMARY}" >/dev/null 2>&1; then
        # A live move only when it is live-safe (#827): the CRM's migrate does
        # not ask. Otherwise a relocate when a disruption is authorized.
        if [[ "${ALLOW_DISRUPTION}" == "1" ]]; then
            MOVE_CMD="relocate"
        else
            PLACEMENT_DEFERRED=1; DEFER_REASON=unsafe
        fi
    fi
fi
HOLD_MOVE=0
[[ ${PLACEMENT_DEFERRED} -eq 1 || "${MOVE_CMD}" == "relocate" ]] && HOLD_MOVE=1
APPLY_FAILBACK="${DESIRED_FAILBACK}"
APPLY_NODES="${DESIRED_NODES}"
APPLY_RULE=1
if [[ ${HOLD_MOVE} -eq 1 ]]; then
    APPLY_FAILBACK=0
    if [[ "${actual_node}" == "${HANODE}" ]]; then
        APPLY_NODES="${DESIRED_PRIMARY}:1,${HANODE}:1"
    else
        APPLY_RULE=0
    fi
fi

# ── Drift accumulation ───────────────────────────────────────────────

declare -a CHANGES=()
DO_ADD_RESOURCE=0
DO_SET_STATE=0
RULE_EXISTS=0
DO_SET_RULE=0
DO_REPL_RECREATE=0
DO_REPL_UPDATE=0
DO_MIGRATE=0
DO_SET_CPU=0
DO_SET_FAILBACK=0

# 1. HA resource membership / state
if [[ -z "${live_ha_state}" ]]; then
    CHANGES+=("ha-resource: absent→started (add vm:${VMID})")
    DO_ADD_RESOURCE=1
elif [[ "${live_ha_state}" != "started" ]]; then
    CHANGES+=("ha-state: ${live_ha_state}→started")
    DO_SET_STATE=1
fi

# 1b. failback: off for haCpu host — the CRM's failback is a live migration —
# and off while the guest waits for a move it must not make live.
if [[ -n "${live_ha_state}" && "${live_failback}" != "${APPLY_FAILBACK}" ]]; then
    if [[ "${APPLY_FAILBACK}" != "${DESIRED_FAILBACK}" ]]; then
        CHANGES+=("ha-failback: ${live_failback}→${APPLY_FAILBACK} (until the guest is on ${DESIRED_PRIMARY})")
    else
        CHANGES+=("ha-failback: ${live_failback}→${DESIRED_FAILBACK} (haCpu ${HACPU})")
    fi
    DO_SET_FAILBACK=1
fi

# 1c. the CPU model (haCpu): a declared field of cluster:vm, which applies it
if [[ "${DESIRED_CPU}" != "${DECLARED_CPU}" ]]; then
    CHANGES+=("cputype: ${DECLARED_CPU}→${DESIRED_CPU} (haCpu ${HACPU}; takes effect when the guest restarts)")
    DO_SET_CPU=1
fi

# 2. node-affinity rule (covers primary-moved and HANode-moved in config).
# While the guest waits for its move, a rule as wanted later is left alone too:
# with failback off it does not move the guest.
[[ -n "${live_rule_nodes}" ]] && RULE_EXISTS=1
if [[ ${APPLY_RULE} -eq 0 ]]; then
    debug "  the HA rule waits for the move to ${DESIRED_PRIMARY}: ${actual_node} is outside the pair"
elif [[ -z "${live_rule_nodes}" ]]; then
    CHANGES+=("ha-rule '${HA_RULE_NAME}': missing→${APPLY_NODES}")
    DO_SET_RULE=1
else
    if [[ "$(normalize_nodes "${live_rule_nodes}")" != "$(normalize_nodes "${APPLY_NODES}")" \
          && "$(normalize_nodes "${live_rule_nodes}")" != "$(normalize_nodes "${DESIRED_NODES}")" ]]; then
        CHANGES+=("ha-rule nodes: ${live_rule_nodes}→${APPLY_NODES}")
        DO_SET_RULE=1
    elif [[ ${HOLD_MOVE} -eq 0 && "$(normalize_nodes "${live_rule_nodes}")" != "$(normalize_nodes "${DESIRED_NODES}")" ]]; then
        CHANGES+=("ha-rule nodes: ${live_rule_nodes}→${DESIRED_NODES}")
        DO_SET_RULE=1
    fi
    if [[ "${live_rule_strict}" != "${DESIRED_STRICT}" ]]; then
        CHANGES+=("ha-rule strict: ${live_rule_strict:-0}→${DESIRED_STRICT} (only ${DESIRED_PRIMARY} and ${HANODE})")
        DO_SET_RULE=1
    fi
fi

# 3. replication job (target drift = HANode moved; schedule drift; or missing)
if [[ -z "${live_repl_id}" ]]; then
    CHANGES+=("replication: missing→target ${HANODE}, schedule ${REPL_SCHEDULE}")
    DO_REPL_RECREATE=1
elif [[ "${live_repl_target}" != "${HANODE}" ]]; then
    CHANGES+=("replication target: ${live_repl_target}→${HANODE} (recreate job)")
    DO_REPL_RECREATE=1
elif [[ "${live_repl_sched}" != "${REPL_SCHEDULE}" ]]; then
    CHANGES+=("replication schedule: ${live_repl_sched}→${REPL_SCHEDULE}")
    DO_REPL_UPDATE=1
fi

# 4. placement drift (VM running off its desired primary; decided above)
if [[ ${NEED_MOVE} -eq 1 ]]; then
    CHANGES+=("placement: ${actual_node}→${DESIRED_PRIMARY} (ha-manager ${MOVE_CMD})")
    DO_MIGRATE=1
fi

# ── Report ───────────────────────────────────────────────────────────

if [[ ${#CHANGES[@]} -eq 0 ]]; then
    report_verdict "  ${GN}✓${CL} HA config is in sync with config — no changes needed"
    exit 0
fi

report_verdict "  Detected drift:"
for c in "${CHANGES[@]}"; do report_verdict "    • ${c}"; done

if [[ "${CHECK_MODE}" == "1" ]]; then
    debug "  CHECK MODE — no changes applied"
    exit 0
fi

# ── Pre-apply validation: failover node + storage must be usable ─────

HA_NODE_FQDN="${HANODE}.${MGMT}.internal"
if [[ ${DO_SET_RULE} -eq 1 || ${DO_REPL_RECREATE} -eq 1 ]]; then
    if ! ssh "${SSH_OPTS[@]}" "root@${HA_NODE_FQDN}" "true" &>/dev/null; then
        die "Failover node ${HANODE} is not reachable — cannot reconcile HA"
    fi
    if ! ssh "${SSH_OPTS[@]}" "root@${HA_NODE_FQDN}" "pvesm status --storage ${STORAGE}" &>/dev/null; then
        die "Storage ${STORAGE} does not exist on failover node ${HANODE}"
    fi
fi

# ── Apply ────────────────────────────────────────────────────────────
#
# Placement is reconciled BEFORE replication. `pvesr create-local-job` names
# only a target; its source is the node the guest is on when the job is
# created, and Proxmox refuses "Source and target must not be identical". A VM
# that has drifted onto its own failover node — a past failover, or a manual
# migrate — hits that every time, and the placement fix that would have
# resolved it used to sit queued behind the create that died. Migrating first
# puts the guest back on its primary, which the HANode != primary guard above
# has already proven is a different node, so the job that follows is always
# well-formed.

if [[ ${DO_ADD_RESOURCE} -eq 1 ]]; then
    debug "  Adding VM ${VMID} to HA resources (state=started)..."
    ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
        "ha-manager add vm:${VMID} --state started --failback ${APPLY_FAILBACK}" >/dev/null || die "ha-manager add failed"
fi

if [[ ${DO_SET_STATE} -eq 1 ]]; then
    debug "  Setting HA resource vm:${VMID} state=started..."
    ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
        "ha-manager set vm:${VMID} --state started" >/dev/null || die "ha-manager set failed"
fi

if [[ ${DO_SET_FAILBACK} -eq 1 ]]; then
    debug "  Setting HA resource vm:${VMID} failback=${APPLY_FAILBACK}..."
    ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
        "ha-manager set vm:${VMID} --failback ${APPLY_FAILBACK}" >/dev/null || die "ha-manager set --failback failed"
fi

# The node-affinity rule: add or set, with the nodes given.
write_rule() {
    if [[ ${RULE_EXISTS} -eq 1 ]]; then
        debug "  Updating node-affinity rule ${HA_RULE_NAME} → $1..."
        ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
            "ha-manager rules set node-affinity ${HA_RULE_NAME} --nodes $1 --strict ${DESIRED_STRICT} --resources vm:${VMID}" \
            >/dev/null || die "ha-manager rules set failed"
    else
        debug "  Creating node-affinity rule ${HA_RULE_NAME} → $1..."
        ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
            "ha-manager rules add node-affinity ${HA_RULE_NAME} --nodes $1 --strict ${DESIRED_STRICT} --resources vm:${VMID}" \
            >/dev/null || die "ha-manager rules add failed"
        RULE_EXISTS=1
    fi
}
[[ ${DO_SET_RULE} -eq 1 ]] && write_rule "${APPLY_NODES}"

if [[ ${PLACEMENT_DEFERRED} -eq 1 ]]; then
    DO_MIGRATE=0
    if [[ "${DEFER_REASON}" == "leftovers" ]]; then
        warn "DEFERRED: ${MODULE} placement ${actual_node}→${DESIRED_PRIMARY} — ${DESIRED_PRIMARY} still holds what an earlier move left of VM ${VMID}:"
        while IFS= read -r _l; do warn "    ${_l}"; done <<< "${LEFTOVERS}"
        warn "  A move there fails on them, and the CRM would retry it every few seconds. Free them on ${DESIRED_PRIMARY}, then update again:"
        warn "    cloudinit-orphans.sh --execute ${DESIRED_PRIMARY}    (a stale cloud-init volume)"
        warn "    zfs destroy <dataset>@__migration__    (a leftover migration snapshot)"
    else
        warn "DEFERRED: ${MODULE} placement ${actual_node}→${DESIRED_PRIMARY} is not live-safe — a stop/start move needs --allow-disruption"
    fi
    info "  ${MODULE} stays on ${actual_node} until then: HA failback is off, so the CRM does not move it either"
fi

if [[ ${DO_MIGRATE} -eq 1 ]]; then
    debug "  Moving VM ${VMID} ${actual_node}→${DESIRED_PRIMARY} (HA ${MOVE_CMD})..."
    ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
        "ha-manager crm-command ${MOVE_CMD} vm:${VMID} ${DESIRED_PRIMARY}" \
        >/dev/null || die "ha-manager crm-command ${MOVE_CMD} failed"

    # crm-command only QUEUES the move: it returns once the CRM has accepted the
    # request, seconds to tens of seconds before the guest actually lands (the
    # #434 race, in its placement form). The replication job below reads its
    # source from exactly that placement, so this waits for real state, bounded,
    # and fails loudly rather than racing the cluster.
    debug "  Waiting for VM ${VMID} to land on ${DESIRED_PRIMARY} (up to ${MIGRATE_TIMEOUT}s)..."
    landed=0
    waited=0
    while true; do
        row="$(vm_placement "${DESIRED_PRIMARY}.${MGMT}.internal")"
        if [[ "${row%% *}" == "${DESIRED_PRIMARY}" ]]; then landed=1; break; fi
        [[ "${waited}" -ge "${MIGRATE_TIMEOUT}" ]] && break
        sleep "${MIGRATE_POLL}"
        waited=$((waited + MIGRATE_POLL))
    done
    [[ "${landed}" -eq 1 ]] || die "VM ${VMID} did not land on ${DESIRED_PRIMARY} within ${MIGRATE_TIMEOUT}s (now on '${row%% *}') — check 'ha-manager status' on ${DESIRED_PRIMARY}"

    # The guest moved, so every remote call after this one belongs on the node
    # it moved to — the pvesr call below most of all, whose source IS this node.
    actual_node="${DESIRED_PRIMARY}"
    NODE_FQDN="${actual_node}.${MGMT}.internal"
    debug "  ${GN}✓${CL} VM ${VMID} is on ${BL}${DESIRED_PRIMARY}${CL}"

    # Placed: the failback and rule held back for the stop/start move now.
    if [[ ${HOLD_MOVE} -eq 1 ]]; then
        if [[ "${APPLY_FAILBACK}" != "${DESIRED_FAILBACK}" ]]; then
            ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
                "ha-manager set vm:${VMID} --failback ${DESIRED_FAILBACK}" >/dev/null \
                || die "ha-manager set --failback failed"
        fi
        [[ "${APPLY_RULE}" -eq 0 || "${APPLY_NODES}" != "${DESIRED_NODES}" ]] && write_rule "${DESIRED_NODES}"
    fi
fi

# Replication, from wherever the guest actually sits now. When placement drift
# could not be fixed — primary offline, so DO_MIGRATE was never set — the guest
# may still be sitting on its own failover target. Name that, instead of letting
# pvesr answer with a bare "Source and target must not be identical" that says
# nothing about which node to bring back.
if [[ ${DO_REPL_RECREATE} -eq 1 && "${actual_node}" == "${HANODE}" && ${PLACEMENT_DEFERRED} -eq 1 ]]; then
    warn "  replication to ${HANODE} waits for the deferred move back to ${DESIRED_PRIMARY}"
    DO_REPL_RECREATE=0
fi
if [[ ${DO_REPL_RECREATE} -eq 1 && "${actual_node}" == "${HANODE}" ]]; then
    die "VM ${VMID} is on its failover node ${HANODE}, so a replication job targeting ${HANODE} would have identical source and target — restore ${DESIRED_PRIMARY} (or migrate the VM back) and re-run"
fi

if [[ ${DO_REPL_RECREATE} -eq 1 ]]; then
    if [[ -n "${live_repl_id}" ]]; then
        debug "  Removing stale replication job ${live_repl_id} (target ${live_repl_target})..."
        ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
            "pvesr delete ${live_repl_id} --force 1" >/dev/null 2>&1 || true
    fi
    JOB_ID="${VMID}-0"
    debug "  Creating replication job ${JOB_ID} → ${HANODE} (schedule ${REPL_SCHEDULE})..."
    ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
        "pvesr create-local-job ${JOB_ID} ${HANODE} --schedule '${REPL_SCHEDULE}'" \
        >/dev/null || die "pvesr create-local-job failed"
elif [[ ${DO_REPL_UPDATE} -eq 1 ]]; then
    debug "  Updating replication job ${live_repl_id} schedule → ${REPL_SCHEDULE}..."
    ssh "${SSH_OPTS[@]}" "root@${NODE_FQDN}" \
        "pvesr update ${live_repl_id} --schedule '${REPL_SCHEDULE}'" \
        >/dev/null || die "pvesr update failed"
fi

# The CPU model last: it is cluster:vm's field, so cluster:vm applies it — in
# place in config, then held until the guest restarts unless a restart is
# authorized (TAPPAAS_ALLOW_DISRUPTION reaches it through the environment).
if [[ ${DO_SET_CPU} -eq 1 ]]; then
    jq_module_write "${MODULE}" '.cputype = $v' --arg v "${DESIRED_CPU}" \
        || die "could not write cputype ${DESIRED_CPU} into ${MODULE}'s config"
    info "  ${MODULE}: cputype ${DECLARED_CPU}→${DESIRED_CPU} (haCpu ${HACPU})"
    _vm_args=("${MODULE}")
    [[ "${ALLOW_DISRUPTION}" == "1" ]] && _vm_args=(--allow-disruption "${MODULE}")
    "${SCRIPT_DIR}/../vm/update-service.sh" "${_vm_args[@]}" \
        || warn "  cluster:vm could not converge cputype for ${MODULE} — the next update retries"
fi

debug "  ${GN}✓${CL} cluster:ha update-service completed"
exit 0
