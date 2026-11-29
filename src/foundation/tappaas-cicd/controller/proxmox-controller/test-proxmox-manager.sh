#!/usr/bin/env bash
#
# Unit tests for proxmox-manager — the Proxmox network provider (ADR-008, #335).
#
# Offline / pure-function tests: no cluster access. Sources proxmox-manager
# (guarded so main() does not run) and exercises the helpers that only need
# zones.json (_norm, _desired_bridge_vids), plus black-box CLI checks.
#
# Usage: ./test-proxmox-manager.sh
# Exit: 0 all passed, 1 otherwise.
#

set -uo pipefail
# A run leaves nothing in /tmp: the suite runs once more inside a TMPDIR of
# its own, which this outer run removes when it ends (whatever traps the
# inner run sets, and however it ends). The temp files its tests make go there.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/proxmox-controller-test-proxmox-manager.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PM="${SCRIPT_DIR}/proxmox-controller"

# Use a self-contained fixture zones.json so the test is independent of live
# operator state.
TMP_ZONES="$(mktemp)"
cat > "${TMP_ZONES}" <<'JSON'
{
  "_README":  { "note": "doc block, no vlantag" },
  "mgmt":     { "state": "Manual",    "vlantag": 0,   "bridge": "lan" },
  "srv":      { "state": "Active",    "vlantag": 200, "bridge": "lan" },
  "home":     { "state": "Active",    "vlantag": 310, "bridge": "lan" },
  "dmz":      { "state": "Mandatory", "vlantag": 610, "bridge": "lan" },
  "old":      { "state": "Inactive",  "vlantag": 999, "bridge": "lan" }
}
JSON
# proxmox-manager reads ${CONFIG_DIR}/zones.json — point CONFIG_DIR at a temp dir.
TMP_CFG="$(mktemp -d)"
cp "${TMP_ZONES}" "${TMP_CFG}/zones.json"
export CONFIG_DIR="${TMP_CFG}"
trap 'rm -rf "${TMP_ZONES}" "${TMP_CFG}"' EXIT

PASS=0
FAIL=0
ck() {
    local desc="$1" exp="$2" got="$3"
    if [[ "${exp}" == "${got}" ]]; then
        echo "  ok: ${desc}"; PASS=$((PASS + 1))
    else
        echo "  FAIL: ${desc} (expected '${exp}', got '${got}')"; FAIL=$((FAIL + 1))
    fi
}
ck_rc() {
    local desc="$1" exp="$2" got="$3"
    ck "${desc} (rc)" "${exp}" "${got}"
}

echo "test-proxmox-manager: sourcing helpers"
# shellcheck source=proxmox-controller disable=SC1091
. "${PM}"   # guarded main() will not run
set +e      # proxmox-manager's `set -e` leaks in via source; we test exit codes

# ── _norm: sort ';'-list numerically, drop blanks ───────────────────
ck "_norm sorts numerically"        "200;210;610"     "$(_norm '610;200;210')"
ck "_norm drops blanks"             "200;310"         "$(_norm ';200;;310;')"
ck "_norm empty stays empty"        ""                "$(_norm '')"

# ── _desired_bridge_vids: active tags only (Active+Mandatory, tag>0) ─
# srv(200) home(310) dmz(610) are active; mgmt(0) excluded, old(Inactive) excluded.
ck "_desired_bridge_vids = active set" "200 310 610"  "$(_desired_bridge_vids)"

# ── Black-box CLI checks ────────────────────────────────────────────
"${PM}" --help >/dev/null 2>&1; ck_rc "--help exits 0" "0" "$?"
"${PM}" >/dev/null 2>&1;        ck_rc "no args exits 0 (usage)" "0" "$?"
"${PM}" bogus-cmd >/dev/null 2>&1; ck_rc "unknown command exits non-zero" "1" "$?"
"${PM}" show no-such-module >/dev/null 2>&1; ck_rc "show missing module exits non-zero" "1" "$?"
# #644: per-verb help, before the zones.json check; per-verb options
CONFIG_DIR=/nonexistent "${PM}" trunks --apply --help >/dev/null 2>&1; ck_rc "trunks --apply --help exits 0 without zones.json" "0" "$?"
ck "live-ok --help prints live-ok's usage" "yes" "$(grep -q 'live-ok <vmname> <node>' <<<"$("${PM}" live-ok --help)" && echo yes || echo no)"
"${PM}" show some-vm --apply >/dev/null 2>&1; ck_rc "show --apply is refused" "1" "$?"

# ── live-migration compatibility (ADR-019) ──────────────────────────
#
# The verdict behind `live-ok`. Everything here is pure: canned QMP output and
# canned feature lists, no cluster. The live plumbing (which node, whose QMP
# socket) is exercised by the deep tier.
_W="$(mktemp -d)"
trap 'rm -rf "${_W}"' EXIT

# An expansion reports every feature as a boolean; only the true ones are given
# to the guest.
echo '{"return":{"model":{"props":{"avx512f":true,"gfni":false,"aes":true}}}}' > "${_W}/q"
ck "expansion keeps only the features the guest gets" \
   "aes avx512f " "$(cpu_features_from_qmp < "${_W}/q" | tr '\n' ' ')"

printf 'aes\navx512f\ngfni\n' > "${_W}/src"; printf 'aes\n' > "${_W}/dst"
ck "missing = what the source has and the destination does not" \
   "avx512f gfni " "$(cpu_missing "${_W}/src" "${_W}/dst" | tr '\n' ' ')"

# The distinction the whole verdict turns on: a guest EXECUTES an instruction
# set and takes SIGILL without it; it merely READS a mitigation bit.
printf 'avx512f\nverw-clear\nv-vmsave-vmload\ngfni\n' > "${_W}/m"
cpu_classify_missing "${_W}/m" "${_W}/hard" "${_W}/soft"
ck "losing an instruction set disqualifies live migration" \
   "avx512f gfni " "$(tr '\n' ' ' < "${_W}/hard")"
ck "losing a mitigation/virt-control bit is advisory only" \
   "verw-clear v-vmsave-vmload " "$(tr '\n' ' ' < "${_W}/soft")"

# The advisory list is a short allow-list, so anything unrecognised must land on
# the refusing side. A new CPU feature must not become silently migratable.
printf 'some-future-isa\n' > "${_W}/m2"
cpu_classify_missing "${_W}/m2" "${_W}/hard2" "${_W}/soft2"
ck "an unrecognised feature fails CLOSED (refuses, not allows)" \
   "some-future-isa " "$(tr '\n' ' ' < "${_W}/hard2")"

# Local disks with snapshots cannot move live (#825). Canned `pvesh get
# /nodes/<src>/qemu/<vmid>/migrate` output, trimmed to the fields that matter.
cat > "${_W}/pre" <<'J'
{"local_disks":[
 {"drivename":"efidisk0","cdrom":0,"is_cloudinit":0,"shared":0,"replicate":1,"referenced_in_snapshot":{"tappaas-1":1}},
 {"drivename":"scsi0","cdrom":0,"is_cloudinit":0,"shared":0,"replicate":1,"referenced_in_snapshot":{"tappaas-1":1}},
 {"drivename":"scsi1","cdrom":1,"is_cloudinit":1,"shared":0,"replicate":1,"referenced_in_snapshot":{"tappaas-1":1}},
 {"drivename":"scsi2","cdrom":0,"is_cloudinit":0,"shared":0,"replicate":1}]}
J
ck "a local disk with snapshots blocks a live migrate; cloud-init and snapshot-free disks do not" \
   "efidisk0 scsi0 " "$(storage_live_blockers tappaas2 343 < "${_W}/pre" 3<<< '[]' | tr '\n' ' ')"
ck "a replication job to the target lifts the block" \
   "" "$(storage_live_blockers tappaas2 343 < "${_W}/pre" 3<<< '[{"guest":"343","target":"tappaas2"}]' | tr '\n' ' ')"
ck "a replication job to ANOTHER node does not" \
   "efidisk0 scsi0 " "$(storage_live_blockers tappaas2 343 < "${_W}/pre" 3<<< '[{"guest":"343","target":"tappaas3"}]' | tr '\n' ' ')"
ck "a disabled replication job does not" \
   "efidisk0 scsi0 " "$(storage_live_blockers tappaas2 343 < "${_W}/pre" 3<<< '[{"guest":"343","target":"tappaas2","disable":1}]' | tr '\n' ' ')"
ck "a VM without snapshots is not blocked" \
   "" "$(storage_live_blockers tappaas2 343 <<< '{"local_disks":[{"drivename":"scsi0","cdrom":0,"is_cloudinit":0,"shared":0}]}' 3<<< '[]' | tr '\n' ' ')"


# A held cputype is not the running one (#827): live-ok must judge what runs.
ck "the running cpu model is the cur line, not the held new one" \
   "host" "$(printf 'cur cores: 2\ncur cpu: host\nnew cpu: x86-64-v3\n' | cpu_running_model)"
ck "…with its flags cut off" \
   "x86-64-v3" "$(printf 'cur cpu: x86-64-v3,flags=+aes\n' | cpu_running_model)"

# A guest keeps its boot node's TSC rate; a node that cannot scale TSC must run
# at that rate, or the guest hangs (Erik's cicd: AMD 2994 MHz → Intel 2200 MHz).
tsc() { tsc_live_safe "$@"; echo $?; }
ck "a different rate on a node without TSC scaling is not live-safe" "2" "$(tsc 2994328000 0 2200000)"
ck "the same rate (within calibration noise) is" "0" "$(tsc 2200012000 0 2200000)"
ck "a node that scales TSC takes any rate" "0" "$(tsc 2994328000 1 2200000)"
ck "no scaling and no known rate: cannot tell" "1" "$(tsc 2994328000 0)"

# ── CPU inventory (#827) ────────────────────────────────────────────
# Pure: canned probe output in, set arithmetic out. The live probe is the
# deep tier's.
V3='aes popcnt pni sse4.1 sse4.2 ssse3 avx avx2 bmi1 bmi2 f16c fma abm movbe xsave'
V4="${V3} avx512f avx512bw avx512cd avx512dq avx512vl"
probe() {  # probe <vendor> <cpu> <features> <runnable models>
    local f m props="" defs=""
    for f in $3; do props+="\"${f}\":true,"; done
    for m in $4; do defs+="{\"name\":\"${m}\",\"unavailable-features\":[]},"; done
    printf '@@features\n{"return":{"model":{"name":"host","props":{%s"never":false}}}}\n' "${props}"
    printf '@@definitions\n{"return":[%s{"name":"EPYC-Genoa","unavailable-features":["avx512-bf16"]}]}\n' "${defs}"
    printf '@@levels\n'
    printf 'x86-64-v2\t+popcnt;+pni;+sse4.1;+sse4.2;+ssse3\n'
    printf 'x86-64-v3\t+%s\n' "${V3// /;+}"
    printf 'x86-64-v4\t+%s\n' "${V4// /;+}"
    printf '@@cpu\n%s\n%s\n' "$1" "$2"
    [[ -n "${5:-}" ]] && printf '@@physbits\n%s\n' "$5"
    return 0
}
r1="$(probe AuthenticAMD "Zen 4" "${V4} gfni flush-l1d" "qemu64 EPYC-Rome EPYC-Milan" | cpu_probe_record n1)"
r2="$(probe AuthenticAMD "Zen 3" "${V3}" "qemu64 EPYC-Rome" | cpu_probe_record n2)"
r3="$(probe AuthenticAMD "Odd" "${V4}" "EPYC-Rome" | cpu_probe_record n3)"
ck "a probe becomes a record: the features the guest gets, not the false ones" \
   "22 false" "$(jq -r '"\(.features | length) \(.features | index("never") != null)"' <<< "${r1}")"
ck "…the models that run with nothing missing, not the others" \
   "EPYC-Milan EPYC-Rome qemu64" "$(jq -r '.models | join(" ")' <<< "${r1}")"
ck "…and Proxmox's x86-64 level definitions" \
   "x86-64-v2 x86-64-v3 x86-64-v4" "$(jq -r '.levels | keys | join(" ")' <<< "${r1}")"

inv="$(jq -s . <<< "${r1}${r2}" | cpu_inventory_compute "${CPU_ADVISORY_FEATURES}")"
ck "a node's level is the richest x86-64 model all of whose flags it offers" \
   "n1=x86-64-v4 n2=x86-64-v3" "$(jq -r '[.nodes[] | "\(.node)=\(.level)"] | join(" ")' <<< "${inv}")"
ck "the common level is the richest one inside every node's features" \
   "x86-64-v3" "$(jq -r '.common.level' <<< "${inv}")"
ck "common vendor models: those every node runs" \
   "EPYC-Rome" "$(jq -r '.common.vendorModels | join(" ")' <<< "${inv}")"
ck "n1 → n2 is not live-safe: n2 lacks instructions n1 offers" \
   "false avx512bw avx512cd avx512dq avx512f avx512vl gfni" \
   "$(jq -r '.matrix[] | select(.from == "n1") | "\(.liveSafe) \(.hard | join(" "))"' <<< "${inv}")"
ck "…a missing mitigation bit is listed apart, as advisory" \
   "flush-l1d" "$(jq -r '.matrix[] | select(.from == "n1") | .soft | join(" ")' <<< "${inv}")"
ck "n2 → n1 is live-safe: n1 offers everything n2 does" \
   "true" "$(jq -r '.matrix[] | select(.from == "n2") | .liveSafe' <<< "${inv}")"
ck "a node that cannot run qemu64 has no x86-64 level" \
   "null" "$(jq -s . <<< "${r3}" | cpu_inventory_compute "" | jq -r '.nodes[0].level')"
ck "a probe without address bits records null, and the matrix does not judge them" \
   "null true" "$(jq -r '"\(.nodes[0].physBits) \([.matrix[] | select(.from == "n2")][0].liveSafe)"' <<< "${inv}")"
ck "…nor sets a cluster minimum" "null" "$(jq -r '.common.physBits' <<< "${inv}")"

# Vendor and address bits (a mixed pair: Intel Atom 39 bits, AMD 48 bits).
ra="$(probe AuthenticAMD "Ryzen" "${V3}" "qemu64 EPYC-Rome" 48 | cpu_probe_record amd)"
ri="$(probe GenuineIntel "Atom C3758" "${V3}" "qemu64" 39 | cpu_probe_record atom)"
ck "a probe records the node's physical address bits" "48" "$(jq -r '.physBits' <<< "${ra}")"
mix="$(jq -s . <<< "${ra}${ri}" | cpu_inventory_compute "${CPU_ADVISORY_FEATURES}")"
ck "same features, other vendor: not live-safe either way" \
   "amd>atom false true; atom>amd false true" \
   "$(jq -r '[.matrix[] | "\(.from)>\(.to) \(.liveSafe) \(.otherVendor)"] | join("; ")' <<< "${mix}")"
ck "…amd → atom also has fewer address bits, atom → amd not" \
   "true false" "$(jq -r '[.matrix[] | .fewerPhysBits] | join(" ")' <<< "${mix}")"
ck "the cluster minimum is the smallest node's bits" "39" "$(jq -r '.common.physBits' <<< "${mix}")"
ri2="$(probe AuthenticAMD "Ryzen small" "${V3}" "qemu64 EPYC-Rome" 39 | cpu_probe_record small)"
same="$(jq -s . <<< "${ra}${ri2}" | cpu_inventory_compute "${CPU_ADVISORY_FEATURES}")"
ck "one vendor, same features, 48 → 39 bits: only the move down is unsafe" \
   "amd>small false; small>amd true" \
   "$(jq -r '[.matrix[] | "\(.from)>\(.to) \(.liveSafe)"] | join("; ")' <<< "${same}")"
mmd="$(cpu_inventory_markdown <<< "${mix}")"
ck "the page shows why: vendor and bits" "| amd | — | ✗ vendor bits |" "$(grep -E '^\| amd \| —' <<< "${mmd}")"
ck "…and the phys-bits the guests get" "1" "$(grep -c 'given phys-bits=39' <<< "${mmd}")"

# live-ok's pure parts for vendor and bits.
ck "lscpu → vendor and bits" "GenuineIntel 39" \
   "$(printf 'Architecture: x86_64\nAddress sizes:  39 bits physical, 48 bits virtual\nVendor ID:  GenuineIntel\n' | cpu_id_from_lscpu)"
ck "guest bits: an explicit phys-bits wins" "39" "$(cpu_guest_phys_bits 'x86-64-v2-AES,phys-bits=39' 48)"
ck "guest bits: a named model without it has QEMU's 40" "40" "$(cpu_guest_phys_bits 'x86-64-v2-AES' 48)"
ck "guest bits: host has the node's own" "48" "$(cpu_guest_phys_bits 'host,flags=+aes' 48)"
ck "guest bits: phys-bits=host too" "48" "$(cpu_guest_phys_bits 'x86-64-v3,phys-bits=host' 48)"
ck "another vendor: refused"            "vendor" "$(cpu_identity_verdict AuthenticAMD GenuineIntel 40 39)"
ck "40 guest bits onto a 39-bit CPU: refused" "bits" "$(cpu_identity_verdict AuthenticAMD AuthenticAMD 40 39)"
ck "39 guest bits onto a 39-bit CPU: fine"    "ok" "$(cpu_identity_verdict GenuineIntel GenuineIntel 39 39)"
ck "unknown vendor or bits: not judged"       "ok" "$(cpu_identity_verdict "" GenuineIntel "" 39)"
# live-ok end to end, the cluster faked: a named-model guest on the AMD node.
lo() ( # lo <dst-vendor> <dst-bits> <guest-bits>
    _vmid_of() { echo 150; }; _vm_node_map() { printf '150\tamd\n'; }; _guest_type_of() { echo qemu; }
    _vm_storage_blockers() { :; }; _vm_tsc_hz() { :; }; _vm_cputype() { echo x86-64-v2-AES; }
    _node_supports_model() { return 0; }; _vm_phys_bits() { echo "$3"; }
    _node_cpu_id() { if [[ "$1" == amd ]]; then echo "AuthenticAMD 48"; else echo "$DV $DB"; fi; }
    info() { :; }; warn() { :; }; error() { :; }; debug() { :; }
    DV="$1" DB="$2" live_ok guest dst >/dev/null 2>&1; echo $?
)
ck "live-ok: a named model to another vendor is refused (the crash that was reported)" "2" "$(lo GenuineIntel 39 39)"
ck "live-ok: same vendor, guest 40 bits onto a 39-bit CPU is refused" "2" "$(lo AuthenticAMD 39 40)"
ck "live-ok: same vendor, enough bits, model supported: safe" "0" "$(lo AuthenticAMD 48 40)"
ck "live-ok: an unreadable destination CPU is not judged here" "0" "$(lo "" "" 40)"
md="$(cpu_inventory_markdown <<< "${inv}")"
ck "the page shows the matrix: ✗ with the count one way, ✓ the other" \
   "| n1 | — | ✗ −6 |
| n2 | ✓ | — |" "$(grep -E '^\| n[12] \| (—|✓)' <<< "${md}")"

# ── _bridge_vids_outcome: what one node's ifreload means ─────────────
echo "── bridge-vids apply outcome ──"
_bvo() { _bridge_vids_outcome n3 "$1" "$2" >/dev/null 2>"${TMP_CFG}/bvo.err"; echo $?; }
ck "a clean ifreload is applied"             0 "$(_bvo 0 '')"
MISS='warning: wan: bridge-fd: value of out range "0": valid attribute range: 2-255
error: lanbond: skipping slave usblan0, does not exist'
ck "only a missing bond member: applied, warned" 1 "$(_bvo 1 "${MISS}")"
w="$(_bridge_vids_outcome n3 1 "${MISS}" 2>&1)"
[[ "${w}" == *"usblan0 (in lanbond)"* ]] && ck "…the warning names the port and its bond" ok ok || ck "…the warning names the port and its bond" "usblan0 (in lanbond)" "${w}"
OTHER="${MISS}
error: lan: netlink: cannot set vlan 298"
ck "any other ifreload error fails the node"   2 "$(_bvo 1 "${OTHER}")"
grep -q "cannot set vlan 298" "${TMP_CFG}/bvo.err" && ck "…and prints that error" ok ok || ck "…and prints that error" "cannot set vlan 298" "$(cat "${TMP_CFG}/bvo.err")"
grep -q "restored" "${TMP_CFG}/bvo.err" && ck "…without claiming a restore it never did" absent present || ck "…without claiming a restore it never did" absent absent
ck "an ssh failure (255) fails the node"       2 "$(_bvo 255 'ssh: connect to host n3 port 22: Connection refused')"

# The whole loop under set -e, as the controller runs: a node that applies with
# a warning must not end the run before the next node.
loop="$(bash -e -c '
    . "$1" >/dev/null 2>&1; set -e
    _desired_bridge_vids() { echo "200 298"; }
    _cluster_nodes() { echo "n3 n1"; }
    ssh() { case "$*" in
        *awk*want*) [[ "$*" == *n3.mgmt* ]] && { echo "error: lanbond: skipping slave usblan0, does not exist"; return 1; }; return 0 ;;
        *) echo "200" ;; esac; }
    DRIFT=0 CHANGED=0 ERRORS=0
    reconcile_bridge_vids 1 >/dev/null 2>&1
    echo "changed=${CHANGED} errors=${ERRORS}"' _ "${PM}" 2>/dev/null)"
ck "under set -e, a warned node does not stop the next one" "changed=2 errors=0" "${loop}"

echo ""
echo "test-proxmox-manager: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
