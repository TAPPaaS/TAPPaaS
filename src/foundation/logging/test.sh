#!/usr/bin/env bash
#
# TAPPaaS logging Health & Regression Test
#
# Validates that the logging stack is running: SSH, Loki ready, Grafana
# responding, Alloy metrics endpoint, and the syslog ingest port open.
#
# Usage: ./test.sh <vmname>
# Example: ./test.sh logging
#

set -euo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_NAME

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

# ── Configuration ─────────────────────────────────────────────────────

# get_config_value reads the module config out of the global $JSON, which
# install-module.sh sets before sourcing install/update.sh. A STANDALONE test.sh
# has no such caller, so it must load the config itself — without this, $JSON is
# unbound and every lookup falls through to its default. That is silent for the
# keys that have one, but `vmid` has none, so the suite aborted on line 1 with
# "Missing required key 'vmid'" and never ran a single assertion.
MODULE_NAME="$(basename "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)")"
# A positional module name is optional — this IS the ${MODULE_NAME} module's test,
# so it defaults to itself. A leading FLAG (e.g. --deep, which the sweep passes)
# is never a module name.
ARG_MODULE=""
[[ -n "${1:-}" && "${1:-}" != -* ]] && ARG_MODULE="$1"
JSON="$(read_module_config "${ARG_MODULE:-${MODULE_NAME}}" 2>/dev/null || echo '{}')"
export JSON

VMNAME="$(get_config_value 'vmname' "${ARG_MODULE:-${MODULE_NAME}}")"
# vmid/zone0 may be overridden to test a non-default instance (issue #196).
VMID="${TAPPAAS_VMID_OVERRIDE:-$(get_config_value 'vmid')}"
ZONE0NAME="${TAPPAAS_ZONE0_OVERRIDE:-$(get_config_value 'zone0' 'mgmt')}"
readonly VMNAME VMID ZONE0NAME

VM_HOST="${VMNAME}.${ZONE0NAME}.internal"
readonly VM_HOST

# SSH options: accept changed host keys after reboot, hard timeout, no interactive prompts
readonly SSH_OPTS="-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes"

PASS_COUNT=0
FAIL_COUNT=0

# ── Helpers ───────────────────────────────────────────────────────────

usage() {
    cat << EOF
Usage: ${SCRIPT_NAME} <vmname>

Run health and regression checks for the logging module.

Arguments:
    vmname    Name of the VM (must have config in /home/tappaas/config/)

Examples:
    ${SCRIPT_NAME} logging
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

check_loki_ready() {
    info "Check 2: Loki /ready endpoint"
    local body
    # shellcheck disable=SC2086
    body=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "curl -s --max-time 10 http://127.0.0.1:3102/ready" 2>/dev/null) || true
    if [[ "${body}" == *"ready"* ]]; then
        check_pass "Loki reports ready"
    else
        check_fail "Loki /ready did not return 'ready' (got: ${body:-no response})"
    fi
}

check_loki_metrics() {
    info "Check 3: Loki /metrics endpoint"
    local http_code
    # shellcheck disable=SC2086
    http_code=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:3102/metrics" 2>/dev/null) || true
    if [[ "${http_code}" == "200" ]]; then
        check_pass "Loki metrics responding"
    else
        check_fail "Loki metrics not responding (status: ${http_code:-timeout})"
    fi
}

check_grafana_http() {
    info "Check 4: Grafana login page"
    local http_code
    # Right after a restart Grafana answers 500 while its migrations hold the
    # database (SQLITE_BUSY): ask for up to two minutes before failing.
    # shellcheck disable=SC2086
    http_code=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "for i in \$(seq 12); do c=\$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:3000/login); case \$c in 200|302|307) break;; esac; sleep 10; done; echo \$c" 2>/dev/null) || true
    # With SSO, Grafana's auto-login answers /login with a 307 to its OIDC login.
    if [[ "${http_code}" =~ ^(200|302|307)$ ]]; then
        check_pass "Grafana login responding (status ${http_code})"
    else
        check_fail "Grafana login not responding (status: ${http_code:-timeout})"
    fi
}

check_grafana_health() {
    info "Check 5: Grafana /api/health"
    local body
    # shellcheck disable=SC2086
    body=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "for i in \$(seq 12); do b=\$(curl -s --max-time 10 http://127.0.0.1:3000/api/health); case \$b in *'\"database\":'*'\"ok\"'*) break;; esac; sleep 10; done; echo \"\$b\"" 2>/dev/null) || true
    if [[ "${body}" == *"\"database\":"*"\"ok\""* ]]; then
        check_pass "Grafana health: database ok"
    else
        check_fail "Grafana health unexpected (got: ${body:-no response})"
    fi
}

check_alloy_metrics() {
    info "Check 6: Alloy metrics endpoint"
    local http_code
    # shellcheck disable=SC2086
    http_code=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:9080/metrics" 2>/dev/null) || true
    if [[ "${http_code}" == "200" ]]; then
        check_pass "Alloy metrics responding"
    else
        check_fail "Alloy metrics not responding (status: ${http_code:-timeout})"
    fi
}

check_syslog_port() {
    info "Check 7: Syslog receiver listening on tcp/1514"
    # shellcheck disable=SC2086
    if ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "ss -lnt 'sport = :1514' | grep -c LISTEN >/dev/null" &>/dev/null; then
        check_pass "Syslog ingest port 1514/tcp is listening"
    else
        check_fail "Syslog ingest port 1514/tcp is NOT listening"
    fi
}

check_tls() {
    info "Check 7c: The same ports over TLS, with the site's internal CA (#787)"
    # Verified against this mothership's trust, which holds the internal CA
    # (ADR-043 D8): a placeholder or a stranger's certificate fails here.
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "https://${VM_HOST}:3111/loki/api/v1/push" 2>/dev/null || true)"
    if [[ "${code}" == "401" ]]; then check_pass "Push over TLS: a verified certificate, and a credential asked for (401)"
    else check_fail "Push over TLS on :3111 got ${code:-no answer} — is the certificate delivered? (ca-manager cert deliver ${VM_HOST%%.*})"; fi
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "https://${VM_HOST}:3110/loki/api/v1/labels" 2>/dev/null || true)"
    if [[ "${code}" == "401" ]]; then check_pass "Query over TLS: a verified certificate, and a credential asked for (401)"
    else check_fail "Query over TLS on :3110 got ${code:-no answer}"; fi
    # shellcheck disable=SC2086
    if ssh ${SSH_OPTS} "tappaas@${VM_HOST}" "ss -lnt 'sport = :6514' | grep -c LISTEN >/dev/null && ss -lnt 'sport = :6515' | grep -c LISTEN >/dev/null" &>/dev/null; then
        check_pass "Syslog over TLS listening on 6514/tcp and 6515/tcp"
    else
        check_fail "Syslog over TLS is NOT listening on 6514/tcp and 6515/tcp"
    fi
}

check_push_receiver() {
    info "Check 7b: Push and query need a credential; a VM writes only as itself (#770, #165)"
    # From here (mgmt), with the mothership's own push credential — the path
    # every VM's journal client takes. Lines carry job="tappaas-test".
    # shellcheck source=../tappaas-cicd/lib/log-shipping.sh
    . "${LOG_SHIPPING_LIB:-${TAPPAAS_BIN:-/home/tappaas/bin}/log-shipping.sh}"
    local now mark pw code body n
    now="$(date +%s%N)"; mark="push-check-${now}"
    pw="$(cat "${LOG_SHIPPING_CRED_DIR}/tappaas-cicd" 2>/dev/null)"
    # The line claims to be another host; Loki must store it as tappaas-cicd.
    body="{\"streams\":[{\"stream\":{\"job\":\"tappaas-test\",\"host\":\"spoofed\"},\"values\":[[\"${now}\",\"${mark}\"]]}]}"
    push() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H 'Content-Type: application/json' \
                -X POST "http://${VM_HOST}:3101/loki/api/v1/push" --data "${body}" "$@" 2>/dev/null || true; }

    code="$(push)"
    if [[ "${code}" == "401" ]]; then check_pass "Push without a credential refused (401)"
    else check_fail "Push without a credential got ${code:-no answer}, not 401"; fi

    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://${VM_HOST}:3100/loki/api/v1/labels" 2>/dev/null || true)"
    if [[ "${code}" == "401" ]]; then check_pass "Query without a credential refused (401)"
    else check_fail "Query without a credential got ${code:-no answer}, not 401"; fi

    if [[ -z "${pw}" ]]; then
        check_fail "No push credential for tappaas-cicd in ${LOG_SHIPPING_CRED_DIR} — re-run update-module.sh logging"
        return
    fi
    code="$(push -u "tappaas-cicd:${pw}")"
    if [[ "${code}" == "204" || "${code}" == "200" ]]; then check_pass "Authenticated push accepted (HTTP ${code})"
    else check_fail "Authenticated push got ${code:-no answer}"; return; fi

    # Loki may take a few seconds to make a pushed line queryable: ask for up to 20s.
    for _try in 1 2 3 4 5 6 7 8 9 10; do
        sleep 2
        n="$(log_shipping_curl_admin -s --max-time 10 -G "http://${VM_HOST}:3100/loki/api/v1/query_range" \
                --data-urlencode "query={job=\"tappaas-test\",host=\"tappaas-cicd\"} |= \"${mark}\"" \
                --data-urlencode "start=$(( now - 60000000000 ))" 2>/dev/null \
             | jq -r '[.data.result[].values[]] | length' 2>/dev/null || echo "")"
        [[ "${n}" == "1" ]] && break
    done
    if [[ "${n}" == "1" ]]; then check_pass "The line is stored as host=tappaas-cicd, not the host it claimed"
    else check_fail "The test line was not found as host=tappaas-cicd (found: ${n:-query failed})"; fi
}

check_loki_query() {
    info "Check 8: Loki has received at least one log line from the local journal"
    local count
    # The Alloy journal scrape ships local journal entries. After a fresh boot
    # there should be at least one stream with job="systemd-journal".
    # shellcheck disable=SC2086
    count=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "curl -s --max-time 10 --get 'http://127.0.0.1:3102/loki/api/v1/label/job/values' | jq -r '.data | length'" 2>/dev/null) || true
    if [[ "${count}" =~ ^[0-9]+$ ]] && (( count >= 1 )); then
        check_pass "Loki has ${count} job label value(s)"
    else
        check_fail "Loki has no log streams yet (got: ${count:-no response})"
    fi
}

# Check 0 (offline): the DiskErrors line filter against real lines — the ones it
# must catch, and the ones it must not. A smartd attribute moving at boot
# ("SMART Prefailure Attribute: … changed from 100 to 64") once fired it.
check_disk_filter() {
    info "Check 0: the DiskErrors filter matches disk errors, not smartd's routine lines"
    local f re line bad=""
    # The rule is the pvehost module's since ADR-039 (pvehost-alerts.json).
    f="$(dirname "${BASH_SOURCE[0]}")/../pvehost/pvehost-alerts.json"
    re="$(jq -r '.rules[] | select(.name == "disk-errors") | .match' "${f}" 2>/dev/null)"
    [[ -n "${re}" ]] || { check_fail "no disk-errors rule in ${f}"; return; }
    while IFS= read -r line; do
        grep -qP -- "${re}" <<<"${line}" || bad+=" [missed: ${line}]"
    done <<'EOF'
eid=412 class=checksum pool='tankc1' vdev=wwn-0x5000c500a1b2c3d4-part1
eid=413 class=statechange pool='tankc1' vdev_state=FAULTED
Device: /dev/sdb [SAT], 8 Currently unreadable (pending) sectors
Device: /dev/sdb [SAT], 8 Offline uncorrectable sectors
Device: /dev/sdb [SAT], FAILED SMART self-check. BACK UP DATA NOW!
Device: /dev/sdb [SAT], Failed SMART usage Attribute: 5 Reallocated_Sector_Ct.
Device: /dev/sdb [SAT], SMART Failure: DATA CHANNEL IMPENDING FAILURE
blk_update_request: I/O error, dev sdb, sector 123456 op 0x0:(READ)
EOF
    while IFS= read -r line; do
        grep -qP -- "${re}" <<<"${line}" && bad+=" [false alarm: ${line}]"
    done <<'EOF'
Device: /dev/sda [SAT], SMART Prefailure Attribute: 1 Raw_Read_Error_Rate changed from 100 to 64
Device: /dev/sda [SAT], SMART Usage Attribute: 194 Temperature_Celsius changed from 64 to 62
eid=7 class=config_sync pool='tanka1'
eid=8 class=pool_import pool='tankb1'
Device: /dev/sda [SAT], opened
EOF
    if [[ -z "${bad}" ]]; then
        check_pass "DiskErrors filter: 8 error lines caught, 5 routine lines ignored"
    else
        check_fail "DiskErrors filter:${bad}"
    fi
}

check_alert_rules() {
    info "Check 9: Grafana has the TAPPaaS alert rules and the webhook contact point (#126)"
    local out want
    # As many as logging.nix defines (each one is an `alertRule {` call), so a
    # new rule does not fail this check until the count here is edited too.
    # The last number: rules whose failed query would act — every rule keeps its
    # last state, the Heartbeat alone goes OK so it stops (#905). Want none.
    # Since ADR-039 the rest are the foundation modules' own (<module>-alerts.json),
    # one group each in the folder "TAPPaaS modules": as many as those files hold.
    # A module rule's uid is <module>-<rule>, so tappaas-cicd's begin with
    # "tappaas-" too: the core count is by uid outside the modules' folder.
    local here mods="" n_mod=0 m
    here="$(dirname "${BASH_SOURCE[0]}")"
    # As many as the applier renders: a security rule only while monitoring is
    # on, a rule with no host in scope not at all, and the module's generated
    # security file (logging-security-alerts.json) with it.
    local ar="${here}/../tappaas-cicd/scripts/tappaas-alert-rules.py" k
    for m in pvehost cluster network backup logging tappaas-cicd; do
        [[ -f "${here}/../${m}/${m}-alerts.json" ]] || continue
        k="$(python3 "${ar}" render "${m}" 2>/dev/null | jq '.rules | length' 2>/dev/null)" \
            || k="$(jq '.rules | length' "${here}/../${m}/${m}-alerts.json")"
        n_mod=$((n_mod + ${k:-0}))
        mods+="${mods:+,}\\\"${m}\\\""
    done
    want="$(grep -c 'alertRule {' "${here}/logging.nix") ${n_mod} 1 0"
    # Asked on the VM itself, with the admin password read there: it never
    # crosses the wire or lands in a log.
    # shellcheck disable=SC2086,SC2016
    out=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" '
        pw=$(sudo cat /etc/secrets/grafana-admin-password 2>/dev/null)
        rules=$(curl -s --max-time 10 -u "admin:${pw}" http://127.0.0.1:3000/api/v1/provisioning/alert-rules)
        r=$(jq -r "[.[] | select((.uid | startswith(\"tappaas-\")) and .folderUID != \"tappaas-modules\")] | length" <<<"${rules}")
        m=$(jq -r "[.[] | select(.folderUID == \"tappaas-modules\" and ([.labels.module] | inside(['"${mods}"'])))] | length" <<<"${rules}")
        e=$(jq -r "[.[] | select((.uid | startswith(\"tappaas-\")) or .folderUID == \"tappaas-modules\")
                   | select(.execErrState != (if .uid == \"tappaas-heartbeat\" then \"OK\" else \"KeepLast\" end))]
                   | length" <<<"${rules}")
        c=$(curl -s --max-time 10 -u "admin:${pw}" http://127.0.0.1:3000/api/v1/provisioning/contact-points \
            | jq -r "[.[] | select(.uid == \"tappaas-site-notify\" and .type == \"webhook\")] | length")
        echo "${r:-?} ${m:-?} ${c:-?} ${e:-?}"' 2>/dev/null) || true
    if [[ "${out}" == "${want}" ]]; then
        check_pass "the heartbeat, ${n_mod} foundation module alert rules, their query-error states and the tappaas-site-notify webhook are provisioned"
    else
        check_fail "alert provisioning incomplete (core rules, module rules, contact points, wrong query-error states: ${out:-no answer}; want ${want})"
    fi
}

check_alert_delivery() {
    info "Check 10: Grafana's token opens the mothership's alert receiver (#126)"
    local code
    # An empty alert list with Grafana's own token: 200 proves the path, the
    # receiver and the token at once, and sends no mail ("nothing to send").
    # shellcheck disable=SC2086,SC2016
    code=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" '
        tok=$(sudo cat /etc/secrets/grafana-alert-webhook-token 2>/dev/null)
        curl -s -o /dev/null -w "%{http_code}" --max-time 10 -X POST \
            -H "Authorization: Bearer ${tok}" -H "Content-Type: application/json" \
            --data "{\"status\":\"firing\",\"alerts\":[]}" \
            http://tappaas-cicd.mgmt.internal:9095/alert' 2>/dev/null) || true
    case "${code}" in
        200) check_pass "the receiver accepts Grafana's token" ;;
        401) check_fail "the receiver refuses Grafana's token — re-run this module's update to deliver it" ;;
        *)   check_fail "the alert receiver is not reachable from ${VMNAME} (HTTP ${code:-none})" ;;
    esac
}

# ── Main ──────────────────────────────────────────────────────────────

# The metrics and trace stores arrive with the logging release that has them. An
# update runs this test before the logging VM is rebuilt, so on the first update
# the VM does not have them yet: that is skipped, not failed. A store that is
# deployed but not answering still fails.
metrics_store_deployed() {
    # shellcheck disable=SC2086
    ssh ${SSH_OPTS} "tappaas@${VM_HOST}" "systemctl cat prometheus.service >/dev/null 2>&1" 2>/dev/null
}

check_metrics() {
    info "Check 11: The metrics store — both Prometheus instances, push and query need a credential, identity from the credential"
    metrics_store_deployed || { info "  the metrics store is not on this logging VM yet; it arrives with this update — skipped"; return 0; }
    # shellcheck source=../tappaas-cicd/lib/metrics-shipping.sh
    . "${METRICS_SHIPPING_LIB:-/home/tappaas/bin/metrics-shipping.sh}"
    local q="https://${VM_HOST}:3121" p="https://${VM_HOST}:3120" code pw now body n id want
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${q}/-/ready" 2>/dev/null || true)"
    [[ "${code}" == "401" ]] && check_pass "Metrics query without a credential refused (401)" \
        || check_fail "Metrics query without a credential got ${code:-no answer}, not 401"
    code="$(metrics_curl_admin -s -o /dev/null -w '%{http_code}' --max-time 10 "${q}/-/ready" 2>/dev/null || true)"
    [[ "${code}" == "200" ]] && check_pass "The metrics store is ready" || check_fail "The metrics store's ready check got ${code:-no answer}"
    code="$(metrics_curl_admin -s -o /dev/null -w '%{http_code}' --max-time 10 "${q}/trends/-/ready" 2>/dev/null || true)"
    [[ "${code}" == "200" ]] && check_pass "The 90-day trends store is ready" || check_fail "The trends store's ready check got ${code:-no answer}"
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST -H 'Content-Type: application/json' "${p}/v1/metrics" --data '{}' 2>/dev/null || true)"
    [[ "${code}" == "401" ]] && check_pass "Metrics push without a credential refused (401)" \
        || check_fail "Metrics push without a credential got ${code:-no answer}, not 401"
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST -H 'Authorization: Token nobody:wrong' "${p}/api/v2/write" --data 'm v=1' 2>/dev/null || true)"
    [[ "${code}" == "401" ]] && check_pass "InfluxDB push with an unknown token refused (401)" \
        || check_fail "InfluxDB push with an unknown token got ${code:-no answer}, not 401"

    if [[ "$(metrics_level)" != off ]]; then
        n="$(metrics_curl_admin -s --max-time 15 -G "${q}/api/v1/query" \
                --data-urlencode 'query=count(count_over_time(proxmox_node_cpustat_cpu{tappaas_ci_id!=""}[5m]))' 2>/dev/null \
             | jq -r '.data.result[0].value[1] // "0"' 2>/dev/null || echo 0)"
        [[ "${n}" =~ ^[0-9]+$ && "${n}" -gt 0 ]] && check_pass "The nodes' numbers arrive with their identity (${n} nodes)" \
            || check_fail "No node series with an identity in 5 min — tappaas-metrics-target.sh pve status"
    fi

    # --purge needs the admin API on both stores: a delete for an id nothing
    # carries changes nothing and answers 204.
    for base in "${q}" "${q}/trends"; do
        code="$(metrics_curl_admin -s -o /dev/null -w '%{http_code}' --max-time 15 -X POST -G "${base}/api/v1/admin/tsdb/delete_series" \
                --data-urlencode 'match[]={tappaas_ci_id="00000000-0000-0000-0000-000000000000"}' 2>/dev/null || true)"
        [[ "${code}" == "204" ]] && check_pass "Series can be purged from ${base##*/} (admin API)" || check_fail "delete_series on ${base} got ${code:-no answer}, not 204"
    done
    # PBS's numbers carry the pbs_ prefix, never a bare measurement name.
    if [[ "$(metrics_pbs_state 2>/dev/null)" == in-sync ]]; then
        n="$(metrics_curl_admin -s --max-time 15 -G "${q}/api/v1/query" --data-urlencode 'query=count({__name__=~"pbs_.+"})' 2>/dev/null | jq -r '.data.result[0].value[1] // "0"' 2>/dev/null || echo 0)"
        b="$(metrics_curl_admin -s --max-time 15 -G "${q}/api/v1/query" --data-urlencode 'query=count({__name__=~"cpustat_.+|memory_.+|datastore_.+"})' 2>/dev/null | jq -r '.data.result[0].value[1] // "0"' 2>/dev/null || echo 0)"
        [[ "${n}" =~ ^[1-9] && "${b}" == "0" ]] && check_pass "PBS's numbers arrive as pbs_* (${n} series)" || check_fail "PBS series: ${n} as pbs_*, ${b} without the prefix"
    fi

    # The deep check: a push with the mothership's credential that claims to be
    # another host, carries a CI id of its own and speaks about a guest. Stored
    # as tappaas-cicd with its CMDB identity; the guest series dropped. The store
    # takes one value a minute, so this waits up to 90 s.
    [[ " ${*} " == *" --deep "* ]] || return 0
    pw="$(cat "${LOG_SHIPPING_CRED_DIR}/tappaas-cicd" 2>/dev/null)"
    [[ -n "${pw}" ]] || { check_fail "No push credential for tappaas-cicd — re-run update-module.sh logging"; return; }
    now="$(date +%s)"
    body="$(jq -nc --arg t "${now}000000000" '{resourceMetrics: [{resource: {attributes: []}, scopeMetrics: [{metrics: [
        {name: "tappaas_test_push", gauge: {dataPoints: [{timeUnixNano: $t, asDouble: 1, attributes: [
            {key: "host", value: {stringValue: "tappaas1"}}, {key: "tappaas_ci_id", value: {stringValue: "spoofed"}}]}]}},
        {name: "tappaas_test_push_guest", gauge: {dataPoints: [{timeUnixNano: $t, asDouble: 1, attributes: [
            {key: "vmid", value: {stringValue: "150"}}]}]}}]}]}]}')"
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -u "tappaas-cicd:${pw}" -H 'Content-Type: application/json' \
            -X POST "${p}/v1/metrics" --data "${body}" 2>/dev/null || true)"
    [[ "${code}" == "200" ]] && check_pass "Authenticated metrics push accepted" || { check_fail "Authenticated metrics push got ${code:-no answer}"; return; }
    want="$(metrics_identity_json 2>/dev/null | jq -r '.hosts["tappaas-cicd"] // ""')"
    for _ in $(seq 18); do
        id="$(metrics_curl_admin -s --max-time 10 -G "${q}/api/v1/query" --data-urlencode 'query=last_over_time(tappaas_test_push[5m])' 2>/dev/null \
              | jq -r '.data.result[] | "\(.metric.host)/\(.metric.tappaas_ci_id // "")"' 2>/dev/null | head -1)"
        [[ -n "${id}" ]] && break
        sleep 5
    done
    if [[ "${id}" == "tappaas-cicd/${want}" && -n "${want}" ]]; then check_pass "The series is stored as host=tappaas-cicd with its own CI id, not the host and id it claimed"
    else check_fail "The test series reads ${id:-nothing}, want tappaas-cicd/${want:-<its CI id>}"; fi
    n="$(metrics_curl_admin -s --max-time 10 -G "${q}/api/v1/query" --data-urlencode 'query=count(last_over_time(tappaas_test_push_guest[5m]))' 2>/dev/null \
         | jq -r '.data.result[0].value[1] // "0"' 2>/dev/null || echo "")"
    [[ "${n}" == "0" ]] && check_pass "A guest's series from a host that is not a node is dropped" \
        || check_fail "A guest series from tappaas-cicd was stored (${n:-query failed})"
}

check_traces() {
    info "Check 12: The trace store runs only while a CI is raised to trace; a span's identity is the sender's"
    # shellcheck source=../tappaas-cicd/lib/metrics-shipping.sh
    . "${METRICS_SHIPPING_LIB:-/home/tappaas/bin/metrics-shipping.sh}"
    local st want p="https://${VM_HOST}:3120" code pw tid now body got
    declare -F metrics_traces_state >/dev/null || { info "  no trace store in this release of the library — skipped"; return 0; }
    metrics_store_deployed || { info "  the trace store is not on this logging VM yet; it arrives with this update — skipped"; return 0; }
    st="$(metrics_traces_state)"; want="$(_ms_traces_wanted)"
    [[ "${st}" == in-sync ]] && check_pass "Tempo and the senders match the raises (${want})" \
        || check_fail "Tempo and the senders do not match the raises (${st}; want ${want}) — tappaas-metrics-target.sh traces apply"
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST -H 'Content-Type: application/json' "${p}/v1/traces" --data '{}' 2>/dev/null || true)"
    [[ "${code}" == "401" ]] && check_pass "Trace push without a credential refused (401)" \
        || check_fail "Trace push without a credential got ${code:-no answer}, not 401"

    # The deep check, only while Tempo runs: a span pushed with the mothership's
    # credential that claims another CI. Its status is ERROR, so the sampling
    # keeps it; stored, it carries tappaas-cicd's CI id and host.
    [[ " ${*} " == *" --deep "* ]] || return 0
    [[ "${want}" == tempo=on* ]] || { info "  no CI is raised to trace: the stored-span check needs one (health-manager perf <ci> --level trace --until 15m)"; return 0; }
    pw="$(cat "${LOG_SHIPPING_CRED_DIR}/tappaas-cicd" 2>/dev/null)"
    [[ -n "${pw}" ]] || { check_fail "No push credential for tappaas-cicd"; return; }
    tid="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    now="$(date +%s)"
    body="$(jq -nc --arg t "${tid}" --arg s "$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')" --arg a "${now}000000000" --arg b "$(( now + 1 ))000000000" '
        {resourceSpans: [{resource: {attributes: [
            {key: "service.name", value: {stringValue: "tappaas-test"}},
            {key: "tappaas.ci.id", value: {stringValue: "spoofed"}},
            {key: "host.name", value: {stringValue: "tappaas1"}}]},
          scopeSpans: [{spans: [{traceId: $t, spanId: $s, name: "trace-check", kind: 2,
            startTimeUnixNano: $a, endTimeUnixNano: $b, status: {code: 2, message: "test"}}]}]}]}')"
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -u "tappaas-cicd:${pw}" -H 'Content-Type: application/json' \
            -X POST "${p}/v1/traces" --data "${body}" 2>/dev/null || true)"
    [[ "${code}" == "200" ]] && check_pass "Authenticated span push accepted" || { check_fail "Authenticated span push got ${code:-no answer}"; return; }
    for _ in $(seq 12); do
        sleep 5
        # shellcheck disable=SC2086
        got="$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" "curl -s --max-time 5 http://127.0.0.1:3200/api/traces/${tid}" 2>/dev/null \
               | jq -r '[((.batches // .resourceSpans // .trace.resourceSpans // [])[]?).resource.attributes[]? | select(.key == "tappaas.ci.id" or .key == "host.name") | "\(.key)=\(.value.stringValue)"] | sort | join(" ")' 2>/dev/null)"
        [[ -n "${got}" ]] && break
    done
    want="$(metrics_identity_json 2>/dev/null | jq -r '.hosts["tappaas-cicd"] // ""')"
    [[ -n "${want}" && "${got}" == "host.name=tappaas-cicd tappaas.ci.id=${want}" ]] \
        && check_pass "The span is stored as tappaas-cicd with its own CI id, not the CI and host it claimed" \
        || check_fail "The test span reads '${got:-not found in Tempo}', want host.name=tappaas-cicd tappaas.ci.id=${want:-<its CI id>}"
}

# CrowdSec runs only while the mothership has written its credentials (the
# site's security monitoring on); then it must be running, not restarting.
check_change_markers() {
    info "Check 13: CMDB changes as annotations — the dashboards ask for them, the mothership may write them (ADR-046 D4.2)"
    # shellcheck source=../tappaas-cicd/lib/metrics-shipping.sh
    . "${METRICS_SHIPPING_LIB:-/home/tappaas/bin/metrics-shipping.sh}"
    declare -F metrics_annotations_credential >/dev/null || { info "  no annotation credential in this release of the library — skipped"; return 0; }
    local uid want got code url
    # Every shipped dashboard carries the built-in annotation query by its CI's tag.
    for uid in tappaas-node tappaas-guest tappaas-pool tappaas-datastore tappaas-service; do
        want='ci:$ci'; [[ "${uid}" == tappaas-pool ]] && want='ci:$node'
        # shellcheck disable=SC2086,SC2016
        got="$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
            'P=$(sudo cat /etc/secrets/grafana-admin-password) && curl -sf --max-time 10 -u "admin:$P" http://127.0.0.1:3000/api/dashboards/uid/'"${uid}" 2>/dev/null \
            | jq -r '[.dashboard.annotations.list[]? | select(.datasource.type == "grafana" and .target.type == "tags") | .target.tags[]] | join(",")' 2>/dev/null || true)"
        [[ "${got}" == "${want}" ]] && check_pass "${uid} shows the annotations tagged ${want}" \
            || check_fail "${uid} has no annotation query for ${want} (got: ${got:-none})"
    done
    # The mothership's token reaches the annotation API over TLS, and nothing without it does.
    url="$(metrics_annotations_url)"
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${url}?limit=1" 2>/dev/null || true)"
    [[ "${code}" == "401" ]] && check_pass "The annotation API without a token refused (401)" \
        || check_fail "The annotation API without a token got ${code:-no answer}, not 401"
    if [[ ! -s "${METRICS_ANNOTATIONS_TOKEN_FILE}" ]]; then
        check_fail "No annotation token at ${METRICS_ANNOTATIONS_TOKEN_FILE} — re-run update-module.sh logging"
        return
    fi
    code="$(printf 'header = "Authorization: Bearer %s"\n' "$(tr -d '\n' < "${METRICS_ANNOTATIONS_TOKEN_FILE}")" \
            | curl -s -o /dev/null -w '%{http_code}' --max-time 10 -K - "${url}?limit=1" 2>/dev/null || true)"
    [[ "${code}" == "200" ]] && check_pass "The mothership's annotation token is accepted over TLS" \
        || check_fail "The annotation token got ${code:-no answer} at ${url} — re-run update-module.sh logging"
}

check_crowdsec() {
    info "Check 14: CrowdSec reads Loki while security monitoring is on"
    # shellcheck disable=SC2086
    if ! ssh ${SSH_OPTS} "tappaas@${VM_HOST}" "sudo test -e /etc/secrets/crowdsec-lapi.yaml" 2>/dev/null; then
        info "  security monitoring is off here (no credentials) — skipped"
        return 0
    fi
    local state="" _
    for _ in $(seq 1 18); do
        # shellcheck disable=SC2086
        state="$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" "systemctl is-active crowdsec" 2>/dev/null)"
        [[ "${state}" == "active" ]] && break
        sleep 5
    done
    if [[ "${state}" == "active" ]]; then
        check_pass "CrowdSec is running"
    else
        check_fail "CrowdSec is ${state:-unknown} — journalctl -u crowdsec on ${VM_HOST}"
    fi
}

main() {
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        usage
        exit 0
    fi

    # No positional module name needed: it defaults to this module (see above).
    # Only a name that was GIVEN but has no config on disk is an error.
    if [[ -n "${ARG_MODULE}" && ! -f "${CONFIG_DIR}/${ARG_MODULE}.json" ]]; then
        error "Module '${ARG_MODULE}' has no config at ${CONFIG_DIR}/${ARG_MODULE}.json"
        usage
        exit 1
    fi

    info "=== logging Health Check ==="
    info "VM: ${VMNAME} (VMID: ${VMID}) at ${VM_HOST}"
    echo ""

    check_disk_filter
    check_ssh
    check_loki_ready
    check_loki_metrics
    check_grafana_http
    check_grafana_health
    check_alloy_metrics
    check_syslog_port
    check_push_receiver
    check_tls
    check_loki_query
    check_alert_rules
    check_alert_delivery
    check_metrics "$@"
    check_traces "$@"
    check_change_markers
    check_crowdsec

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
