#!/usr/bin/env bash
# test-unit-notice.sh — tappaas-unit-notice.sh (#946): a failing check unit is
# mailed once per condition, with its last journal line, and a RESOLVED follows
# its first clean run; a notice queued on a node is handed over again on the
# next failure (site-notify decides whether it has gone out), never repeated
# once delivered. A fake site-notify keeps the open keys as the real one does.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
U="${HERE}/../tappaas-unit-notice.sh"

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/unitnotice.XXXXXX")"; trap 'rm -rf "${T}"' EXIT INT TERM
mkdir -p "${T}/open"
cat > "${T}/notify" <<'FAKE'
#!/usr/bin/env bash
S=""; K=""; R=0
while [[ $# -gt 0 ]]; do case "$1" in --subject) S="$2"; shift 2 ;; --key) K="$2"; shift 2 ;; --resolve) R=1; shift ;; *) shift ;; esac; done
cat > "${FAKE_BODY}"
f="${FAKE_OPEN}/${K}"
if [[ ${R} -eq 1 ]]; then [[ -f "${f}" ]] || exit 0; rm -f "${f}"; echo "${S}" >> "${FAKE_SUBJECTS}"; exit "${FAKE_RC:-0}"; fi
echo "${S}" >> "${FAKE_SUBJECTS}"
case "${FAKE_RC:-0}" in
  0) printf '{"sent":"2026-11-22T02:46:00+01:00","delivery":"delivered"}\n' > "${f}" ;;
  3) printf '{"sent":"2026-11-22T02:46:00+01:00","delivery":"queued"}\n' > "${f}" ;;
esac
exit "${FAKE_RC:-0}"
FAKE
printf '#!/usr/bin/env bash\nprintf "checking 12 hosts\\n\\ncoverage: Loki did not answer\\n"\n' > "${T}/journal"
chmod +x "${T}/notify" "${T}/journal"
export TAPPAAS_NOTIFY_CMD="${T}/notify" TAPPAAS_ALERT_STATE="${T}/open" TAPPAAS_ALERT_BREADCRUMB="${T}/crumbs" \
       TAPPAAS_UNIT_JOURNAL="${T}/journal" FAKE_OPEN="${T}/open" FAKE_SUBJECTS="${T}/subjects" FAKE_BODY="${T}/body"
run() { bash "${U}" check-siem-coverage "$@" >/dev/null 2>&1; echo $?; }
mails() { [[ -f "${T}/subjects" ]] && wc -l < "${T}/subjects" | tr -d ' ' || echo 0; }

ck "a clean run with nothing open: quiet" "0 0" "$(run --result success) $(mails)"
ck "a failure: one ALERT" "0 1" "$(MONITOR_SERVICE_RESULT=exit-code run) $(mails)"
ck "…naming the unit and its last line" "ALERT: check-siem-coverage failed: coverage: Loki did not answer" "$(tail -1 "${T}/subjects")"
ck "…under the key unit:check-siem-coverage" "yes" "$([[ -f ${T}/open/unit:check-siem-coverage ]] && echo yes || echo no)"
ck "…the body carries the run's lines and says why it is mailed" "yes yes" \
   "$(grep -q 'coverage: Loki did not answer' "${T}/body" && echo yes || echo no) $(grep -q 'to Loki, which may be what is down' "${T}/body" && echo yes || echo no)"
ck "the next day's failure: nothing more (told already)" "0 1" "$(MONITOR_SERVICE_RESULT=exit-code run) $(mails)"
ck "the first clean run: a RESOLVED" "0 2" "$(run --result success) $(mails)"
ck "…saying so" "RESOLVED: check-siem-coverage runs clean again" "$(tail -1 "${T}/subjects")"
ck "…and the key is closed" "no" "$([[ -f ${T}/open/unit:check-siem-coverage ]] && echo yes || echo no)"
ck "another clean run: quiet" "0 2" "$(run --result success) $(mails)"

# queued, not delivered (site-notify exit 3)
ck "a failure whose notice is queued: exit 1" "1 3" "$(FAKE_RC=3 MONITOR_SERVICE_RESULT=exit-code run) $(mails)"
ck "the next failure hands it over again (site-notify checks the queued copy)" "0 4" "$(MONITOR_SERVICE_RESULT=exit-code run) $(mails)"
ck "…once delivered, a further failure says nothing" "0 4" "$(MONITOR_SERVICE_RESULT=exit-code run) $(mails)"
run --result success >/dev/null

# no node takes it (site-notify exit 1): nothing recorded, tried on the next failure
ck "a notice that does not go out: exit 1" "1" "$(FAKE_RC=1 MONITOR_SERVICE_RESULT=exit-code run)"
ck "…and the next failure tries again" "0" "$(MONITOR_SERVICE_RESULT=exit-code run)"

# systemd passes no result when one notice unit is both OnFailure= and OnSuccess=:
# the script asks the unit (fake systemctl). A clean run must stay quiet.
run --result success >/dev/null
printf '#!/usr/bin/env bash\nprintf "Result=%%s\\nInvocationID=abc\\n" "${FAKE_UNIT_RESULT}"\n' > "${T}/systemctl"
chmod +x "${T}/systemctl"
n0="$(mails)"
ck "no result from systemd, unit ended success: quiet" "0 ${n0}" "$(TAPPAAS_SYSTEMCTL="${T}/systemctl" FAKE_UNIT_RESULT=success run) $(mails)"
ck "no result from systemd, unit ended exit-code: one ALERT" "0 $((n0+1))" "$(TAPPAAS_SYSTEMCTL="${T}/systemctl" FAKE_UNIT_RESULT=exit-code run) $(mails)"
ck "no result and the unit unreadable: exit 1, nothing sent" "1 $((n0+1))" "$(TAPPAAS_SYSTEMCTL=false run) $(mails)"
ck "a bad unit name: exit 2" "2" "$(bash "${U}" 'x;y' >/dev/null 2>&1; echo $?)"

echo
echo "── ${PASS} passed, ${FAIL} failed ──"
[[ "${FAIL}" -eq 0 ]]
