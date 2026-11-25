#!/usr/bin/env bash
#
# TAPPaaS Backup VM Service - Test
#
# Verifies that backup is configured and backups exist for a module's VM.
# Called by test-module.sh for any module that depends on backup:vm.
#
# Tests:
#   1. PBS storage is configured and available on the VM's node (error if not)
#   2. At least one backup exists for the VM (warning if not)
#   3. The VM is in the backup job its schedule picks, and in no other (what
#      update-service.sh puts in place)
#   Deep mode:
#   3. Most recent backup is less than 48 hours old
#   4. Backup job exists covering this VM
#
# Usage: test-service.sh <module-name>
#
# Exit codes:
#   0  All checks passed
#   1  One or more checks failed (warnings)
#   2  Fatal error (backup not configured)
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
# shellcheck source=../../lib/pbs-placement.sh disable=SC1091
. "${SCRIPT_DIR}/../../lib/pbs-placement.sh"
# shellcheck source=../../lib/pbs-job.sh disable=SC1091
. "${SCRIPT_DIR}/../../lib/pbs-job.sh"

MODULE="${1:-}"
if [[ -z "${MODULE}" ]]; then
    echo "Usage: $0 <module-name>"
    exit 2
fi

check_json "/home/tappaas/config/${MODULE}.json" || exit 2

# Shim backup (ADR-012): no PBS datastore by design. dependsOn:backup:vm is
# satisfied structurally, so there is nothing to verify — a shim is the intended
# state, not a failure. Skip cleanly so the dependent module's post-update test
# passes; the VM is verified for real once backup is promoted (update.sh).
if pbs_is_shim; then
    warn "  backup:vm: backup is a shim (no PBS datastore) — skipping backup verification for ${MODULE}."
    exit 0
fi

VMID="${TAPPAAS_VMID_OVERRIDE:-$(get_config_value 'vmid')}"  # override: issue #196
VMNAME="$(get_config_value 'vmname' "${MODULE}")"
NODE="$(get_config_value 'node' "$(get_node_hostname 0)")"
MGMT="mgmt"

# PBS storage name belongs to the backup module, not the module under test
# (whose config is loaded into $JSON above), so read it straight from
# backup.json. Default keeps backward compatibility. Issue #199.
STORAGE_NAME="$(jq -r '.pbsStorageName // "tappaas_backup"' /home/tappaas/config/backup.json 2>/dev/null || echo "tappaas_backup")"
readonly STORAGE_NAME

DEEP="${TAPPAAS_TEST_DEEP:-0}"
PASS=0
FAIL=0
WARN_COUNT=0

pass() { info "    ${GN}✓${CL} $1"; PASS=$((PASS + 1)); }
fail() { error "    ✗ $1"; FAIL=$((FAIL + 1)); }
skip() { warn "    ⚠ $1"; WARN_COUNT=$((WARN_COUNT + 1)); }

info "  ${BOLD}backup:vm tests for ${BL}${VMNAME}${CL} (VMID ${VMID} on ${NODE})"

# Find a reachable Proxmox node to query
QUERY_NODE=""
for candidate in "${NODE}" $(get_all_node_hostnames); do
    candidate_fqdn="${candidate}.${MGMT}.internal"
    if ssh -o ConnectTimeout=5 -o BatchMode=yes -o LogLevel=ERROR \
        "root@${candidate_fqdn}" "true" &>/dev/null; then
        QUERY_NODE="${candidate}"
        break
    fi
done

if [[ -z "${QUERY_NODE}" ]]; then
    error "    No Proxmox nodes reachable"
    exit 2
fi

QUERY_FQDN="${QUERY_NODE}.${MGMT}.internal"

# ── Test 1: PBS storage is configured and available ──────────────────

info "  Check 1: PBS storage '${STORAGE_NAME}' configured on ${NODE}"

probe_rc=0
storage_status=$(ssh -o ConnectTimeout=10 -o BatchMode=yes -o LogLevel=ERROR \
    "root@${QUERY_FQDN}" \
    "timeout 30 pvesm status --storage ${STORAGE_NAME} 2>&1" 2>/dev/null) || probe_rc=$?

storage_state="$(pbs_storage_probe_state "${storage_status}" "${probe_rc}" "${STORAGE_NAME}")"
case "${storage_state}" in
    active)
        pass "PBS storage '${STORAGE_NAME}' is configured and active" ;;
    unknown)
        # A running backup makes this probe time out (#636): not a fault.
        skip "PBS storage '${STORAGE_NAME}' status unknown — the probe did not answer ($(grep -m1 -iE 'error|timeout|connect' <<<"${storage_status}" || echo "rc ${probe_rc}")); a running backup causes this" ;;
    inactive|missing)
        if [[ "${storage_state}" == "missing" ]]; then
            fail "PBS storage '${STORAGE_NAME}' is not configured on node ${NODE}"
        else
            fail "PBS storage '${STORAGE_NAME}' exists but is not active"
        fi
        info "  Results: ${GN}${PASS} passed${CL}, ${RD}${FAIL} failed${CL}, ${YW}${WARN_COUNT} warnings${CL}"
        exit 2 ;;
esac

# ── Test 2: At least one backup exists for this VM ───────────────────

info "  Check 2: Backup exists for VMID ${VMID}"

backup_list=$(ssh -o ConnectTimeout=10 -o BatchMode=yes -o LogLevel=ERROR \
    "root@${QUERY_FQDN}" \
    "pvesh get /nodes/${QUERY_NODE}/storage/${STORAGE_NAME}/content --vmid ${VMID} --content backup --output-format json" 2>/dev/null) || true

backup_count=0
if [[ -n "${backup_list}" ]]; then
    backup_count=$(echo "${backup_list}" | jq 'length' 2>/dev/null) || true
    backup_count="${backup_count:-0}"
fi

if [[ "${backup_count}" -gt 0 ]]; then
    pass "Found ${backup_count} backup(s) for VMID ${VMID}"
elif [[ "${storage_state}" == "unknown" ]]; then
    skip "Could not list backups for VMID ${VMID} — the storage did not answer"
else
    skip "No backups found for VMID ${VMID} — has the first backup run yet?"
fi

# ── Test 3: In the backup job its schedule picks, and only that one ───
#
# What update-service.sh converges (pbs_place_vmid). Checked on every run, so
# a skipped re-apply still notices a VM that fell out of its job or sits in
# two after a schedule change.

info "  Check 3: VMID ${VMID} in its schedule's backup job"
if ! BUCKET="$(pbs_module_bucket "${MODULE}" 2>/dev/null)"; then
    fail "Backup schedule for ${MODULE} is not one update-service.sh can place (daily | weekly | monthly | HH:MM)"
else
    cluster_jobs=$(ssh -o ConnectTimeout=10 -o BatchMode=yes -o LogLevel=ERROR \
        "root@${QUERY_FQDN}" "pvesh get /cluster/backup --output-format json" 2>/dev/null) || cluster_jobs=""
    case "$(pbs_placement_verdict "${cluster_jobs:-null}" "${VMID}" "${BUCKET}")" in
        ok)      pass "VMID ${VMID} is in the ${BUCKET} backup job only" ;;
        foreign) pass "VMID ${VMID} is backed up by a job TAPPaaS did not create (left as it is)" ;;
        missing) fail "VMID ${VMID} is not in the ${BUCKET} backup job" ;;
        also:*)  _v="$(pbs_placement_verdict "${cluster_jobs}" "${VMID}" "${BUCKET}")"
                 fail "VMID ${VMID} is also in the ${_v#also:} backup job(s); its schedule puts it in ${BUCKET} only" ;;
        *)       skip "Could not read the cluster's backup jobs" ;;
    esac
fi

# ── Deep mode tests ──────────────────────────────────────────────────

if [[ "${DEEP}" -eq 1 ]]; then

    # Test 3: Most recent backup age
    info "  Check 3: Most recent backup age"
    if [[ "${backup_count}" -gt 0 ]]; then
        # Get the most recent backup timestamp (ctime = creation time, epoch)
        latest_ctime=$(echo "${backup_list}" | jq '[.[] | .ctime // 0] | max' 2>/dev/null) || true
        if [[ -n "${latest_ctime}" && "${latest_ctime}" -gt 0 ]]; then
            now=$(date +%s)
            age_hours=$(( (now - latest_ctime) / 3600 ))
            if [[ "${age_hours}" -lt 48 ]]; then
                pass "Most recent backup is ${age_hours}h old (within 48h)"
            else
                skip "Most recent backup is ${age_hours}h old (older than 48h)"
            fi
        else
            skip "Could not determine backup age"
        fi
    else
        skip "No backups to check age for"
    fi

    # Test 4: Backup job covers this VM
    info "  Check 4: Backup job exists for VMID ${VMID}"
    backup_jobs=$(ssh -o ConnectTimeout=10 -o BatchMode=yes -o LogLevel=ERROR \
        "root@${QUERY_FQDN}" \
        "pvesh get /cluster/backup --output-format json" 2>/dev/null) || true

    job_found=false
    if [[ -n "${backup_jobs}" ]]; then
        # Check if any job covers this VM (either --all or explicit vmid list)
        job_found=$(echo "${backup_jobs}" | jq -r \
            --argjson vmid "${VMID}" \
            '[.[] | select(.all == 1 or (.vmid // "" | split(",") | map(tonumber? // empty) | any(. == $vmid)))] | length > 0' \
            2>/dev/null) || true
    fi

    if [[ "${job_found}" == "true" ]]; then
        pass "Backup job covers VMID ${VMID}"
    else
        skip "No backup job found covering VMID ${VMID}"
    fi
fi

# ── Summary ──────────────────────────────────────────────────────────

info "  Results: ${GN}${PASS} passed${CL}, ${RD}${FAIL} failed${CL}, ${YW}${WARN_COUNT} warnings${CL}"

if [[ "${FAIL}" -gt 0 ]]; then
    exit 1
fi
exit 0
