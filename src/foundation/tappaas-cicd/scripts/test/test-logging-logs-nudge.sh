#!/usr/bin/env bash
# test-logging-logs-nudge.sh — logging:logs nudges a NixOS guest's Alloy that
# has not pushed yet: when Loki holds no line from the guest in 15 min (it was
# backing off while it had no pinhole or no credential), its Alloy is restarted
# and a line is waited for. Nothing happens when lines are there, when Loki does
# not answer, or for a syslog sender, a container or a Debian guest.
# Offline: Loki, ssh, the config reader and sleep are stubs.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"; else fail=$((fail+1)); echo "  FAIL: $1 (want '$2', got '$3')"; fi; }

T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/bin"
# Loki: answers the counts listed in $T/answers, one per query ("down": no answer);
# the last answer repeats.
cat > "${T}/lib.sh" <<EOF
log_shipping_syslog_kind() { cat "${T}/kind" 2>/dev/null; }
log_shipping_transport() { [ -s "${T}/transport" ] && cat "${T}/transport"; }
log_shipping_query_url() { echo http://loki.invalid; }
log_shipping_curl_admin() {
    echo q >> "${T}/queries"
    a="\$(head -1 "${T}/answers")"; tail -n +2 "${T}/answers" > "${T}/answers.n"; mv "${T}/answers.n" "${T}/answers"
    [ -n "\${a}" ] || a="\$(cat "${T}/last")"; echo "\${a}" > "${T}/last"
    [ "\${a}" = down ] && return 7
    printf '{"data":{"result":[{"value":[0,"%s"]}]}}' "\${a}"
}
EOF
cat > "${T}/bin/ssh" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in tappaas@*) echo "\${a}" >> "${T}/ssh" ;; esac; done
[ "\$(cat "${T}/ssh-fails" 2>/dev/null)" = 1 ] && exit 1
exit 0
EOF
chmod +x "${T}/bin/ssh"

run() {  # run <answers…> — "<hosts restarted>|<queries made>"
    : > "${T}/ssh"; : > "${T}/queries"; printf '%s\n' "$@" > "${T}/answers"; echo 0 > "${T}/last"
    (
        export TAPPAAS_BIN="${HERE}/../../lib" LOG_SHIPPING_LIB="${T}/lib.sh" PATH="${T}/bin:${PATH}"
        # shellcheck source=../../../logging/services/logs/_common.sh disable=SC1091
        . "${HERE}/../../../logging/services/logs/_common.sh" builder >/dev/null 2>&1
        read_module_config() { printf '%s\n' "${CFG:-{\"kind\":\"vm\",\"vmname\":\"builder-x\",\"zone0\":\"tappaas\"}}"; }
        sleep() { :; }
        logs_nudge_collector >"${T}/out" 2>&1
    )
    printf '%s|%s' "$(paste -sd' ' - < "${T}/ssh")" "$(wc -l < "${T}/queries" | tr -d ' ')"
}
: > "${T}/kind"; : > "${T}/transport"; echo 0 > "${T}/ssh-fails"

ck "lines in Loki: nothing restarted, one query" "|1" "$(run 42)"
ck "no line: the guest's Alloy restarted, then a line" "tappaas@builder-x.tappaas.internal|3" "$(run 0 0 7)"
if grep -q "journal reaches Loki" "${T}/out"; then ck "… and it says so" y y; else ck "… and it says so" y n; fi
ck "Loki does not answer: nothing restarted" "|1" "$(run down)"
ck "still no line after 90 s: restarted once, 1+18 queries" "tappaas@builder-x.tappaas.internal|19" "$(run 0)"
if grep -q "90 s after restarting its Alloy" "${T}/out"; then ck "… with a warning naming the pinhole" y y; else ck "… with a warning naming the pinhole" y n; fi
echo 1 > "${T}/ssh-fails"
ck "a guest without Alloy (ssh says no): no wait" "tappaas@builder-x.tappaas.internal|1" "$(run 0)"
echo 0 > "${T}/ssh-fails"
echo opnsense > "${T}/kind"
ck "a syslog sender: left alone, not even asked" "|0" "$(run 0)"
: > "${T}/kind"; echo "ssh:deb.srv.internal" > "${T}/transport"
ck "a Debian guest: its client is applied elsewhere" "|1" "$(run 0)"
: > "${T}/transport"
ck "a container module: left alone" "|0" "$(CFG='{"kind":"lxc","vmname":"c"}' run 0)"

echo "── ${pass} passed, ${fail} failed ──"
(( fail == 0 ))
