#!/usr/bin/env bash
#
# test-usb-attach.sh — offline tests for update.sh's ConBee II attach: it goes
# through the node the VM runs on (the controller has no qm), is set only when
# usb0 is not the stick already, and warns only when an attach really failed.
# The cluster is a stubbed ssh; the toolbox a stub.
#
# Usage: test-usb-attach.sh   (prints "Results: N passed, M failed"; exit 1 on fail)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/bin" "${T}/sbin"

cat > "${T}/sbin/common-install-routines.sh" <<'SH'
GN='' CL=''
info()  { echo "info: $*"; }; debug() { :; }; warn() { echo "warn: $*"; }
error() { echo "error: $*"; }; die() { error "$@"; exit 1; }
install_note() { :; }
get_node_hostname() { echo tappaas1; }
get_all_node_hostnames() { printf 'tappaas1\ntappaas2\n'; }
get_config_value() {
    case "$1" in vmid) echo 512 ;; node) echo tappaas1 ;; vmname) echo deconz ;; *) echo "${2:-}" ;; esac
}
SH
# The VM runs on tappaas2, not on its configured node.
cat > "${T}/bin/ssh" <<'SH'
#!/usr/bin/env bash
host="" ; for a in "$@"; do [[ "$a" == root@* ]] && host="${a#root@}"; done
cmd="${*: -1}"
echo "${host} ${cmd}" >> "${UA_LOG}"
case "${cmd}" in
    pvesh*) echo '[{"vmid":512,"type":"qemu","node":"tappaas2"},{"vmid":513,"type":"qemu","node":"tappaas1"}]' ;;
    "qm config 512") cat "${UA_CFG}" ;;
    "qm set 512 "*) [[ -n "${UA_SET_FAIL:-}" ]] && exit 1; echo "usb0: host=1cf1:0030" >> "${UA_CFG}" ;;
    *) exit 1 ;;
esac
SH
chmod +x "${T}/bin/ssh"

pass=0; fail=0
has()  { if [[ "$1" == *"$2"* ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $3 (got '$1')"; fi; }
hasnt(){ if [[ "$1" != *"$2"* ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $3 (got '$1')"; fi; }
run() {
    : > "${T}/log"
    UA_LOG="${T}/log" UA_CFG="${T}/cfg" TAPPAAS_BIN="${T}/sbin" PATH="${T}/bin:${PATH}" \
        bash "${HERE}/update.sh" deconz 2>&1
}

printf 'name: deconz\n' > "${T}/cfg"
out="$(run)"
has "$(cat "${T}/log")" "tappaas2.mgmt.internal qm set 512 -usb0 host=1cf1:0030" "the stick is attached on the node the VM runs on"
has "${out}" "attached to VM 512 as usb0" "…and said so"
hasnt "${out}" "warn:" "…without a warning"

out="$(run)"
hasnt "$(cat "${T}/log")" "qm set" "already attached: nothing is set again"
hasnt "${out}" "warn:" "…and nothing is said above debug"

printf 'name: deconz\n' > "${T}/cfg"
out="$(UA_SET_FAIL=1 run)"
has "${out}" "warn:   deCONZ: could not attach the ConBee II" "a failed attach is a warning, with the command"

echo "Results: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
