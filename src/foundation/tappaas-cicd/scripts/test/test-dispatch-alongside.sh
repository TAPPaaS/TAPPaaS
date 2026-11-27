#!/usr/bin/env bash
# test-dispatch-alongside.sh — the manager/ and controller/ dispatchers run a
# component marked test-parallel-safe in the background (at most
# TAPPAAS_COMPONENT_TEST_CONCURRENCY at once) while the others run one after
# another; held output is printed, every suite is timed, and a failure anywhere
# still fails the dispatcher.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CICD="${HERE}/../.."
pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"; else fail=$((fail+1)); echo "  FAIL: $1 (want '$2', got '$3')"; fi; }

T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
mk() { # mk <name> <seconds> <rc> [safe]
    mkdir -p "${T}/d/$1"
    printf '#!/usr/bin/env bash\necho "start %s $(date +%%s%%N)" >> "%s/ev"\necho "output of %s"\nsleep %s\necho "end %s $(date +%%s%%N)" >> "%s/ev"\nexit %s\n' \
        "$1" "${T}" "$1" "$2" "$1" "${T}" "$3" > "${T}/d/$1/test.sh"
    chmod +x "${T}/d/$1/test.sh"
    [[ -n "${4:-}" ]] && touch "${T}/d/$1/test-parallel-safe"
    return 0
}
peak() { sort -k3,3n "${T}/ev" | awk '$1=="start"{n++; if(n>m)m=n} $1=="end"{n--} END{print m+0}'; }

for kind in manager controller; do
    rm -rf "${T}/d"; mkdir -p "${T}/d"; : > "${T}/ev"
    cp "${CICD}/${kind}/test.sh" "${T}/d/test.sh"
    mk a-serial 1 0; mk b-serial 1 0
    mk p1 1 0 safe; mk p2 1 3 safe; mk p3 1 0 safe; mk p4 1 0 safe
    t0=${SECONDS}
    ( cd "${T}/d" && TAPPAAS_COMPONENT_TEST_CONCURRENCY=2 ./test.sh ) > "${T}/out" 2>&1; rc=$?
    took=$(( SECONDS - t0 ))
    ck "${kind}: a failing alongside suite fails the dispatcher (its rc)" 3 "${rc}"
    ck "${kind}: never more than 2 alongside + 1 serial at once" 3 "$(peak)"
    ck "${kind}: all six ran" 6 "$(grep -c '^start' "${T}/ev")"
    ck "${kind}: held output is printed" 4 "$(grep -c '^output of p' "${T}/out")"
    ck "${kind}: marked as ran alongside" 4 "$(grep -c '(ran alongside)' "${T}/out")"
    ck "${kind}: every suite in the times line" 6 "$(grep "^${kind} suite times:" "${T}/out" | grep -o "${kind}/" | wc -l | tr -d ' ')"
    ck "${kind}: faster than one after another (6 s)" yes "$( (( took <= 4 )) && echo yes || echo "no: ${took}s")"
done

# Nothing marked: exactly the old serial behaviour.
rm -rf "${T}/d"; mkdir -p "${T}/d"; : > "${T}/ev"
cp "${CICD}/manager/test.sh" "${T}/d/test.sh"
mk a 1 0; mk b 1 0
( cd "${T}/d" && ./test.sh ) > "${T}/out" 2>&1; rc=$?
ck "no marker: one at a time" 1 "$(peak)"
ck "no marker: rc 0" 0 "${rc}"

echo "── ${pass} passed, ${fail} failed ──"
(( fail == 0 ))
