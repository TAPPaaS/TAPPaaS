#!/usr/bin/env bash
# test-test-module-parallel.sh — test-module.sh --runtime-only runs the
# dependency checks and the module's own test.sh side by side, and reports them
# in the usual order with the usual verdicts. Offline: a copy of test-module.sh
# pointed at a temp config dir, with sleeping stub checks.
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

# Provider p with services a, b (sleep 1 s, pass) and c (sleep 1 s, rc from a file).
P="${T}/src/p"; M="${T}/src/m"
for svc in a b c; do
    mkdir -p "${P}/services/${svc}"
    cat > "${P}/services/${svc}/test-service.sh" <<EOF
#!/usr/bin/env bash
sleep 1
echo "check ${svc} for \$1"
exit \$(cat "${T}/rc.${svc}" 2>/dev/null || echo 0)
EOF
    chmod +x "${P}/services/${svc}/test-service.sh"
done
mkdir -p "${M}"
cat > "${M}/test.sh" <<EOF
#!/usr/bin/env bash
sleep 1
echo "module test in \$PWD"
exit \$(cat "${T}/rc.module" 2>/dev/null || echo 0)
EOF
chmod +x "${M}/test.sh"
echo "{\"moduleSource\":\"${P}\"}" > "${CFG}/p.json"
echo "{\"moduleSource\":\"${M}\",\"dependsOn\":[\"p:a\",\"p:b\",\"p:c\"]}" > "${CFG}/m.json"
( cd "${P}" && git init -q . && git add -A && git -c user.email=t@t -c user.name=t commit -qm i ) >/dev/null 2>&1
( cd "${M}" && git init -q . && git add -A && git -c user.email=t@t -c user.name=t commit -qm i ) >/dev/null 2>&1

run() {  # run [env...] → "<rc> <seconds>" ; output in ${T}/out
    local s e rc
    s=$(date +%s)
    env "$@" "${T}/bin/test-module.sh" --runtime-only m > "${T}/out" 2>&1; rc=$?
    e=$(date +%s)
    echo "${rc} $((e - s))"
}
strip() { sed 's/\x1b\[[0-9;]*m//g' "${T}/out" | grep -vE '^\[Debug\]' ; }

r="$(run)"; out_par="$(strip)"
ck "parallel: passes" "0" "${r%% *}"
ck "parallel: the four 1 s checks overlap (≤ 2 s)" "yes" "$([[ ${r##* } -le 2 ]] && echo yes || echo no)"
r="$(run TAPPAAS_TEST_JOBS=2)"; out_two="$(strip)"
ck "two at a time: passes" "0" "${r%% *}"
ck "two at a time: the four 1 s checks take two rounds (≥ 2 s)" "yes" "$([[ ${r##* } -ge 2 ]] && echo yes || echo no)"
ck "two at a time: same report" "${out_par}" "${out_two}"
r="$(run TAPPAAS_TEST_JOBS=1)"
ck "one at a time: one after another (≥ 4 s)" "yes" "$([[ ${r##* } -ge 4 ]] && echo yes || echo no)"
r="$(run TAPPAAS_TEST_SERIAL=1)"; out_ser="$(strip)"
ck "serial: passes" "0" "${r%% *}"
ck "serial: one after another (≥ 4 s)" "yes" "$([[ ${r##* } -ge 4 ]] && echo yes || echo no)"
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
