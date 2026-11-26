#!/usr/bin/env bash
# controller/test.sh — ADR-007 P4/S0 two-level dispatcher (no shared runner).
# Runs each child component's test.sh, skipping TEMPLATE/. Idempotent; a
# failing child does not stop the others (worst rc is returned). Each child's
# time is printed after it, and all of them, slowest first, at the end: the
# deep test's step 8 is these dispatchers, and its time had no breakdown.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rc=0
times=()
for d in "${here}"/*/; do
    [ "$(basename "${d}")" = TEMPLATE ] && continue
    [ -x "${d}test.sh" ] || continue
    name="controller/$(basename "${d}")"
    echo "==> ${name}/test.sh"
    t0=${SECONDS}
    "${d}test.sh" "$@" || rc=$?
    times+=("$(( SECONDS - t0 )) ${name}")
    echo "<== ${name}: $(( SECONDS - t0 ))s"
done
if (( ${#times[@]} > 0 )); then
    echo "controller suite times: $(printf '%s\n' "${times[@]}" | sort -rn | awk '{printf "%s%s %ss", (NR>1 ? " · " : ""), $2, $1}')"
fi
exit "${rc}"
