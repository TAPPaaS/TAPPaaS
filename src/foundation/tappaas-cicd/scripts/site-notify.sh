#!/usr/bin/env bash
# site-notify.sh — mail the site owner through a Proxmox node (ADR-007e v1.3).
#
# The site notification target: the notice goes to site.json `email` through a
# Proxmox node's own mail system (postfix/sendmail, the channel PVE already uses
# for its own mail) — the cicd has no mailer, and a notice that stays on the
# cicd reaches no one. Nodes are tried in order until one accepts the mail.
# The failed-sweep notice (#651), the log alerts (#126) and the security scan
# (ADR-011) send through it.
#
# An ALERT and its RESOLVED are one condition, named by --key (#883): the alert
# is recorded as open, and a --resolve for that key is sent only while it is
# open — as a reply to the alert, so a mail client threads the two — and then
# closes it. A --resolve for a key that is not open sends nothing.
#
# Usage: site-notify.sh --subject <text> [--what <label>] [--breadcrumb FILE]
#                       [--to ADDR] [--attach FILE] [--key K [--resolve]] [--dry-run] < body
#        site-notify.sh --list-open
#   --subject     what follows "[TAPPaaS <site>] " in the Subject header
#   --what        how the log and breadcrumb name the notice (default "notice")
#   --breadcrumb  append a timestamped line saying whether it was sent
#   --to          one address instead of site.json `email` (a test, a forward)
#   --attach      attach FILE (a support bundle, tappaas-support-bundle.sh); the
#                 body then says to forward it to site.json `supportEmail`.
#                 Over 5 MB it is not attached and the body says where it is.
#   --key         the condition this notice is about (letters, digits, . _ : @ -)
#   --resolve     it has cleared: send only if the key is open, then close it
#   --list-open   print the open keys, one per line: key, first sent, subject
#   --dry-run     print the mail instead of sending it (records nothing)
# The body is read from stdin; a "Site: … — host …" line is put in front of it.
#
# Handing the mail to a node is not delivering it (#946): a node whose ISP
# blocks outbound port 25 takes the mail and keeps it in its queue. So after the
# hand-off this asks the node's Postfix what became of the message (its mail log,
# by Message-ID → queue id → status, and its queue), waiting up to
# TAPPAAS_NOTIFY_WAIT seconds:
#   delivered             "sent to … through <node>", exit 0
#   deferred / in queue   "queued, not delivered (<reason>)", exit 3
#   bounced               "rejected, not delivered (<reason>)", exit 3
#   no record in the log  "handed to <node>, delivery not confirmed", exit 0
# A keyed notice remembers its last attempt in its state file. While that copy
# is still in a node's queue, or bounced less than TAPPAAS_NOTIFY_RETRY seconds
# ago, a repeat is not handed over again (exit 3): a caller that retries every
# few minutes does not fill the queue. Once it has gone out, the repeat says so
# and exits 0 without a second copy.
#
# Environment:
#   TAPPAAS_CONFIG_DIR   config dir (default /home/tappaas/config; tests)
#   TAPPAAS_NOTIFY_SSH   ssh command (default ssh; tests)
#   TAPPAAS_NOTIFY_NODES space-separated node names (default: the site's nodes; tests)
#   TAPPAAS_ALERT_STATE  where open keys are kept (default /var/lib/tappaas/alerts-open)
#   TAPPAAS_NOTIFY_WAIT  seconds to wait for the node to deliver (default 20)
#   TAPPAAS_NOTIFY_RETRY seconds before a bounced keyed notice is sent again (default 3600)
#   TAPPAAS_NOTIFY_MAILLOG  the node's mail log besides its journal (default /var/log/mail.log)
#   TAPPAAS_NOW          the time, in epoch seconds (tests)
#
# Exit codes: 0 delivered (or not confirmed, or nothing to send to, or nothing
# open to resolve), 1 no node accepted the mail or the address is not a single
# address, 2 bad arguments, 3 a node took the mail but it is not delivered
# (queued or bounced) — callers count that as not delivered.

set -euo pipefail

CONFIG_DIR="${TAPPAAS_CONFIG_DIR:-/home/tappaas/config}"
SSH="${TAPPAAS_NOTIFY_SSH:-ssh}"
STATE_DIR="${TAPPAAS_ALERT_STATE:-/var/lib/tappaas/alerts-open}"
WAIT="${TAPPAAS_NOTIFY_WAIT:-20}"
RETRY="${TAPPAAS_NOTIFY_RETRY:-3600}"
MAILLOG="${TAPPAAS_NOTIFY_MAILLOG:-/var/log/mail.log}"
NOW="${TAPPAAS_NOW:-$(date +%s)}"
[[ "${WAIT}" =~ ^[0-9]+$ ]] || WAIT=20
[[ "${RETRY}" =~ ^[0-9]+$ ]] || RETRY=3600
DRY_RUN=0
SUBJECT=""
WHAT="notice"
BREADCRUMB=""
TO=""
ATTACH=""
KEY=""
RESOLVE=0
LIST_OPEN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --subject)    SUBJECT="${2:-}"; shift 2 ;;
        --what)       WHAT="${2:-}"; shift 2 ;;
        --breadcrumb) BREADCRUMB="${2:-}"; shift 2 ;;
        --to)         TO="${2:-}"; shift 2 ;;
        --attach)     ATTACH="${2:-}"; shift 2 ;;
        --key)        KEY="${2:-}"; shift 2 ;;
        --resolve)    RESOLVE=1; shift ;;
        --list-open)  LIST_OPEN=1; shift ;;
        --dry-run)    DRY_RUN=1; shift ;;
        -h|--help)    sed -n '2,62p' "$0"; exit 0 ;;
        *) echo "site-notify: unknown option: $1" >&2; exit 2 ;;
    esac
done

if [[ "${LIST_OPEN}" -eq 1 ]]; then
    for f in "${STATE_DIR}"/*; do
        [[ -f "${f}" ]] || continue
        jq -r '[.key, .sent, .subject] | @tsv' "${f}" 2>/dev/null || true
    done
    exit 0
fi

[[ -n "${SUBJECT}" ]] || { echo "site-notify: --subject is required" >&2; exit 2; }
# It names a file under STATE_DIR: no slash, no leading dot.
if [[ -n "${KEY}" ]] && ! [[ "${KEY}" =~ ^[A-Za-z0-9_@-][A-Za-z0-9_.:@-]{0,127}$ ]]; then
    echo "site-notify: --key must be letters, digits and . _ : @ - (at most 128)" >&2; exit 2
fi
[[ "${RESOLVE}" -eq 0 || -n "${KEY}" ]] || { echo "site-notify: --resolve needs --key" >&2; exit 2; }
[[ -z "${ATTACH}" || -r "${ATTACH}" ]] || { echo "site-notify: --attach: cannot read ${ATTACH}" >&2; exit 2; }
# It goes into a header: one line of printable characters.
SUBJECT="$(printf '%s' "${SUBJECT}" | tr -d '\r\n' | tr -c '[:print:]' ' ')"
BODY="$(cat)"

log() { echo "site-notify: $*"; }
breadcrumb() { [[ -n "${BREADCRUMB}" ]] || return 0; printf '%s %s\n' "$(date -Is)" "$*" >> "${BREADCRUMB}" 2>/dev/null || true; }
single_address() { [[ "$1" =~ ^[^@[:space:]\<\>,\;\"\(\)]+@[^@[:space:]\<\>,\;\"\(\)]+$ ]]; }

# A resolve with nothing open is the common case (every good sweep asks): it
# needs no site.json, no node and no mail.
STATE_FILE="${KEY:+${STATE_DIR}/${KEY}}"
if [[ "${RESOLVE}" -eq 1 && ! -f "${STATE_FILE}" ]]; then
    log "nothing open for ${KEY} — ${WHAT} not sent"
    exit 0
fi

SITE="${CONFIG_DIR}/site.json"
to="${TO:-$(jq -r '.email // empty' "${SITE}" 2>/dev/null || true)}"
support="$(jq -r '.supportEmail // empty' "${SITE}" 2>/dev/null || true)"
single_address "${support}" || support=""
site_name="$(jq -r '.name // empty' "${SITE}" 2>/dev/null || true)"
# It goes into the Subject header: a site code, or nothing.
[[ "${site_name}" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || site_name=""

# The site's public domain, which is what tells one site from another in an
# inbox: a site code like "rossen" and a host like "tappaas-cicd" look the same
# from every installation. It lives on the environments, not on the site — take
# the default environment's primary domain, else mgmt's, else the domain of the
# address the notice goes to.
site_domain=""
for _envname in "$(jq -r '.defaultEnvironment // empty' "${SITE}" 2>/dev/null || true)" mgmt; do
    [[ -n "${_envname}" ]] || continue
    _envfile="${CONFIG_DIR}/environments/${_envname}.json"
    [[ -f "${_envfile}" ]] || continue
    site_domain="$(jq -r '.domains.primary // empty' "${_envfile}" 2>/dev/null || true)"
    # `[[ … ]] && break` would end the SCRIPT under set -e on the last iteration.
    if [[ -n "${site_domain}" ]]; then break; fi
done
[[ -n "${site_domain}" ]] || site_domain="${to##*@}"
# It becomes part of a mail header: a hostname, or nothing.
[[ "${site_domain}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]] || site_domain=""
if [[ -z "${to}" ]]; then
    log "site.json has no email — ${WHAT} not sent (set one: site-manager site modify --email <address>)"
    breadcrumb "${WHAT} NOT sent: site.json has no email"
    exit 0
fi
# It becomes a mail header: one plain address or nothing.
if ! single_address "${to}"; then
    log "${TO:+--to}${TO:-site.json email} is not a single address — ${WHAT} not sent"
    breadcrumb "${WHAT} NOT sent: ${TO:+--to}${TO:-site.json email} is not a single address"
    exit 1
fi

if [[ -n "${TAPPAAS_NOTIFY_NODES:-}" ]]; then
    read -r -a nodes <<<"${TAPPAAS_NOTIFY_NODES}"
else
    # The cluster's nodes (their pvehost instances, cluster-nodes.sh).
    for _cnl in "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../lib/cluster-nodes.sh" /home/tappaas/bin/cluster-nodes.sh; do
        # shellcheck source=/dev/null
        [[ -r "${_cnl}" ]] && { . "${_cnl}"; break; }
    done
    nodes=()
    declare -F tappaas_cluster_nodes >/dev/null 2>&1 \
        && mapfile -t nodes < <(tappaas_cluster_nodes "${CONFIG_DIR}" 2>/dev/null | grep -E '^[A-Za-z0-9_-]+$')
    [[ ${#nodes[@]} -gt 0 ]] || nodes=(tappaas1)
fi

host="$(hostname 2>/dev/null || echo tappaas-cicd)"
# The domain leads: it is the one part of this that names THIS installation.
_label="${site_domain:-${site_name}}"
subject="[TAPPaaS${_label:+ ${_label}}] ${SUBJECT}"
body="Site: ${site_name:-(unnamed)}${site_domain:+ (${site_domain})} — host ${host}

${BODY}"

# ── the attachment (#883) ─────────────────────────────────────────────
MAX_ATTACH=$(( 5 * 1024 * 1024 ))
attach_name=""
if [[ -n "${ATTACH}" ]]; then
    attach_name="$(printf '%s' "$(basename "${ATTACH}")" | tr -c 'A-Za-z0-9._-' '_')"
    size="$(stat -c %s "${ATTACH}" 2>/dev/null || stat -f %z "${ATTACH}")"
    if (( size > MAX_ATTACH )); then
        body+="

The support bundle is too large to mail ($(( size / 1024 )) KB): it is on
${host} at ${ATTACH}."
        attach_name=""
    else
        body+="

--
Attached: ${attach_name}, a support bundle — the logs of this event and the
site's configuration with personal data and secrets removed (manifest.json in
it lists what is there and what was removed).
To have the TAPPaaS maintainers look at it, forward this mail with its
attachment to ${support:-your TAPPaaS support contact}."
    fi
fi

# ── threading an ALERT and its RESOLVED (#883) ────────────────────────
# Every mail carries a Message-ID of ours: it is how the node's mail log is
# asked what became of it (#946).
_tag="${KEY:-${WHAT}}"
msgid="<$(date +%s).$$.${RANDOM}.${_tag//[^A-Za-z0-9.-]/-}@${site_domain:-tappaas.invalid}>"
reply_to=""
if [[ -n "${KEY}" ]]; then
    [[ -f "${STATE_FILE}" ]] && reply_to="$(jq -r '.message_id // empty' "${STATE_FILE}" 2>/dev/null || true)"
    [[ "${reply_to}" =~ ^\<[^[:space:]\<\>]+\>$ ]] || reply_to=""
fi
record_open() {  # record_open <delivery: delivered|queued|bounced|unconfirmed> <node> <queue id> <reason>
    [[ -n "${KEY}" ]] || return 0
    if [[ "${RESOLVE}" -eq 1 ]]; then rm -f "${STATE_FILE}"; return 0; fi
    mkdir -p "${STATE_DIR}" 2>/dev/null || true
    # A repeat keeps the first alert: replies thread to it, and "sent" is when
    # the condition began to be reported. The last attempt is what changes.
    local prev='{}'
    [[ -f "${STATE_FILE}" ]] && prev="$(cat "${STATE_FILE}" 2>/dev/null || echo '{}')"
    if jq --arg key "${KEY}" --arg sent "$(date -Is)" --arg subject "${subject}" --arg id "${msgid}" \
          --arg delivery "$1" --arg node "$2" --arg qid "$3" --arg reason "$4" --argjson at "${NOW}" \
          '{key: $key, sent: $sent, subject: $subject, message_id: $id} + . +
           {delivery: $delivery, node: $node, queue_id: $qid, reason: $reason, attempted: $at}' \
          <<<"${prev}" > "${STATE_FILE}.new" 2>/dev/null && mv "${STATE_FILE}.new" "${STATE_FILE}"; then
        return 0
    fi
    rm -f "${STATE_FILE}.new"; log "could not record ${KEY} as open (${STATE_DIR})"
}

# The mail: headers, then a plain body or, with an attachment, multipart/mixed.
compose() {  # compose <from header line or "">
    printf 'To: %s\n%sSubject: %s\n' "${to}" "$1" "${subject}"
    [[ -n "${msgid}" ]] && printf 'Message-ID: %s\n' "${msgid}"
    [[ -n "${reply_to}" ]] && printf 'In-Reply-To: %s\nReferences: %s\n' "${reply_to}" "${reply_to}"
    if [[ -z "${attach_name}" ]]; then
        printf 'Content-Type: text/plain; charset=UTF-8\n\n%s\n' "${body}"
        return
    fi
    local b
    b="tappaas-$(date +%s)-$$"
    printf 'MIME-Version: 1.0\nContent-Type: multipart/mixed; boundary="%s"\n\n' "${b}"
    printf -- '--%s\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n\n%s\n\n' "${b}" "${body}"
    printf -- '--%s\nContent-Type: application/gzip; name="%s"\nContent-Transfer-Encoding: base64\n' "${b}" "${attach_name}"
    printf 'Content-Disposition: attachment; filename="%s"\n\n' "${attach_name}"
    base64 -w 76 "${ATTACH}" 2>/dev/null || base64 -b 76 -i "${ATTACH}"
    printf -- '\n--%s--\n' "${b}"
}

ssh_node() {
    "${SSH}" -n -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none \
        "root@$1.mgmt.internal" "$2"
}

# What became of one message on a node: its Postfix mail log (the journal's mail
# facility, and the mail log file where rsyslog writes one) and its queue. Asked
# by Message-ID (just handed over) or by queue id (an earlier attempt). Prints
# qid=, status= (sent|deferred|bounced|expired|queued|unknown) and reason=.
# It waits up to <wait> seconds for an answer: a status line in the log, or the
# deferral reason in the queue.
# shellcheck disable=SC2016
PROBE='
by="$1"; want="$2"; wait="${3:-0}"; maillog="${4:-/var/log/mail.log}"
logs() {
    journalctl -q -o cat --no-pager --since "-6h" SYSLOG_FACILITY=2 2>/dev/null
    [ -r "${maillog}" ] && tail -n 50000 "${maillog}"
    return 0
}
inqueue() {  # "<yes> <deferral reason>" when the queue holds $1
    postqueue -p 2>/dev/null | awk -v q="$1" '"'"'
        f == 1 { if ($0 ~ /^[[:space:]]*\(/) { r = $0; sub(/^[[:space:]]*\(/, "", r); sub(/\)[[:space:]]*$/, "", r); print "yes " r } else print "yes"; exit }
        { id = $1; sub(/[*!]$/, "", id); if (id == q) f = 1 }'"'"'
}
qid=""; [ "${by}" = qid ] && qid="${want}"
end=$(( $(date +%s) + wait ))
while :; do
    if [ -z "${qid}" ]; then
        qid="$(logs | grep -F "message-id=${want}" | tail -n 1 | grep -oE "[0-9A-Za-z]+: message-id=" | cut -d: -f1)"
    fi
    if [ -n "${qid}" ]; then
        line="$(logs | grep -E "(^|[[:space:]])${qid}: to=<" | grep "status=" | tail -n 1)"
        st="$(printf "%s" "${line}" | sed -n "s/.*status=\([a-z]*\).*/\1/p")"
        why="$(printf "%s" "${line}" | sed -n "s/.*status=[a-z]* (\(.*\))[[:space:]]*$/\1/p")"
        relay="$(printf "%s" "${line}" | sed -n "s/.* relay=\([^,]*\),.*/\1/p")"
        q="$(inqueue "${qid}")"
        case "${st}" in
            sent|bounced|expired)
                [ "${st}" = sent ] && why="relay ${relay:-?}"
                printf "qid=%s\nstatus=%s\nreason=%s\n" "${qid}" "${st}" "${why}"; exit 0 ;;
            deferred)
                if [ -n "${q}" ]; then printf "qid=%s\nstatus=deferred\nreason=%s\n" "${qid}" "${why}"; exit 0; fi ;;
        esac
        if [ -n "${q}" ] && [ "${q}" != yes ]; then
            printf "qid=%s\nstatus=deferred\nreason=%s\n" "${qid}" "${q#yes }"; exit 0
        fi
    fi
    [ "$(date +%s)" -ge "${end}" ] && break
    sleep 1
done
if [ -n "${qid}" ] && [ -n "$(inqueue "${qid}")" ]; then
    printf "qid=%s\nstatus=queued\nreason=still in the queue after %ss\n" "${qid}" "${wait}"
elif [ -n "${qid}" ]; then
    printf "qid=%s\nstatus=unknown\nreason=left the queue with no status in the mail log\n" "${qid}"
else
    printf "qid=\nstatus=unknown\nreason=no record of it in the node mail log\n"
fi
'
probe() {  # probe <node> mid|qid <value> <wait> → sets P_QID P_STATUS P_REASON
    local out
    out="$(printf '%s' "${PROBE}" | "${SSH}" -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none \
            "root@$1.mgmt.internal" "bash -s -- '$2' '$3' '$4' '${MAILLOG}'" 2>/dev/null || true)"
    P_QID="$(sed -n 's/^qid=//p' <<<"${out}" | head -n 1 | tr -cd 'A-Za-z0-9')"
    P_STATUS="$(sed -n 's/^status=//p' <<<"${out}" | head -n 1 | tr -cd '[:lower:]')"
    P_REASON="$(sed -n 's/^reason=//p' <<<"${out}" | head -n 1 | tr -d '\r\n' | tr -c '[:print:]' ' ' | cut -c1-300)"
    [[ -n "${P_STATUS}" ]] || { P_STATUS=unknown; P_REASON="the node did not answer the delivery check"; }
}

# ── an earlier attempt of this notice that has not gone out (#946) ────
# A repeat (the watchdog's daily one, a health notice tried again, Grafana's
# repeat) while the last copy still waits in a node's queue would only add a
# copy next to it; one that bounced is not sent again before RETRY.
if [[ -n "${KEY}" && "${RESOLVE}" -eq 0 && "${DRY_RUN}" -eq 0 && -f "${STATE_FILE}" ]]; then
    p_delivery="$(jq -r '.delivery // empty' "${STATE_FILE}" 2>/dev/null || true)"
    p_node="$(jq -r '.node // empty' "${STATE_FILE}" 2>/dev/null | tr -cd 'A-Za-z0-9_-')"
    p_qid="$(jq -r '.queue_id // empty' "${STATE_FILE}" 2>/dev/null | tr -cd 'A-Za-z0-9')"
    p_at="$(jq -r '.attempted // 0' "${STATE_FILE}" 2>/dev/null || echo 0)"
    [[ "${p_at}" =~ ^[0-9]+$ ]] || p_at=0
    if [[ "${p_delivery}" == queued && -n "${p_node}" && -n "${p_qid}" ]]; then
        probe "${p_node}" qid "${p_qid}" 0
        case "${P_STATUS}" in
            sent)
                log "${WHAT} sent to ${to} through ${p_node} (the earlier copy, ${P_REASON}) — not sent again"
                breadcrumb "${WHAT} sent to ${to} through ${p_node} (earlier copy delivered)"
                record_open delivered "${p_node}" "${p_qid}" "${P_REASON}"
                exit 0 ;;
            deferred|queued)
                log "${WHAT} queued, not delivered (${P_REASON}) — the earlier copy still waits on ${p_node}; not sent again"
                breadcrumb "${WHAT} NOT delivered: still queued on ${p_node} (${P_REASON})"
                record_open queued "${p_node}" "${p_qid}" "${P_REASON}"
                exit 3 ;;
        esac
    elif [[ "${p_delivery}" == bounced ]] && (( NOW - p_at < RETRY )); then
        p_reason="$(jq -r '.reason // empty' "${STATE_FILE}" 2>/dev/null || true)"
        log "${WHAT} rejected, not delivered (${p_reason}) — not sent again before $(( (p_at + RETRY - NOW + 59) / 60 )) min"
        exit 3
    fi
fi

for node in "${nodes[@]}"; do
    # The sender Proxmox is configured with (Datacenter → email_from), if any.
    from="$(ssh_node "${node}" "pvesh get /cluster/options --output-format json" 2>/dev/null \
            | jq -r '.email_from // empty' 2>/dev/null || true)"
    from_hdr=""
    [[ "${from}" =~ ^[^@[:space:]\<\>,\;\"\(\)]+@[^@[:space:]\<\>,\;\"\(\)]+$ ]] && from_hdr="From: TAPPaaS <${from}>"$'\n'
    mail="$(compose "${from_hdr}")"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        printf '%s\n' "${mail}"
        log "dry run — would send through ${node}"
        exit 0
    fi
    if printf '%s\n' "${mail}" | "${SSH}" -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none \
            "root@${node}.mgmt.internal" "/usr/sbin/sendmail -t -oi"; then
        _k=""
        if [[ -n "${KEY}" && "${RESOLVE}" -eq 1 ]]; then _k=" (${KEY}, resolved)"; elif [[ -n "${KEY}" ]]; then _k=" (${KEY})"; fi
        probe "${node}" mid "${msgid}" "${WAIT}"
        case "${P_STATUS}" in
            sent)
                log "${WHAT} sent to ${to} through ${node} (${P_REASON})"
                breadcrumb "${WHAT} sent to ${to} through ${node}${_k}"
                record_open delivered "${node}" "${P_QID}" "${P_REASON}"
                exit 0 ;;
            deferred|queued)
                log "${WHAT} queued, not delivered (${P_REASON}) — ${node} keeps it and retries"
                breadcrumb "${WHAT} NOT delivered: queued on ${node} (${P_REASON})${_k}"
                record_open queued "${node}" "${P_QID}" "${P_REASON}"
                exit 3 ;;
            bounced|expired)
                log "${WHAT} rejected, not delivered (${P_REASON}) — through ${node}"
                breadcrumb "${WHAT} NOT delivered: rejected through ${node} (${P_REASON})${_k}"
                record_open bounced "${node}" "${P_QID}" "${P_REASON}"
                exit 3 ;;
            *)
                log "${WHAT} handed to ${node} for ${to}; delivery not confirmed (${P_REASON})"
                breadcrumb "${WHAT} handed to ${node} for ${to}, delivery not confirmed${_k}"
                record_open unconfirmed "${node}" "${P_QID}" "${P_REASON}"
                exit 0 ;;
        esac
    fi
    log "${node} did not take the mail — trying the next node"
done

log "no node accepted the mail — ${WHAT} NOT sent"
breadcrumb "${WHAT} NOT sent: no node accepted the mail"
exit 1
