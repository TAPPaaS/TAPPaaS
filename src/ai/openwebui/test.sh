#!/usr/bin/env bash
#
# TAPPaaS OpenWebUI Health & Regression Test
#
# Validates that the OpenWebUI module is running correctly: SSH, the container,
# HTTP, PostgreSQL, Redis, the data, API sign-in, nightly backups and the logs.
# Memory and disk are checked for every VM by the cluster:vm service test.
#
# Usage: ./test.sh <vmname>
# Example: ./test.sh openwebui
#

set -euo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_NAME

# ── Parse arguments ───────────────────────────────────────────────────
# Usage: ./test.sh [vmname] [--vmid <id>] [--zone0 <zone>]
_MODULE="${1:-openwebui}"
# Seed overrides from the env vars exported by test-module.sh (issue #196);
# explicit --vmid/--zone0 args below take precedence.
_OVERRIDE_VMID="${TAPPAAS_VMID_OVERRIDE:-}"
_OVERRIDE_ZONE="${TAPPAAS_ZONE0_OVERRIDE:-}"

shift 2>/dev/null || true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --vmid)  _OVERRIDE_VMID="$2"; shift 2 ;;
    --zone0) _OVERRIDE_ZONE="$2"; shift 2 ;;
    *) shift ;;
  esac
done

# shellcheck source=../../foundation/tappaas-cicd/lib/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${_MODULE}" 2>/dev/null || true

# ── Configuration ─────────────────────────────────────────────────────

VMNAME="$(get_config_value 'vmname' "${_MODULE}")"
VMID="${_OVERRIDE_VMID:-$(get_config_value 'vmid')}"
ZONE0NAME="${_OVERRIDE_ZONE:-$(get_config_value 'zone0' 'mgmt')}"
EXPECTED_VERSION="$(get_config_value 'appVersion')"
readonly VMNAME VMID ZONE0NAME EXPECTED_VERSION

VM_HOST="${VMNAME}.${ZONE0NAME}.internal"
readonly VM_HOST

# SSH options: accept changed host keys after reboot, hard timeout, no interactive prompts
readonly SSH_OPTS="-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes"

PASS_COUNT=0
FAIL_COUNT=0

# ── Helper functions ──────────────────────────────────────────────────

usage() {
    cat << EOF
Usage: ${SCRIPT_NAME} [vmname] [--vmid <id>] [--zone0 <zone>]

Run health checks for the OpenWebUI module. Defaults to config in /home/tappaas/config/openwebui.json.

Options:
    --vmid <id>     Override VMID from config
    --zone0 <zone>  Override zone from config

Examples:
    ${SCRIPT_NAME}
    ${SCRIPT_NAME} openwebui
    ${SCRIPT_NAME} openwebui --vmid 313 --zone0 srv-cust
EOF
}

check_pass() {
    info "  ${GN}✓${CL} $1"
    PASS_COUNT=$((PASS_COUNT + 1))
}

check_fail() {
    error "  ✗ $1"
    FAIL_COUNT=$((FAIL_COUNT + 1))
}

# Advisory only — does not affect PASS_COUNT/FAIL_COUNT or exit code.
# Use for conditions that are expected/benign in some valid call contexts
# (e.g. version mismatch is expected pre-update, since the deployed VM still
# runs the old version right up until nixos-rebuild actually applies the new
# config) but still worth surfacing.
check_warn() {
    warn "  ⚠ $1"
}

# ── Test functions ────────────────────────────────────────────────────

check_ssh() {
    info "Check 1: SSH connectivity to ${VM_HOST}"
    # shellcheck disable=SC2086
    if ssh ${SSH_OPTS} "tappaas@${VM_HOST}" "exit 0" &>/dev/null; then
        check_pass "SSH connection successful"
    else
        check_fail "SSH connection failed to tappaas@${VM_HOST}"
    fi
}

check_container() {
    info "Check 2: OpenWebUI container is running"
    local status
    # shellcheck disable=SC2086
    status=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "sudo podman ps --filter name=openwebui --format '{{.Status}}'" 2>/dev/null) || true
    if [[ "${status}" == *"Up"* ]]; then
        check_pass "Container is running (${status})"
    else
        check_fail "Container is not running (status: ${status:-not found})"
    fi
}

check_version() {
    info "Check 2b: Container image matches configured version (${EXPECTED_VERSION:-unset})"
    if [[ -z "${EXPECTED_VERSION}" ]]; then
        check_fail "appVersion not found in config — cannot verify running image version"
        return
    fi
    local image
    # shellcheck disable=SC2086
    image=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "sudo podman ps --filter name=openwebui --format '{{.Image}}'" 2>/dev/null) || true
    if [[ "${image}" == *":${EXPECTED_VERSION}" ]]; then
        check_pass "Running image matches configured version (${image})"
    else
        check_warn "Running image (${image:-not found}) does not match configured appVersion ${EXPECTED_VERSION} — expected pre-update (old version still running); should read as a real problem only after an update completes"
    fi
}

check_http() {
    info "Check 3: HTTP health check on port 8080"
    # After a NixOS rebuild + reboot the OpenWebUI container takes a few seconds
    # to start serving HTTP, so the very first probe can miss it (#138). Retry up
    # to 15 times over ~60s before declaring failure — widened 2026-07-02 after
    # the 0.10.2 upgrade's real container needed longer than the original ~10s
    # window (larger image / possible startup migration work on a bigger
    # version bump), which triggered a false-failure rollback on an otherwise
    # successful update.
    local http_code attempt max_attempts=15
    for (( attempt = 1; attempt <= max_attempts; attempt++ )); do
        # shellcheck disable=SC2086
        http_code=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
            "curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://localhost:8080/" 2>/dev/null) || true
        if [[ "${http_code}" =~ ^(200|301|302)$ ]]; then
            check_pass "HTTP responding (status ${http_code}, attempt ${attempt}/${max_attempts})"
            return
        fi
        if (( attempt < max_attempts )); then
            sleep 4
        fi
    done
    check_fail "HTTP not responding after ${max_attempts} attempts (last status: ${http_code:-timeout})"
}

check_postgresql() {
    info "Check 4: PostgreSQL accepting connections"
    # shellcheck disable=SC2086
    if ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "pg_isready -h 127.0.0.1 -p 5432 -U openwebui -d openwebui" &>/dev/null; then
        check_pass "PostgreSQL is accepting connections"
    else
        check_fail "PostgreSQL is not accepting connections"
    fi
}

check_redis() {
    info "Check 5: Redis responding"
    local pong
    # shellcheck disable=SC2086
    pong=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "redis-cli -h 127.0.0.1 -p 6379 ping" 2>/dev/null) || true
    if [[ "${pong}" == "PONG" ]]; then
        check_pass "Redis is responding"
    else
        check_fail "Redis is not responding (got: ${pong:-no response})"
    fi
}

# The checks above pass on an empty database: an update that lost the data
# would leave a healthy, empty OpenWebUI. The guest remembers the most rows it
# has seen per table; a table that had rows and now has none fails. A fresh
# install has nothing remembered and passes.
check_data() {
    info "Check 6: data still present"
    local rows t now seen
    # shellcheck disable=SC2086
    rows=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" 'sudo mkdir -p /var/lib/tappaas-openwebui-rows
for t in user chat file; do
    now=$(sudo -u postgres psql -At openwebui -c "SELECT count(*) FROM \"$t\";" 2>/dev/null)
    seen=$(sudo cat /var/lib/tappaas-openwebui-rows/$t 2>/dev/null)
    echo "$t ${now:-unreadable} ${seen:-0}"
    [ "${now:-0}" -gt "${seen:-0}" ] 2>/dev/null && echo "$now" | sudo tee /var/lib/tappaas-openwebui-rows/$t >/dev/null
done' 2>/dev/null) || true
    if [[ -z "${rows}" ]]; then
        check_fail "Could not count OpenWebUI rows"
        return
    fi
    while read -r t now seen; do
        if [[ "${now}" == "unreadable" ]]; then
            check_fail "Table ${t} could not be read"
        elif [[ "${now}" -eq 0 && "${seen}" -gt 0 ]]; then
            check_fail "Table ${t} is empty, it held ${seen} rows before — the data is gone"
        else
            check_pass "Table ${t}: ${now} rows (most seen: ${seen})"
        fi
    done <<< "${rows}"
}

check_api_auth() {
    info "Check 7: the API refuses a caller without a sign-in"
    local code
    # shellcheck disable=SC2086
    code=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://localhost:8080/api/v1/users/" 2>/dev/null) || true
    if [[ "${code}" =~ ^(401|403)$ ]]; then
        check_pass "The user list needs a sign-in (status ${code})"
    else
        check_fail "The user list answered ${code:-nothing} without a sign-in (expected 401)"
    fi
}

# Each nightly backup job: its timer is scheduled and its folder holds a copy
# from the last two days. A timer that has never fired (a fresh install) warns.
check_backups() {
    info "Check 8: nightly backups"
    local out timer dir active last recent
    # shellcheck disable=SC2086
    out=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" 'for p in postgresqlBackup:postgresql redis-backup:redis openwebui-container-backup:openwebui-data openwebui-env-backup:openwebui-env; do
    t=${p%%:*}; d=${p#*:}
    echo "$t $d $(systemctl is-active $t.timer) $(systemctl show -P LastTriggerUSec $t.timer | tr " " _) $(sudo find /var/backup/$d -type f -mtime -2 2>/dev/null | wc -l)"
done' 2>/dev/null) || true
    if [[ -z "${out}" ]]; then
        check_fail "Could not read the backup timers"
        return
    fi
    while read -r timer dir active last recent; do
        if [[ "${active}" != "active" ]]; then
            check_fail "Backup timer ${timer} is ${active}"
        elif [[ "${recent}" -gt 0 ]]; then
            check_pass "${dir}: a copy from the last two days"
        elif [[ -z "${last}" || "${last}" == "n/a" ]]; then
            check_warn "${dir}: the backup has not run yet (fresh install)"
        else
            check_fail "${dir}: no copy from the last two days though ${timer} has run"
        fi
    done <<< "${out}"
}

check_logs() {
    info "Check 9: service logs readable"
    local n
    # shellcheck disable=SC2086
    n=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "sudo journalctl -u openwebui-wrapper -n 5 --no-pager -q 2>/dev/null | wc -l" 2>/dev/null) || true
    if [[ "${n:-0}" -gt 0 ]]; then
        check_pass "The journal holds OpenWebUI's log"
    else
        check_fail "No OpenWebUI log in the journal (journalctl -u openwebui-wrapper)"
    fi
}

# ── Main ──────────────────────────────────────────────────────────────

main() {
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        usage
        exit 0
    fi

    # vmname is optional — defaults to 'openwebui' from config

    info "=== OpenWebUI Health Check ==="
    info "VM: ${VMNAME} (VMID: ${VMID}) at ${VM_HOST}"
    echo ""

    check_ssh
    check_container
    check_version
    check_http
    check_postgresql
    check_redis
    check_data
    check_api_auth
    check_backups
    check_logs

    echo ""
    info "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"

    if [[ "${FAIL_COUNT}" -gt 0 ]]; then
        error "Health check FAILED — ${FAIL_COUNT} check(s) did not pass"
        exit 1
    fi

    info "${GN}All health checks passed${CL}"
    exit 0
}

main "$@"
