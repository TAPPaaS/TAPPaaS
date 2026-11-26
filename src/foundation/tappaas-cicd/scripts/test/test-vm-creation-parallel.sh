#!/usr/bin/env bash
# test-vm-creation-parallel.sh — the VM creation suite runs its cases side by
# side (TAPPAAS_DEEP_VM_CONCURRENCY, default 3), never more at once, reports
# them in the suite's order, and counts a failed case as failed. Runs the real
# test-vm-creation/test.sh on a copy whose install, test and delete are stubs.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${HERE}/../../test-vm-creation"
pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"; else fail=$((fail+1)); echo "  FAIL: $1 (want '$2', got '$3')"; fi; }

T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/suite" "${T}/bin" "${T}/config" "${T}/logs" "${T}/runs"
cp "${SRC}"/test.sh "${SRC}"/*.json "${T}/suite/"
sed -i -e "s#/home/tappaas/bin/#${T}/bin/#g" -e "s#/home/tappaas/config#${T}/config#g" \
       -e "s#^LOG_DIR=.*#LOG_DIR=${T}/logs#" "${T}/suite/test.sh"

cat > "${T}/bin/common-install-routines.sh" <<'EOF'
validate_zone_active() { return 0; }
vm_node_holding() { :; }
EOF
# install: note the start and end, hold a slot for a moment, write the config
# (no node, so the suite skips its onboot ssh).
cat > "${T}/bin/install-module.sh" <<EOF
#!/usr/bin/env bash
echo "start \$1 \$(date +%s%N)" >> "${T}/runs/events"
sleep 0.6
echo "end \$1 \$(date +%s%N)" >> "${T}/runs/events"
echo '{"vmid": 1}' > "${T}/config/\$1.json"
EOF
cat > "${T}/suite/test-vm.sh" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == "test-deb-vlannode" ]] && { echo "Passed: 3"; exit 1; }
exit 0
EOF
cat > "${T}/bin/delete-module.sh" <<EOF
#!/usr/bin/env bash
rm -f "${T}/config/\$1.json"
EOF
chmod +x "${T}"/bin/*.sh "${T}"/suite/*.sh

# The most installs that were running at the same moment.
peak() { sort -k3,3n "${T}/runs/events" | awk '$1=="start"{n++; if(n>m)m=n} $1=="end"{n--} END{print m+0}'; }

run() { : > "${T}/runs/events"; ( cd "${T}/suite" && TAPPAAS_BIN="${T}/bin" TAPPAAS_VM_READY_WAIT=0 "$@" ./test.sh ) > "${T}/runs/out" 2>&1; echo $?; }

rc="$(run env)"
ck "default: a failed case fails the suite" 1 "${rc}"
ck "default: at most three installs at once" 3 "$(peak)"
ck "default: all seven installed" 7 "$(grep -c '^start' "${T}/runs/events")"
ck "the report lists the cases in the suite's order" \
   "test-debian test-deb-nonode test-deb-n3noha test-deb-vlannode test-nixos test-nix-vlannode test-ubuntu-vlan" \
   "$(grep -oE '^\[test-[a-z0-9-]+\]' "${T}/runs/out" | tr -d '[]' | tr '\n' ' ' | sed 's/ $//')"
ck "each case's line says how it went" "yes" \
   "$(grep -q '^\[test-debian\] Installing... OK. Testing... .*PASS' "${T}/runs/out" && grep -q '^\[test-deb-vlannode\] .*PARTIAL' "${T}/runs/out" && echo yes || echo no)"
ck "the totals count six passed, one failed" "yes" \
   "$(sed 's/\x1b\[[0-9;]*m//g' "${T}/runs/out" | grep -c 'Total: 6 passed, 1 failed' >/dev/null && echo yes || echo no)"
ck "every test VM is deleted afterwards" 0 "$(ls "${T}/config" | wc -l)"

run env TAPPAAS_DEEP_VM_CONCURRENCY=1 >/dev/null
ck "concurrency 1: one install at a time" 1 "$(peak)"
run env TAPPAAS_DEEP_VM_CONCURRENCY=8 >/dev/null
ck "concurrency 8: all seven at once" 7 "$(peak)"
run env TAPPAAS_DEEP_VM_CONCURRENCY=bad >/dev/null
ck "a bad value falls back to three" 3 "$(peak)"

echo "── ${pass} passed, ${fail} failed ──"
(( fail == 0 ))
