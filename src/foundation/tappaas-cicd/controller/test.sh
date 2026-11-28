#!/usr/bin/env bash
# controller/test.sh — ADR-007 P4/S0 two-level dispatcher (no shared runner).
# Runs each child component's test.sh, skipping TEMPLATE/. Idempotent; a
# failing child does not stop the others (worst rc is returned). Each child's
# time is printed after it, and all of them, slowest first, at the end.
#
# A component whose suite touches nothing outside its own directory and temp
# dirs (no ssh, no live service, no site config) says so with a
# test-parallel-safe file beside its test.sh. Those run in the background,
# TAPPAAS_COMPONENT_TEST_CONCURRENCY at a time (default 3), while the others run
# one after another as before; their output is held and printed after. The
# deep test spent 15 minutes here, a third of it in three offline suites. They
# read no stdin (/dev/null), as in the deep run, where they are proven.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rc=0
times=()
serial=(); alongside=()
for d in "${here}"/*/; do
    [ "$(basename "${d}")" = TEMPLATE ] && continue
    [ -x "${d}test.sh" ] || continue
    if [ -f "${d}test-parallel-safe" ]; then alongside+=("${d}"); else serial+=("${d}"); fi
done

conc="${TAPPAAS_COMPONENT_TEST_CONCURRENCY:-3}"
[[ "${conc}" =~ ^[1-9][0-9]*$ ]] || conc=3
held="$(mktemp -d)"
trap 'rm -rf "${held}"' EXIT
pool=""
run_alongside() {
    local d
    for d in "${alongside[@]}"; do
        while (( $(jobs -rp | wc -l) >= conc )); do wait -n || true; done
        (
            n="$(basename "${d}")"; t0=${SECONDS}; r=0
            "${d}test.sh" "$@" < /dev/null > "${held}/${n}.out" 2>&1 || r=$?
            echo "${r} $(( SECONDS - t0 ))" > "${held}/${n}.rc"
        ) &
    done
    wait
}
if (( ${#alongside[@]} > 0 )); then
    run_alongside "$@" &
    pool=$!
fi

for d in "${serial[@]}"; do
    name="controller/$(basename "${d}")"
    echo "==> ${name}/test.sh"
    t0=${SECONDS}
    "${d}test.sh" "$@" < /dev/null || rc=$?
    times+=("$(( SECONDS - t0 )) ${name}")
    echo "<== ${name}: $(( SECONDS - t0 ))s"
done

if [[ -n "${pool}" ]]; then
    wait "${pool}" || true
    for d in "${alongside[@]}"; do
        n="$(basename "${d}")"; name="controller/${n}"
        echo "==> ${name}/test.sh (ran alongside)"
        cat "${held}/${n}.out" 2>/dev/null || true
        r=1; s=0
        [ -s "${held}/${n}.rc" ] && read -r r s < "${held}/${n}.rc"
        [ "${r}" = 0 ] || rc="${r}"
        times+=("${s} ${name}")
        echo "<== ${name}: ${s}s"
    done
fi

if (( ${#times[@]} > 0 )); then
    echo "controller suite times: $(printf '%s\n' "${times[@]}" | sort -rn | awk '{printf "%s%s %ss", (NR>1 ? " · " : ""), $2, $1}')"
fi
exit "${rc}"
