#!/usr/bin/env bash
# test-qdevice-lib.sh — how qdevice.sh reaches the QDevice's host: the pure
# functions, then qdevice.sh add against a fake ssh (no host, no node).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
check() { if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); printf '  FAIL: %s\n--- got\n%s\n--- want\n%s\n' "$1" "$2" "$3"; fi; }

. "${HERE}/qdevice-lib.sh"

check "no node: no jump" "$(qd_jump_opts '' mgmt)" ""
check "through tappaas1" "$(qd_jump_opts tappaas1 mgmt)" "-o ProxyJump=root@tappaas1.mgmt.internal"
check "--via wins" "$(qd_choose_via tappaas2 1 1 tappaas1)" "tappaas2"
check "reached directly: no node" "$(qd_choose_via '' 1 0 tappaas1; echo "rc=$?")" "rc=0"
check "only the first node reaches it" "$(qd_choose_via '' 0 1 tappaas1)" "tappaas1"
qd_choose_via '' 0 0 tappaas1 >/dev/null; check "nobody reaches it: refused" "$?" "1"
check "the hint names the key and root" "$(qd_login_hint 172.31.2.2 root 'ssh-ed25519 AAAA m' | grep -c 'ssh-ed25519 AAAA m\|--user root')" "2"

# ── qdevice.sh add, against a fake ssh ──────────────────────────────────────
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/bin" "${T}/home/.ssh"
echo "ssh-ed25519 MOTHERSHIP tappaas@cicd" > "${T}/home/.ssh/id_ed25519.pub"
cat > "${T}/bin/common-install-routines.sh" <<'EOF'
MGMT=mgmt; GN=""; CL=""; BOLD=""
info() { echo "INFO $*"; }; warn() { echo "WARN $*"; }; die() { echo "DIE $*"; exit 1; }; debug() { :; }
get_all_node_hostnames() { printf 'tappaas1\ntappaas2\n'; }
EOF
# The fake ssh: logs every call; FAKE_* say what the world looks like.
cat > "${T}/bin/ssh" <<'EOF'
#!/usr/bin/env bash
echo "ssh $*" >> "${FAKE_LOG}"
args="$*"
case "${args}" in
    *"@172.31.2.2"*) cat >/dev/null; [[ "${FAKE_LOGIN:-1}" == 1 ]]; exit ;;
    *"root@tappaas"*"pvecm status"*) [[ -f "${FAKE_DIR}/has-qd" ]] && echo "0x0 1 Qdevice"; exit 0 ;;
    *"root@tappaas"*"cat /root/.ssh/id_rsa.pub"*) echo "ssh-rsa NODE1 root@tappaas1"; exit 0 ;;
    *"root@tappaas1"*"/dev/tcp/"*"/22"*) [[ "${FAKE_N1_REACH:-1}" == 1 ]]; exit ;;
    *"root@tappaas"*"/dev/tcp/"*"/5403"*) [[ "${FAKE_5403:-1}" == 1 ]]; exit ;;
    *"root@tappaas1"*"pvecm qdevice setup"*) touch "${FAKE_DIR}/has-qd"; exit 0 ;;
    *"root@tappaas"*) cat >/dev/null 2>&1 || true; exit 0 ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\nexit 1\n' > "${T}/bin/timeout"   # the mothership reaches nothing directly
chmod +x "${T}/bin/ssh" "${T}/bin/timeout"
run_add() { rm -f "${T}/has-qd" "${T}/log"; env PATH="${T}/bin:${PATH}" HOME="${T}/home" TAPPAAS_BIN="${T}/bin" \
    FAKE_LOG="${T}/log" FAKE_DIR="${T}" "$@" bash "${HERE}/../qdevice.sh" add 172.31.2.2 --user root 2>&1 </dev/null; }

out="$(run_add)"
check "through the first node: added" "$(grep -c 'QDevice on 172.31.2.2 added' <<<"${out}")" "1"
check "…says how it reaches the host" "$(grep -c 'reached through tappaas1' <<<"${out}")" "1"
check "every call to the host jumps through tappaas1" \
    "$(grep '@172.31.2.2' "${T}/log" | grep -vc 'ProxyJump=root@tappaas1.mgmt.internal')" "0"
check "…as root, without sudo" "$(grep '@172.31.2.2' "${T}/log" | grep -cE 'root@172.31.2.2 +bash -s')" \
    "$(grep -c '@172.31.2.2' "${T}/log")"

out="$(run_add FAKE_LOGIN=0)"
check "no login: stops with the mothership's key" "$(grep -c 'DIE .*cannot log in to 172.31.2.2 as root' <<<"${out}")$(grep -c 'MOTHERSHIP' <<<"${out}")" "11"
check "…before any node is touched" "$(grep -c 'apt-get install' "${T}/log")" "0"

out="$(run_add FAKE_5403=0)"
check "a node without TCP 5403: stops before pvecm setup" "$(grep -c 'does not reach 172.31.2.2 on TCP 5403' <<<"${out}")$(grep -c 'pvecm qdevice setup' "${T}/log")" "10"

out="$(run_add FAKE_N1_REACH=0)"
check "nobody reaches the host: stops at once" "$(grep -c 'DIE 172.31.2.2 does not answer on ssh' <<<"${out}")$(grep -c '@172.31.2.2' "${T}/log")" "10"

echo "Results: ${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
