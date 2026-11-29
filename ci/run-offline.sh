#!/usr/bin/env bash
#
# ci/run-offline.sh — run TAPPaaS's offline (component) suites, the way CI does.
#
# Every suite runs:
#   - with stdin closed (</dev/null): a suite that reads it fails, never hangs;
#   - under a timeout (CI_SUITE_TIMEOUT, default 900 s);
#   - in a TMPDIR of its own, checked afterwards: anything left there is a leak;
#   - with TAPPAAS_BIN made fresh from this checkout (ci/dev-bin.sh), and on
#     PATH, as a mothership has ~/bin; TZ=UTC, and a UTF-8 locale (C.UTF-8)
#     unless one is set, as a mothership has.
# Exit 77 from a suite means "cannot run here" and its last line says why: a
# skip, not a failure.
#
# Which suites: the discovery globs below, minus ci/exclude.txt (live suites:
# they deploy or need a cluster). ci/slow.txt marks the slow tier; ci/serial.txt
# the suites that must not run beside another (fixed ports, shared files).
#
# Usage: ci/run-offline.sh [--tier fast|slow|all] [-j N] [--only REGEX] [--list]
#                          [--out DIR] [--strict-leaks]
#   --tier fast   every suite not in slow.txt (default)
#   --tier slow   only the slow ones;  --tier all  both
#   -j N          suites at a time (default: the CPU count)
#   --only REGEX  only suites whose path matches
#   --list        print the suites that would run, and their tier; run nothing
#   --out DIR     where the summary and the logs go (default ./ci-out)
#   --strict-leaks  a leak fails the run (default: reported, not failed)
#
# Output: one line per suite as it finishes; the failing suites' last 40 lines;
# DIR/summary.txt and DIR/logs/<suite>.log. Exit 0 when nothing failed.

set -uo pipefail

TOP="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
CI="${TOP}/ci"
TIER=fast; JOBS=""; ONLY=""; LIST=0; OUT="${PWD}/ci-out"; STRICT_LEAKS=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tier) TIER="${2:?--tier needs fast, slow or all}"; shift 2 ;;
        -j) JOBS="${2:?-j needs a number}"; shift 2 ;;
        --only) ONLY="${2:?--only needs a pattern}"; shift 2 ;;
        --list) LIST=1; shift ;;
        --out) OUT="${2:?--out needs a directory}"; shift 2 ;;
        --strict-leaks) STRICT_LEAKS=1; shift ;;
        -h|--help) sed -n '2,/^set -uo/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//; $d'; exit 0 ;;
        *) echo "run-offline: unknown argument $1 (see --help)" >&2; exit 2 ;;
    esac
done
case "${TIER}" in fast|slow|all) ;; *) echo "run-offline: --tier is fast, slow or all" >&2; exit 2 ;; esac
[[ -n "${JOBS}" ]] || JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
[[ "${JOBS}" =~ ^[1-9][0-9]*$ ]] || { echo "run-offline: -j must be a positive number" >&2; exit 2; }

# listed <file> <path> — is <path> in a list file (one path per line, # comments)?
# (grep -c, not -q: under pipefail -q can kill sed mid-write and read a miss.)
listed() { [[ -f "$1" ]] && sed 's/[[:space:]]*#.*$//' "$1" | grep -cxF -- "$2" >/dev/null; }

# ── the suites ──
discover() {
    local c="src/foundation/tappaas-cicd"
    (
        cd "${TOP}" || exit 1
        shopt -s nullglob
        printf '%s\n' "${c}"/scripts/test/*.sh "${c}"/lib/test-*.sh \
            "${c}"/manager/*/test.sh "${c}"/controller/*/test.sh \
            "${c}"/controller/proxmox-controller/test-*.sh \
            "${c}"/update-tappaas/test.sh "${c}"/ui/test.sh \
            src/*/*/lib/test-*.sh src/*/*/scripts/test-*.sh \
            | while IFS= read -r f; do [[ -f "${f}" ]] && printf '%s\n' "${f}"; done
    ) | grep -v -e '/services/' -e '/test-vm-creation/' -e '/test-variants/' -e 'deep' -e 'live' \
      | sort -u
}
SUITES=()
while IFS= read -r s; do
    [[ -n "${s}" ]] || continue
    listed "${CI}/exclude.txt" "${s}" && continue
    [[ -z "${ONLY}" || "${s}" =~ ${ONLY} ]] || continue
    slow=0; listed "${CI}/slow.txt" "${s}" && slow=1
    case "${TIER}" in fast) [[ ${slow} -eq 0 ]] || continue ;; slow) [[ ${slow} -eq 1 ]] || continue ;; esac
    SUITES+=("${s}")
done < <(discover)

if [[ ${LIST} -eq 1 ]]; then
    for s in "${SUITES[@]}"; do
        t=fast; listed "${CI}/slow.txt" "${s}" && t=slow
        x=""; listed "${CI}/serial.txt" "${s}" && x=" serial"
        printf '%s %s%s\n' "${t}" "${s}" "${x}"
    done
    exit 0
fi
[[ ${#SUITES[@]} -gt 0 ]] || { echo "run-offline: no suites match"; exit 0; }

# ── the run ──
mkdir -p "${OUT}/logs"
RUN="$(mktemp -d "${TMPDIR:-/tmp}/ci-run.XXXXXX")"
trap 'rm -rf "${RUN}"' EXIT
BIN="$("${CI}/dev-bin.sh" "${RUN}/bin")" || { echo "run-offline: could not make TAPPAAS_BIN" >&2; exit 1; }

# run_one <index> <suite> — writes "<status>\t<rc>\t<secs>\t<leaks>\t<reason>" to RUN/r.<index>
run_one() {
    local i="$1" s="$2" t log rc start end status reason leaks dir base
    t="$(mktemp -d "${RUN}/t.XXXXXX")"
    log="${OUT}/logs/$(tr '/' '_' <<<"${s}").log"
    dir="${TOP}/$(dirname "${s}")"; base="$(basename "${s}")"
    start="$(date +%s)"
    # NODE_COMPILE_CACHE: tsc turns on Node's compile cache, which would land in
    # every suite's TMPDIR; one shared cache for the run instead (faster, too).
    ( cd "${dir}" && TMPDIR="${t}" TAPPAAS_BIN="${BIN}" PATH="${BIN}:${PATH}" TZ=UTC LC_ALL="${LC_ALL:-${LANG:-C.UTF-8}}" NODE_COMPILE_CACHE="${RUN}/node-cache" \
        timeout -k 10 "${CI_SUITE_TIMEOUT:-900}" bash "./${base}" </dev/null >"${log}" 2>&1 )
    rc=$?
    end="$(date +%s)"
    reason=""
    case "${rc}" in
        0)   status=PASS ;;
        77)  status=SKIP; reason="$(grep -v '^[[:space:]]*$' "${log}" | tail -1 | cut -c1-160)" ;;
        124|137) status=FAIL; reason="timed out after ${CI_SUITE_TIMEOUT:-900} s" ;;
        *)   status=FAIL; reason="exit ${rc}" ;;
    esac
    leaks="$(find "${t}" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')"
    if [[ "${leaks}" -gt 0 ]]; then
        find "${t}" -mindepth 1 -maxdepth 1 2>/dev/null | sed "s#^${t}/##" | head -5 > "${RUN}/leak.${i}"
    fi
    rm -rf "${t}" 2>/dev/null || chmod -R u+w "${t}" 2>/dev/null; rm -rf "${t}" 2>/dev/null
    printf '%s\t%s\t%s\t%s\t%s\n' "${status}" "${rc}" "$((end - start))" "${leaks}" "${reason}" > "${RUN}/r.${i}"
    printf '%-4s %4ss  %s%s\n' "${status}" "$((end - start))" "${s}" \
        "$([[ -n "${reason}" && ${status} != PASS ]] && printf ' — %s' "${reason}")"
}

echo "run-offline: ${#SUITES[@]} suites (tier ${TIER}), ${JOBS} at a time"
T0="$(date +%s)"
PAR=(); SER=()
for i in "${!SUITES[@]}"; do
    if listed "${CI}/serial.txt" "${SUITES[$i]}"; then SER+=("${i}"); else PAR+=("${i}"); fi
done
running=0
for i in "${PAR[@]}"; do
    run_one "${i}" "${SUITES[$i]}" &
    running=$((running + 1))
    if [[ ${running} -ge ${JOBS} ]]; then wait -n; running=$((running - 1)); fi
done
wait
for i in "${SER[@]}"; do run_one "${i}" "${SUITES[$i]}"; done
WALL=$(( $(date +%s) - T0 ))

# ── the summary ──
pass=0; fail=0; skip=0; leaky=0; sum=0
{
    echo "TAPPaaS offline suites — tier ${TIER}, $(date -u +%FT%TZ)"
    echo "commit: $(git -C "${TOP}" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    echo ""
} > "${OUT}/summary.txt"
for i in "${!SUITES[@]}"; do
    IFS=$'\t' read -r status rc secs leaks reason < "${RUN}/r.${i}" || { status=FAIL; rc="?"; secs=0; leaks=0; reason="no result"; }
    sum=$((sum + secs))
    case "${status}" in PASS) pass=$((pass + 1)) ;; SKIP) skip=$((skip + 1)) ;; *) fail=$((fail + 1)) ;; esac
    [[ "${leaks}" -gt 0 ]] && leaky=$((leaky + 1))
    printf '%s\t%ss\t%s%s%s\n' "${status}" "${secs}" "${SUITES[$i]}" \
        "$([[ -n "${reason}" ]] && printf '\t%s' "${reason}")" \
        "$([[ "${leaks}" -gt 0 ]] && printf '\tLEAK %s: %s' "${leaks}" "$(paste -sd' ' "${RUN}/leak.${i}")")" >> "${OUT}/summary.txt"
done

if [[ ${fail} -gt 0 ]]; then
    echo ""
    echo "── failing suites, last 40 lines each ──"
    for i in "${!SUITES[@]}"; do
        IFS=$'\t' read -r status _ < "${RUN}/r.${i}" || status=FAIL
        [[ "${status}" == FAIL ]] || continue
        echo ""
        echo "=== ${SUITES[$i]}"
        tail -40 "${OUT}/logs/$(tr '/' '_' <<<"${SUITES[$i]}").log" | sed 's/\x1b\[[0-9;]*m//g'
    done
fi
if [[ ${leaky} -gt 0 ]]; then
    echo ""
    echo "── suites that left files in their TMPDIR ──"
    grep $'\tLEAK ' "${OUT}/summary.txt" | awk -F'\t' '{print "  " $3 "  (" $NF ")"}'
fi
line="run-offline: ${pass} passed, ${fail} failed, ${skip} skipped, ${leaky} leaked — ${WALL}s wall, ${sum}s in suites"
{ echo ""; echo "${line}"; } >> "${OUT}/summary.txt"
echo ""
echo "${line}"
[[ ${fail} -eq 0 ]] || exit 1
[[ ${STRICT_LEAKS} -eq 1 && ${leaky} -gt 0 ]] && exit 1
exit 0
