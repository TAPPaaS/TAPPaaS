#!/usr/bin/env bash
# test-update-os-quiet-log.sh — update-os.sh's run_quiet_rc and run_quiet keep a
# failed step's output for the operator, but leave no file behind for a step
# that printed nothing (an empty log per failed stub piled up in /tmp: 243 on
# hrossen), and none at all for a step that succeeded. TMPDIR is honoured.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${HERE}/../../manager/health-manager/update-os.sh"
pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"; else fail=$((fail+1)); echo "  FAIL: $1 (want '$2', got '$3')"; fi; }

T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
for fn in run_quiet run_quiet_rc run_logged; do
    awk -v fn="${fn}" '$0 ~ "^"fn"\\(\\) \\{$"{f=1} f{print} f&&/^}$/{exit}' "${SRC}" >> "${T}/lib.sh"
done
cat >> "${T}/lib.sh" <<'L'
error() { :; }; warn() { :; }; info() { :; }; debug() { :; }; die() { exit 1; }; progress() { cat >/dev/null; }
L
export TMPDIR="${T}/tmp"; mkdir -p "${TMPDIR}"
n() { find "${TMPDIR}" -name 'tappaas-update-os.*.log' -type f | wc -l | tr -d ' '; }

rc=$( bash -c ". '${T}/lib.sh'; r=0; run_quiet_rc step true || r=\$?; echo \$r" )
ck "a good step: rc 0" 0 "${rc}"
ck "…and no file left" 0 "$(n)"

out=$( bash -c ". '${T}/lib.sh'; r=0; run_quiet_rc step false || r=\$?; echo \"\$r [\${RUN_QUIET_LOG}]\"" )
ck "a silent failed step: its rc, and RUN_QUIET_LOG empty" "1 []" "${out}"
ck "…and no file left" 0 "$(n)"

out=$( bash -c ". '${T}/lib.sh'; r=0; run_quiet_rc step sh -c 'echo boom; exit 4' >/dev/null || r=\$?; echo \"\$r \${RUN_QUIET_LOG}\"" )
ck "a failed step with output: its rc" 4 "${out%% *}"
ck "…its log kept under TMPDIR, holding the output" "boom" "$(cat "${out#* }" 2>/dev/null)"
rm -f "${out#* }"

( bash -c ". '${T}/lib.sh'; run_quiet step false" ) >/dev/null 2>&1
ck "run_quiet: a silent failure leaves no file" 0 "$(n)"
( bash -c ". '${T}/lib.sh'; run_quiet step sh -c 'echo bang; exit 2'" ) >/dev/null 2>&1
ck "run_quiet: a failure with output keeps its log" 1 "$(n)"

echo "── ${pass} passed, ${fail} failed ──"
(( fail == 0 ))
