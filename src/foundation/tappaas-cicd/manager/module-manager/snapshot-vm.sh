#!/usr/bin/env bash
#
# TAPPaaS Cluster VM Service - Snapshot
#
# Manages VM snapshots on the Proxmox cluster for an installed module.
#
# Usage: snapshot-vm.sh <module-name> [--list | --cleanup <N> | --restore <N>]
#
# Arguments:
#   module-name   Name of the module (must have config in ~/config)
#
# Options:
#   (none)          Create a new snapshot: of the running guest, or of a
#                   cleanly shut down one when the module sets snapshotMode: shutdown
#   --list          List all snapshots on the VM
#   --cleanup <N>   Delete all tappaas-* snapshots except the newest N
#                   (snapshots made by hand are never touched), and those older
#                   than the module's snapshotMaxAgeDays (the newest stays);
#                   then the disks a storage move left behind that no snapshot
#                   holds any more
#   --restore <N>   Restore snapshot N steps back in history (1 = most recent)
#
# Examples:
#   snapshot-vm.sh vaultwarden                # Create snapshot
#   snapshot-vm.sh vaultwarden --list         # List snapshots
#   snapshot-vm.sh vaultwarden --cleanup 3    # Keep only last 3
#   snapshot-vm.sh vaultwarden --restore 1    # Restore most recent snapshot
#

set -euo pipefail

# ── Shared library ────────────────────────────────────────────────────

# shellcheck source=common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

# #533: managers run as the tappaas operator, never root — under sudo, SSH
# resolves identity from /root/.ssh and fails (ADR-018). Refuse root up front.
tappaas_require_operator

# ha-vm-lib.sh is new (#434). A system that has not re-run pre-update.sh since it
# landed has no /home/tappaas/bin symlink for it yet, so fall back to the repo
# copy next to this script rather than failing the restore that needs it.
if [[ -r /home/tappaas/bin/ha-vm-lib.sh ]]; then
    # shellcheck source=../../lib/ha-vm-lib.sh disable=SC1091
    . /home/tappaas/bin/ha-vm-lib.sh
else
    _SELF="$(readlink -f "${BASH_SOURCE[0]}")"
    # shellcheck source=../../lib/ha-vm-lib.sh disable=SC1091
    . "$(dirname "${_SELF}")/../../lib/ha-vm-lib.sh"
fi

# ── Usage ────────────────────────────────────────────────────────────

usage() {
    cat << 'EOF'
Usage: snapshot-vm.sh <module-name> [--list | --cleanup <N> | --restore <N>]

Options:
    (none)          Create a new snapshot
    --list          List all snapshots on the VM
    --cleanup <N>   Delete all tappaas-* snapshots except the newest N
                    (snapshots made by hand are never touched)
    --restore <N>   Restore snapshot N steps back in history (1 = most recent)
    -h, --help      Show this help message
EOF
}

# ── Arguments ────────────────────────────────────────────────────────

if [[ -z "${1:-}" || "$1" == "-h" || "$1" == "--help" ]]; then
    usage
    exit 0
fi

MODULE="$1"
shift

MODULE_JSON="${CONFIG_DIR}/${MODULE}.json"
readonly MGMT="mgmt"

# Restore-path timeouts (#434). The stop/start budgets cover the CRM's own
# latency — it can take tens of seconds just to observe a queued command — plus
# the guest's shutdown or boot. Each is a hard bound: exceeding it fails the
# restore rather than continuing on an unverified assumption.
readonly STOP_TIMEOUT=180
readonly START_TIMEOUT=180
readonly READY_TIMEOUT=180
readonly BOOT_GRACE=45

# ── Validate module config ───────────────────────────────────────────

if [[ ! -f "${MODULE_JSON}" ]]; then
    die "Module config not found: ${MODULE_JSON} — is '${MODULE}' installed?"
fi

VMID=$(get_config_value 'vmid' '')
NODE=$(get_config_value 'node' '')
[[ -z "${NODE}" ]] && NODE="$(get_node_hostname 0)"
VMNAME=$(get_config_value 'vmname' '')
[[ -z "${VMNAME}" ]] && VMNAME="${MODULE}"

if [[ -z "${VMID}" ]]; then
    # A machine/application/device owns no Proxmox guest (ADR-022f D1): say
    # what it is rather than report a missing field (#669).
    KIND=$(get_config_value 'kind' '')
    case "${KIND}" in
        machine|application|device) die "'${MODULE}' is a ${KIND} (kind: ${KIND}) — it has no Proxmox guest to snapshot" ;;
    esac
    die "No vmid defined in ${MODULE_JSON}"
fi

NODE_FQDN="${NODE}.${MGMT}.internal"

# Detect whether VMID is a QEMU VM or LXC container, and where it runs. The
# configured node is where the guest SHOULD be; after a node change in config
# and before the migrate, it is somewhere else, and the snapshot must be taken
# there (#825).
read -r VM_TYPE VM_NODE < <(ssh -n -o ConnectTimeout=5 -o BatchMode=yes -o LogLevel=ERROR root@"${NODE_FQDN}" \
    "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
    | jq -r --argjson id "${VMID}" \
        '.[] | select(.vmid == $id) | "\(.type) \(.node)"' 2>/dev/null || true) || true

if [[ -z "${VM_TYPE:-}" ]]; then
    die "VM ${VMID} (${VMNAME}) not found on node ${NODE}"
fi
if [[ -n "${VM_NODE:-}" && "${VM_NODE}" != "${NODE}" ]]; then
    debug "VM ${VMID} runs on ${VM_NODE}, not on its configured node ${NODE} — using ${VM_NODE}"
    NODE="${VM_NODE}"
    NODE_FQDN="${NODE}.${MGMT}.internal"
fi

# qm for QEMU VMs, pct for LXC containers
CMD="qm"
[[ "${VM_TYPE}" == "lxc" ]] && CMD="pct"

# ── Parse action ─────────────────────────────────────────────────────

ACTION="create"
ACTION_ARG=""

if [[ -n "${1:-}" ]]; then
    case "$1" in
        --list)
            ACTION="list"
            ;;
        --cleanup)
            ACTION="cleanup"
            if [[ -z "${2:-}" ]] || ! [[ "$2" =~ ^[0-9]+$ ]]; then
                die "--cleanup requires a positive integer argument"
            fi
            ACTION_ARG="$2"
            ;;
        --restore)
            ACTION="restore"
            if [[ -z "${2:-}" ]] || ! [[ "$2" =~ ^[0-9]+$ ]] || [[ "$2" -lt 1 ]]; then
                die "--restore requires a positive integer argument (1 = most recent)"
            fi
            ACTION_ARG="$2"
            ;;
        *)
            die "Unknown option: $1"
            ;;
    esac
fi

debug "snapshot-vm for ${BL}${VMNAME}${CL} (VMID: ${VMID}) on ${NODE} — action: ${BOLD}${ACTION}${CL}"

# ── Helper: get sorted snapshot names ────────────────────────────────

get_snapshot_names() {
    # qm/pct listsnapshot outputs lines like:
    #   `-> snapname   date   description
    # Filter out "current" which is not a real snapshot
    ssh -n root@"${NODE_FQDN}" "${CMD} listsnapshot ${VMID}" 2>/dev/null \
        | grep -v '^\s*$' \
        | sed 's/^[[:space:]`|>+\-]*//g' \
        | awk '{print $1}' \
        | grep -v '^current$' \
        | grep -v '^$'
}

# The snapshots this script creates, oldest first. Their names embed the
# timestamp, so a name sort is chronological — listsnapshot's tree order is not
# once a restore further back than the newest has branched the tree.
get_tappaas_snapshot_names() {
    get_snapshot_names | grep -E '^tappaas-[0-9]{8}-[0-9]{6}$' | sort || true
}

# ── Actions ──────────────────────────────────────────────────────────

# The disks a storage move kept for this VM's snapshots (update-storage.sh): each
# goes once it is an unused volume that nothing else in the VM's config names.
drop_moved_disks() {
    local list="${TAPPAAS_CONFIG:-/home/tappaas/config}/storage-move-leftovers"
    [[ -f "${list}" ]] || return 0
    local conf vol key
    conf="$(ssh -n root@"${NODE_FQDN}" "cat /etc/pve/qemu-server/${VMID}.conf")" || return 0
    while read -r id vol; do
        [[ "${id}" == "${VMID}" ]] || continue
        key="$(awk -v v="${vol}" -F': ' '$1 ~ /^unused[0-9]+$/ && $2 == v {print $1; exit}' <<< "${conf}")"
        [[ -n "${key}" ]] || continue
        grep -v '^unused[0-9]*:' <<< "${conf}" | grep -qF "${vol}" && continue
        info "  Removing ${vol}, left by a storage move"
        if ssh -n root@"${NODE_FQDN}" "qm disk unlink ${VMID} --idlist ${key} --force 1"; then
            grep -vxF "${id} ${vol}" "${list}" > "${list}.tmp" || true
            mv "${list}.tmp" "${list}"
        else
            warn "Could not remove ${vol} (${key} of VM ${VMID})"
        fi
    done < <(cat "${list}")
}

# Shut the guest down cleanly and confirm it stopped; rc 1 when it did not
# within STOP_TIMEOUT (it is then left running). An HA resource goes through the
# CRM, which shuts it down; anything else gets `qm/pct shutdown` — never `stop`,
# which pulls the plug and leaves exactly the unclean disk this is for.
clean_shutdown() {
    local rid probe_rc=0
    rid="$(havm_resource_id "${VM_TYPE}" "${VMID}")"
    havm_ha_probe "${NODE_FQDN}" "${rid}" >/dev/null || probe_rc=$?
    if [[ "${probe_rc}" -ne 1 ]]; then
        havm_stop "${NODE_FQDN}" "${VMID}" "${VM_TYPE}" "${STOP_TIMEOUT}"
        return
    fi
    havm_exec "${NODE_FQDN}" "${CMD} shutdown ${VMID} --timeout ${STOP_TIMEOUT}" >/dev/null 2>&1 || return 1
    havm_wait_status "${NODE_FQDN}" "${VMID}" stopped 30
}

case "${ACTION}" in

    create)
        # SELF-SNAPSHOT GUARD (#352, incident 2026-06-15): never snapshot the VM
        # that is running THIS script. `qm snapshot` fsfreezes the guest via the
        # QEMU agent to get a consistent image; freezing the controller's OWN root
        # filesystem mid-run can hang the thaw and strand the VM for hours (same
        # incident class as the #275 self-reboot guard in update-os.sh).
        if [[ "${VMNAME}" == "$(hostname)" || "${VMNAME}" == "$(hostname -s)" ]]; then
            die "Refusing to snapshot '${VMNAME}' (VM ${VMID}) — it is THIS host. Freezing the filesystem this command runs from can hang it for hours. Snapshot it from a PVE node under supervision if you really need to."
        fi
        SNAP_NAME="tappaas-$(date +'%Y%m%d-%H%M%S')"
        SNAP_DESC="TAPPaaS snapshot for ${MODULE}"

        # snapshotMode shutdown: a snapshot of a running database restores as
        # after a power cut, its lock and pid files still on disk. Taken of a
        # cleanly shut down guest it restores as a clean stop — for the price of
        # the guest being down while it shuts down, is snapshotted and boots.
        SNAP_MODE="$(get_config_value 'snapshotMode' 'live')"
        case "${SNAP_MODE}" in
            live|shutdown) ;;
            *) die "snapshotMode '${SNAP_MODE}' in ${MODULE_JSON}: use live or shutdown" ;;
        esac
        RESTART_AFTER=0
        if [[ "${SNAP_MODE}" == "shutdown" && "$(havm_status "${NODE_FQDN}" "${VMID}")" == "running" ]]; then
            # Every path after the shutdown starts the guest again, the failed
            # ones included: a snapshot is never worth leaving it down.
            restart_on_abort() {
                warn "Snapshot of ${VMNAME} did not complete — starting VM ${VMID} again"
                havm_start "${NODE_FQDN}" "${VMID}" "${VM_TYPE}" "${START_TIMEOUT}" >/dev/null 2>&1 \
                    || warn "VM ${VMID} did not start — start it by hand: ${CMD} start ${VMID}"
            }
            trap restart_on_abort EXIT
            info "  Shutting ${VMNAME} down for a clean snapshot (snapshotMode shutdown)..."
            clean_shutdown || die "VM ${VMID} did not shut down cleanly within ${STOP_TIMEOUT}s — no snapshot taken"
            RESTART_AFTER=1
        fi

        info "  Creating snapshot: ${BL}${SNAP_NAME}${CL}"
        ssh -n root@"${NODE_FQDN}" "${CMD} snapshot ${VMID} '${SNAP_NAME}' --description '${SNAP_DESC}'" \
            || die "Failed to create snapshot"
        if [[ "${RESTART_AFTER}" -eq 1 ]]; then
            trap - EXIT
            info "  Starting VM ${VMID} again..."
            havm_start "${NODE_FQDN}" "${VMID}" "${VM_TYPE}" "${START_TIMEOUT}" \
                || die "VM ${VMID} did not start after its snapshot '${SNAP_NAME}' was taken"
        fi
        info "${GN}Snapshot '${SNAP_NAME}' created successfully${CL}"
        ;;

    list)
        info "  Snapshots for VM ${VMNAME} (${VMID}):"
        echo ""
        ssh -n root@"${NODE_FQDN}" "${CMD} listsnapshot ${VMID}" 2>/dev/null || die "Failed to list snapshots"
        echo ""
        ;;

    cleanup)
        KEEP="${ACTION_ARG}"
        SNAPSHOTS=$(get_tappaas_snapshot_names)
        SNAP_COUNT=$(echo "${SNAPSHOTS}" | grep -c . || true)

        # A module whose guest holds data with a deletion duty (mail, files) caps
        # how old a snapshot may get, so a deleted item does not live on in one
        # longer than the backups keep it. 0 or unset: the count alone decides.
        MAX_AGE="$(get_config_value 'snapshotMaxAgeDays' '0')"
        [[ "${MAX_AGE}" =~ ^[0-9]+$ ]] || die "snapshotMaxAgeDays '${MAX_AGE}' in ${MODULE_JSON}: use a whole number of days"

        DELETE_COUNT=0
        [[ "${SNAP_COUNT}" -gt "${KEEP}" ]] && DELETE_COUNT=$((SNAP_COUNT - KEEP))
        TO_DELETE=$(echo "${SNAPSHOTS}" | head -n "${DELETE_COUNT}")
        if [[ "${MAX_AGE}" -gt 0 && "${SNAP_COUNT}" -gt 1 ]]; then
            # Names embed the time they were taken: tappaas-YYYYMMDD-HHMMSS.
            CUTOFF="tappaas-$(date -d "-${MAX_AGE} days" +'%Y%m%d-%H%M%S')"
            OLD=$(echo "${SNAPSHOTS}" | head -n $((SNAP_COUNT - 1)) | awk -v c="${CUTOFF}" '$0 < c')
            TO_DELETE=$(printf '%s\n%s\n' "${TO_DELETE}" "${OLD}" | grep . | sort -u || true)
        fi

        if [[ -z "${TO_DELETE}" ]]; then
            debug "  ${SNAP_COUNT} tappaas snapshot(s) found, keeping ${KEEP} — nothing to delete"
            drop_moved_disks
            exit 0
        fi
        DELETE_COUNT=$(echo "${TO_DELETE}" | grep -c .)

        AGE_NOTE=""
        [[ "${MAX_AGE}" -gt 0 ]] && AGE_NOTE=" (at most ${MAX_AGE} days old)"
        debug "  Found ${SNAP_COUNT} tappaas snapshots, keeping last ${KEEP}${AGE_NOTE}, deleting ${DELETE_COUNT}"
        # ssh -n: without it ssh reads the loop's stdin and swallows the rest of
        # the list, so only the first snapshot was ever deleted (#646).
        deleted=0
        failed=0
        while IFS= read -r snap; do
            [[ -z "${snap}" ]] && continue
            debug "  Deleting snapshot: ${BL}${snap}${CL}"
            if ssh -n root@"${NODE_FQDN}" "${CMD} delsnapshot ${VMID} '${snap}'"; then
                deleted=$((deleted + 1))
            else
                warn "Failed to delete snapshot '${snap}'"
                failed=$((failed + 1))
            fi
        done <<< "${TO_DELETE}"

        if [[ "${failed}" -gt 0 ]]; then
            die "Cleanup incomplete — ${deleted} snapshot(s) removed, ${failed} failed"
        fi
        debug "${VMNAME}: ${deleted} old snapshot(s) removed (keeping last ${KEEP})"
        drop_moved_disks
        ;;

    restore)
        STEPS_BACK="${ACTION_ARG}"
        SNAPSHOTS=$(get_snapshot_names)
        SNAP_COUNT=$(echo "${SNAPSHOTS}" | grep -c . || true)

        if [[ "${SNAP_COUNT}" -eq 0 ]]; then
            die "No snapshots found for VM ${VMNAME}"
        fi

        if [[ "${STEPS_BACK}" -gt "${SNAP_COUNT}" ]]; then
            die "Requested ${STEPS_BACK} steps back but only ${SNAP_COUNT} snapshot(s) exist"
        fi

        # Get the snapshot N steps back from the end (tail gives newest-first order reversed)
        TARGET=$(echo "${SNAPSHOTS}" | tail -n "${STEPS_BACK}" | head -n 1)

        if [[ -z "${TARGET}" ]]; then
            die "Could not determine target snapshot"
        fi

        warn "Restoring VM ${VMNAME} (${VMID}) to snapshot: ${BOLD}${TARGET}${CL}"
        warn "This will stop the VM and roll back to the snapshot state."

        # Stop → rollback → start, each step CONFIRMED before the next begins
        # (#434). The previous version issued `qm stop`, discarded its exit
        # status, slept 3s and carried on — but on an HA-managed VM `qm stop` only
        # queues a CRM command. The stop completed after the start had gone by,
        # HA settled the service on the 'stopped' it had been asked for, and the
        # VM stayed down while the run reported success. ha-vm-lib drives HA
        # resources through `ha-manager set --state` and polls actual state.
        HA_RID="$(havm_resource_id "${VM_TYPE}" "${VMID}")"

        # Any abort between the stop and the start leaves the CRM's requested
        # state at 'stopped', which holds the VM down until an operator notices.
        # Hand it back to HA on every path that does not reach a running VM.
        # HAVM_LAST_STOP_WAS_HA is set by havm_stop before it starts waiting, so
        # this fires for a stop that was requested but never completed too.
        restore_ha_on_abort() {
            [[ "${HAVM_LAST_STOP_WAS_HA}" -eq 1 ]] || return 0
            warn "Restore did not complete — handing ${HA_RID} back to HA (requested state 'started')"
            havm_release_ha_stop "${NODE_FQDN}" "${HA_RID}"
        }
        trap restore_ha_on_abort EXIT

        info "  Stopping VM ${VMID}..."
        havm_stop "${NODE_FQDN}" "${VMID}" "${VM_TYPE}" "${STOP_TIMEOUT}" \
            || die "Failed to stop VM ${VMID} — NOT rolling back to '${TARGET}' (a rollback over a running VM fails or corrupts the disk)"

        info "  Rolling back to snapshot: ${BL}${TARGET}${CL}"
        ssh -n root@"${NODE_FQDN}" "${CMD} rollback ${VMID} '${TARGET}'" \
            || die "Failed to rollback to snapshot '${TARGET}'"

        info "  Starting VM ${VMID}..."
        havm_start "${NODE_FQDN}" "${VMID}" "${VM_TYPE}" "${START_TIMEOUT}" \
            || die "VM ${VMID} did not start after rollback to '${TARGET}'"
        # Started and confirmed running; HA's requested state is 'started' again,
        # so the abort hand-back is no longer needed (and must not re-fire).
        HAVM_LAST_STOP_WAS_HA=0
        trap - EXIT

        # A restore must return a USABLE VM, not merely a started one. Otherwise
        # the caller's post-restore verification races the guest boot and a
        # perfectly good rollback looks like a failure — e.g. update-module.sh's
        # post-rollback test, or cluster:vm's test-service which pings the guest
        # and is fatal if it's unreachable (#307). For QEMU VMs with the guest
        # agent, wait for it to respond (proves the OS is up and networking is
        # live), then a short settle so sshd/ICMP are ready. Agent-less VMs and
        # LXC fall back to a fixed grace period.
        agent_on=0
        if [[ "${CMD}" == "qm" ]] \
           && ssh -n root@"${NODE_FQDN}" "qm config ${VMID}" 2>/dev/null \
                | grep -q '^agent:.*1'; then
            agent_on=1
        fi
        if [[ "${agent_on}" -eq 1 ]]; then
            info "  Waiting for guest agent on VM ${VMID} to respond..."
            waited=0
            up=0
            while [[ "${waited}" -lt "${READY_TIMEOUT}" ]]; do
                if ssh -n root@"${NODE_FQDN}" "qm guest cmd ${VMID} ping" >/dev/null 2>&1; then
                    up=1
                    break
                fi
                sleep 5
                waited=$((waited + 5))
            done
            if [[ "${up}" -eq 1 ]]; then
                info "  ${GN}Guest agent responding after ${waited}s — settling...${CL}"
                sleep 20
            else
                # A timeout here IS the "not usable" condition described above,
                # so it fails the restore rather than being downgraded to a
                # warning (#434). The VM is left running — HA's requested state
                # is 'started' — so an operator inherits a booting VM, not a
                # stopped one.
                die "Guest agent on VM ${VMID} did not respond within ${READY_TIMEOUT}s of the rollback to '${TARGET}' — the VM is running but not verified usable"
            fi
        else
            info "  No guest agent detected — waiting ${BOOT_GRACE}s grace period for boot..."
            sleep "${BOOT_GRACE}"
        fi

        # Report the VM's actual state, not the sequence of commands we issued.
        FINAL_STATUS="$(havm_status "${NODE_FQDN}" "${VMID}")"
        [[ "${FINAL_STATUS}" == "running" ]] \
            || die "VM ${VMNAME} rolled back to '${TARGET}' but is ${FINAL_STATUS:-unknown}, not running"
        info "${GN}VM ${VMNAME} restored to snapshot '${TARGET}' — status: ${FINAL_STATUS}${CL}"
        ;;
esac
