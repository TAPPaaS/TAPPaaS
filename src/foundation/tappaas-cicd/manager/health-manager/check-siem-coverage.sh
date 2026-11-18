#!/usr/bin/env bash
#
# check-siem-coverage.sh — the security monitoring's coverage report (ADR-050
# D9: the sweep's siem source).
#
# Daily: every instance config/ says ships its logs (logging:logs), against
# what Loki holds. Each is covered when it wrote a line in the last 6 hours
# and, for a NixOS guest, when its audit rules are loaded. One that is not is
# logged as
#   tappaas-siem-unmonitored: host=<name> ci=<CI id> why=<no-logs|no-audit-rules>
# which logging's UnmonitoredHost rule raises on it. A host that writes to
# Loki with no CI is listed in the report, not removed: its push credential
# is the logging module's to take back. The report is
# /var/lib/tappaas/siem-coverage.json.
#
# Usage: check-siem-coverage.sh [--dry-run]
set -uo pipefail

DRY=0; [[ "${1:-}" == "--dry-run" ]] && DRY=1
BIN="${TAPPAAS_BIN:-/home/tappaas/bin}"
# shellcheck source=../../lib/metrics-shipping.sh
. "${METRICS_SHIPPING_LIB:-${BIN}/metrics-shipping.sh}"

REPORT="${TAPPAAS_SIEM_COVERAGE:-/var/lib/tappaas/siem-coverage.json}"
GUEST_SSH="${GUEST_SSH:-ssh -n -o BatchMode=yes -o ConnectTimeout=8}"

# The instances that ship: {host: {module, kind, fqdn}}, kind nixos | debian |
# opnsense | node.
siem_expected() {
    local cfg f m host zone kind os out='{}'
    cfg="$(_ls_config_dir)"
    for f in "${cfg}"/*.json; do
        m="$(basename "${f}" .json)"
        [[ "${m}" =~ ^[A-Za-z0-9-]+$ ]] || continue
        jq -e 'type == "object" and (.vmname // .moduleSource // .location) != null' "${f}" >/dev/null 2>&1 || continue
        log_shipping_wanted "${m}" 2>/dev/null || continue
        kind="$(log_shipping_syslog_kind "${m}")"
        host="$(jq -r '.vmname // empty' "${f}")"; host="${host:-${m}}"
        zone="$(jq -r '.zone0 // "mgmt"' "${f}")"
        if [[ -z "${kind}" ]]; then
            os="$(jq -r '.os // .template // ""' "${f}")"
            [[ "${os}" == debian ]] && kind=debian || kind=nixos
        fi
        out="$(jq -c --arg h "${host}" --arg m "${m}" --arg k "${kind}" --arg q "${host}.${zone}.internal" '. + {($h): {module: $m, kind: $k, fqdn: $q}}' <<<"${out}")"
    done
    printf '%s\n' "${out}"
}

# Pure: the report and the lines, from what is expected, the hosts Loki saw,
# the identity map and the audit answers ({host: true|false}).
#   siem_report <expected> <loki hosts> <map> <audit> <now iso> → {report, lines}
siem_report() {
    jq -nc --argjson exp "$1" --argjson seen "$2" --argjson map "$3" --argjson audit "$4" --arg now "$5" '
        ($map.hosts // {}) as $ci
        | ([$exp | to_entries[] | .key as $h | .value + {host: $h, ci: ($ci[$h] // ""),
             logs: ($seen | index($h) != null),
             audit: (if .value.kind == "nixos" then ($audit[$h] // false) else null end)}]) as $rows
        | {report: {time: $now, hosts: ($rows | map({(.host): {module, kind, ci, logs, audit}}) | add // {}),
                    unknown: [$seen[] | select(($ci[.] // null) == null and ($exp[.] // null) == null)]},
           lines: [$rows[] | select(.ci != "") | select((.logs | not) or (.audit == false))
                   | "tappaas-siem-unmonitored: host=\(.host) ci=\(.ci) why=\(if .logs | not then "no-logs" else "no-audit-rules" end)"]}'
}

main() {
    if [[ "$(security_monitoring)" != on ]]; then
        rm -f "${REPORT}"
        return 0
    fi
    [[ -f "$(_ls_config_dir)/logging.json" ]] || return 0
    local exp seen map audit='{}' h q out
    exp="$(siem_expected)"
    # The hosts with a stream in the last 6 hours: the index answers, no lines are read.
    seen="$(log_shipping_curl_admin -sfG --max-time 60 "$(log_shipping_query_url)/loki/api/v1/label/host/values" \
        --data-urlencode 'since=6h' | jq -ce '.data | sort')" || { echo "coverage: Loki did not answer" >&2; return 1; }
    map="$(metrics_identity_json 2>/dev/null)" || map='{}'
    while IFS=$'\t' read -r h q; do
        [[ -n "${h}" ]] || continue
        if ${GUEST_SSH} "tappaas@${q}" "sudo -n auditctl -l 2>/dev/null | grep -q 'key=tappaas-'" 2>/dev/null; then
            audit="$(jq -c --arg h "${h}" '. + {($h): true}' <<<"${audit}")"
        fi
    done < <(jq -r 'to_entries[] | select(.value.kind == "nixos") | [.key, .value.fqdn] | @tsv' <<<"${exp}")
    out="$(siem_report "${exp}" "${seen}" "${map}" "${audit}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")" || return 1
    jq -r '.lines[]' <<<"${out}"
    [[ "${DRY}" -eq 1 ]] && { jq '.report' <<<"${out}" >&2; return 0; }
    jq '.report' <<<"${out}" > "${REPORT}.tmp" && mv -f "${REPORT}.tmp" "${REPORT}"
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] && main "$@"
