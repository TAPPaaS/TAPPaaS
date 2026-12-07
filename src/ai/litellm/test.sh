#!/usr/bin/env bash
# TAPPaaS LiteLLM verification tests
#
# Checks a LiteLLM install from tappaas-cicd: the service, the API, the database,
# Redis, sign-in, models, a request end to end, backups, logs and resources.
#
# Usage: test.sh [module]     (module defaults to litellm)
#        test.sh --help
#
# Results go to the screen and to ~/logs/litellm-test-<timestamp>.log.

# No -e: a test run carries on past a failing check and reports them all.
set -uo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_NAME

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} [module]

Runs the LiteLLM verification tests against the module's VM (default module:
litellm). TAPPAAS_ZONE0_OVERRIDE tests an instance in another zone;
TAPPAAS_TEST_RUNTIME_ONLY=1 skips the source-tree checks.
EOF
}

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
esac
MODULE="${1:-litellm}"
readonly MODULE

# shellcheck source=../../foundation/tappaas-cicd/lib/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${MODULE}" 2>/dev/null || true

# The shared colours when the library loaded; plain ones otherwise.
: "${YW:=$'\033[33m'}" "${RD:=$'\033[01;31m'}" "${GN:=$'\033[32m'}" "${BL:=$'\033[34m'}" "${CL:=$'\033[m'}" "${BOLD:=$'\033[1m'}"

_VMNAME="$(get_config_value 'vmname' "${MODULE}" 2>/dev/null || echo "${MODULE}")"
# zone0 may be overridden to test a non-default instance.
_ZONE="${TAPPAAS_ZONE0_OVERRIDE:-$(get_config_value 'zone0' 'srv' 2>/dev/null || echo 'srv')}"
readonly TARGET="${_VMNAME}.${_ZONE}.internal"
readonly SSH_CMD="ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 -o BatchMode=yes tappaas@${TARGET}"
TIMESTAMP="$(date '+%Y-%m-%d_%H%M%S')"
readonly LOG_DIR="${HOME:-/home/tappaas}/logs"
readonly LOG_FILE="${LOG_DIR}/litellm-test-${TIMESTAMP}.log"

# Results also go to the log file, so these stand in for the library's info/error.
# Counters
PASSED=0
FAILED=0
SKIPPED=0

# Logging function - writes to both screen and log file
log() {
    echo -e "$1" | tee -a "$LOG_FILE"
}

# Test result functions
pass() {
    log "${GN}[PASS]${CL} $1"
    ((PASSED++))
}

fail() {
    log "${RD}[FAIL]${CL} $1"
    ((FAILED++))
}

skip() {
    log "${YW}[SKIP]${CL} $1"
    ((SKIPPED++))
}

info() {
    log "${BL}[INFO]${CL} $1"
}

header() {
    log ""
    log "${BOLD}═══════════════════════════════════════════════════════════════${CL}"
    log "${BOLD}  $1${CL}"
    log "${BOLD}═══════════════════════════════════════════════════════════════${CL}"
}

subheader() {
    log ""
    log "${BOLD}--- $1 ---${CL}"
}

# Remote command helper
remote() {
    # shellcheck disable=SC2086  # SSH_CMD is a command line, split on purpose
    $SSH_CMD "$1" 2>/dev/null
}

main() {
    mkdir -p "$LOG_DIR"
    header "TAPPaaS LiteLLM Verification Tests"
    log "Timestamp: $(date)"
    log "Target: tappaas@${TARGET}"
    log "Log file: ${LOG_FILE}"

    # ============================================================================
    # Source-tree checks
    # ============================================================================
    # The offline guards under scripts/ read this module's own source, so they need
    # no VM and run before the connectivity gate below — a provider that is down is
    # exactly when a contract regression matters. Skipped under --runtime-only
    # (#595): there test.sh is a gate on a mutation, and a source-tree defect must
    # not abort the update of a healthy module.
    if [ "${TAPPAAS_TEST_RUNTIME_ONLY:-0}" != "1" ]; then
        header "Source-tree checks"
        _MODULE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        for _check in "${_MODULE_DIR}"/scripts/test-*.sh; do
            [ -x "${_check}" ] || continue
            _name="$(basename "${_check}")"
            if _out="$("${_check}" 2>&1)"; then
                pass "${_name}"
            else
                fail "${_name}"
                log "${_out}"
            fi
        done
    fi

    # Check if VM is reachable
    info "Checking connectivity to ${TARGET}..."
    if ! $SSH_CMD "exit 0" 2>/dev/null; then
        log "${RD}[ERROR]${CL} Cannot connect to ${TARGET}. Is the VM running?"
        exit 1
    fi
    info "Connection established."

    # ============================================================================
    # Test 1: Service Health
    # ============================================================================
    header "Test 1: Service Health"
    info "Checking if all services are running..."

    # Get all service statuses in one SSH call
    SERVICE_STATUS=$(remote "systemctl is-active postgresql redis-litellm podman-litellm 2>/dev/null || true")

    PG_STATUS=$(echo "$SERVICE_STATUS" | sed -n '1p')
    REDIS_STATUS=$(echo "$SERVICE_STATUS" | sed -n '2p')
    PODMAN_STATUS=$(echo "$SERVICE_STATUS" | sed -n '3p')

    subheader "Service: postgresql"
    if [ "$PG_STATUS" = "active" ]; then
        pass "postgresql is active"
    else
        fail "postgresql is ${PG_STATUS:-unknown}"
    fi

    subheader "Service: redis-litellm"
    if [ "$REDIS_STATUS" = "active" ]; then
        pass "redis-litellm is active"
    else
        fail "redis-litellm is ${REDIS_STATUS:-unknown}"
    fi

    subheader "Service: podman-litellm"
    if [ "$PODMAN_STATUS" = "active" ]; then
        pass "podman-litellm is active"
    else
        fail "podman-litellm is ${PODMAN_STATUS:-unknown}"
    fi

    # ============================================================================
    # Test 2: API Health Check
    # ============================================================================
    header "Test 2: API Health Check"
    info "Testing LiteLLM API health endpoint..."

    HEALTH_RESPONSE=$(remote "curl -s --max-time 10 http://localhost:4000/health" || echo "connection_failed")
    log "Response: $HEALTH_RESPONSE"

    if echo "$HEALTH_RESPONSE" | grep -ci "healthy" >/dev/null; then
        pass "API health check passed"
    elif echo "$HEALTH_RESPONSE" | grep -ci "auth" >/dev/null; then
        # API is responding but requires authentication - this is still a valid response
        pass "API is responding (authentication required for /health)"
    else
        fail "API health check failed"
    fi

    # ============================================================================
    # Test 3: Database Connectivity
    # ============================================================================
    header "Test 3: Database Connectivity"
    info "Testing PostgreSQL connectivity..."

    subheader "PostgreSQL Version"
    PG_VERSION=$(remote "sudo -u postgres psql -t -c 'SELECT version();'" || echo "failed")
    if echo "$PG_VERSION" | grep -ci "postgresql" >/dev/null; then
        pass "PostgreSQL is responding"
        log "  Version: $(echo $PG_VERSION | head -1 | xargs)"
    else
        fail "PostgreSQL not responding"
    fi

    subheader "LiteLLM Database Tables"
    TABLE_COUNT=$(remote "sudo -u postgres psql -t litellm -c \"SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public';\"" || echo "0")
    TABLE_COUNT=$(echo "$TABLE_COUNT" | xargs)

    if [ "$TABLE_COUNT" -gt 0 ] 2>/dev/null; then
        pass "LiteLLM database has $TABLE_COUNT tables"
    else
        fail "LiteLLM database has no tables or is inaccessible"
    fi

    # Tables alone prove nothing about the data: a database that came up empty (a
    # failed migration, a PostgreSQL major bump that started a fresh data directory)
    # has every table and no rows, and the check above passes. The guest remembers
    # the most rows it has seen per table; a table that had rows and now has none
    # fails. A fresh install has nothing remembered and passes.
    subheader "LiteLLM Data Still Present"
    ROWS=$(remote 'sudo mkdir -p /var/lib/tappaas-litellm-rows
    for t in LiteLLM_VerificationToken LiteLLM_TeamTable LiteLLM_UserTable; do
        now=$(sudo -u postgres psql -At litellm -c "SELECT count(*) FROM \"$t\";" 2>/dev/null)
        seen=$(sudo cat /var/lib/tappaas-litellm-rows/$t 2>/dev/null)
        echo "$t ${now:-unreadable} ${seen:-0}"
        [ "${now:-0}" -gt "${seen:-0}" ] 2>/dev/null && echo "$now" | sudo tee /var/lib/tappaas-litellm-rows/$t >/dev/null
    done' || true)
    if [ -z "$ROWS" ]; then
        fail "Could not count LiteLLM rows"
    else
        while read -r t now seen; do
            if [ "$now" = "unreadable" ]; then
                fail "$t could not be read"
            elif [ "$now" -eq 0 ] 2>/dev/null && [ "$seen" -gt 0 ] 2>/dev/null; then
                fail "$t is empty, it held $seen rows before — the data is gone"
            else
                pass "$t: $now rows (most seen: $seen)"
            fi
        done <<< "$ROWS"
    fi

    # ============================================================================
    # Test 4: Redis Connectivity
    # ============================================================================
    header "Test 4: Redis Connectivity"
    info "Testing Redis connectivity..."

    subheader "Redis PING"
    REDIS_PING=$(remote "redis-cli PING" || echo "failed")
    if [ "$REDIS_PING" = "PONG" ]; then
        pass "Redis is responding (PONG)"
    else
        fail "Redis not responding - got: $REDIS_PING"
    fi

    subheader "Redis Stats"
    REDIS_KEYS=$(remote "redis-cli DBSIZE" || echo "unknown")
    info "Database size: $REDIS_KEYS"

    # ============================================================================
    # Test 5: API Authentication
    # ============================================================================
    header "Test 5: API Authentication"
    info "Testing API authentication with master key..."

    # Get master key
    MASTER_KEY=$(remote "sudo cat /etc/secrets/litellm.env | grep LITELLM_MASTER_KEY | cut -d= -f2" || echo "")

    if [ -z "$MASTER_KEY" ]; then
        fail "Could not retrieve master key from /etc/secrets/litellm.env"
        skip "Skipping authentication test - no master key"
    else
        info "Master key retrieved (${#MASTER_KEY} characters)"

        # Test authenticated endpoint
        AUTH_RESPONSE=$(remote "curl -s --max-time 10 -X GET http://localhost:4000/key/info -H 'Authorization: Bearer $MASTER_KEY'" || echo "failed")

        if echo "$AUTH_RESPONSE" | grep -ci "key" >/dev/null; then
            pass "API authentication successful"
        elif echo "$AUTH_RESPONSE" | grep -ci "error" >/dev/null; then
            fail "API authentication failed"
        else
            fail "API authentication returned unexpected response"
        fi
    fi

    # ============================================================================
    # Test 6: Model Management
    # ============================================================================
    header "Test 6: Model Management"
    info "Checking model configuration..."

    if [ -z "$MASTER_KEY" ]; then
        skip "Skipping model management test - no master key"
    else
        MODEL_INFO=$(remote "curl -s --max-time 10 -X GET http://localhost:4000/model/info -H 'Authorization: Bearer $MASTER_KEY'" || echo "failed")

        if echo "$MODEL_INFO" | grep -ci "data" >/dev/null; then
            pass "Model info endpoint accessible"
            MODEL_COUNT=$(echo "$MODEL_INFO" | grep -o '"model_name"' | wc -l || echo "0")
            info "Models configured: $MODEL_COUNT"
        else
            fail "Model info endpoint not accessible"
        fi
    fi

    # ============================================================================
    # Test 7: Complete Request Flow
    # ============================================================================
    header "Test 7: Complete Request Flow"
    info "This test requires a configured model with valid API key"

    if [ -z "$MASTER_KEY" ]; then
        skip "Skipping request flow test - no master key"
    else
        # Check if there are any models configured
        if echo "$MODEL_INFO" | grep -ci '"model_name"' >/dev/null; then
            info "Models are configured - but skipping live test (requires provider API key)"
            skip "Request flow test skipped - requires provider API key configuration"
        else
            skip "No models configured - skipping request flow test"
        fi
    fi

    # ============================================================================
    # Test 8: Backup System
    # ============================================================================
    header "Test 8: Backup System"
    info "Checking backup directories and timers..."

    subheader "Backup Directories"
    BACKUP_CHECK=$(remote "ls -d /var/backup/postgresql /var/backup/redis /var/backup/litellm-env 2>/dev/null | wc -l" || echo "0")

    if [ "$BACKUP_CHECK" -eq 3 ]; then
        pass "All backup directories exist"
    else
        fail "Some backup directories missing ($BACKUP_CHECK/3 found)"
    fi

    subheader "Backup Timers"
    TIMER_COUNT=$(remote "systemctl list-timers 2>/dev/null | grep -c backup || echo 0")
    if [ "$TIMER_COUNT" -gt 0 ]; then
        pass "$TIMER_COUNT backup timer(s) scheduled"
    else
        fail "No backup timers found"
    fi

    # ============================================================================
    # Test 9: Log Accessibility
    # ============================================================================
    header "Test 9: Log Accessibility"
    info "Checking if service logs are accessible..."

    LOG_CHECK=$(remote "sudo journalctl -u podman-litellm -n 1 2>/dev/null | wc -l" || echo "0")
    if [ "$LOG_CHECK" -gt 0 ]; then
        pass "Service logs are accessible"
    else
        fail "Cannot access service logs"
    fi

    # ============================================================================
    # Test 9b: Sign-in settings
    # ============================================================================
    header "Test 9b: Sign-in settings"
    CONF_CHECK=$(remote "grep -c '^  trusted_proxy_ranges: \[\"' /var/lib/litellm/config.yaml 2>/dev/null" || echo "0")
    if [ "${CONF_CHECK:-0}" -ge 1 ]; then
        pass "The config names the firewall as the trusted proxy"
    else
        fail "No trusted_proxy_ranges in /var/lib/litellm/config.yaml (systemctl restart litellm-integrations)"
    fi
    SSO_ON=$(remote "sudo grep -c '^GENERIC_CLIENT_ID=' /etc/secrets/litellm-integrations.env 2>/dev/null" || echo "0")
    ENV_OFF=$(remote "grep -c '^  disable_env_credential_login: true' /var/lib/litellm/config.yaml 2>/dev/null" || echo "0")
    if [ "${SSO_ON:-0}" -ge 1 ] && [ "${ENV_OFF:-0}" -ge 1 ]; then
        pass "SSO is wired, so the UI no longer takes the master key"
    elif [ "${SSO_ON:-0}" -ge 1 ]; then
        fail "SSO is wired but the UI still takes the master key (disable_env_credential_login missing)"
    else
        skip "No SSO: the master key stays the UI's way in"
    fi

    # ============================================================================
    # Test 10: Resource Usage
    # ============================================================================
    header "Test 10: Resource Usage"
    info "Checking system resource usage..."

    subheader "Memory Usage"
    MEMORY_INFO=$(remote "free -h | grep Mem" || echo "")
    if [ -n "$MEMORY_INFO" ]; then
        pass "Memory info retrieved"
        log "  $MEMORY_INFO"
    else
        fail "Could not retrieve memory info"
    fi

    subheader "Disk Usage"
    DISK_INFO=$(remote "df -h / | tail -1" || echo "")
    if [ -n "$DISK_INFO" ]; then
        pass "Disk info retrieved"
        log "  $DISK_INFO"
    else
        fail "Could not retrieve disk info"
    fi

    subheader "Workers"
    WORKERS=$(remote "sudo grep -m1 '^NUM_WORKERS=' /etc/secrets/litellm-integrations.env 2>/dev/null | cut -d= -f2" || echo "")
    if [[ "${WORKERS}" =~ ^[0-9]+$ ]] && [ "${WORKERS}" -ge 1 ]; then
        pass "${WORKERS} worker(s), sized to the VM's memory and cores"
    else
        fail "No worker count in /etc/secrets/litellm-integrations.env (systemctl restart litellm-integrations)"
    fi

    subheader "PostgreSQL Connections"
    PG_CONNECTIONS=$(remote "sudo -u postgres psql -t -c 'SELECT count(*) FROM pg_stat_activity;'" || echo "0")
    PG_CONNECTIONS=$(echo "$PG_CONNECTIONS" | xargs)
    if [ "$PG_CONNECTIONS" -gt 0 ] 2>/dev/null; then
        pass "PostgreSQL has $PG_CONNECTIONS active connection(s)"
    else
        info "Could not retrieve PostgreSQL connection count"
    fi

    # ============================================================================
    # Summary
    # ============================================================================
    header "Test Summary"
    log ""
    log "Results:"
    log "  ${GN}Passed:${CL}  $PASSED"
    log "  ${RD}Failed:${CL}  $FAILED"
    log "  ${YW}Skipped:${CL} $SKIPPED"
    log ""
    log "Total tests: $((PASSED + FAILED + SKIPPED))"
    log ""

    if [ "$FAILED" -eq 0 ]; then
        log "${GN}${BOLD}All tests passed!${CL}"
        EXIT_CODE=0
    else
        log "${RD}${BOLD}Some tests failed. Review the output above for details.${CL}"
        EXIT_CODE=1
    fi

    log ""
    log "Full log saved to: ${LOG_FILE}"
    log ""

    exit $EXIT_CODE
}

main "$@"
