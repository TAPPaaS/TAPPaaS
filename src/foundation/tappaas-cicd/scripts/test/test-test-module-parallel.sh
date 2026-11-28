#!/usr/bin/env bash
# test-test-module-parallel.sh — test-module.sh --runtime-only runs the
# dependency checks and the module's own test.sh side by side, and reports them
# in the usual order with the usual verdicts. Offline: a copy of test-module.sh
# pointed at a temp config dir, with sleeping stub checks. How many checks ran
# at once is read from the start/end stamps the stubs write, not from wall-clock
# time: a busy machine (a deep test running beside it) made "≤ 2 s" fail.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CICD="${HERE}/../.."
pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"; else fail=$((fail+1)); echo "  FAIL: $1 (want '$2', got '$3')"; fi; }

T="$(mktemp -d)"; [[ -n "${KEEP:-}" ]] && echo "keep ${T}" || trap 'rm -rf "${T}"' EXIT
CFG="${T}/config"; mkdir -p "${CFG}" "${T}/bin"
sed "s#/home/tappaas/config#${CFG}#g" "${CICD}/manager/module-manager/test-module.sh" > "${T}/bin/test-module.sh"
chmod +x "${T}/bin/test-module.sh"
export TAPPAAS_BIN="${CICD}/lib" CONFIG_DIR="${CFG}" HOME="${T}"
cp "${CICD}/../schemas/module-fields.json" "${CFG}/module-fields.json"

# Provider p with services a, b (sleep 2 s, pass) and c (sleep 2 s, rc from a file).
P="${T}/src/p"; M="${T}/src/m"
for svc in a b c; do
    mkdir -p "${P}/services/${svc}"
    cat > "${P}/services/${svc}/test-service.sh" <<EOF
#!/usr/bin/env bash
echo "start \$(date +%s%N)" >> "${T}/ev"
sleep 2
echo "end \$(date +%s%N)" >> "${T}/ev"
echo "check ${svc} for \$1"
exit \$(cat "${T}/rc.${svc}" 2>/dev/null || echo 0)
EOF
    chmod +x "${P}/services/${svc}/test-service.sh"
done
mkdir -p "${M}"
cat > "${M}/test.sh" <<EOF
#!/usr/bin/env bash
echo "start \$(date +%s%N)" >> "${T}/ev"
sleep 2
echo "end \$(date +%s%N)" >> "${T}/ev"
echo "module test in \$PWD"
exit \$(cat "${T}/rc.module" 2>/dev/null || echo 0)
EOF
chmod +x "${M}/test.sh"
echo "{\"moduleSource\":\"${P}\"}" > "${CFG}/p.json"
echo "{\"moduleSource\":\"${M}\",\"dependsOn\":[\"p:a\",\"p:b\",\"p:c\"]}" > "${CFG}/m.json"
( cd "${P}" && git init -q . && git add -A && git -c user.email=t@t -c user.name=t commit -qm i ) >/dev/null 2>&1
( cd "${M}" && git init -q . && git add -A && git -c user.email=t@t -c user.name=t commit -qm i ) >/dev/null 2>&1

run() {  # run [env...] → "<rc> <most checks at once>" ; output in ${T}/out
    local rc
    : > "${T}/ev"
    # Not the caller's test settings: under a deep run TAPPAAS_TEST_DEEP=1 is
    # exported, and a deep run is one check at a time by design.
    env -u TAPPAAS_TEST_DEEP -u TAPPAAS_TEST_SERIAL -u TAPPAAS_TEST_JOBS -u TAPPAAS_TEST_RUNTIME_ONLY \
        "$@" "${T}/bin/test-module.sh" --runtime-only m > "${T}/out" 2>&1; rc=$?
    echo "${rc} $(sort -k2,2n "${T}/ev" | awk '$1=="start"{n++; if(n>m)m=n} $1=="end"{n--} END{print m+0}')"
}
strip() { sed 's/\x1b\[[0-9;]*m//g' "${T}/out" | grep -vE '^\[Debug\]' ; }

r="$(run)"; out_par="$(strip)"
ck "parallel: passes" "0" "${r%% *}"
ck "parallel: the four checks run at once" "4" "${r##* }"
r="$(run TAPPAAS_TEST_JOBS=2)"; out_two="$(strip)"
ck "two at a time: passes" "0" "${r%% *}"
ck "two at a time: never more than two at once" "2" "${r##* }"
ck "two at a time: same report" "${out_par}" "${out_two}"
r="$(run TAPPAAS_TEST_JOBS=1)"
ck "one at a time: one after another" "1" "${r##* }"
r="$(run TAPPAAS_TEST_SERIAL=1)"; out_ser="$(strip)"
ck "serial: passes" "0" "${r%% *}"
ck "serial: one after another" "1" "${r##* }"
ck "same report either way" "${out_ser}" "${out_par}"

echo 1 > "${T}/rc.c"
r="$(run)"
ck "a failing dependency check fails the run" "1" "${r%% *}"
ck "…and is named" "yes" "$(grep -q 'p:c service tests failed' "${T}/out" && echo yes || echo no)"
rm -f "${T}/rc.c"; echo 2 > "${T}/rc.module"
r="$(run)"
ck "a fatal module test.sh is fatal (exit 2)" "2" "${r%% *}"
ck "test.sh ran in the module's directory" "yes" "$(grep -q "module test in ${M}" "${T}/out" && echo yes || echo no)"
rm -f "${T}/rc.module"; echo 2 > "${T}/rc.b"
r="$(run)"
ck "a fatal dependency check is fatal (exit 2)" "2" "${r%% *}"
rm -f "${T}/rc.b"
rm -f "${T}/rc.module"

echo "── ${pass} passed, ${fail} failed ──"
(( fail == 0 ))
