#!/usr/bin/env bash
#
# tappaas-unit-notice.sh — mail when a check unit fails, and when it runs clean again.
#
# For a check whose failure the logs cannot report (#946): check-siem-coverage
# fails when Loki does not answer, and a failure that only reaches the journal
# reaches Loki — the one thing that is down. So the unit's OnFailure and
# OnSuccess start tappaas-unit-notice@<unit>.service, which runs this with the
# unit's name; systemd passes the result (MONITOR_SERVICE_RESULT, …):
#
#   failed   "ALERT: <unit> failed: <its last line>", once per condition (key
#            unit:<unit>, kept by site-notify.sh); a failure while it is open
#            and was delivered says nothing more. One that was not delivered
#            (queued on a node) is handed to site-notify.sh again, which says
#            whether it has gone out since, without a second copy.
#   success  "RESOLVED: <unit> runs clean again", only while the ALERT is open,
#            as a reply to it.
#
# Usage: tappaas-unit-notice.sh <unit> [--result success|failed]
#   --result overrides MONITOR_SERVICE_RESULT (tests, a manual run)
#
# Environment (tests):
#   TAPPAAS_NOTIFY_CMD     the mailer (default /home/tappaas/bin/site-notify.sh)
#   TAPPAAS_ALERT_STATE    site-notify.sh's open conditions (default /var/lib/tappaas/alerts-open)
#   TAPPAAS_ALERT_BREADCRUMB  (default /home/tappaas/config/alerts.log)
#   TAPPAAS_UNIT_JOURNAL   prints the run's journal (default: journalctl for the invocation)
#
# Exit: 0 nothing to say, or the notice went out · 1 it did not go out, or is
# queued and not delivered · 2 bad arguments
set -uo pipefail

UNIT=""; RESULT="${MONITOR_SERVICE_RESULT:-}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --result) RESULT="${2:-}"; shift 2 ;;
        -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
        -*) echo "unit-notice: unknown option: $1" >&2; exit 2 ;;
        *) UNIT="$1"; shift ;;
    esac
done
UNIT="${UNIT%.service}"
[[ "${UNIT}" =~ ^[A-Za-z0-9@_.:-]{1,100}$ ]] || { echo "usage: $0 <unit> [--result success|failed]" >&2; exit 2; }

# systemd passes no MONITOR_* variables when the same notice unit is in both
# OnFailure= and OnSuccess= ("multiple trigger source candidates … skipping"),
# and an empty result must never read as a failure: every clean run would mail
# an ALERT. So ask the unit itself — its Result and InvocationID are final by
# the time OnFailure/OnSuccess start this.
if [[ -z "${RESULT}" || -z "${MONITOR_INVOCATION_ID:-}" ]]; then
    _show="$(${TAPPAAS_SYSTEMCTL:-systemctl} show -p Result -p InvocationID "${UNIT}.service" 2>/dev/null || true)"
    if [[ -z "${RESULT}" ]]; then
        RESULT="$(sed -n 's/^Result=//p' <<<"${_show}")"
        [[ -n "${RESULT}" ]] || { echo "unit-notice: cannot tell how ${UNIT} ended — nothing sent" >&2; exit 1; }
    fi
    [[ -n "${MONITOR_INVOCATION_ID:-}" ]] || MONITOR_INVOCATION_ID="$(sed -n 's/^InvocationID=//p' <<<"${_show}")"
fi

NOTIFY="${TAPPAAS_NOTIFY_CMD:-/home/tappaas/bin/site-notify.sh}"
STATE_DIR="${TAPPAAS_ALERT_STATE:-/var/lib/tappaas/alerts-open}"
BREADCRUMB="${TAPPAAS_ALERT_BREADCRUMB:-/home/tappaas/config/alerts.log}"
KEY="unit:${UNIT//@/-}"
OPEN="${STATE_DIR}/${KEY}"
host="$(hostname 2>/dev/null || echo tappaas-cicd)"

notice() {  # notice <subject> [site-notify options…] — body on stdin
    local subject="$1"; shift
    "${NOTIFY}" --subject "${subject}" --what "${UNIT} notice" --breadcrumb "${BREADCRUMB}" --key "${KEY}" "$@"
}

if [[ "${RESULT}" == success ]]; then
    # Nothing open is the common case: every clean run asks.
    [[ -f "${OPEN}" ]] || exit 0
    since="$(jq -r '.sent // empty' "${OPEN}" 2>/dev/null || true)"
    if notice "RESOLVED: ${UNIT} runs clean again" --resolve <<EOF
${UNIT} on ${host} completed cleanly at $(date '+%Y-%m-%d %H:%M %Z').
${since:+It had failed since ${since}.}

Sent by tappaas-unit-notice.
EOF
    then
        echo "unit-notice: ${UNIT} runs clean again — notified"
        exit 0
    fi
    echo "unit-notice: ${UNIT} runs clean again, but the notice is not delivered" >&2
    exit 1
fi

# A failure. One notice per condition: open and delivered is told already.
if [[ -f "${OPEN}" ]]; then
    delivery="$(jq -r '.delivery // "delivered"' "${OPEN}" 2>/dev/null || echo delivered)"
    if [[ "${delivery}" != queued && "${delivery}" != bounced ]]; then
        echo "unit-notice: ${UNIT} failed again; notified already"
        exit 0
    fi
fi

journal() {
    if [[ -n "${TAPPAAS_UNIT_JOURNAL:-}" ]]; then ${TAPPAAS_UNIT_JOURNAL}; return; fi
    if [[ -n "${MONITOR_INVOCATION_ID:-}" ]]; then
        journalctl -q -o cat --no-pager "_SYSTEMD_INVOCATION_ID=${MONITOR_INVOCATION_ID}" -n 40 2>/dev/null
    else
        # By unit, systemd's own lines about it come too ("Triggering OnSuccess=…"):
        # keep only what the unit's processes wrote.
        journalctl -q -o json --no-pager -u "${UNIT}.service" -n 60 --since "-1d" 2>/dev/null \
            | jq -r 'select(._PID != "1") | .MESSAGE | if type == "array" then implode else . end' 2>/dev/null
    fi
}
lines="$(journal | tail -n 40)"
last="$(grep -v '^[[:space:]]*$' <<<"${lines}" | tail -n 1 | tr -d '\r\n' | LC_ALL=C tr -c '[:print:]' ' ' | cut -c1-120)"
result="${RESULT:-failed}"

if notice "ALERT: ${UNIT} failed${last:+: ${last}}" <<EOF
${UNIT} on ${host} failed (result ${result}${MONITOR_EXIT_STATUS:+, exit ${MONITOR_EXIT_STATUS}}).
This failure is mailed directly: a failure that only reaches the journal goes
to Loki, which may be what is down.

The last lines of the run:
${lines:-(no journal lines)}

Look further: journalctl -u ${UNIT}
Run it again: sudo systemctl start ${UNIT}
One RESOLVED follows when it runs clean again. Sent by tappaas-unit-notice.
EOF
then
    echo "unit-notice: ${UNIT} failed — notified"
    exit 0
else
    rc=$?
fi
if [[ ${rc} -eq 3 ]]; then
    echo "unit-notice: ${UNIT} failed — the notice is queued, not delivered" >&2
else
    echo "unit-notice: ${UNIT} failed — the notice did NOT go out" >&2
fi
exit 1
