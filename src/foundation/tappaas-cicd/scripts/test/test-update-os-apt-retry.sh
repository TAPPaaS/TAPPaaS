#!/usr/bin/env bash
# test-update-os-apt-retry.sh — a Debian guest's apt steps (update-os.sh
# guest_apt) are tried again when ssh itself fails (exit 255: a reset while a
# fresh guest restarts sshd), at most three times; apt's own failure is not.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${HERE}/../../manager/health-manager/update-os.sh"
pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"; else fail=$((fail+1)); echo "  FAIL: $1 (want '$2', got '$3')"; fi; }

T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
for fn in guest_apt run_quiet_rc run_logged; do
    awk -v fn="${fn}" '$0 ~ "^"fn"\\(\\) \\{$"{f=1} f{print} f&&/^}$/{exit}' "${SRC}" >> "${T}/lib.sh"
done
cat >> "${T}/lib.sh" <<L
error() { :; }; warn() { echo "WARN \$*" >> "${T}/warn"; }; info() { :; }; debug() { :; }
die() { echo "DIE \$*" >> "${T}/warn"; exit 1; }; progress() { cat >/dev/null; }
# The rcs the stub ssh answers with, one per call, in order.
tappaas_ssh_guest() { echo "\$*" >> "${T}/calls"; local n; n=\$(wc -l < "${T}/calls"); local a=(\${RCS}); return "\${a[\$((n-1))]:-0}"; }
L
export TMPDIR="${T}" GUEST_APT_RETRY_WAIT=0

run() { : > "${T}/calls"; : > "${T}/warn"; RCS="$1" bash -c ". '${T}/lib.sh'; guest_apt 10.0.0.9 'apt-get update' 'sudo apt-get update'; echo done" > "${T}/out" 2>&1; echo $?; }

ck "255, 255, then 0: it succeeds" 0 "$(run "255 255 0")"
ck "…after three tries" 3 "$(wc -l < "${T}/calls" | tr -d ' ')"
ck "…saying why it tries again" 2 "$(grep -c 'exit 255' "${T}/warn")"
ck "…and the update goes on" "done" "$(tail -1 "${T}/out")"

ck "apt's own failure (100): it stops" 1 "$(run "100")"
ck "…after one try" 1 "$(wc -l < "${T}/calls" | tr -d ' ')"
ck "…naming the step and its exit" "DIE apt-get update failed (exit 100)" "$(tail -1 "${T}/warn")"

ck "255 three times: it stops" 1 "$(run "255 255 255")"
ck "…after three tries, no fourth" 3 "$(wc -l < "${T}/calls" | tr -d ' ')"

ck "a first-try success: one call" 0 "$(run "0")"
ck "…and no retry warning" 0 "$(grep -c 'exit 255' "${T}/warn")"

echo "── ${pass} passed, ${fail} failed ──"
(( fail == 0 ))
