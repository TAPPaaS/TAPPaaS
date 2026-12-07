#!/usr/bin/env bash
#
# TAPPaaS Cluster Module Test
#
# Validates the cluster foundation module: VM/LXC lifecycle scripts, the
# vm-net.sh network helpers, the cluster:vm drift reconciler (services/vm/
# update-service.sh, #192), the cluster:ha drift reconciler (services/ha/
# update-service.sh, #193), and the cluster:lxc provisioner + reconciler
# (services/lxc/, #203).
#
# Standard mode: quick checks (~seconds) — file presence, vm-net.sh unit
#                tests, and a read-only drift --check against installed VMs.
# Deep mode:     additionally stands up disposable test guests and verifies the
#                reconcilers correct induced drift:
#                  #192 — VM zone change (net0 VLAN tag + DNS)
#                  #193 — replication-schedule + HA-rule node drift (≥2 nodes)
#                  #203 — LXC create in the default zone + DNS + cores drift
#                The drift target is the org-named DEFAULT zone (site.json .name,
#                Active per zones-init), NOT a hardcoded legacy zone — see the
#                resolver below.
#                Creates and deletes real VMs/containers (~minutes).
#
# Usage: ./test.sh [module-name]
#
# Environment:
#   TAPPAAS_TEST_DEEP=1  Run deep tests (VM creation + drift reconcile)
#   TAPPAAS_DEBUG=1      Show debug output
#

set -uo pipefail
# No `| grep -q` here: grep -q exits at its first match, the writer then dies of
# SIGPIPE and pipefail fails the check — a timing flake (deep run, 2026-10-08).

# Accept --deep as well as TAPPAAS_TEST_DEEP=1. Every gate below reads the
# variable, so exporting it here is all a flag needs to do — and exporting (not
# just setting) is what carries it into any suite this one dispatches. Without
# this, `test.sh --deep` silently ran the fast path.
for _a in "$@"; do [[ "${_a}" == "--deep" ]] && export TAPPAAS_TEST_DEEP=1; done


# shellcheck source=/home/tappaas/bin/common-install-routines.sh disable=SC1091
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly CONFIG_DIR="/home/tappaas/config"
readonly MGMT="mgmt"

DEEP="${TAPPAAS_TEST_DEEP:-0}"
# The composed field schema (#567). vmtag lives in cluster/fields.json and bios
# in cluster/services/vm/fields.json now, so reading schemas/module-fields.json
# would find neither — it holds only the 19 fields no service owns.
CT_SCHEMA="$(mktemp)"
trap 'rm -f "${CT_SCHEMA}"' EXIT
"${SCRIPT_DIR}/../tappaas-cicd/scripts/compose-fields.sh" "${SCRIPT_DIR}/.." > "${CT_SCHEMA}" 2>/dev/null || true


PASS=0
FAIL=0
SKIP=0

pass() { info "  ${GN}✓${CL} $1"; PASS=$((PASS + 1)); }
fail() { error "  ✗ $1"; FAIL=$((FAIL + 1)); }
skip() { info "  ${YW}⊘${CL} $1 (skipped)"; SKIP=$((SKIP + 1)); }
indent() { while IFS= read -r _l; do printf '      %s\n' "${_l}"; done; }

readonly SSH_OPTS="-o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes"

# Find the node a VMID lives on (cluster-wide); echoes "<node> <status>".
# Matches both qemu VMs and lxc containers (vmid is unique cluster-wide).
find_vm() {
    local vmid="$1" node row
    for node in $(get_all_node_hostnames); do
        # shellcheck disable=SC2086  # SSH_OPTS is intentionally word-split
        row=$(ssh ${SSH_OPTS} "root@${node}.${MGMT}.internal" \
            "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
            | jq -r --argjson id "${vmid}" \
                '.[] | select(.vmid == $id and (.type == "qemu" or .type == "lxc")) | "\(.node) \(.status)"' 2>/dev/null) || true
        if [[ -n "${row}" ]]; then echo "${row}"; return 0; fi
    done
    return 1
}

# ── Default service zone resolution (ADR-007) ──────────────────────
# The deep drift tests must target the zone a REAL module lands in — the
# org-named default zone that `zones-init --name <N>` makes Active on every
# fresh install AND migration (site.json .name; renamed from `srv`). The former
# hardcode (`srvHome`/VLAN 210) is a catalog zone that stays Inactive on a
# minimal deploy, so a VM placed there never gets DHCP and the install times out
# — which is exactly why the deep sweep's srvHome VMs failed while the mgmt ones
# passed. Resolve site.json .name, assert it is present + Active in zones.json,
# and read its VLAN tag. Echoes "<zone> <vlantag>"; non-zero when unresolvable
# (callers skip the drift tests rather than fail).
resolve_default_zone_and_vlan() {
    local site="${CONFIG_DIR}/site.json" zones="${CONFIG_DIR}/zones.json"
    local name state vlan
    [[ -f "$site" && -f "$zones" ]] || return 1
    name="$(jq -r '.defaultEnvironment // .name // empty' "$site" 2>/dev/null)"
    [[ -n "$name" && "$name" != "mgmt" ]] || return 1
    state="$(jq -r --arg z "$name" '.[$z].state // empty' "$zones" 2>/dev/null)"
    vlan="$(jq -r --arg z "$name" '.[$z].vlantag // empty' "$zones" 2>/dev/null)"
    [[ "$state" == "Active" && -n "$vlan" ]] || return 1
    printf '%s %s\n' "$name" "$vlan"
}

DEFAULT_ZONE=""
DEFAULT_VLAN=""
if _dz="$(resolve_default_zone_and_vlan)"; then
    DEFAULT_ZONE="${_dz%% *}"
    DEFAULT_VLAN="${_dz##* }"
fi

# The HA drift test (#193) needs a replication target — i.e. ≥2 cluster nodes.
NODE_COUNT="$(get_all_node_hostnames 2>/dev/null | wc -w | tr -d ' ')"

# --runtime-only (the update's pre- and post-update tests, #595): only what says
# something about the live cluster. The checks that read only this source tree
# (scripts present, library unit tests, source-order assertions) say the same
# before and after every module update; they run in the module's own test.
# Where a long run spends its time: one line per step, and a step-times line at
# the end (test_step). Seven with --deep, three without.
TEST_STEPS=$(( DEEP == 1 ? 7 : 3 ))
test_step "source checks (Tests 1-2c)"
RUNTIME_ONLY="${TAPPAAS_TEST_RUNTIME_ONLY:-0}"
if [[ "${RUNTIME_ONLY}" == "1" ]]; then
    info "${BOLD}Tests 1–2c: source checks${CL} — skipped (--runtime-only: live checks only)"
else

# ── Test 1: VM lifecycle + reconciler scripts present ───────────────

info "${BOLD}Test 1: Cluster scripts present${CL}"

required=(
    Create-TAPPaaS-VM.sh
    Create-TAPPaaS-LXC.sh
    lib/vm-net.sh
    lib/test-node-mgmt-ip.sh
    lib/test-node-placeholders.sh
    lib/test-storage-resolve.sh
    lib/test-config-storage-free.sh
    lib/test-guest-hook.sh
    setup-node-mail.sh
    lib/test-node-mail.sh
    setup-guest-hook.sh
    lib/test-vm-net.sh
    lib/zfs-thin.sh
    lib/test-zfs-thin.sh
    lib/remove-node-lib.sh
    lib/test-remove-node.sh
    remove-node.sh
    lan-uplink.sh
    lib/lan-bond-lib.sh
    lib/vswitch-lib.sh
    lib/test-vswitch-lib.sh
    lib/test-bootstrap-join.sh
    lib/lan-uplink-lib.sh
    lib/test-lan-bond-lib.sh
    lib/test-lan-uplink-lib.sh
    services/vm/install-service.sh
    services/vm/update-service.sh
    services/vm/delete-service.sh
    services/vm/test-service.sh
    services/ha/install-service.sh
    services/ha/update-service.sh
    services/ha/delete-service.sh
    services/ha/test-service.sh
    services/lxc/install-service.sh
    services/lxc/update-service.sh
    services/lxc/delete-service.sh
    services/lxc/test-service.sh
)
missing=0
for f in "${required[@]}"; do
    if [[ ! -f "${SCRIPT_DIR}/${f}" ]]; then
        fail "Missing: ${f}"; missing=$((missing + 1))
    fi
done
[[ "${missing}" -eq 0 ]] && pass "All ${#required[@]} cluster scripts present"

# Both update-service.sh reconcilers must be executable (called by update-module.sh)
if [[ -x "${SCRIPT_DIR}/services/vm/update-service.sh" \
   && -x "${SCRIPT_DIR}/services/ha/update-service.sh" ]]; then
    pass "vm + ha update-service.sh are executable"
else
    fail "an update-service.sh is not executable"
fi

# cluster:ha apply order: migrate BEFORE pvesr. `pvesr create-local-job` takes
# its source from the node the guest is on, and Proxmox rejects source ==
# target — so a VM that has drifted onto its own failover node can only get a
# replication job after the migrate that moves it off. With the two the other
# way round, reconcile died on "Source and target must not be identical" with
# the fix for it still queued behind. Asserted on source order because the live
# case needs a two-node failover to reproduce (deep test-hadrift territory).
HA_UPSVC="${SCRIPT_DIR}/services/ha/update-service.sh"
ha_code_line() { grep -n "$1" "${HA_UPSVC}" | grep -vE '^[0-9]+:[[:space:]]*#' | tail -1 | cut -d: -f1; }
mig_ln=$(ha_code_line 'crm-command \${MOVE_CMD}')
repl_ln=$(ha_code_line 'pvesr create-local-job')
if [[ -n "${mig_ln}" && -n "${repl_ln}" && "${mig_ln}" -lt "${repl_ln}" ]]; then
    pass "cluster:ha applies placement before replication (pvesr source != target)"
else
    fail "cluster:ha would create the replication job before migrating (line ${repl_ln:-?} before ${mig_ln:-?})"
fi

# ... and when the migrate cannot run (primary offline), the identical
# source/target case must be named by us, not by a bare pvesr error.
if grep -q 'is on its failover node' "${HA_UPSVC}"; then
    pass "cluster:ha names the identical source/target case when it cannot migrate"
else
    fail "cluster:ha has no guard for 'guest sits on its own replication target'"
fi

# ── Test 2: vm-net.sh helper unit tests ─────────────────────────────

info "${BOLD}Test 2: vm-net.sh helper unit tests${CL}"

if [[ -x "${SCRIPT_DIR}/lib/test-vm-net.sh" ]]; then
    if vmnet_out=$("${SCRIPT_DIR}/lib/test-vm-net.sh" 2>&1); then
        pass "$(tail -1 <<< "${vmnet_out}")"
    else
        fail "vm-net.sh unit tests failed"
        indent <<< "${vmnet_out}"
    fi
else
    fail "lib/test-vm-net.sh not found or not executable"
fi

# Thin provisioning (#773): which disks count, report, thin/thick.
info "${BOLD}Test 2a0: zfs-thin node script (#773)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-zfs-thin.sh" ]]; then
    if zt_out=$("${SCRIPT_DIR}/lib/test-zfs-thin.sh" 2>&1); then
        pass "$(tail -1 <<< "${zt_out}")"
    else
        fail "zfs-thin unit tests failed"
        indent <<< "${zt_out}"
    fi
else
    fail "lib/test-zfs-thin.sh not found or not executable"
fi

# Automatic disk growth (#100): when, by how much, and whether the pool has room.
info "${BOLD}Test 2a0a: disk auto-grow decisions (#100)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-disk-grow-lib.sh" ]]; then
    if dg_out=$("${SCRIPT_DIR}/lib/test-disk-grow-lib.sh" 2>&1); then
        pass "$(tail -1 <<< "${dg_out}")"
    else
        fail "disk-grow-lib unit tests failed"
        indent <<< "${dg_out}"
    fi
else
    fail "lib/test-disk-grow-lib.sh not found or not executable"
fi

# The failover node carries the guest's network (#836).
info "${BOLD}Test 2a0e: HA failover node bridges (#836)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-ha-bridge-lib.sh" ]]; then
    if hb_out=$("${SCRIPT_DIR}/lib/test-ha-bridge-lib.sh" 2>&1); then
        pass "$(tail -1 <<< "${hb_out}")"
    else
        fail "ha-bridge-lib unit tests failed"
        indent <<< "${hb_out}"
    fi
else
    fail "lib/test-ha-bridge-lib.sh not found or not executable"
fi

# Rented servers joined by a vSwitch: underlay, lan over VXLAN, corosync links.
info "${BOLD}Test 2a0e2: vSwitch and lan across rented servers${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-vswitch-lib.sh" ]]; then
    if vs_out=$("${SCRIPT_DIR}/lib/test-vswitch-lib.sh" 2>&1); then
        pass "$(tail -1 <<< "${vs_out}")"
    else
        fail "vswitch-lib unit tests failed"
        indent <<< "${vs_out}"
    fi
else
    fail "lib/test-vswitch-lib.sh not found or not executable"
fi

# The lan uplink as a bond (#40): rendering, findings, port names.
info "${BOLD}Test 2a0f: lan uplink — bond rendering and findings (#40)${CL}"
for _t in test-lan-bond-lib.sh test-lan-uplink-lib.sh; do
    if [[ -x "${SCRIPT_DIR}/lib/${_t}" ]]; then
        if lu_out=$("${SCRIPT_DIR}/lib/${_t}" 2>&1); then
            pass "${_t}: $(tail -1 <<< "${lu_out}")"
        else
            fail "${_t} failed"
            indent <<< "${lu_out}"
        fi
    else
        fail "lib/${_t} not found or not executable"
    fi
done

# haCpu (#827): the CPU model an HA guest runs, from the cluster's inventory.
info "${BOLD}Test 2a0d: HA CPU model decisions (#827)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-ha-cpu-lib.sh" ]]; then
    if hc_out=$("${SCRIPT_DIR}/lib/test-ha-cpu-lib.sh" 2>&1); then
        pass "$(tail -1 <<< "${hc_out}")"
    else
        fail "ha-cpu-lib unit tests failed"
        indent <<< "${hc_out}"
    fi
else
    fail "lib/test-ha-cpu-lib.sh not found or not executable"
fi

# The installer's pool loop (#405): a pool with no free disk left is not offered.
info "${BOLD}Test 2a0b: config-storage free disks (#405)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-config-storage-free.sh" ]]; then
    if cs_out=$("${SCRIPT_DIR}/lib/test-config-storage-free.sh" 2>&1); then
        pass "$(tail -1 <<< "${cs_out}")"
    else
        fail "config-storage free-disk unit tests failed"
        indent <<< "${cs_out}"
    fi
else
    fail "lib/test-config-storage-free.sh not found or not executable"
fi

# Guests wait for the firewall (#127): the node script and the hookscript.
info "${BOLD}Test 2a0c: guest start hook (#127)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-guest-hook.sh" ]]; then
    if gh_out=$("${SCRIPT_DIR}/lib/test-guest-hook.sh" 2>&1); then
        pass "$(tail -1 <<< "${gh_out}")"
    else
        fail "guest start hook unit tests failed"
        indent <<< "${gh_out}"
    fi
else
    fail "lib/test-guest-hook.sh not found or not executable"
fi

# The nodes' mail alias database (#946): setup-node-mail.sh against a fake Postfix.
info "${BOLD}Test 2a0d: node mail alias database (#946)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-node-mail.sh" ]]; then
    if nm_out=$("${SCRIPT_DIR}/lib/test-node-mail.sh" 2>&1); then
        pass "$(tail -1 <<< "${nm_out}")"
    else
        fail "node mail unit tests failed"
        indent <<< "${nm_out}"
    fi
else
    fail "lib/test-node-mail.sh not found or not executable"
fi

# Removing a node (#417): what blocks it, the storage entries, the erase.
info "${BOLD}Test 2a1: remove-node decisions (#417)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-remove-node.sh" ]]; then
    if rn_out=$("${SCRIPT_DIR}/lib/test-remove-node.sh" 2>&1); then
        pass "$(tail -1 <<< "${rn_out}")"
    else
        fail "remove-node unit tests failed"
        indent <<< "${rn_out}"
    fi
else
    fail "lib/test-remove-node.sh not found or not executable"
fi

# A node number is a sequence, not a list of nine (#673): tappaasN gets
# <subnet>.<9+N> until the mgmt DHCP pool. No node, no console.
info "${BOLD}Test 2a2: node mgmt IP is a sequence (#673)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-node-mgmt-ip.sh" ]]; then
    if nm_out=$("${SCRIPT_DIR}/lib/test-node-mgmt-ip.sh" 2>&1); then
        pass "$(tail -1 <<< "${nm_out}")"
    else
        fail "node-mgmt-ip unit tests failed"
        indent <<< "${nm_out}"
    fi
else
    fail "lib/test-node-mgmt-ip.sh not found or not executable"
fi

# A guest is built on a pool the target node actually has (#692). `tanka1` was
# the fallback whatever node it landed on, and the mismatch only surfaced at
# `qm importdisk`, after the image download. Stubbed pvesh, no cluster.
info "${BOLD}Test 2a4: the storage pool is resolved against the node (#692)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-storage-resolve.sh" ]]; then
    if st_out=$("${SCRIPT_DIR}/lib/test-storage-resolve.sh" 2>&1); then
        pass "$(tail -1 <<< "${st_out}")"
    else
        fail "storage-resolve unit tests failed"
        indent <<< "${st_out}"
    fi
else
    fail "lib/test-storage-resolve.sh not found or not executable"
fi

# The shipped node placeholders are retired on every site by the update, not by
# a config migration — the firewall is live state (ADR-025 D3). Stubbed dns-manager.
info "${BOLD}Test 2a3: unused node DNS placeholders are retired (#673)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-node-placeholders.sh" ]]; then
    if np_out=$("${SCRIPT_DIR}/lib/test-node-placeholders.sh" 2>&1); then
        pass "$(tail -1 <<< "${np_out}")"
    else
        fail "node-placeholders unit tests failed"
        indent <<< "${np_out}"
    fi
else
    fail "lib/test-node-placeholders.sh not found or not executable"
fi

# reboot_one_node drain-timeout must disable HA maintenance mode, not strand the
# node (#507). Stubbed cluster calls; no ssh/Proxmox.
info "${BOLD}Test 2b: reboot-node-lib drain-timeout HA maintenance (#507)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-reboot-node-lib.sh" ]]; then
    if rn_out=$("${SCRIPT_DIR}/lib/test-reboot-node-lib.sh" 2>&1); then
        pass "$(tail -1 <<< "${rn_out}")"
    else
        fail "reboot-node-lib unit tests failed"
        indent <<< "${rn_out}"
    fi
else
    fail "lib/test-reboot-node-lib.sh not found or not executable"
fi

# bootstrap's rescue check waits for the rescue system to boot after a reset,
# but not for a refused key. Stubbed ssh; no server.
info "${BOLD}Test 2c: bootstrap waits for the rescue system${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-bootstrap-rescue.sh" ]]; then
    if br_out=$("${SCRIPT_DIR}/lib/test-bootstrap-rescue.sh" 2>&1); then
        pass "$(tail -1 <<< "${br_out}")"
    else
        fail "bootstrap rescue_wait unit tests failed"
        indent <<< "${br_out}"
    fi
else
    fail "lib/test-bootstrap-rescue.sh not found or not executable"
fi

# bootstrap's join of a second rented server: its name, the vSwitch addresses,
# the network scripts fetched on both servers. No server.
info "${BOLD}Test 2c2: bootstrap plans a second rented server's join${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-bootstrap-join.sh" ]]; then
    if bj_out=$("${SCRIPT_DIR}/lib/test-bootstrap-join.sh" 2>&1); then
        pass "$(tail -1 <<< "${bj_out}")"
    else
        fail "bootstrap join_plan unit tests failed"
        indent <<< "${bj_out}"
    fi
else
    fail "lib/test-bootstrap-join.sh not found or not executable"
fi

# qdevice.sh reaches the QDevice's host directly or through a node, and stops
# before changing anything when it cannot log in or a node lacks TCP 5403.
info "${BOLD}Test 2c3: qdevice.sh reaches its host through a node${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-qdevice-lib.sh" ]]; then
    if qd_out=$("${SCRIPT_DIR}/lib/test-qdevice-lib.sh" 2>&1 </dev/null); then
        pass "$(tail -1 <<< "${qd_out}")"
    else
        fail "qdevice.sh unit tests failed"
        indent <<< "${qd_out}"
    fi
else
    fail "lib/test-qdevice-lib.sh not found or not executable"
fi

# When install-platform.sh stops, the re-run line repeats the real arguments.
info "${BOLD}Test 2d: install re-run line repeats the install's arguments${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-install-rerun-hint.sh" ]]; then
    if ih_out=$("${SCRIPT_DIR}/lib/test-install-rerun-hint.sh" 2>&1); then
        pass "$(tail -1 <<< "${ih_out}")"
    else
        fail "install re-run hint unit tests failed"
        indent <<< "${ih_out}"
    fi
else
    fail "lib/test-install-rerun-hint.sh not found or not executable"
fi

# A re-run of the install recognises the firewall it built, API on 443 or 8443.
info "${BOLD}Test 2e: firewall re-run recognises the built firewall${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-firewall-rerun.sh" ]]; then
    if fr_out=$("${SCRIPT_DIR}/lib/test-firewall-rerun.sh" 2>&1); then
        pass "$(tail -1 <<< "${fr_out}")"
    else
        fail "firewall re-run unit tests failed"
        indent <<< "${fr_out}"
    fi
else
    fail "lib/test-firewall-rerun.sh not found or not executable"
fi

# The repository an install comes from: --repo / TAPPAAS_REPO, cicd's clone, site.json.
info "${BOLD}Test 2f: install from another repository${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-bootstrap-repo.sh" ]]; then
    if br_out=$("${SCRIPT_DIR}/lib/test-bootstrap-repo.sh" 2>&1); then
        pass "$(tail -1 <<< "${br_out}")"
    else
        fail "install repository unit tests failed"
        indent <<< "${br_out}"
    fi
else
    fail "lib/test-bootstrap-repo.sh not found or not executable"
fi

# The kernel-prune keep/remove computation must never drop the RUNNING kernel
# and must keep running + latest + latest-1 (#592). Pure logic on synthetic
# package lists; no ssh/apt.
info "${BOLD}Test 2c: kernel-prune keep/remove computation (#592)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-kernel-prune.sh" ]]; then
    if kp_out=$("${SCRIPT_DIR}/lib/test-kernel-prune.sh" 2>&1); then
        pass "$(tail -1 <<< "${kp_out}")"
    else
        fail "kernel-prune unit tests failed"
        indent <<< "${kp_out}"
    fi
else
    fail "lib/test-kernel-prune.sh not found or not executable"
fi

fi  # Tests 1–2c (source)

test_step "live checks (Tests 3-6)"
# ── Test 3: drift --check against an installed VM (read-only) ───────

info "${BOLD}Test 3: Drift reconciler --check (read-only)${CL}"

# Is any Proxmox node reachable?
node_reachable=0
for node in $(get_all_node_hostnames); do
    # shellcheck disable=SC2086
    if ssh ${SSH_OPTS} "root@${node}.${MGMT}.internal" "true" &>/dev/null; then
        node_reachable=1; break
    fi
done

# A config whose guest exists and runs: the live checks below need one.
HAS_GUEST='(.status // "") != "archived" and (.suspended // false) != true and (.stack // "") != "template"'

if [[ "${node_reachable}" -eq 0 ]]; then
    skip "no Proxmox node reachable"
else
    # Pick an installed module that dependsOn cluster:vm (skip the test fixture).
    # Only one with a guest: an archived module's VM is gone, a suspended one is
    # stopped on purpose and a template is no running guest — each made every
    # run fail on a module the sweep does not touch (report-service exit 5).
    target=""
    for j in "${CONFIG_DIR}"/*.json; do
        m=$(basename "$j" .json)
        [[ "$m" == "test-vmdrift" || "$m" == "test-hadrift" || "$m" == "test-lxcdrift" ]] && continue
        if jq -e "${HAS_GUEST}"' and ((.dependsOn // []) | index("cluster:vm") != null)' "$j" >/dev/null 2>&1; then
            target="$m"; break
        fi
    done

    if [[ -z "${target}" ]]; then
        skip "no installed cluster:vm module to check"
    elif "${SCRIPT_DIR}/services/vm/update-service.sh" --check "${target}" >/dev/null 2>&1; then
        pass "update-service.sh --check ${target} succeeded (live qm config parsed)"
    else
        fail "update-service.sh --check ${target} failed"
    fi
fi

if [[ "${RUNTIME_ONLY}" != "1" ]]; then  # Tests 3a0–3a2 read only the source
# ── Test 3a2: both create paths agree on the vmtag default (ADR-020 D9) ──
#
# An undeclared field is compared against its module-fields.json default, which
# is only safe while the INSTALL path builds with that same default. vmtag is
# where the two guest types had drifted apart: the VM path read it with NO
# default, making a missing vmtag a hard error mid-install, while the LXC path
# quietly defaulted. (That no manifest reintroduces a per-field opt-out is
# asserted in module-manager's manifest.test.ts, across every field.)
info "${BOLD}Test 3a0: the cluster's only node changes its lan uplink in place${CL}"
# lab2 2026-11-04: a first node cannot be drained (no other node), so its LAN port could not move.
if grep -q 'rn_undrain_node() { :; }   # nothing was drained' "${SCRIPT_DIR}/lan-uplink.sh" \
   && grep -q '\[\[ "${alone}" != 1 \]\]' "${SCRIPT_DIR}/lan-uplink.sh"; then
    pass "lan-uplink set skips the drain and the watchdog wait on a one-node cluster"
else
    fail "lan-uplink set drains even the cluster's only node — the first node's LAN port cannot move"
fi

info "${BOLD}Test 3a1: a clone is built on the resolved storage${CL}"
# lab2 2026-11-03: identity cloned onto local-zfs, the template's pool, with tanka1 there.
if grep -q '_clone_with_progress "${CURRENT_NODE}" "${IMAGE}" "${VMID}" "${VMNAME}" "" "${STORAGE}"' "${SCRIPT_DIR}/Create-TAPPaaS-VM.sh" \
   && grep -q 'qm migrate $VMID $NODE --online 0 --targetstorage ${STORAGE}' "${SCRIPT_DIR}/Create-TAPPaaS-VM.sh"; then
    pass "a local clone takes --storage, a remote one migrates with --targetstorage"
else
    fail "a clone stays on the template's storage, not the one resolve_storage chose"
fi

info "${BOLD}Test 3a2: the create paths agree with the schema default${CL}"

_vm_tag="$(sed -n "s/^VMTAG=\"\$(get_config_value 'vmtag' *'\([^']*\)')\"/\1/p" "${SCRIPT_DIR}/Create-TAPPaaS-VM.sh")"
_ct_tag="$(sed -n "s/^VMTAG=\"\$(get_config_value 'vmtag' *'\([^']*\)')\"/\1/p" "${SCRIPT_DIR}/Create-TAPPaaS-LXC.sh")"
_schema_tag="$(jq -r '.fields.vmtag.default' "${CT_SCHEMA}" 2>/dev/null)"

if [[ -z "${_vm_tag}" ]]; then
    fail "Create-TAPPaaS-VM.sh reads vmtag with no default — a missing vmtag would be a hard error"
elif [[ "${_vm_tag}" != "${_ct_tag}" ]]; then
    fail "create paths disagree on the vmtag default (VM='${_vm_tag}' LXC='${_ct_tag}')"
elif [[ "${_vm_tag}" != "${_schema_tag}" ]]; then
    fail "create paths default vmtag to '${_vm_tag}' but the schema says '${_schema_tag}'"
else
    pass "both create paths default vmtag to the schema's '${_schema_tag}'"
fi

fi  # Tests 3a0–3a2 (source)

# ── Test 3a3: no module can drift unfixably on bios (ADR-020 D9) ──
#
# bios is `recreate`: config and reality can never be reconciled in place, so a
# divergence FAILS the converge with no way out short of a rebuild. Every other
# field retired from the v0.5 opt-out degrades to noise; this one degrades to a
# broken update, which is why it gets a HARD gate rather than an advisory check.
#
# A guest TAPPaaS created is on the schema default (ovmf), so the danger is a
# guest built elsewhere and adopted while declaring nothing. install-service.sh
# now records the observed firmware at install; this asserts the estate has no
# pre-existing instance of the case that record exists to prevent.
info "${BOLD}Test 3a3: bios is declared wherever it differs from the default${CL}"

_bios_default="$(jq -r '.fields.bios.default' "${CT_SCHEMA}" 2>/dev/null)"
if [[ -z "${_bios_default}" || "${_bios_default}" == "null" ]]; then
    fail "cannot read the bios schema default"
elif [[ "${node_reachable}" -eq 0 ]]; then
    skip "bios gate (no reachable node)"
else
    _bios_bad=""
    _bios_mods=()
    for _cfg in "${CONFIG_DIR}"/*.json; do
        [[ -f "${_cfg}" ]] || continue
        _mod="$(basename "${_cfg}" .json)"
        jq -e '.vmid != null and (.status // "") != "external"
               and (((.dependsOn // []) | index("cluster:vm")) != null)' "${_cfg}" >/dev/null 2>&1 || continue
        # Declared is always safe — the operator has stated the firmware.
        jq -e '(.bios // .config."cluster:vm".bios) != null' "${_cfg}" >/dev/null 2>&1 && continue
        _bios_mods+=("${_mod}")
    done
    # One report per guest, six at a time: each is an ssh round trip to its node,
    # and one after another they were most of this test's time on a large site.
    _bios_out="$(mktemp -d "${TMPDIR:-/tmp}/cluster-bios.XXXXXX")"
    if [[ ${#_bios_mods[@]} -gt 0 ]]; then
        printf '%s\n' "${_bios_mods[@]}" | xargs -P 6 -I{} sh -c \
            '"$1" "$2" 2>/dev/null | jq -r ".bios // empty" > "$3/$2"' _ \
            "${SCRIPT_DIR}/services/vm/report-service.sh" {} "${_bios_out}"
    fi
    for _mod in "${_bios_mods[@]+"${_bios_mods[@]}"}"; do
        _live="$(cat "${_bios_out}/${_mod}" 2>/dev/null)"
        [[ -z "${_live}" ]] && continue          # unreachable guest: not this test's verdict
        [[ "${_live}" == "${_bios_default}" ]] || _bios_bad+=" ${_mod}(${_live})"
    done
    rm -f "${_bios_out}"/* && rmdir "${_bios_out}"
    if [[ -z "${_bios_bad}" ]]; then
        pass "every undeclared guest runs the schema default bios (${_bios_default})"
    else
        fail "undeclared bios != '${_bios_default}' — unfixable recreate drift:${_bios_bad}; declare it (module modify --set bios=...)"
    fi
fi

# ── Test 3b: report-service.sh — the actual-state reader (ADR-020) ──
#
# report-service.sh is the READ half of the ADR-020 D7 contract: the manager
# resolves DESIRED, this reports ACTUAL, and the one differ in the manager
# compares them. What is asserted here is the CONTRACT, not any particular
# value: valid JSON, every declared key present, and the located node agreeing
# with the cluster — because a consumer that cannot tell "the guest has no
# net1" from "the reporter did not look" is exactly what this replaces.

info "${BOLD}Test 3b: cluster:vm report-service.sh (actual-state contract)${CL}"

REPORTER="${SCRIPT_DIR}/services/vm/report-service.sh"
# The liveKeys fields.json declares, plus the three locator keys.
# `cloudInit` is here because it is ALWAYS observable (the cloud-init drive is
# in the config text); `os` deliberately is NOT, because it comes from the guest
# agent and is omitted when the agent cannot answer — see the os assertions
# below, which check exactly that conditional contract.
readonly REPORT_KEYS="vmid node status name cores memory cpu tags bios ostype storage diskSize net0 net1 cloudInit"

if [[ ! -x "${REPORTER}" ]]; then
    fail "report-service.sh is missing or not executable"
elif ! bash -n "${REPORTER}" 2>/dev/null; then
    fail "report-service.sh does not parse"
else
    pass "report-service.sh parses and is executable"

    # Usage contract: no module name is a usage error (2), not a crash.
    "${REPORTER}" >/dev/null 2>&1
    rc=$?
    if [[ ${rc} -eq 2 ]]; then
        pass "report-service.sh with no module exits 2 (usage)"
    else
        fail "report-service.sh with no module should exit 2, got ${rc}"
    fi

    # Each failure mode has its OWN exit code, so a consumer never has to
    # pattern-match stderr to tell "the cluster is down" from "this guest is
    # gone" from "it is there but unreadable" (#526). An unknown module is 3:
    # not deployed here.
    "${REPORTER}" __no_such_module__ >/dev/null 2>&1
    rc=$?
    if [[ ${rc} -eq 3 ]]; then
        pass "report-service.sh on an undeployed module exits 3 (not deployed)"
    else
        fail "report-service.sh on an undeployed module should exit 3, got ${rc}"
    fi

    # A guest of the WRONG TYPE for this reporter is "not present on any node"
    # (5), not a crash — that is the code module-manager retries the other
    # reporter on, so a module whose dependsOn names the wrong cluster service
    # is still reported.
    lxc_probe=""
    for j in "${CONFIG_DIR}"/*.json; do
        if jq -e "${HAS_GUEST}"' and ((.dependsOn // []) | index("cluster:lxc") != null)' "$j" >/dev/null 2>&1; then
            lxc_probe="$(basename "$j" .json)"; break
        fi
    done
    if [[ -n "${lxc_probe}" ]]; then
        "${REPORTER}" "${lxc_probe}" >/dev/null 2>&1
        rc=$?
        if [[ ${rc} -eq 5 ]]; then
            pass "the VM reporter says 'not present' (5) for a container, so the caller can retry"
        else
            fail "the VM reporter should exit 5 for a container, got ${rc}"
        fi
    else
        skip "wrong-guest-type probe (no cluster:lxc module deployed)"
    fi

    if [[ "${node_reachable}" -eq 0 || -z "${target:-}" ]]; then
        skip "live report (no reachable node / no installed cluster:vm module)"
    else
        report="$("${REPORTER}" "${target}" 2>/dev/null)"
        rc=$?
        if [[ ${rc} -ne 0 ]]; then
            fail "report-service.sh ${target} exited ${rc}"
        elif ! jq -e . >/dev/null 2>&1 <<< "${report}"; then
            fail "report-service.sh ${target} did not emit valid JSON"
        else
            pass "report-service.sh ${target} emits valid JSON"

            missing=""
            for k in ${REPORT_KEYS}; do
                jq -e --arg k "$k" 'has($k)' >/dev/null 2>&1 <<< "${report}" || missing+=" ${k}"
            done
            if [[ -z "${missing}" ]]; then
                pass "every declared liveKey is present (absent values are empty, not omitted)"
            else
                fail "report-service.sh omitted key(s):${missing}"
            fi

            # Every value must be a STRING. The manager normalizes per the
            # manifest's declared normalizer; a reporter that emitted a number
            # for cores and a string for memory would make that comparison
            # type-dependent.
            if jq -e 'to_entries | all(.value | type == "string")' >/dev/null 2>&1 <<< "${report}"; then
                pass "every reported value is a string (the manager normalizes, not the reporter)"
            else
                fail "report-service.sh emitted a non-string value"
            fi

            # The reported node must be where the cluster actually holds the
            # guest — not config.node. That is what makes `node` drift visible
            # at all (#526: a migrate leaves .node unchanged on purpose).
            rvmid="$(jq -r '.vmid' <<< "${report}")"
            rnode="$(jq -r '.node' <<< "${report}")"
            cluster_row="$(find_vm "${rvmid}")" || cluster_row=""
            if [[ -z "${cluster_row}" ]]; then
                skip "cluster could not confirm the node for vmid ${rvmid}"
            elif [[ "${cluster_row%% *}" == "${rnode}" ]]; then
                pass "reported node (${rnode}) is where the cluster holds vmid ${rvmid}"
            else
                fail "reported node ${rnode} != cluster node ${cluster_row%% *} for vmid ${rvmid}"
            fi

            # net0 is mandatory on a TAPPaaS VM; net1 is optional and must be
            # reported as an EMPTY STRING when the guest has one NIC.
            # ── cloudInit / os (ADR-020 D9) ──────────────────────────
            #
            # These two were `not-reported` until D9 pointed out that was a
            # statement about the reporter, not about the fields. They are
            # observed differently and so have DIFFERENT contracts, which is
            # the whole point of the assertions below.

            # cloudInit is read from the config text the reporter already
            # holds, so it is observable for every guest, always — and must be
            # a strict boolean string, never empty.
            ci="$(jq -r '.cloudInit' <<< "${report}")"
            if [[ "${ci}" == "true" || "${ci}" == "false" ]]; then
                pass "cloudInit is reported as a boolean string (${ci})"
            else
                fail "cloudInit must be 'true' or 'false', got '${ci}'"
            fi

            # It must agree with the guest's actual cloud-init drive rather
            # than being hardcoded: cross-check against the cluster directly.
            if [[ -n "${rvmid:-}" && -n "${rnode:-}" ]]; then
                ci_live=false
                if ssh -o BatchMode=yes -o ConnectTimeout=10 \
                       -o StrictHostKeyChecking=accept-new \
                       "root@${rnode}.mgmt.internal" "qm config ${rvmid}" 2>/dev/null \
                     | grep -cE "^[a-z]+[0-9]+:[^,]*vm-${rvmid}-cloudinit" >/dev/null; then
                    ci_live=true
                fi
                if [[ "${ci}" == "${ci_live}" ]]; then
                    pass "cloudInit (${ci}) matches the guest's actual cloud-init drive"
                else
                    fail "cloudInit reported ${ci} but the guest's drive says ${ci_live}"
                fi
            else
                skip "cloudInit cross-check (no vmid/node resolved)"
            fi

            # os is agent-sourced. The contract is CONDITIONAL: present with a
            # schema value when the agent answers, and OMITTED — not empty —
            # when it cannot. An empty string would read as "the guest has no
            # OS" and drift against every module that declares one, so the
            # distinction is load-bearing, not cosmetic.
            if jq -e 'has("os")' >/dev/null 2>&1 <<< "${report}"; then
                ros="$(jq -r '.os' <<< "${report}")"
                case "${ros}" in
                    debian|ubuntu|nixos|windows|unknown)
                        pass "os is reported in the schema vocabulary (${ros})" ;;
                    "") fail "os is present but EMPTY — it must be omitted when unknown, not blank" ;;
                    *)  fail "os '${ros}' is not a module-fields.json value (agent ids must be mapped)" ;;
                esac
            else
                pass "os is omitted (agent unavailable) rather than reported empty"
            fi

            if [[ -n "$(jq -r '.net0' <<< "${report}")" ]]; then
                pass "net0 is reported for an installed VM"
            else
                fail "net0 was empty for ${target} — every TAPPaaS VM has a primary NIC"
            fi

            # Each NIC is reported whole AND split, so the manager never parses
            # a netopts string itself (ADR-020 Resolved Question 11).
            if [[ "$(jq -r '."net0.bridge"' <<< "${report}")" \
                  == "$(sed -n 's/.*bridge=\([^,]*\).*/\1/p' <<< "$(jq -r '.net0' <<< "${report}")")" ]]; then
                pass "net0.bridge matches the bridge inside the whole net0 value"
            else
                fail "net0.bridge disagrees with the net0 string it was split from"
            fi
        fi
    fi
fi

# The same contract for the LXC reporter. A container spells almost every key
# differently (hostname/rootfs/hwaddr, no bios or cpu), so it is a separate
# script over the shared mechanism — and a separate assertion.
LXC_REPORTER="${SCRIPT_DIR}/services/lxc/report-service.sh"
lxc_target=""
for j in "${CONFIG_DIR}"/*.json; do
    m=$(basename "$j" .json)
    [[ "$m" == "test-lxcdrift" ]] && continue
    if jq -e "${HAS_GUEST}"' and ((.dependsOn // []) | index("cluster:lxc") != null)' "$j" >/dev/null 2>&1; then
        lxc_target="$m"; break
    fi
done

if [[ ! -x "${LXC_REPORTER}" ]]; then
    fail "cluster:lxc report-service.sh is missing or not executable"
elif [[ "${node_reachable}" -eq 0 || -z "${lxc_target}" ]]; then
    skip "live LXC report (no reachable node / no installed cluster:lxc module)"
else
    lxc_report="$("${LXC_REPORTER}" "${lxc_target}" 2>/dev/null)"
    if ! jq -e . >/dev/null 2>&1 <<< "${lxc_report}"; then
        fail "cluster:lxc report-service.sh ${lxc_target} did not emit valid JSON"
    else
        pass "cluster:lxc report-service.sh ${lxc_target} emits valid JSON"
        # hostname, not name; rootfs-derived size; and the hwaddr spelling of
        # the MAC, which the shared parser had to learn to read (#465).
        if [[ -n "$(jq -r '.hostname' <<< "${lxc_report}")" ]]; then
            pass "a container reports 'hostname' (its spelling of the guest name)"
        else
            fail "cluster:lxc report omitted hostname"
        fi
        if [[ "$(jq -r '."net0.mac"' <<< "${lxc_report}")" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]]; then
            pass "a container's hwaddr= MAC is parsed by the same vm-net parser"
        else
            fail "cluster:lxc report-service.sh did not parse the container's hwaddr MAC"
        fi
        if [[ -n "$(jq -r '.diskSize' <<< "${lxc_report}")" ]]; then
            pass "a container's rootfs size is reported as diskSize"
        else
            fail "cluster:lxc report omitted diskSize (rootfs)"
        fi
    fi
fi

# ── Test 4: every node's sshd is key-only (#19) ──────────────────────
# Reads what sshd will actually enforce (sshd -T), not the config files, so an
# sshd_config that overrides the TAPPaaS drop-in is caught. prohibit-password
# prints under its older name, without-password.
# In the pre-update gate (--runtime-only) a node that is not key-only yet is
# reported, not failed: update.sh Step 5 is what converges it, so failing here
# would block the very update that fixes it (same rule as tappaas-cicd Test 5b).

info "${BOLD}Test 4: node sshd is key-only${CL}"

for _node in $(get_all_node_hostnames 2>/dev/null); do
    # shellcheck disable=SC2086
    _eff="$(ssh ${SSH_OPTS} "root@${_node}.${MGMT}.internal" "sshd -T" 2>/dev/null || true)"
    if [[ -z "${_eff}" ]]; then
        fail "${_node}: could not read sshd -T over a key login"
        continue
    fi
    _bad=""
    for _kv in "permitrootlogin without-password" "passwordauthentication no" "kbdinteractiveauthentication no"; do
        _k="${_kv%% *}"; _want="${_kv#* }"
        _got="$(awk -v k="${_k}" '$1 == k { print $2; exit }' <<< "${_eff}")"
        [[ "${_got}" == "${_want}" ]] || _bad+="${_k}=${_got:-unset} "
    done
    if [[ -z "${_bad}" ]]; then
        pass "${_node}: key-only (no password SSH; root by key only)"
    elif [[ "${RUNTIME_ONLY}" == "1" ]]; then
        skip "${_node}: not key-only yet (${_bad% }) — update.sh Step 5 converges it"
    else
        fail "${_node}: sshd accepts passwords (${_bad% }) — run: module-manager module update cluster"
    fi
done

# ── Test 5: microcode and the audit trail on every node (#128) ──────
# setup-host-hardening.sh's own check, fed over the key login: the vendor's
# microcode package, auditd running with the TAPPaaS rules loaded, and its syslog
# plugin on so the records reach Loki. Same pre-update-gate rule as Test 4:
# update.sh Step 5b converges a node, so in the gate it is reported, not failed.

info "${BOLD}Test 5: node microcode and audit trail${CL}"

for _node in $(get_all_node_hostnames 2>/dev/null); do
    # shellcheck disable=SC2086
    if _hh="$(ssh ${SSH_OPTS} "root@${_node}.${MGMT}.internal" 'bash -s -- check' \
            < "${SCRIPT_DIR}/setup-host-hardening.sh" 2>&1)"; then
        pass "${_node}: $(paste -sd';' <<<"${_hh}" | sed 's/;/ · /g')"
    elif [[ "${RUNTIME_ONLY}" == "1" ]]; then
        skip "${_node}: not in force yet ($(grep -E 'NOT|not' <<<"${_hh}" | paste -sd';' -)) — update.sh Step 5b converges it"
    else
        fail "${_node}: $(grep -E 'NOT|not' <<<"${_hh}" | paste -sd';' -) — run: module-manager module update cluster"
    fi
done

# ── Test 5d: every guest waits for the firewall (#127) ──────────────
# setup-guest-hook.sh's own check per node: the hook installed, and on every
# guest but the firewall. Same gate rule as Test 5: update.sh Step 5d converges.

info "${BOLD}Test 5d: guests wait for the firewall before they start${CL}"

for _node in $(get_all_node_hostnames 2>/dev/null); do
    # shellcheck disable=SC2086
    if _gh="$(ssh ${SSH_OPTS} "root@${_node}.${MGMT}.internal" 'bash -s -- check' \
            < "${SCRIPT_DIR}/setup-guest-hook.sh" 2>&1)"; then
        pass "${_node}: $(paste -sd';' <<<"${_gh}" | sed 's/;/ · /g')"
    elif [[ "${RUNTIME_ONLY}" == "1" ]]; then
        skip "${_node}: not in force yet ($(paste -sd';' <<<"${_gh}")) — update.sh Step 5d converges it"
    else
        fail "${_node}: $(paste -sd';' <<<"${_gh}") — run: module-manager module update cluster"
    fi
done

# ── Test 6: Proxmox's own notification mails are off (#126) ─────────
# Alerts come from the logging module; PVE's built-in default-matcher is
# disabled by update.sh Step 5c. Cluster-wide, so one node is asked. Same gate
# rule as Tests 4 and 5.

info "${BOLD}Test 6: PVE notification mails off${CL}"
_dm=""
for _node in $(get_all_node_hostnames 2>/dev/null); do
    # shellcheck disable=SC2086
    _dm="$(ssh ${SSH_OPTS} "root@${_node}.${MGMT}.internal" \
        "pvesh get /cluster/notifications/matchers --output-format json" 2>/dev/null \
        | jq -r '.[] | select(.name == "default-matcher") | .disable // 0' 2>/dev/null)" || _dm=""
    [[ -n "${_dm}" ]] && break
done
if [[ "${_dm}" == "1" ]]; then
    pass "PVE's default-matcher is disabled — alerts come from the logging module"
elif [[ -z "${_dm}" ]]; then
    fail "could not read PVE's notification matchers from any node"
elif [[ "${RUNTIME_ONLY}" == "1" ]]; then
    skip "PVE still mails through its default-matcher — update.sh Step 5c turns it off"
else
    fail "PVE still mails through its default-matcher — run: module-manager module update cluster"
fi

[[ "${DEEP}" -eq 1 ]] && test_step "deep: a VM, zone drift, reconcile"
# ── Deep Test: create a VM, induce zone drift, verify reconcile ─────

deep_cleanup() {
    # Remove DNS records the reconciler may have registered (delete-module
    # does not touch DNS). Harmless if absent.
    dns-manager --no-ssl-verify delete test-vmdrift "${DEFAULT_ZONE:-srvHome}.internal"  >/dev/null 2>&1 || true
    dns-manager --no-ssl-verify delete test-vmdrift mgmt.internal >/dev/null 2>&1 || true
    # The auto-grow step logs its grow; the log is for real disks.
    [[ -f /home/tappaas/logs/disk-resize.log ]] && sed -i '/ - test-vmdrift: /d' /home/tappaas/logs/disk-resize.log
    [[ -f "${CONFIG_DIR}/test-vmdrift.json" ]] || return 0
    info "  Cleaning up test VM (delete-module test-vmdrift)..."
    /home/tappaas/bin/delete-module.sh test-vmdrift --force >/dev/null 2>&1 || true
}

if [[ "${DEEP}" -eq 1 && -n "${DEFAULT_ZONE}" ]]; then
    info "${BOLD}Deep Test: cluster:vm drift reconcile (issue #192)${CL}"
    info "  Drift target = default zone ${BL}${DEFAULT_ZONE}${CL} (VLAN ${DEFAULT_VLAN})"
    trap deep_cleanup EXIT

    TVM="test-vmdrift"
    FIX="${SCRIPT_DIR}/test-vmdrift"
    UPSVC="${SCRIPT_DIR}/services/vm/update-service.sh"
    deep_ok=1

    # 1. Install the disposable test VM (zone0=mgmt).
    info "  Installing ${TVM} (NixOS clone on mgmt)..."
    if ( cd "${FIX}" && /home/tappaas/bin/install-module.sh "${TVM}" ) >/dev/null 2>&1; then
        pass "test VM installed"
    else
        fail "test VM install failed — aborting deep test"
        deep_ok=0
    fi

    # 2. Right after install, the reconciler should report no drift.
    if [[ "${deep_ok}" -eq 1 ]]; then
        info "  Waiting for VM to settle..."
        sleep 30
        if "${UPSVC}" --check "${TVM}" 2>&1 | grep "in sync" >/dev/null; then
            pass "post-install: reconciler reports in sync"
        else
            fail "post-install: expected 'in sync'"
        fi
    fi

    # 2b-2d. Hardware spec (#531): cores, memory and disk follow the config.
    #   cores/memory are `set` fields; without CPU/memory hotplug Proxmox holds
    #   them until the VM restarts, and the converge must say so (DEFERRED) rather
    #   than count them applied. Authorized (--force), it restarts the VM so the
    #   guest runs the new values. The disk only grows: a smaller size is refused.
    vm_conf() {
        local row node; row=$(find_vm 920) || true; node="${row%% *}"
        # shellcheck disable=SC2086,SC2029
        ssh ${SSH_OPTS} "root@${node}.${MGMT}.internal" "qm config 920; echo '@@pending'; qm pending 920 | grep '^new'" 2>/dev/null
    }
    disk_gb() { sed -n 's/^scsi0:.*size=\([0-9]*\)G.*/\1/p' <<< "$1" | head -1; }
    guest_mem_mb() {
        # shellcheck disable=SC2086
        ssh ${SSH_OPTS} "tappaas@${TVM}.mgmt.internal" "free -m | awk '/^Mem:/ {print \$2}'" 2>/dev/null
    }
    if [[ "${deep_ok}" -eq 1 ]]; then
        mem0="$(guest_mem_mb)"
        if jq_module_write "${TVM}" '.cores = 3 | .memory = 3072 | .diskSize = "26G"'; then
            pass "induced drift: cores 2→3, memory 2048→3072, diskSize 24G→26G in config"
        else
            fail "could not edit test config"; deep_ok=0
        fi
    fi
    if [[ "${deep_ok}" -eq 1 ]]; then
        chk="$("${UPSVC}" --check "${TVM}" 2>&1)"
        for f in cores memory diskSize; do
            grep -q "${f}" <<< "${chk}" && pass "--check reports ${f} drift" || fail "--check did not report ${f} drift"
        done
        info "  Applying reconcile WITHOUT --force (in-place + grow)..."
        out="$("${UPSVC}" "${TVM}" 2>&1)"; rc=$?
        indent <<< "${out}"
        [[ "${rc}" -eq 0 ]] && pass "unauthorized converge exits 0" || fail "unauthorized converge exited ${rc}"
        conf="$(vm_conf)"
        grep -q '^cores: 3$' <<< "${conf}" && pass "VM config holds cores 3" || fail "VM config cores not 3"
        grep -q '^memory: 3072$' <<< "${conf}" && pass "VM config holds memory 3072" || fail "VM config memory not 3072"
        [[ "$(disk_gb "${conf}")" == "26" ]] && pass "disk grown to 26G live" || fail "disk not 26G ($(disk_gb "${conf}")G)"
        held="$(sed -n '/@@pending/,$p' <<< "${conf}" | sed -n 's/^new \([^:]*\):.*/\1/p' | paste -sd, -)"
        if [[ -n "${held}" ]]; then
            grep -q "DEFERRED: ${TVM}" <<< "${out}" \
                && pass "held changes (${held}) reported DEFERRED, not counted applied" \
                || fail "Proxmox holds ${held} but the converge did not say DEFERRED"
        else
            pass "nothing held: the changes are live without a restart"
        fi
    fi
    if [[ "${deep_ok}" -eq 1 && -n "${held:-}" ]]; then
        info "  Applying reconcile WITH --force (a held change may restart the VM)..."
        out="$("${UPSVC}" --force "${TVM}" 2>&1)"; rc=$?
        indent <<< "${out}"
        [[ "${rc}" -eq 0 ]] && pass "authorized converge exits 0" || fail "authorized converge exited ${rc}"
        sleep 20
        conf="$(vm_conf)"
        left="$(sed -n '/@@pending/,$p' <<< "${conf}" | sed -n 's/^new \([^:]*\):.*/\1/p' | paste -sd, -)"
        [[ -z "${left}" ]] && pass "authorized: nothing held any more" || fail "authorized converge left ${left} held — the guest still runs the old values"
        for _ in $(seq 1 30); do mem1="$(guest_mem_mb)"; [[ -n "${mem1}" ]] && break; sleep 5; done
        if [[ -n "${mem1}" && -n "${mem0}" && "${mem1}" -gt $(( mem0 + 512 )) ]]; then
            pass "the guest runs the new memory (${mem0} → ${mem1} MB)"
        else
            fail "the guest still sees ${mem1:-?} MB (was ${mem0:-?})"
        fi
    fi
    if [[ "${deep_ok}" -eq 1 ]]; then
        jq_module_write "${TVM}" '.diskSize = "20G"' >/dev/null
        out="$("${UPSVC}" "${TVM}" 2>&1)"; rc=$?
        indent <<< "${out}"
        conf="$(vm_conf)"
        [[ "$(disk_gb "${conf}")" == "26" ]] && pass "a smaller diskSize is not applied (disk stays 26G)" || fail "disk changed to $(disk_gb "${conf}")G on a shrink"
        grep -q "diskSize only grows" <<< "${out}" && pass "…and the converge says why" || fail "shrink not reported"
        [[ "$(jq -r "[.. | objects | .diskSize? // empty][0]" "${CONFIG_DIR}/${TVM}.json" 2>/dev/null)" == "26G" ]] \
            && pass "…and config adopts the real size (26G)" || fail "config diskSize not adopted"
        jq_module_write "${TVM}" '.diskSize = "26G"' >/dev/null
    fi

    # 2e. Automatic disk growth (#100). Fill the guest's / past 80%: a pool with
    #     no room (ceiling forced to 1%) defers without touching anything; with
    #     room the update grows disk, filesystem and config in one pass; the
    #     next pass leaves it alone; a module that opts out is never grown.
    if [[ "${deep_ok}" -eq 1 ]]; then
        # shellcheck disable=SC2086,SC2016
        filled=$(ssh ${SSH_OPTS} "tappaas@${TVM}.mgmt.internal" \
            'set -- $(df -B1G --output=size,used / | tail -1); n=$(( ($1 * 85 + 99) / 100 - $2 )); [ $n -gt 0 ] && fallocate -l ${n}G ~/autogrow-fill; df --output=pcent / | tail -1 | tr -dc 0-9' 2>/dev/null) || true
        if [[ "${filled:-0}" -ge 80 ]]; then
            pass "guest / filled to ${filled}%"
        else
            fail "could not fill the guest's / past 80% (${filled:-?}%)"; deep_ok=0
        fi
    fi
    if [[ "${deep_ok}" -eq 1 ]]; then
        out="$(TAPPAAS_AUTOGROW_POOL_CEILING=1 "${UPSVC}" "${TVM}" 2>&1)"; rc=$?
        [[ "${rc}" -eq 0 ]] && pass "no room on the pool: the update still exits 0" || fail "no-room update exited ${rc}"
        grep -q "DEFERRED: ${TVM} disk / is .*no room" <<< "${out}" \
            && pass "…and prints a DEFERRED: line naming the pool" || { fail "no DEFERRED for a pool without room"; indent <<< "${out}"; }
        [[ "$(disk_gb "$(vm_conf)")" == "26" ]] && pass "…and the disk is untouched (26G)" || fail "disk changed without room"

        out="$("${UPSVC}" "${TVM}" 2>&1)"; rc=$?
        indent <<< "$(grep -i 'auto-grow\|resize' <<< "${out}")"
        [[ "${rc}" -eq 0 ]] && pass "auto-grow update exits 0" || fail "auto-grow update exited ${rc}"
        grep -q "auto-grow ${TVM}: diskSize 26G→39G" <<< "${out}" && pass "auto-grow decided 26G→39G (+50%)" || fail "auto-grow did not decide 26G→39G"
        [[ "$(disk_gb "$(vm_conf)")" == "39" ]] && pass "the disk is 39G live" || fail "disk not grown to 39G ($(disk_gb "$(vm_conf)")G)"
        [[ "$(jq -r "[.. | objects | .diskSize? // empty][0]" "${CONFIG_DIR}/${TVM}.json" 2>/dev/null)" == "39G" ]] \
            && pass "config follows (diskSize 39G)" || fail "config diskSize not 39G"
        # shellcheck disable=SC2086
        fs=$(ssh ${SSH_OPTS} "tappaas@${TVM}.mgmt.internal" "df -B1G --output=size / | tail -1 | tr -dc 0-9" 2>/dev/null) || true
        [[ "${fs:-0}" -ge 37 ]] && pass "the guest's filesystem grew (${fs}G)" || fail "guest filesystem is ${fs:-?}G"

        out="$("${UPSVC}" "${TVM}" 2>&1)"
        grep -q "auto-grow ${TVM}: diskSize" <<< "${out}" && fail "a second pass grew again" || pass "a second pass leaves it alone"

        jq_module_write "${TVM}" '.diskAutoGrow = false' >/dev/null
        out="$(TAPPAAS_AUTOGROW_THRESHOLD=1 "${UPSVC}" --check "${TVM}" 2>&1)"
        grep -q "would grow" <<< "${out}" && fail "diskAutoGrow: false still grows" || pass "diskAutoGrow: false is never grown"
        jq_module_write "${TVM}" 'del(.diskAutoGrow)' >/dev/null
        # shellcheck disable=SC2086
        ssh ${SSH_OPTS} "tappaas@${TVM}.mgmt.internal" "rm -f ~/autogrow-fill" 2>/dev/null || true
    fi

    # 3. Induce zone drift mgmt -> <default zone> (Active, VLAN ${DEFAULT_VLAN},
    #    has DHCP — the zone a real module lands in by default).
    if [[ "${deep_ok}" -eq 1 ]]; then
        # Pattern A-aware write (#207).
        if jq_module_write "${TVM}" ".zone0 = \"${DEFAULT_ZONE}\""; then
            pass "induced drift: zone0 mgmt→${DEFAULT_ZONE} in config"
        else
            fail "could not edit test config"; deep_ok=0
        fi
    fi

    # 4. --check must now detect the net0 drift.
    if [[ "${deep_ok}" -eq 1 ]]; then
        if "${UPSVC}" --check "${TVM}" 2>&1 | grep "net0:" >/dev/null; then
            pass "reconciler detects net0 drift"
        else
            fail "reconciler did not detect net0 drift"
        fi
    fi

    # 5a. UNAUTHORIZED: a subnet change reboots the guest, and ADR-020 D8 says a
    #     converge may not do that unattended. Without --force (and with no
    #     rebootOk on this fixture) it must DEFER: apply nothing disruptive, say
    #     so in a machine-parseable line, and still exit 0 — not applying a
    #     change is not a failure.
    if [[ "${deep_ok}" -eq 1 ]]; then
        info "  Applying reconcile WITHOUT --force (must defer)..."
        reconcile_out=$("${UPSVC}" "${TVM}" 2>&1); reconcile_rc=$?
        indent <<< "${reconcile_out}"
        if [[ "${reconcile_rc}" -eq 0 ]]; then
            pass "an unauthorized disruptive change exits 0 (a deferral is not a failure)"
        else
            fail "deferred converge should exit 0, got ${reconcile_rc}"; deep_ok=0
        fi
        if grep -q "DEFERRED: ${TVM} net0" <<< "${reconcile_out}"; then
            pass "…and prints the DEFERRED: line update-tappaas summarises"
        else
            fail "no DEFERRED: line for net0"
        fi
        # The guest must be untouched: deferring means NOT applying.
        vmrow=$(find_vm 920) || true
        vmnode="${vmrow%% *}"
        # shellcheck disable=SC2086
        net0=$(ssh ${SSH_OPTS} "root@${vmnode}.${MGMT}.internal" "qm config 920 | grep '^net0'" 2>/dev/null) || true
        if grep -q "tag=${DEFAULT_VLAN}" <<< "${net0}"; then
            fail "the deferred change was applied anyway (net0 is tagged ${DEFAULT_VLAN})"
        else
            pass "…and the guest is untouched — the NIC was not moved"
        fi
    fi

    # 5b. AUTHORIZED: with --force the same change applies — qm set net0
    #     tag=${DEFAULT_VLAN}, reboot, wait for a lease in the new subnet, DNS.
    if [[ "${deep_ok}" -eq 1 ]]; then
        info "  Applying reconcile WITH --force (this reboots the VM)..."
        reconcile_out=$("${UPSVC}" --force "${TVM}" 2>&1); reconcile_rc=$?
        indent <<< "${reconcile_out}"
        if [[ "${reconcile_rc}" -eq 0 ]]; then
            pass "reconcile --force applied without error"
        else
            fail "reconcile apply failed"; deep_ok=0
        fi
    fi

    # 6. Verify the live VM is now tagged onto the default zone's VLAN.
    if [[ "${deep_ok}" -eq 1 ]]; then
        vmrow=$(find_vm 920) || true
        vmnode="${vmrow%% *}"
        if [[ -n "${vmnode}" ]]; then
            # shellcheck disable=SC2086
            net0=$(ssh ${SSH_OPTS} "root@${vmnode}.${MGMT}.internal" "qm config 920 | grep '^net0'" 2>/dev/null) || true
            if grep -q "tag=${DEFAULT_VLAN}" <<< "${net0}"; then
                pass "live net0 bound to ${DEFAULT_ZONE} VLAN (tag=${DEFAULT_VLAN})"
            else
                fail "live net0 not tagged ${DEFAULT_VLAN} (got: ${net0:-none})"
            fi
        else
            fail "could not locate test VM after reconcile"
        fi
    fi

    # 7. Verify DNS RESOLVES in the new zone, to a target-subnet address. The
    #    reconciler registers a static fast-path when it gets the IP in time; a
    #    slow guest re-DHCP falls back to masqdns (dynamic, lease-based) — either
    #    way <vm>.<zone>.internal must RESOLVE via the firewall (the old check
    #    queried only the STATIC host list, which the masqdns-only path misses).
    #    Generous retry + subnet check: NixOS boot + re-DHCP into a new subnet
    #    can be slow, and a lingering old-subnet lease must not satisfy the test.
    if [[ "${deep_ok}" -eq 1 ]]; then
        vfqdn="test-vmdrift.${DEFAULT_ZONE}.internal"
        vprefix=""
        zcidr=$(jq -r --arg z "${DEFAULT_ZONE}" '.[$z].ip // empty' "${CONFIG_DIR}/zones.json" 2>/dev/null)
        [[ "${zcidr}" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\. ]] && vprefix="${BASH_REMATCH[1]}."
        vresolved=""
        for _ in $(seq 1 30); do
            vresolved=$(getent hosts "${vfqdn}" 2>/dev/null | awk '{print $1}' | head -1)
            if [[ -n "${vresolved}" ]]; then
                [[ -z "${vprefix}" || "${vresolved}" == "${vprefix}"* ]] && break
                vresolved=""   # resolved but old-subnet/stale — keep waiting
            fi
            sleep 6
        done
        if [[ -n "${vresolved}" ]]; then
            pass "DNS resolves ${vfqdn} → ${vresolved} (${DEFAULT_ZONE} subnet, masqdns/static)"
        else
            fail "DNS did not resolve ${vfqdn} to a ${DEFAULT_ZONE}-subnet address"
        fi
    fi

    deep_cleanup
    trap - EXIT
elif [[ "${DEEP}" -eq 1 ]]; then
    info "${BOLD}Deep Test: cluster:vm drift reconcile${CL}"
    skip "no Active default zone resolved (site.json .name / zones.json) — drift test needs it"
else
    info "${BOLD}Deep Test: cluster:vm drift reconcile${CL}"
    skip "VM creation + drift test (use TAPPAAS_TEST_DEEP=1 to run)"
fi

[[ "${DEEP}" -eq 1 ]] && test_step "deep: an HA VM, HA drift, reconcile"
# ── Deep Test: create an HA VM, induce HA drift, verify reconcile ───

deep_cleanup_ha() {
    dns-manager --no-ssl-verify delete test-hadrift "${DEFAULT_ZONE:-srvHome}.internal" >/dev/null 2>&1 || true
    [[ -f "${CONFIG_DIR}/test-hadrift.json" ]] || return 0
    info "  Cleaning up HA test VM (delete-module test-hadrift)..."
    /home/tappaas/bin/delete-module.sh test-hadrift --force >/dev/null 2>&1 || true
}

if [[ "${DEEP}" -eq 1 && -n "${DEFAULT_ZONE}" && "${NODE_COUNT}" -ge 2 ]]; then
    info "${BOLD}Deep Test: cluster:ha drift reconcile (issue #193)${CL}"
    info "  Default zone ${BL}${DEFAULT_ZONE}${CL} (VLAN ${DEFAULT_VLAN}); ${NODE_COUNT} nodes"
    trap deep_cleanup_ha EXIT

    THVM="test-hadrift"
    HFIX="${SCRIPT_DIR}/test-hadrift"
    HUPSVC="${SCRIPT_DIR}/services/ha/update-service.sh"
    HVMID=921
    hdeep_ok=1

    # 1. Install the disposable HA-managed test VM. The cluster:vm service
    #    creates the VM in the default zone (--zone0 override beats the fixture's
    #    baked value) so it is Active + reachable on either node; the cluster:ha
    #    service configures the rule + replication.
    info "  Installing ${THVM} (NixOS clone, HA-managed on ${DEFAULT_ZONE}/${DEFAULT_VLAN})..."
    if ( cd "${HFIX}" && /home/tappaas/bin/install-module.sh "${THVM}" --zone0 "${DEFAULT_ZONE}" ) >/dev/null 2>&1; then
        pass "HA test VM installed + HA configured"
    else
        fail "HA test VM install failed — aborting deep test"
        hdeep_ok=0
    fi

    # Locate the node hosting VM 921 for live state queries.
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        hrow=$(find_vm "${HVMID}") || true
        HNODE="${hrow%% *}"
        if [[ -z "${HNODE}" ]]; then
            fail "could not locate ${THVM} (VMID ${HVMID}) after install"; hdeep_ok=0
        fi
    fi

    # 2. Right after install, the reconciler should report no drift.
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        info "  Waiting for HA + replication to register..."
        sleep 20
        if "${HUPSVC}" --check "${THVM}" 2>&1 | grep "in sync" >/dev/null; then
            pass "post-install: HA reconciler reports in sync"
        else
            fail "post-install: expected 'in sync'"
        fi
    fi

    # 3. Induce replication-schedule drift (*/15 → */30) in config.
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        # Pattern A-aware write (#207).
        if jq_module_write "${THVM}" '.replicationSchedule = "*/30"'; then
            pass "induced drift: replicationSchedule */15→*/30 in config"
        else
            fail "could not edit test config"; hdeep_ok=0
        fi
    fi

    # 4. --check detects schedule drift; apply; verify the live job changed.
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        if "${HUPSVC}" --check "${THVM}" 2>&1 | grep "replication schedule" >/dev/null; then
            pass "reconciler detects replication-schedule drift"
        else
            fail "reconciler did not detect replication-schedule drift"
        fi
    fi
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        info "  Applying HA reconcile (replication schedule)..."
        "${HUPSVC}" "${THVM}" 2>&1 | indent
        # shellcheck disable=SC2086
        live_sched=$(ssh ${SSH_OPTS} "root@${HNODE}.${MGMT}.internal" \
            "pvesh get /cluster/replication --output-format json" 2>/dev/null \
            | jq -r --argjson id "${HVMID}" '.[] | select(.guest==$id) | .schedule' 2>/dev/null) || true
        if [[ "${live_sched}" == "*/30" ]]; then
            pass "live replication schedule reconciled to */30"
        else
            fail "live replication schedule not */30 (got: ${live_sched:-none})"
        fi
    fi

    # 5. Induce HA-rule node drift directly in the live cluster (config-vs-
    #    reality). A spurious low-priority tappaas3 is added; primary stays
    #    tappaas1 so this does NOT trigger a live migration. (The placement-
    #    migrate path is logic-only here to keep the test from doing a slow
    #    online migration.)
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        # shellcheck disable=SC2086,SC2029
        if ssh ${SSH_OPTS} "root@${HNODE}.${MGMT}.internal" \
            "ha-manager rules set node-affinity ha-${THVM} --nodes tappaas1:2,tappaas2:1,tappaas3:1 --strict 0 --resources vm:${HVMID}" \
            >/dev/null 2>&1; then
            pass "induced drift: HA rule nodes mangled in live state"
        else
            fail "could not mangle live HA rule"; hdeep_ok=0
        fi
    fi

    # 6. --check detects rule-nodes drift; apply; verify normalized back.
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        if "${HUPSVC}" --check "${THVM}" 2>&1 | grep "ha-rule nodes" >/dev/null; then
            pass "reconciler detects HA-rule node drift"
        else
            fail "reconciler did not detect HA-rule node drift"
        fi
        if "${HUPSVC}" --check "${THVM}" 2>&1 | grep "ha-rule strict" >/dev/null; then
            pass "reconciler detects a rule that is not strict"
        else
            fail "reconciler did not detect a rule that is not strict"
        fi
    fi
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        info "  Applying HA reconcile (rule nodes)..."
        "${HUPSVC}" "${THVM}" 2>&1 | indent
        # shellcheck disable=SC2086
        live_nodes=$(ssh ${SSH_OPTS} "root@${HNODE}.${MGMT}.internal" \
            "pvesh get /cluster/ha/rules --output-format json" 2>/dev/null \
            | jq -r --arg res "vm:${HVMID}" '.[] | select(.resources==$res) | .nodes' 2>/dev/null) || true
        norm=$(tr ', ' '\n' <<< "${live_nodes}" | sed '/^$/d' | sort | paste -sd',' -)
        if [[ "${norm}" == "tappaas1:2,tappaas2:1" ]]; then
            pass "live HA rule reconciled to tappaas1:2,tappaas2:1"
        else
            fail "live HA rule not reconciled (got: ${live_nodes:-none})"
        fi
        # shellcheck disable=SC2086
        live_strict=$(ssh ${SSH_OPTS} "root@${HNODE}.${MGMT}.internal" \
            "pvesh get /cluster/ha/rules --output-format json" 2>/dev/null \
            | jq -r --arg res "vm:${HVMID}" '.[] | select(.resources==$res) | .strict // 0' 2>/dev/null) || true
        [[ "${live_strict}" == "1" ]] && pass "live HA rule is strict again (only its node and HANode)" \
            || fail "live HA rule not strict after reconcile (strict=${live_strict:-?})"
    fi

    # 7-9. ADR-019: `module-manager migrate` moves a running HA guest to its
    #      HANode and back — live, the rule re-pointed each time, with its
    #      `strict` flag and comment carried over, HA settling on `started`
    #      (never stuck in `migrate`, #528), and config.node left alone.
    ha_rule_json() {
        # shellcheck disable=SC2086
        ssh ${SSH_OPTS} "root@tappaas1.${MGMT}.internal" \
            "pvesh get /cluster/ha/rules --output-format json" 2>/dev/null \
            | jq -c --arg res "vm:${HVMID}" '[.[] | select(.resources==$res)][0] // {}' 2>/dev/null
    }
    ha_state() {
        # shellcheck disable=SC2086
        ssh ${SSH_OPTS} "root@tappaas1.${MGMT}.internal" \
            "pvesh get /cluster/ha/resources/vm:${HVMID} --output-format json" 2>/dev/null \
            | jq -r '.state // empty' 2>/dev/null
    }
    # The running state the CRM reports (started / migrate / ...), not the request.
    ha_crm_state() {
        # shellcheck disable=SC2086
        ssh ${SSH_OPTS} "root@tappaas1.${MGMT}.internal" "ha-manager status" 2>/dev/null \
            | awk -v r="vm:${HVMID}" '$1=="service" && $2==r {gsub(/[(),]/," "); print $4}' | head -1
    }
    # mig_check <expected node> <label>: placement, rule preference, strict +
    # comment, settled HA state.
    mig_check() {
        local want="$1" label="$2" row on rule pref st i
        # An offline move stops and starts the guest: allow 4 minutes.
        for i in $(seq 1 60); do
            st="$(ha_crm_state)"
            [[ "${st}" == "started" ]] && break
            sleep 4
        done
        row=$(find_vm "${HVMID}") || true
        on="${row%% *}"
        if [[ "${on}" == "${want}" ]]; then
            pass "${label}: ${THVM} runs on ${want}"
        else
            fail "${label}: ${THVM} on ${on:-?}, expected ${want}"
        fi
        rule="$(ha_rule_json)"
        # The preferred node is the one with the highest priority.
        pref=$(jq -r '.nodes // ""' <<< "${rule}" | tr ',' '\n' | sed '/^$/d' \
               | awk -F: '{print ($2==""?1:$2), $1}' | sort -rn | head -1 | cut -d' ' -f2)
        if [[ "${pref}" == "${want}" ]]; then
            pass "${label}: HA rule prefers ${want}"
        else
            fail "${label}: HA rule prefers ${pref:-?}, expected ${want} (nodes: $(jq -r '.nodes // ""' <<< "${rule}"))"
        fi
        if [[ "$(jq -r '.strict // 0' <<< "${rule}")" == "1" \
              && "$(jq -r '.comment // ""' <<< "${rule}")" == "${HA_COMMENT}" ]]; then
            pass "${label}: rule keeps strict and its comment"
        else
            fail "${label}: rule lost strict or its comment ($(jq -c '{strict,comment}' <<< "${rule}"))"
        fi
        if [[ "${st}" == "started" ]]; then
            pass "${label}: HA settled on started"
        else
            fail "${label}: HA state '${st:-?}' after 240 s (stuck?)"
        fi
    }
    HA_COMMENT="adr-019 deep test"
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        # shellcheck disable=SC2086,SC2029
        if ssh ${SSH_OPTS} "root@tappaas1.${MGMT}.internal" \
            "ha-manager rules set node-affinity ha-${THVM} --strict 1 --comment '${HA_COMMENT}'" >/dev/null 2>&1; then
            pass "HA rule given strict=1 and a comment"
        else
            fail "could not set strict/comment on the HA rule"; hdeep_ok=0
        fi
    fi
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        hrow=$(find_vm "${HVMID}") || true
        HFROM="${hrow%% *}"
        HTO=$([[ "${HFROM}" == "tappaas1" ]] && echo tappaas2 || echo tappaas1)
        info "  module-manager migrate ${THVM} (${HFROM} → ${HTO}, live)..."
        if module-manager migrate "${THVM}" 2>&1 | indent; then
            mig_check "${HTO}" "migrate"
        else
            fail "module-manager migrate ${THVM} failed"; hdeep_ok=0
        fi
        if [[ "$(jq -r '.node' "${CONFIG_DIR}/${THVM}.json")" == "tappaas1" ]]; then
            pass "migrate left config .node unchanged (placement is runtime only)"
        else
            fail "migrate rewrote config .node"
        fi
    fi
    # Failback. With `cpu: host` a guest on a node whose CPU has MORE features
    # than the one it is going back to can use them (QEMU there answers CPUID
    # with that host's set), so the move back may only be offline: migrate must
    # refuse it live (rc 10, asking for --force) rather than stop the guest
    # unasked, and --force then moves it. Equal CPUs: it simply moves live.
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        info "  module-manager migrate ${THVM} again (failback ${HTO} → ${HFROM})..."
        mig_out="$(module-manager migrate "${THVM}" 2>&1)"; mig_rc=$?
        indent <<< "${mig_out}"
        if [[ "${mig_rc}" -eq 0 ]]; then
            mig_check "${HFROM}" "failback"
        elif [[ "${mig_rc}" -eq 10 ]] && grep -q -- "--force" <<< "${mig_out}"; then
            pass "failback refused live (${HFROM}'s CPU lacks features) — asks for --force, guest untouched"
            row=$(find_vm "${HVMID}") || true
            [[ "${row%% *}" == "${HTO}" ]] \
                && pass "failback: guest still running on ${HTO} after the refusal" \
                || fail "failback: guest moved although the move was refused"
            info "  module-manager migrate ${THVM} --force (offline failback)..."
            if module-manager migrate "${THVM}" --force 2>&1 | indent; then
                mig_check "${HFROM}" "failback --force"
            else
                fail "module-manager migrate ${THVM} --force (failback) failed"
            fi
        else
            fail "module-manager migrate ${THVM} (failback) failed (rc ${mig_rc})"
        fi
    fi

    # 10-12. haCpu (#827). Install gave the guest the CPU model both its nodes
    #        run (config/cluster-cpu.json); once the guest has restarted — the
    #        offline failback above did that — a move between them is live-safe.
    #        haCpu host takes it back to `host` and turns HA failback off.
    if [[ "${hdeep_ok}" -eq 1 ]]; then
        # shellcheck source=lib/ha-cpu-lib.sh
        . "${SCRIPT_DIR}/lib/ha-cpu-lib.sh"
        hinv="$(cat "${CONFIG_DIR}/cluster-cpu.json" 2>/dev/null)"
        hpair="$(jq -r '"\(.node) \(.HANode)"' "${HFIX}/${THVM}.json")"
        # shellcheck disable=SC2086
        hwant="$(hacpu_common "${hinv}" ${hpair})"
        hcfg="$(jq -r '[.. | objects | select(has("cputype")) | .cputype][0] // "host"' "${CONFIG_DIR}/${THVM}.json")"
        if [[ -n "${hwant}" && "${hcfg}" == "${hwant}" ]]; then
            pass "haCpu common: config cputype is ${hwant}, the level ${hpair/ / and } share"
        else
            fail "haCpu common: config cputype '${hcfg}', want '${hwant:-?}' (is config/cluster-cpu.json there?)"
        fi
        row=$(find_vm "${HVMID}") || row=""; hnode="${row%% *}"
        # shellcheck disable=SC2086
        hrun=$(ssh ${SSH_OPTS} "root@${hnode}.${MGMT}.internal" "qm pending ${HVMID}" 2>/dev/null | sed -n 's/^cur cpu: *//p' | cut -d, -f1)
        [[ "${hrun}" == "${hwant}" ]] && pass "…and the guest runs it after its restart" || fail "guest runs cpu '${hrun:-?}', want '${hwant}'"
        hother="${hpair%% *}"; [[ "${hother}" == "${hnode}" ]] && hother="${hpair##* }"
        if proxmox-controller live-ok "${THVM}" "${hother}" >/dev/null 2>&1; then
            pass "…so a move ${hnode} → ${hother} is live-safe"
        else
            fail "a move ${hnode} → ${hother} is still not live-safe with cpu ${hrun}"
        fi

        jq_module_write "${THVM}" '.haCpu = "host"' >/dev/null
        "${HUPSVC}" "${THVM}" 2>&1 | indent
        hcfg="$(jq -r '[.. | objects | select(has("cputype")) | .cputype][0] // "host"' "${CONFIG_DIR}/${THVM}.json")"
        [[ "${hcfg}" == "host" ]] && pass "haCpu host: config cputype back to host" || fail "haCpu host: cputype '${hcfg}'"
        # shellcheck disable=SC2086
        hfb=$(ssh ${SSH_OPTS} "root@tappaas1.${MGMT}.internal" "pvesh get /cluster/ha/resources --output-format json" 2>/dev/null \
            | jq -r --arg s "vm:${HVMID}" '.[] | select(.sid == $s) | .failback // 1')
        [[ "${hfb}" == "0" ]] && pass "…and HA failback is off (the CRM never moves it back live)" || fail "HA failback is '${hfb:-?}', want 0"
    fi

    deep_cleanup_ha
    trap - EXIT
elif [[ "${DEEP}" -eq 1 && -n "${DEFAULT_ZONE}" && "${NODE_COUNT}" -lt 2 ]]; then
    info "${BOLD}Deep Test: cluster:ha drift reconcile${CL}"
    skip "HA drift test needs ≥2 cluster nodes for a replication target (found ${NODE_COUNT})"
elif [[ "${DEEP}" -eq 1 ]]; then
    info "${BOLD}Deep Test: cluster:ha drift reconcile${CL}"
    skip "no Active default zone resolved (site.json .name / zones.json) — HA drift test skipped"
else
    info "${BOLD}Deep Test: cluster:ha drift reconcile${CL}"
    skip "HA VM creation + drift test (use TAPPAAS_TEST_DEEP=1 to run)"
fi

[[ "${DEEP}" -eq 1 ]] && test_step "deep: an LXC, drift, reconcile"
# ── Deep Test: create an LXC, verify net/DNS, induce drift, reconcile ─

deep_cleanup_lxc() {
    dns-manager --no-ssl-verify delete test-lxcdrift "${DEFAULT_ZONE:-srvHome}.internal" >/dev/null 2>&1 || true
    [[ -f "${CONFIG_DIR}/test-lxcdrift.json" ]] || return 0
    info "  Cleaning up LXC test container (delete-module test-lxcdrift)..."
    /home/tappaas/bin/delete-module.sh test-lxcdrift --force >/dev/null 2>&1 || true
}

if [[ "${DEEP}" -eq 1 && -n "${DEFAULT_ZONE}" ]]; then
    info "${BOLD}Deep Test: cluster:lxc provisioner + drift reconcile (issue #203)${CL}"
    info "  Default zone ${BL}${DEFAULT_ZONE}${CL} (VLAN ${DEFAULT_VLAN})"
    trap deep_cleanup_lxc EXIT

    TLVM="test-lxcdrift"
    LFIX="${SCRIPT_DIR}/test-lxcdrift"
    LUPSVC="${SCRIPT_DIR}/services/lxc/update-service.sh"
    LVMID=922
    ldeep_ok=1

    # 1. Install the disposable plain-Debian container (no GPU/meta) in the
    #    default zone (--zone0 override beats the fixture's baked value). The
    #    default zone is Active + trunked cross-node, unlike the legacy srvHome.
    info "  Installing ${TLVM} (Debian CT on ${DEFAULT_ZONE}/${DEFAULT_VLAN}; first run downloads the template)..."
    if ( cd "${LFIX}" && /home/tappaas/bin/install-module.sh "${TLVM}" --zone0 "${DEFAULT_ZONE}" ) >/dev/null 2>&1; then
        pass "LXC container installed via cluster:lxc"
    else
        fail "LXC install failed — aborting deep test"
        ldeep_ok=0
    fi

    # Locate the node hosting CT 922.
    if [[ "${ldeep_ok}" -eq 1 ]]; then
        lrow=$(find_vm "${LVMID}") || true
        LNODE="${lrow%% *}"
        [[ -z "${LNODE}" ]] && { fail "could not locate ${TLVM} (VMID ${LVMID}) after install"; ldeep_ok=0; }
    fi

    # 2. net0 must be on the default zone's VLAN tag — proves zone→tag for LXC.
    if [[ "${ldeep_ok}" -eq 1 ]]; then
        # shellcheck disable=SC2086,SC2029
        lnet0=$(ssh ${SSH_OPTS} "root@${LNODE}.${MGMT}.internal" "pct config ${LVMID} | grep '^net0'" 2>/dev/null) || true
        if grep -q "tag=${DEFAULT_VLAN}" <<< "${lnet0}"; then
            pass "container net0 bound to ${DEFAULT_ZONE} VLAN (tag=${DEFAULT_VLAN})"
        else
            fail "container net0 not tagged ${DEFAULT_VLAN} (got: ${lnet0:-none})"
        fi
    fi

    # 3. post-install reconciler reports in sync.
    if [[ "${ldeep_ok}" -eq 1 ]]; then
        if "${LUPSVC}" --check "${TLVM}" 2>&1 | grep "in sync" >/dev/null; then
            pass "post-install: LXC reconciler reports in sync"
        else
            fail "post-install: expected 'in sync'"
        fi
    fi

    # 4. DNS RESOLVES in the default zone. LXCs use masqdns (dynamic, lease-based
    #    DNS) — install-service.sh deliberately registers NO static dns-manager
    #    pin (a static addn-host would shadow the live lease). So verify that
    #    <vm>.<zone>.internal RESOLVES via the firewall resolver, not that it
    #    appears in the STATIC host list (`dns-manager list`) — the old check
    #    asserted the wrong mechanism. Retry: the lease + masqdns take a moment.
    if [[ "${ldeep_ok}" -eq 1 ]]; then
        lfqdn="test-lxcdrift.${DEFAULT_ZONE}.internal"
        resolved=""
        for _ in $(seq 1 15); do
            resolved=$(getent hosts "${lfqdn}" 2>/dev/null | awk '{print $1}' | head -1)
            [[ -n "${resolved}" ]] && break
            sleep 4
        done
        if [[ -n "${resolved}" ]]; then
            pass "DNS resolves ${lfqdn} → ${resolved} (masqdns lease)"
        else
            fail "DNS did not resolve ${lfqdn} (masqdns lease)"
        fi
    fi

    # 5. Induce cores (1→2) and memory (1024→1536) drift, plus a disk change;
    #    detect; apply; verify live (#531). A container takes cores and memory
    #    live, and its rootfs grows live (grow-only, #901).
    if [[ "${ldeep_ok}" -eq 1 ]]; then
        # Pattern A-aware write (#207).
        if jq_module_write "${TLVM}" '.cores = 2 | .memory = 1536 | .diskSize = "10G"'; then
            pass "induced drift: cores 1→2, memory 1024→1536, diskSize 8G→10G in config"
        else
            fail "could not edit test config"; ldeep_ok=0
        fi
    fi
    if [[ "${ldeep_ok}" -eq 1 ]]; then
        lchk="$("${LUPSVC}" --check "${TLVM}" 2>&1)"
        for f in cores memory diskSize; do
            grep -q "${f}" <<< "${lchk}" && pass "reconciler detects ${f} drift" || fail "reconciler did not detect ${f} drift"
        done
    fi
    if [[ "${ldeep_ok}" -eq 1 ]]; then
        info "  Applying LXC reconcile (cores, memory)..."
        lout="$("${LUPSVC}" "${TLVM}" 2>&1)"
        indent <<< "${lout}"
        # shellcheck disable=SC2086,SC2029
        lconf=$(ssh ${SSH_OPTS} "root@${LNODE}.${MGMT}.internal" "pct config ${LVMID}" 2>/dev/null) || true
        live_cores=$(awk -F': ' '/^cores/{print $2}' <<< "${lconf}")
        if [[ "${live_cores}" == "2" ]]; then
            pass "live container reconciled to cores=2"
        else
            fail "live container cores not 2 (got: ${live_cores:-none})"
        fi
        grep -q '^memory: 1536$' <<< "${lconf}" && pass "live container reconciled to memory=1536" || fail "live container memory not 1536"
        # shellcheck disable=SC2086,SC2029
        lmem=$(ssh ${SSH_OPTS} "root@${LNODE}.${MGMT}.internal" "pct exec ${LVMID} -- free -m" 2>/dev/null | awk '/^Mem:/{print $2}') || true
        [[ "${lmem:-0}" -ge 1400 ]] && pass "the container sees the new memory (${lmem} MB)" || fail "the container sees ${lmem:-?} MB"
        grep -q 'rootfs:.*size=10G' <<< "${lconf}" && pass "rootfs grown live to 10G (diskSize grow-only, #901)" || fail "rootfs not grown to 10G"
        # shellcheck disable=SC2086,SC2029
        lfs=$(ssh ${SSH_OPTS} "root@${LNODE}.${MGMT}.internal" "pct exec ${LVMID} -- df -B1G --output=size /" 2>/dev/null | tail -1 | tr -dc 0-9) || true
        [[ "${lfs:-0}" -ge 9 ]] && pass "…and the container sees it (${lfs}G)" || fail "the container's / is ${lfs:-?}G"
    fi

    # 5b. A smaller diskSize is never a shrink: the reconcile keeps the rootfs
    #     and config adopts the real size, as for a VM.
    if [[ "${ldeep_ok}" -eq 1 ]]; then
        jq_module_write "${TLVM}" '.diskSize = "8G"' >/dev/null
        "${LUPSVC}" "${TLVM}" >/dev/null 2>&1 || true
        # shellcheck disable=SC2086,SC2029
        lconf=$(ssh ${SSH_OPTS} "root@${LNODE}.${MGMT}.internal" "pct config ${LVMID}" 2>/dev/null) || true
        grep -q 'rootfs:.*size=10G' <<< "${lconf}" && pass "a smaller diskSize does not shrink the rootfs" || fail "the rootfs changed on a smaller diskSize"
        [[ "$(jq -r "[.. | objects | .diskSize? // empty][0]" "${CONFIG_DIR}/${TLVM}.json" 2>/dev/null)" == "10G" ]] \
            && pass "…and config adopts the real size (10G)" || fail "config diskSize not adopted"
    fi

    # 5c. Automatic disk growth reaches a container (#901): fill its / past 80%
    #     through pct exec — random data, as a ZFS subvolume neither reserves a
    #     fallocate nor stores zeros; the update grows the rootfs +50% (10G→15G),
    #     config with it, and the next pass leaves it alone.
    if [[ "${ldeep_ok}" -eq 1 ]]; then
        # shellcheck disable=SC2086,SC2029,SC2016
        lfilled=$(ssh ${SSH_OPTS} "root@${LNODE}.${MGMT}.internal" "pct exec ${LVMID} -- sh -c 'set -- \$(df -B1M --output=size,used / | tail -1); n=\$(( (\$1 * 85 + 99) / 100 - \$2 )); [ \$n -gt 0 ] && dd if=/dev/urandom of=/root/autogrow-fill bs=1M count=\$n status=none; sync; df --output=pcent / | tail -1 | tr -dc 0-9'" 2>/dev/null) || true
        if [[ "${lfilled:-0}" -ge 80 ]]; then
            pass "container / filled to ${lfilled}%"
            lout="$("${LUPSVC}" "${TLVM}" 2>&1)"
            grep -q "auto-grow ${TLVM}: diskSize 10G→15G" <<< "${lout}" && pass "auto-grow decided 10G→15G for the container" \
                || { fail "auto-grow did not decide 10G→15G"; indent <<< "$(grep -i 'auto-grow\|resize\|disk' <<< "${lout}")"; }
            # shellcheck disable=SC2086,SC2029
            lconf=$(ssh ${SSH_OPTS} "root@${LNODE}.${MGMT}.internal" "pct config ${LVMID}" 2>/dev/null) || true
            grep -q 'rootfs:.*size=15G' <<< "${lconf}" && pass "the rootfs is 15G live" || fail "rootfs not grown to 15G"
            lout="$("${LUPSVC}" "${TLVM}" 2>&1)"
            grep -q "auto-grow ${TLVM}: diskSize" <<< "${lout}" && fail "a second pass grew again" || pass "a second pass leaves it alone"
            # shellcheck disable=SC2086,SC2029
            ssh ${SSH_OPTS} "root@${LNODE}.${MGMT}.internal" "pct exec ${LVMID} -- rm -f /root/autogrow-fill" 2>/dev/null || true
        else
            fail "could not fill the container's / past 80% (${lfilled:-?}%)"
        fi
    fi

    deep_cleanup_lxc
    trap - EXIT
elif [[ "${DEEP}" -eq 1 ]]; then
    info "${BOLD}Deep Test: cluster:lxc provisioner + drift reconcile${CL}"
    skip "no Active default zone resolved (site.json .name / zones.json) — LXC drift test skipped"
else
    info "${BOLD}Deep Test: cluster:lxc provisioner + drift reconcile${CL}"
    skip "LXC creation + drift test (use TAPPAAS_TEST_DEEP=1 to run)"
fi

[[ "${DEEP}" -eq 1 ]] && test_step "deep: storage nodes-list drift"
# ── Deep Test: storage nodes-list drift reconcile (node-prov. §7.3) ──
# Induce drift on a REAL pool (drop the last node that declares it from
# its storage.cfg nodes list), run reconcile-storage-nodes.sh, verify the
# node is restored. Self-healing by construction: the reconcile itself is
# the cleanup, and a trap restores the original list on abort.

if [[ "${DEEP}" -eq 1 ]]; then
    info "${BOLD}Deep Test: storage nodes-list drift reconcile${CL}"
    _sd_node1="$(get_primary_node_fqdn)"
    # Pick a pool declared for >= 2 nodes whose storage entry HAS a nodes list.
    _sd_pool="" _sd_orig=""
    while read -r _p; do
        _l="$(ssh -n -o BatchMode=yes root@"${_sd_node1}" \
            "sed -n '/^zfspool: ${_p}\$/,/^\$/s/^[[:space:]]*nodes //p' /etc/pve/storage.cfg" 2>/dev/null | head -1)"
        [[ "${_l}" == *,* ]] && { _sd_pool="${_p}"; _sd_orig="${_l}"; break; }
    done < <(tappaas_cluster_nodes_json "${CONFIG_DIR}" 2>/dev/null | jq -r '[.[].storagePools[]?] | unique | .[]')
    if [[ -z "${_sd_pool}" ]]; then
        skip "no multi-node pool with a nodes list found — drift test needs one"
    else
        _sd_drifted="${_sd_orig%,*}"   # drop the last member
        _sd_restore() { ssh -n -o BatchMode=yes root@"${_sd_node1}" "pvesm set '${_sd_pool}' --nodes '${_sd_orig}'" >/dev/null 2>&1 || true; }
        trap _sd_restore EXIT
        ssh -n -o BatchMode=yes root@"${_sd_node1}" "pvesm set '${_sd_pool}' --nodes '${_sd_drifted}'" >/dev/null 2>&1
        if bash "${SCRIPT_DIR}/reconcile-storage-nodes.sh" >/dev/null 2>&1; then
            _sd_now="$(ssh -n -o BatchMode=yes root@"${_sd_node1}" \
                "sed -n '/^zfspool: ${_sd_pool}\$/,/^\$/s/^[[:space:]]*nodes //p' /etc/pve/storage.cfg" 2>/dev/null | head -1)"
            _sd_lost="${_sd_orig##*,}"
            case ",${_sd_now}," in
                *",${_sd_lost},"*) pass "reconcile restored '${_sd_lost}' to ${_sd_pool} nodes (${_sd_now})" ;;
                *) fail "reconcile did not restore '${_sd_lost}' to ${_sd_pool} (now: ${_sd_now})"; _sd_restore ;;
            esac
        else
            fail "reconcile-storage-nodes.sh exited non-zero"
            _sd_restore
        fi
        trap - EXIT
    fi
else
    info "${BOLD}Deep Test: storage nodes-list drift reconcile${CL}"
    skip "storage drift test (use TAPPAAS_TEST_DEEP=1 to run)"
fi

test_step "install flags and the cloud-init orphan sweep"
if [[ "${RUNTIME_ONLY}" != "1" ]]; then  # source only
# ── Test: the node step's flags reach it ────────────────────────────
# site-manager node add runs the top-level install.sh, which refuses what it
# does not know: a flag only cluster/install.sh takes stops the join.
for flag in --wan-port --no-wan --lan-port --lan-mode --lan-primary; do
    if grep -q -- "${flag}" "${SCRIPT_DIR}/../install.sh" && grep -q -- "${flag}" "${SCRIPT_DIR}/install.sh"; then
        pass "install.sh and cluster/install.sh both take ${flag}"
    else
        fail "${flag} is not taken by both install.sh and cluster/install.sh"
    fi
done

fi  # node step flags (source)

# ── Test: cloud-init orphan sweep (#146) ────────────────────────────
#
# A cloud-init volume stranded on a node by an HA recovery aborts every
# subsequent migration back to it ("volume already exists", allow_rename=0),
# leaving the CRM to retry every ~10s forever. Standard mode checks the sweep
# runs and classifies live volumes correctly; deep mode stages a real orphan.

info "${BOLD}Test: cloud-init orphan sweep${CL}"
SWEEP="${SCRIPT_DIR}/cloudinit-orphans.sh"

if [[ -x "${SWEEP}" ]]; then
    pass "cloudinit-orphans.sh present and executable"

    if "${SWEEP}" --help >/dev/null 2>&1; then
        pass "cloudinit-orphans.sh --help works"
    else
        fail "cloudinit-orphans.sh --help failed"
    fi

    # rc 0 = clean, rc 2 = orphans found (a real finding, not a test failure);
    # rc 1 = the sweep itself broke.
    sweep_rc=0
    sweep_out=$("${SWEEP}" 2>&1) || sweep_rc=$?
    case "${sweep_rc}" in
        0) pass "cluster-wide sweep clean — no orphaned cloud-init volumes" ;;
        2) pass "sweep ran; orphans found (see below) — run --execute to clear"
           printf '%s\n' "${sweep_out}" | grep -E 'ORPHAN|UNOWNED' | indent ;;
        *) fail "cloudinit-orphans.sh exited ${sweep_rc}"
           printf '%s\n' "${sweep_out}" | indent ;;
    esac

    # Live cloud-init volumes whose VM is on that same node must be classified
    # 'inuse' and never touched — the guard that keeps the sweep safe to
    # automate. Debug output lists them.
    #
    # Capture first, then grep: piping straight into `grep -q` makes grep exit
    # on the first match, SIGPIPEs the sweep, and `set -o pipefail` then reports
    # the whole pipeline as failed — a false "skip".
    dbg_out=$(TAPPAAS_DEBUG=1 "${SWEEP}" 2>&1) || true
    if grep -q 'is on this node' <<< "${dbg_out}"; then
        pass "in-use cloud-init volumes classified 'inuse' (left alone)"
    else
        skip "no in-use cloud-init volumes to classify"
    fi
else
    fail "cloudinit-orphans.sh not found at ${SWEEP}"
fi

# reboot-node-lib's HA readers now go through ha-vm-lib's single parser (#434).
# Exercised against a stubbed `ha-manager status`, so no cluster is touched.
# This asserts the real code path, not a copy of the parser pasted into the test
# — the previous version of this check re-implemented the sed it was verifying,
# so it would have passed no matter what the library did.
_ha_stub_dir="$(mktemp -d "${TMPDIR:-/tmp}/rn-ha-stub.XXXXXX")"
cat > "${_ha_stub_dir}/exec" <<'STUB'
#!/usr/bin/env bash
# $1 = node fqdn, $2 = remote command. Only `ha-manager status` is stubbed.
[[ "$2" == "ha-manager status" ]] || exit 1
cat <<'OUT'
quorum OK
master tappaas1 (active, Mon Aug 17 12:00:00 2026)
lrm tappaas1 (idle, Mon Aug 17 12:00:00 2026)
service vm:1100 (tappaas3, error)
service vm:110 (tappaas1, started)
service vm:130 (tappaas2, migrate)
service vm:140 (tappaas1, freeze)
service vm:150 (tappaas10, started)
service ct:200 (tappaas1, started)
OUT
STUB
chmod +x "${_ha_stub_dir}/exec"

if (
    # shellcheck source=lib/reboot-node-lib.sh disable=SC1091
    . "${SCRIPT_DIR}/lib/reboot-node-lib.sh" 2>/dev/null
    export TAPPAAS_HAVM_EXEC="${_ha_stub_dir}/exec"

    # Only transitional services are reported; 'freeze' and 'started' rest.
    [[ "$(havm_ha_unsettled tappaas1.mgmt.internal)" \
        == "$(printf 'vm:1100=error\nvm:130=migrate')" ]] || exit 1

    # Per-node listing is exact on the node field — 'vm:130' sits on tappaas2,
    # 'vm:150' on tappaas10 (which a substring match on "tappaas1" would wrongly
    # sweep in), and the ct: service is filtered out here.
    [[ "$(rn_ha_vms_on_node tappaas1)" == "$(printf 'vm:110\nvm:140')" ]] || exit 1

    # The drain predicate sees the one service still 'started' on tappaas1...
    [[ -n "$(havm_ha_services_on_node tappaas1.mgmt.internal tappaas1 started)" ]] || exit 1
    # ...and nothing 'started' on tappaas2, whose only service is migrating.
    [[ -z "$(havm_ha_services_on_node tappaas1.mgmt.internal tappaas2 started)" ]] || exit 1

    # Per-resource state must match the service id EXACTLY. vm:1100 is listed
    # first and on another node: a substring or regex match (migrate-vm.sh's old
    # `grep "vm:${vmid}"`) answers 'error' for vm:110 and picks the wrong node.
    [[ "$(havm_ha_state tappaas1.mgmt.internal vm:110)"  == "started" ]] || exit 1
    [[ "$(havm_ha_state tappaas1.mgmt.internal vm:1100)" == "error" ]]   || exit 1
    [[ "$(havm_ha_state tappaas1.mgmt.internal vm:11)"   == "" ]]        || exit 1
); then
    pass "reboot-node-lib HA readers use ha-vm-lib's parser (states, node, exact ids)"
else
    fail "reboot-node-lib HA readers misparsed ha-manager status"
fi
rm -rf "${_ha_stub_dir}"

if [[ "${DEEP}" == "1" ]]; then
    info "${BOLD}Deep Test: staged cloud-init orphan${CL}"

    # Pick a VM that HA does NOT manage, so staging a volume for it on another
    # node cannot interfere with a real migration.
    _co_node1=$(get_all_node_hostnames | head -1)
    # shellcheck disable=SC2086
    _co_ha=$(ssh ${SSH_OPTS} "root@${_co_node1}.${MGMT}.internal" \
        "ha-manager status 2>/dev/null | sed -n 's/^service vm:\([0-9]*\).*/\1/p'" 2>/dev/null || true)
    # shellcheck disable=SC2086
    _co_vms=$(ssh ${SSH_OPTS} "root@${_co_node1}.${MGMT}.internal" \
        "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
        | jq -r '.[] | select(.template != 1) | "\(.vmid) \(.node)"' 2>/dev/null || true)

    _co_vmid=""; _co_owner=""
    while read -r _id _nd; do
        [[ -n "${_id}" ]] || continue
        printf '%s\n' "${_co_ha}" | grep -cx "${_id}" >/dev/null && continue
        _co_vmid="${_id}"; _co_owner="${_nd}"; break
    done <<< "${_co_vms}"

    # Stage the orphan on a node that is NOT the VM's owner.
    _co_target=$(get_all_node_hostnames | grep -vx "${_co_owner}" | head -1 || true)

    if [[ -z "${_co_vmid}" || -z "${_co_target}" ]]; then
        skip "no non-HA VM + spare node available to stage an orphan"
    else
        _co_vol="tanka1:vm-${_co_vmid}-cloudinit"
        _co_cleanup() {
            # shellcheck disable=SC2086,SC2029
            ssh ${SSH_OPTS} "root@${_co_target}.${MGMT}.internal" \
                "pvesm free ${_co_vol}" >/dev/null 2>&1 || true
        }
        trap _co_cleanup EXIT

        info "  Staging ${_co_vol} on ${_co_target} (VM ${_co_vmid} lives on ${_co_owner})"
        # shellcheck disable=SC2086,SC2029
        if ssh ${SSH_OPTS} "root@${_co_target}.${MGMT}.internal" \
               "pvesm alloc tanka1 ${_co_vmid} vm-${_co_vmid}-cloudinit 4M" >/dev/null 2>&1; then

            # 1. Dry-run must report it and exit 2, without deleting anything.
            _co_rc=0; _co_out=$("${SWEEP}" "${_co_target}" 2>&1) || _co_rc=$?
            if [[ "${_co_rc}" -eq 2 ]] && printf '%s' "${_co_out}" | grep "ORPHAN.*${_co_vol}" >/dev/null; then
                pass "dry-run detected staged orphan (exit 2, not freed)"
            else
                fail "dry-run did not report the staged orphan (rc ${_co_rc})"
                printf '%s\n' "${_co_out}" | indent
            fi
            # shellcheck disable=SC2086
            if ssh ${SSH_OPTS} "root@${_co_target}.${MGMT}.internal" \
                   "pvesm list tanka1" 2>/dev/null | grep "vm-${_co_vmid}-cloudinit" >/dev/null; then
                pass "dry-run left the volume in place"
            else
                fail "dry-run deleted the volume — must be report-only"
            fi

            # 2. --execute frees it.
            if "${SWEEP}" --execute "${_co_target}" >/dev/null 2>&1; then
                pass "--execute freed the staged orphan"
            else
                fail "--execute did not complete cleanly"
            fi
            # shellcheck disable=SC2086
            if ssh ${SSH_OPTS} "root@${_co_target}.${MGMT}.internal" \
                   "pvesm list tanka1" 2>/dev/null | grep "vm-${_co_vmid}-cloudinit" >/dev/null; then
                fail "orphan still present after --execute"
            else
                pass "volume gone from ${_co_target} after --execute"
            fi

            # 3. Re-run is clean and idempotent.
            if "${SWEEP}" "${_co_target}" >/dev/null 2>&1; then
                pass "re-run reports clean (idempotent)"
            else
                fail "re-run still reports orphans"
            fi
        else
            skip "could not allocate a staged orphan on ${_co_target}"
        fi
        trap - EXIT
        _co_cleanup
    fi

    # An 'unowned' volume (no VM config anywhere) must be reported, never freed.
    _uo_vmid=9999
    _uo_node=$(get_all_node_hostnames | head -1)
    # shellcheck disable=SC2086,SC2029
    if ssh ${SSH_OPTS} "root@${_uo_node}.${MGMT}.internal" \
           "test ! -e /etc/pve/nodes/*/qemu-server/${_uo_vmid}.conf && pvesm alloc tanka1 ${_uo_vmid} vm-${_uo_vmid}-cloudinit 4M" >/dev/null 2>&1; then
        if "${SWEEP}" --execute "${_uo_node}" 2>&1 | grep "UNOWNED.*vm-${_uo_vmid}-cloudinit" >/dev/null; then
            pass "unowned volume reported, not freed"
        else
            fail "unowned volume was not reported as UNOWNED"
        fi
        # shellcheck disable=SC2086
        if ssh ${SSH_OPTS} "root@${_uo_node}.${MGMT}.internal" \
               "pvesm list tanka1" 2>/dev/null | grep "vm-${_uo_vmid}-cloudinit" >/dev/null; then
            pass "unowned volume survived --execute (report-only guard holds)"
        else
            fail "unowned volume was deleted — the guard failed"
        fi
        # shellcheck disable=SC2086,SC2029
        ssh ${SSH_OPTS} "root@${_uo_node}.${MGMT}.internal" \
            "pvesm free tanka1:vm-${_uo_vmid}-cloudinit" >/dev/null 2>&1 || true
    else
        skip "could not stage an unowned cloud-init volume"
    fi
else
    info "${BOLD}Deep Test: staged cloud-init orphan${CL}"
    skip "orphan staging test (use TAPPAAS_TEST_DEEP=1 to run)"
fi

test_steps_done

# ── Summary ─────────────────────────────────────────────────────────

info "  Results: ${GN}${PASS} passed${CL}, ${RD}${FAIL} failed${CL}, ${YW}${SKIP} skipped${CL}"

[[ "${FAIL}" -gt 0 ]] && exit 1
exit 0
