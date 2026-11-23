#!/usr/bin/env bash
# shellcheck disable=SC2015  # `cond && ok || bad`: ok never fails
# test-site-notify-delivery.sh — site-notify.sh says "sent" only for a delivered
# mail (#946). A fake ssh stands in for the node: it takes the mail, and runs the
# delivery check site-notify sends it with a fake journalctl and postqueue that
# answer from fixtures (the node's mail log and its queue).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
N="${HERE}/../site-notify.sh"

pass=0; fail=0
ok()  { echo "  ✓ $1"; pass=$((pass+1)); }
bad() { echo "  ✗ $1"; fail=$((fail+1)); }

d="$(mktemp -d)"; trap 'rm -rf "${d}"' EXIT
mkdir -p "${d}/config" "${d}/bin"
printf '{"name":"rossen","email":"owner@example.org"}\n' > "${d}/config/site.json"

cat > "${d}/fake-ssh" <<'FAKE'
#!/usr/bin/env bash
host=""; for a in "$@"; do case "$a" in root@*) host="${a#root@}"; host="${host%%.*}" ;; esac; done
cmd="${!#}"
echo "${host} ${cmd%% *}" >> "${FAKE_LOG}"
case "${cmd}" in
  pvesh*) echo '{}' ;;
  *sendmail*) cat > "${FAKE_MAIL}"; echo "${host}" > "${FAKE_MAIL}.node" ;;
  "bash -s"*) eval "set -- ${cmd#bash -s}"; PATH="${FAKE_BIN}:${PATH}" bash -s "$@" ;;
esac
FAKE
# The journal: the fixture with the Message-ID of the mail just taken.
cat > "${d}/bin/journalctl" <<'FAKE'
#!/usr/bin/env bash
[[ -f "${FAKE_JOURNAL}" ]] || exit 0
mid="$(sed -n 's/^Message-ID: //p' "${FAKE_MAIL}" 2>/dev/null | head -n 1)"
sed "s|@MSGID@|${mid}|g" "${FAKE_JOURNAL}"
FAKE
cat > "${d}/bin/postqueue" <<'FAKE'
#!/usr/bin/env bash
[[ "$1" == "-p" && -f "${FAKE_QUEUE}" ]] && cat "${FAKE_QUEUE}"
exit 0
FAKE
chmod +x "${d}/fake-ssh" "${d}/bin/"*
export TAPPAAS_CONFIG_DIR="${d}/config" TAPPAAS_NOTIFY_SSH="${d}/fake-ssh" TAPPAAS_NOTIFY_NODES="tappaas1 tappaas2" \
       TAPPAAS_ALERT_STATE="${d}/open" TAPPAAS_NOTIFY_WAIT=0 TAPPAAS_NOTIFY_MAILLOG="${d}/no-mail.log" \
       FAKE_LOG="${d}/ssh.log" FAKE_MAIL="${d}/mail.txt" FAKE_BIN="${d}/bin" \
       FAKE_JOURNAL="${d}/journal" FAKE_QUEUE="${d}/queue"
BC="${d}/alerts.log"
run() { : > "${FAKE_LOG}"; rm -f "${FAKE_MAIL}"; echo "body" | bash "${N}" --subject "ALERT: test" --what "test notice" --breadcrumb "${BC}" "$@" > "${d}/out" 2>&1; }
state() { jq -r "$1" "${d}/open/$2" 2>/dev/null; }

DEFERRED='3F1A2C: to=<owner@example.org>, relay=none, delay=31, delays=0.01/0/31/0, dsn=4.4.1, status=deferred (connect to alt2.gmail-smtp-in.l.google.com[142.250.1.27]:25: Connection timed out)'
QUEUED='-Queue ID-  --Size-- ----Arrival Time---- -Sender/Recipient-------
3F1A2C        612 Sat Nov 22 10:00:00  root@tappaas1.mgmt.internal
(connect to alt2.gmail-smtp-in.l.google.com[142.250.1.27]:25: Connection timed out)
                                         owner@example.org

-- 1 Kbytes in 1 Request.'

# 1. delivered: the relay took it
printf '3F1A2C: message-id=@MSGID@\n3F1A2C: to=<owner@example.org>, relay=mx.example.org[192.0.2.5]:25, delay=1.2, dsn=2.0.0, status=sent (250 2.0.0 OK)\n' > "${d}/journal"
rm -f "${d}/queue"
run; rc=$?
[[ ${rc} -eq 0 ]] && grep -q 'test notice sent to owner@example.org through tappaas1 (relay mx.example.org\[192.0.2.5\]:25)' "${d}/out" \
    && ok "delivered: sent, naming the relay" || bad "delivered: rc=${rc} $(cat "${d}/out")"
grep -q '^Message-ID: <.*@example.org>$' "${FAKE_MAIL}" && ok "every mail carries a Message-ID (unkeyed too)" || bad "Message-ID: $(grep -i message-id "${FAKE_MAIL}")"
tail -n1 "${BC}" | grep -c 'test notice sent to owner@example.org through tappaas1' >/dev/null && ok "the breadcrumb says sent" || bad "breadcrumb: $(tail -n1 "${BC}")"

# 2. deferred: outbound 25 blocked — queued, not delivered, exit 3
printf '3F1A2C: message-id=@MSGID@\n%s\n' "${DEFERRED}" > "${d}/journal"
printf '%s\n' "${QUEUED}" > "${d}/queue"
run --key alert-watchdog; rc=$?
[[ ${rc} -eq 3 ]] && grep -q 'queued, not delivered (connect to alt2.gmail-smtp-in.l.google.com.*Connection timed out) — tappaas1 keeps it' "${d}/out" \
    && ok "deferred: queued, not delivered, with the reason (exit 3)" || bad "deferred: rc=${rc} $(cat "${d}/out")"
! grep -q ' sent to ' "${d}/out" && ok "…and never says sent" || bad "says sent: $(cat "${d}/out")"
! grep -q 'tappaas2' "${FAKE_LOG}" && ok "…and is not handed to a second node" || bad "second node: $(cat "${FAKE_LOG}")"
[[ "$(state .delivery alert-watchdog) $(state .node alert-watchdog) $(state .queue_id alert-watchdog)" == "queued tappaas1 3F1A2C" ]] \
    && ok "…the open key records the queued copy" || bad "state: $(cat "${d}/open/alert-watchdog")"
tail -n1 "${BC}" | grep -c 'NOT delivered: queued on tappaas1' >/dev/null && ok "…and the breadcrumb says NOT delivered" || bad "breadcrumb: $(tail -n1 "${BC}")"

# 3. a repeat while that copy still waits: no second copy, exit 3
run --key alert-watchdog; rc=$?
[[ ${rc} -eq 3 ]] && grep -q 'earlier copy still waits on tappaas1; not sent again' "${d}/out" \
    && ok "repeat while queued: not handed over again (exit 3)" || bad "repeat queued: rc=${rc} $(cat "${d}/out")"
! grep -q 'sendmail' "${FAKE_LOG}" && ok "…no sendmail" || bad "sendmail ran: $(cat "${FAKE_LOG}")"

# 4. the earlier copy went out meanwhile: delivered, no second copy, exit 0
printf '3F1A2C: to=<owner@example.org>, relay=mx.example.org[192.0.2.5]:25, delay=4000, dsn=2.0.0, status=sent (250 OK)\n' > "${d}/journal"
rm -f "${d}/queue"
run --key alert-watchdog; rc=$?
[[ ${rc} -eq 0 ]] && grep -q 'the earlier copy, relay mx.example.org' "${d}/out" && ! grep -q 'sendmail' "${FAKE_LOG}" \
    && ok "earlier copy delivered: says so, no second copy (exit 0)" || bad "earlier delivered: rc=${rc} $(cat "${d}/out")"
[[ "$(state .delivery alert-watchdog)" == "delivered" ]] && ok "…and records it delivered" || bad "state: $(cat "${d}/open/alert-watchdog")"

# 5. a repeat after delivery is sent again (the daily repeat)
printf '3F1A2D: message-id=@MSGID@\n3F1A2D: to=<owner@example.org>, relay=mx.example.org[192.0.2.5]:25, dsn=2.0.0, status=sent (250 OK)\n' > "${d}/journal"
run --key alert-watchdog; rc=$?
[[ ${rc} -eq 0 ]] && grep -q 'sendmail' "${FAKE_LOG}" && [[ "$(state .queue_id alert-watchdog)" == "3F1A2D" ]] \
    && ok "a repeat after delivery goes out" || bad "repeat after delivery: rc=${rc} $(cat "${d}/out")"
rm -f "${d}/open/alert-watchdog"

# 6. bounced (no PTR): rejected, not delivered; not sent again within the hour
printf '3F1A2E: message-id=@MSGID@\n3F1A2E: to=<owner@example.org>, relay=gmail-smtp-in.l.google.com[142.250.1.26]:25, dsn=5.7.25, status=bounced (host said: 550-5.7.25 the IP address sending this message does not have a PTR record)\n' > "${d}/journal"
TAPPAAS_NOW=1000000 run --key grafana:Disk:tappaas1; rc=$?
[[ ${rc} -eq 3 ]] && grep -q 'rejected, not delivered (host said: 550-5.7.25 .*PTR record)' "${d}/out" \
    && ok "bounced: rejected, not delivered, with the reason (exit 3)" || bad "bounced: rc=${rc} $(cat "${d}/out")"
TAPPAAS_NOW=1000600 run --key grafana:Disk:tappaas1; rc=$?
[[ ${rc} -eq 3 ]] && ! grep -q 'sendmail' "${FAKE_LOG}" && grep -q 'not sent again before 50 min' "${d}/out" \
    && ok "…not sent again within the retry time" || bad "bounce retry: rc=${rc} $(cat "${d}/out")"
TAPPAAS_NOW=1004000 run --key grafana:Disk:tappaas1
grep -q 'sendmail' "${FAKE_LOG}" && ok "…and tried again after it" || bad "bounce retry after: $(cat "${FAKE_LOG}")"

# 7. still in the active queue when the wait ends: queued
printf '3F1A2F: message-id=@MSGID@\n' > "${d}/journal"
printf '%s\n' '-Queue ID-  --Size-- ----Arrival Time---- -Sender/Recipient-------' '3F1A2F*       612 Sat Nov 22 10:00:00  root@tappaas1' '                                         owner@example.org' > "${d}/queue"
TAPPAAS_NOTIFY_WAIT=1 run; rc=$?
[[ ${rc} -eq 3 ]] && grep -q 'queued, not delivered (still in the queue after 1s)' "${d}/out" \
    && ok "still being delivered after the wait: queued (exit 3)" || bad "active: rc=${rc} $(cat "${d}/out")"

# 8. no record in the mail log: handed over, delivery not confirmed (exit 0)
rm -f "${d}/journal" "${d}/queue"
run; rc=$?
[[ ${rc} -eq 0 ]] && grep -q 'handed to tappaas1 for owner@example.org; delivery not confirmed (no record of it in the node mail log)' "${d}/out" \
    && ! grep -q ' sent to ' "${d}/out" && ok "no log record: not confirmed, not 'sent' (exit 0)" || bad "unknown: rc=${rc} $(cat "${d}/out")"

# 9. a queued RESOLVED closes the key (it is in the queue) and says so
mkdir -p "${d}/open"; printf '{"key":"k1","sent":"x","subject":"s","message_id":"<a@b>","delivery":"delivered"}\n' > "${d}/open/k1"
printf '3F1A30: message-id=@MSGID@\n%s\n' "${DEFERRED/3F1A2C/3F1A30}" > "${d}/journal"
printf '%s\n' "${QUEUED/3F1A2C/3F1A30}" > "${d}/queue"
run --key k1 --resolve; rc=$?
[[ ${rc} -eq 3 && ! -f "${d}/open/k1" ]] && grep -q 'queued, not delivered' "${d}/out" \
    && ok "a queued RESOLVED: exit 3, the key closed" || bad "resolve queued: rc=${rc} $(cat "${d}/out")"

# 10. the mail log file (rsyslog) is read too, with its syslog prefix
rm -f "${d}/journal" "${d}/queue"
cat > "${d}/bin/journalctl" <<'FAKE'
#!/usr/bin/env bash
mid="$(sed -n 's/^Message-ID: //p' "${FAKE_MAIL}" 2>/dev/null | head -n 1)"
printf 'Nov 22 10:00:01 tappaas1 postfix/cleanup[123]: 4B2C1D: message-id=%s\n' "${mid}" > "${MAILLOG_FILE}"
printf 'Nov 22 10:00:02 tappaas1 postfix/smtp[124]: 4B2C1D: to=<owner@example.org>, relay=mx.example.org[192.0.2.5]:25, status=sent (250 OK)\n' >> "${MAILLOG_FILE}"
FAKE
chmod +x "${d}/bin/journalctl"
MAILLOG_FILE="${d}/mail.log" TAPPAAS_NOTIFY_MAILLOG="${d}/mail.log" run; rc=$?
[[ ${rc} -eq 0 ]] && grep -q 'sent to owner@example.org through tappaas1' "${d}/out" \
    && ok "the mail log file's lines are understood" || bad "mail.log: rc=${rc} $(cat "${d}/out")"

echo "── summary: ${pass} pass, ${fail} fail ──"
[[ ${fail} -eq 0 ]]
