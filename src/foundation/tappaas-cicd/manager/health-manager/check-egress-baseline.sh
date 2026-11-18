#!/usr/bin/env bash
#
# check-egress-baseline.sh — a guest that talks to the internet on a port it
# has not used in the last 7 days (ADR-050 P3, the flow baseline).
#
# Every TAPPaaS firewall rule logs (log=1), so each connection a guest opens
# through its zone's pass to the internet is a filterlog line in Loki. Hourly,
# this asks Loki which guest opened which protocol and port to a public IPv4
# address in the last hour, and compares that with what each guest used in the
# last 7 days (a state file here). A pair not in it is logged as
#   tappaas-egress-new: host=<guest> ci=<CI id> port=<proto>/<port> count=<n>
# which logging's NewEgressPort rule raises on the guest's CI (it sets host and
# tappaas_ci_id from the line). The first 7 days only learn.
#
# Only guests with a CI and an address are looked at: clients in a client zone
# are not CIs, and their browsing is not a baseline. IPv6 is left out: the
# site's own clients use global addresses, which filterlog cannot tell from
# the internet's without the zone's prefix.
#
# Usage: check-egress-baseline.sh [--dry-run]
#   TAPPAAS_EGRESS_STATE  the state file (default /var/lib/tappaas/egress-baseline.json)
#   TAPPAAS_EGRESS_LEARN_DAYS  days that only learn (default 7)
set -uo pipefail

DRY=0; [[ "${1:-}" == "--dry-run" ]] && DRY=1
BIN="${TAPPAAS_BIN:-/home/tappaas/bin}"
# shellcheck source=../../lib/metrics-shipping.sh
. "${METRICS_SHIPPING_LIB:-${BIN}/metrics-shipping.sh}"

STATE="${TAPPAAS_EGRESS_STATE:-/var/lib/tappaas/egress-baseline.json}"
LEARN_DAYS="${TAPPAAS_EGRESS_LEARN_DAYS:-7}"
KEEP_DAYS=7
PRIVATE='^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|127\.|169\.254\.|22[4-9]\.|23[0-9]\.|2[45][0-9]\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)'
# filterlog's CSV for IPv4: rule,sub,anchor,label,iface,reason,action,dir,4,tos,
# ecn,ttl,id,offset,flags,protonum,proto,length,src,dst,sport,dport,...
RE4='^[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,pass,in,4,[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,(?P<proto>tcp|udp),[^,]*,(?P<src>[^,]*),(?P<dst>[^,]*),[^,]*,(?P<dport>[0-9]+)'

# The guests: address → "name ci", from config/ (vmname, zone0) and the CMDB's
# identity map. Printed as JSON {ip: {host, ci}}.
egress_guests() {
    local map cfg f n z ip id out='{}'
    map="$(metrics_identity_json 2>/dev/null)" || return 1
    cfg="$(_ls_config_dir)"
    for f in "${cfg}"/*.json; do
        n="$(jq -r 'select(type == "object") | .vmname // empty' "${f}" 2>/dev/null)" || continue
        z="$(jq -r 'select(type == "object") | .zone0 // empty' "${f}" 2>/dev/null)" || continue
        [[ "${n}" =~ ^[A-Za-z0-9-]+$ && "${z}" =~ ^[A-Za-z0-9-]+$ ]] || continue
        id="$(jq -r --arg n "${n}" '.hosts[$n] // empty' <<<"${map}")"
        [[ -n "${id}" ]] || continue
        ip="$(getent ahostsv4 "${n}.${z}.internal" 2>/dev/null | awk '{print $1; exit}')"
        [[ "${ip}" =~ ^[0-9.]+$ ]] || continue
        out="$(jq -c --arg ip "${ip}" --arg n "${n}" --arg id "${id}" '. + {($ip): {host: $n, ci: $id}}' <<<"${out}")"
    done
    printf '%s\n' "${out}"
}

# The query: per guest address, protocol and port, the connections to a public
# address in the last hour. A label filter's regex matches the whole value.
egress_query() {
    local guests="$1" ips
    ips="$(jq -r 'keys | map(gsub("\\."; "\\.")) | join("|")' <<<"${guests}")"
    [[ -n "${ips}" ]] || return 1
    printf 'sum by (src, proto, dport) (count_over_time({source="opnsense", unit="filterlog"} |= ",pass,in,4," | regexp `%s` | src =~ `^(%s)$` | dst !~ `%s` [1h]))' \
        "${RE4}" "${ips}" "${PRIVATE}.*"
}

# Pure: the new pairs, and the state after this hour.
#   egress_compare <state> <loki result> <guests> <now epoch> → {"new": [...], "state": {...}}
egress_compare() {
    jq -nc --argjson st "$1" --argjson res "$2" --argjson g "$3" --argjson now "$4" \
           --argjson learn "${LEARN_DAYS}" --argjson keep "${KEEP_DAYS}" '
        ($st.started // $now) as $started
        | ([$res[] | select($g[.metric.src]) | {key: ($g[.metric.src].ci + "|" + .metric.proto + "/" + .metric.dport),
             host: $g[.metric.src].host, ci: $g[.metric.src].ci, port: (.metric.proto + "/" + .metric.dport),
             count: (.value[1] | tonumber | floor)}]) as $now_pairs
        | (($st.seen // {}) | with_entries(select(.value >= $now - $keep * 86400))) as $kept
        | {new: (if $now - $started >= $learn * 86400 then [$now_pairs[] | select($kept[.key] == null)] else [] end),
           state: {version: 1, started: $started, seen: ($kept + ([$now_pairs[] | {(.key): $now}] | add // {}))}}'
}

main() {
    if [[ "$(security_monitoring)" != on ]]; then
        [[ -f "${STATE}" ]] && rm -f "${STATE}"
        return 0
    fi
    [[ -f "$(_ls_config_dir)/logging.json" ]] || return 0
    local guests q res st out now
    guests="$(egress_guests)" || { echo "egress baseline: the CMDB's identities could not be read" >&2; return 1; }
    q="$(egress_query "${guests}")" || return 0
    res="$(log_shipping_curl_admin -sfG --max-time 120 "$(log_shipping_query_url)/loki/api/v1/query" \
        --data-urlencode "query=${q}" | jq -c '.data.result // empty')" || res=""
    [[ -n "${res}" ]] || { echo "egress baseline: Loki did not answer" >&2; return 1; }
    st="$(cat "${STATE}" 2>/dev/null || echo '{}')"; jq -e 'type == "object"' <<<"${st}" >/dev/null 2>&1 || st='{}'
    now="$(date +%s)"
    out="$(egress_compare "${st}" "${res}" "${guests}" "${now}")" || return 1
    jq -r '.new[] | "tappaas-egress-new: host=\(.host) ci=\(.ci) port=\(.port) count=\(.count)"' <<<"${out}"
    [[ "${DRY}" -eq 1 ]] && return 0
    mkdir -p "$(dirname "${STATE}")" && jq -c '.state' <<<"${out}" > "${STATE}.tmp" && mv -f "${STATE}.tmp" "${STATE}"
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] && main "$@"
