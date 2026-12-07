#!/usr/bin/env bash
#
# test-reboot-node-lib.sh — unit tests for reboot_one_node's maintenance-mode paths.
#
# Drives reboot_one_node to the HA-migration timeout with stubbed cluster calls
# (no ssh, no Proxmox, no waiting) and asserts it DISABLES HA maintenance mode
# before returning — restoring the pre-attempt state instead of stranding the
# node in maintenance — and that it does NOT proceed to reboot on that path.
#
# Usage: ./test-reboot-node-lib.sh   Exit: 0 all passed, 1 otherwise.
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Colour vars + logging stubs so the lib can be sourced standalone under set -u.
BOLD=""; GN=""; CL=""; YW=""; RD=""; BL=""
: "${BOLD}${GN}${CL}${YW}${RD}${BL}"  # referenced by the sourced lib, not here
info()  { :; }
debug() { :; }
warn()  { echo "WARN: $*" >&2; }
error() { echo "ERR: $*"  >&2; }
die()   { echo "DIE: $*"  >&2; exit 1; }

# shellcheck source=reboot-node-lib.sh disable=SC1091
. "${SCRIPT_DIR}/reboot-node-lib.sh"

PASS=0
FAIL=0
pass() { echo "  ok: $*";   PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $*"; FAIL=$((FAIL + 1)); }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
SSH_LOG="${WORK}/ssh.log"; : > "${SSH_LOG}"

# ── Stubs: quorum OK, drain never completes, record every ssh command ──
sleep() { :; }                                   # no real waiting
rn_ha_active_count()       { echo 2; }           # quorum OK (>=2)
rn_quorate_without() { :; }   # three votes: a node may leave
rn_latest_kernel()         { echo "6.1.0-test"; }
rn_node_fqdn()             { echo "$1"; }
havm_ha_services_on_node() { echo "vm:100"; }    # a VM never drains off → timeout
rn_node_ssh() { shift; printf '%s\n' "$*" >> "${SSH_LOG}"; return 0; }
rn_live_unsafe_guests()    { :; }                # #827 guard: every drain live-safe here
rn_host_guests()           { :; }                # …and no haCpu-host guest to relocate

# ── Drive it ─────────────────────────────────────────────────────────
reboot_one_node "testnode" >/dev/null 2>&1 && rc=0 || rc=$?

if [[ "${rc}" -ne 0 ]]; then
    pass "reboot_one_node returns non-zero on drain timeout"
else
    fail "reboot_one_node should return non-zero on drain timeout (got ${rc})"
fi

if grep -q 'node-maintenance disable testnode' "${SSH_LOG}"; then
    pass "drain timeout disables HA maintenance mode (#507)"
else
    fail "drain timeout did NOT disable maintenance mode — node stranded (#507); ssh log: $(tr '\n' ';' < "${SSH_LOG}")"
fi

if grep -qx 'reboot' "${SSH_LOG}"; then
    fail "drain timeout must NOT reboot the node"
else
    pass "drain timeout does not reboot the node"
fi


# ── Drain must wait out `migrate`, not just `started` (2026-10-08) ───
(
    LOG="${WORK}/m.log"; : > "${LOG}"; N="${WORK}/m.n"; echo 0 > "${N}"
    sleep() { :; }
    rn_ha_active_count() { echo 2; }
    rn_quorate_without() { :; }   # three votes: a node may leave
    rn_latest_kernel()   { echo ""; }
    rn_node_fqdn()       { echo "$1"; }
    rn_wait_for_node()   { return 1; }           # stop right after the reboot
    # Three polls in `migrate`, then the service is on the other node.
    havm_ha_services_on_node() {
        local n; n=$(( $(cat "${N}") + 1 )); echo "${n}" > "${N}"
        # Honour the optional state filter the way the real helper does.
        if (( n <= 3 )) && [[ -z "${3:-}" || "${3}" == migrate ]]; then echo "vm:130 testnode migrate"; fi
    }
    rn_node_ssh() {
        shift; printf '%s\n' "$*" >> "${LOG}"
        [[ "$*" == reboot ]] && echo "polls=$(cat "${N}")" >> "${LOG}"
        return 0
    }
    reboot_one_node "testnode" >/dev/null 2>&1
    grep -qx 'polls=4' "${LOG}"
) && pass "drain waits while a service is in migrate, reboots after it left" \
  || fail "drain rebooted with a service still migrating"

(
    sleep() { :; }
    rn_node_fqdn() { echo "$1"; }
    havm_ha_services_on_node() { printf '%s\n' "vm:1 testnode stopped" "vm:2 testnode disabled" "vm:3 testnode ignored"; }
    [[ -z "$(rn_ha_left_on_node testnode)" ]]
) && pass "stopped/disabled/ignored services do not block the drain" \
  || fail "a service with nothing running blocked the drain"

# ── Post-reboot maintenance-disable scenarios ────────────────────────
#
# A node that reboots and never leaves maintenance mode sits out of HA
# placement indefinitely. It used to be reported as a successful reboot, which
# hid exactly that for 13 hours (2026-08-25). Each scenario runs in a subshell
# so it can carry its own stubs.
#
# `state` holds the simulated LRM line; the rn_node_ssh stub answers
# `ha-manager status` from it, so membership and the maintenance flag are
# observable the same way the real code observes them.

# Shared stubs for a node that drains and reboots cleanly.
scenario_common() {
    rn_ha_active_count()          { echo 2; }
    rn_quorate_without() { :; }   # three votes: a node may leave
    rn_latest_kernel()            { echo "6.1.0-test"; }
    rn_running_kernel()           { echo "6.1.0-test"; }
    rn_node_fqdn()                { echo "$1"; }
    havm_ha_services_on_node()    { echo ""; }      # drains immediately
    rn_wait_for_node()            { return 0; }     # comes back on the first probe
    rn_sweep_cloudinit_orphans()  { :; }
    rn_wait_ha_settled()          { return 0; }
    RN_CLUSTER_WAIT_MAX=10
    RN_MAINT_DISABLE_TRIES=2
}

# A: node rejoins and the disable takes effect → success, flag cleared.
(
    scenario_common
    STATE="${WORK}/a.state"; echo "maintenance mode" > "${STATE}"
    LOG="${WORK}/a.log"; : > "${LOG}"
    rn_node_ssh() {
        local node="$1"; shift
        printf '%s\n' "$*" >> "${LOG}"
        case "$*" in
            *"ha-manager status"*) echo "lrm ${node} ($(cat "${STATE}"), watchdog)" ;;
            *"node-maintenance disable"*) echo "active" > "${STATE}" ;;
        esac
        return 0
    }
    reboot_one_node "testnode" >/dev/null 2>&1 && rc=0 || rc=$?
    [[ "${rc}" -eq 0 ]] && grep -q "active" "${STATE}"
) && pass "clean reboot clears maintenance mode and returns 0" \
  || fail "clean reboot should clear maintenance and return 0"

# B: node reboots but never rejoins the cluster → non-zero, and the HA stack is
# never touched (the disable must not be attempted against a non-member).
(
    scenario_common
    LOG="${WORK}/b.log"; : > "${LOG}"
    rn_node_ssh() {
        local node="$1"; shift
        printf '%s\n' "$*" >> "${LOG}"
        # `ha-manager status` answers, but never lists this node's LRM.
        case "$*" in *"ha-manager status"*) echo "lrm othernode (active, watchdog)" ;; esac
        return 0
    }
    reboot_one_node "testnode" >/dev/null 2>&1 && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] && ! grep -q 'node-maintenance disable' "${LOG}"
) && pass "node that never rejoins the cluster fails the reboot, no HA call made" \
  || fail "a node that never rejoins must fail the reboot without calling ha-manager"

# C: the regression under test. The node is a member, but the disable is
# rejected every time (as `no such cluster node` did) and the flag never
# clears. This MUST fail the reboot rather than warn and report success.
(
    scenario_common
    STATE="${WORK}/c.state"; echo "maintenance mode" > "${STATE}"
    LOG="${WORK}/c.log"; : > "${LOG}"
    rn_node_ssh() {
        local node="$1"; shift
        printf '%s\n' "$*" >> "${LOG}"
        case "$*" in
            *"ha-manager status"*) echo "lrm ${node} ($(cat "${STATE}"), watchdog)" ;;
            *"node-maintenance disable"*) echo "no such cluster node '${node}'" ;;  # never clears
        esac
        return 0
    }
    reboot_one_node "testnode" >/dev/null 2>&1 && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] && [[ "$(grep -c 'node-maintenance disable' "${LOG}")" -ge 2 ]]
) && pass "a disable that never takes effect fails the reboot (and is retried)" \
  || fail "a stuck maintenance flag must fail the reboot, not warn"

# ── #827: a drain that is not live-safe is refused before anything moves ──
RULES='[{"rule":"ha-a","type":"node-affinity","resources":"vm:110","nodes":"n1:2,n3:1"},
        {"rule":"ha-b","type":"node-affinity","resources":"vm:120,vm:121","nodes":"n1:2,n2:1,n3:1"}]'
check_targets() {  # <want> <node> <sid> <online>
    local got; got="$(rn_drain_targets "$2" "$3" "${RULES}" "$4" | sort | tr '\n' ' ')"
    [[ "${got}" == "$1" ]] && pass "drain target of $3 from $2 (online: $4): ${got:-none}" \
                           || fail "drain target of $3 from $2: got '${got}', want '$1'"
}
check_targets "n3 "     n1 vm:110 "n1 n2 n3"    # the rule's other node, not any node
check_targets "n1 "     n3 vm:110 "n1 n2 n3"    # back to the preferred one
check_targets "n2 n3 "  n1 vm:121 "n1 n2 n3"    # a tie: either may be chosen
check_targets "n3 "     n1 vm:121 "n1 n3"       # an offline node is not a target
check_targets "n2 n3 "  n1 vm:999 "n1 n2 n3"    # no rule: any other online node
check_targets ""        n1 vm:110 "n1 n2"       # its only partner is down

(
    . "${SCRIPT_DIR}/reboot-node-lib.sh"
    LOG="${WORK}/g.log"; : > "${LOG}"
    sleep() { :; }
    rn_ha_active_count() { echo 2; }
    rn_quorate_without() { :; }   # three votes: a node may leave
    rn_latest_kernel()   { echo ""; }
    rn_node_fqdn()       { echo "$1"; }
    havm_ha_services_on_node() { printf 'vm:110 n1 started\nvm:111 n1 started\n'; }
    rn_node_ssh() {
        shift; printf '%s\n' "$*" >> "${LOG}"
        case "$*" in
            *"/cluster/resources"*) echo '[{"type":"node","node":"n1","status":"online"},{"type":"node","node":"n3","status":"online"},
                                          {"type":"qemu","vmid":110,"name":"network","status":"running"},
                                          {"type":"qemu","vmid":111,"name":"spare","status":"stopped"}]' ;;
            *"/cluster/ha/rules"*)  echo "${RULES}" ;;
        esac
        return 0
    }
    printf '#!/usr/bin/env bash\necho "$*" >> "%s"\n[ "$3" = n3 ] && exit 2; exit 0\n' "${WORK}/liveok.log" > "${WORK}/liveok"
    chmod +x "${WORK}/liveok"; export RN_LIVEOK_BIN="${WORK}/liveok"

    out="$(rn_live_unsafe_guests n1)"
    [[ "${out}" == "vm:110 network → n3" ]] && pass "a running guest bound for a lesser CPU is named: ${out}" \
                                             || fail "unsafe guests: got '${out}'"
    grep -q "spare" "${WORK}/liveok.log" && fail "a stopped guest was checked" || pass "a stopped guest is not checked (it moves cold)"

    rc=0; reboot_one_node n1 >/dev/null 2>&1 || rc=$?
    [[ ${rc} -eq 3 ]] && pass "reboot_one_node returns 3 (left alone) for an unsafe drain" || fail "unsafe drain rc ${rc}, want 3"
    grep -q 'node-maintenance enable' "${LOG}" && fail "maintenance was enabled despite an unsafe drain" \
                                              || pass "…and never enables maintenance: nothing moves"

    : > "${LOG}"
    printf '#!/usr/bin/env bash\nexit 0\n' > "${WORK}/liveok"
    rn_wait_for_node() { return 1; }
    rc=0; reboot_one_node n1 >/dev/null 2>&1 || rc=$?
    grep -q 'node-maintenance enable n1' "${LOG}" && pass "a live-safe drain proceeds to maintenance" || fail "a live-safe drain did not enable maintenance"

    : > "${LOG}"
    rn_node_ssh() { shift; printf '%s\n' "$*" >> "${LOG}"; echo "garbage"; }
    rc=0; reboot_one_node n1 >/dev/null 2>&1 || rc=$?
    [[ ${rc} -eq 3 ]] && ! grep -q 'node-maintenance enable' "${LOG}" \
        && pass "unreadable cluster state: not drained blind (rc 3)" || fail "unreadable state: rc ${rc}"

    # haCpu host: relocated by stop/start before maintenance, back afterwards,
    # and never counted as a live-unsafe move.
    export CONFIG_DIR="${WORK}/cfg"; mkdir -p "${CONFIG_DIR}"
    echo '{"vmname":"network","haCpu":"host"}' > "${CONFIG_DIR}/network.json"
    echo n1 > "${WORK}/where"; echo running > "${WORK}/st"
    : > "${LOG}"
    havm_ha_services() { echo "vm:110 $(cat "${WORK}/where") started"; }
    rn_node_ssh() {
        shift; printf '%s\n' "$*" >> "${LOG}"
        case "$*" in
            *"crm-command relocate vm:110 "*) echo "${*##* }" > "${WORK}/where" ;;
            *"set vm:110 --state stopped"*) echo stopped > "${WORK}/st" ;;
            *"set vm:110 --state started"*) echo running > "${WORK}/st" ;;
            *"--type vm"*) echo "[{\"type\":\"qemu\",\"vmid\":110,\"node\":\"$(cat "${WORK}/where")\",\"status\":\"$(cat "${WORK}/st")\"}]" ;;
            *"/cluster/resources"*) echo '[{"type":"node","node":"n1","status":"online"},{"type":"node","node":"n3","status":"online"},
                                          {"type":"qemu","vmid":110,"name":"network","status":"running"}]' ;;
            *"/cluster/ha/rules"*)  echo "${RULES}" ;;
            *"ha-manager status"*)  echo "lrm n1 (active, watchdog)" ;;
        esac
        return 0
    }
    printf '#!/usr/bin/env bash\n[ "$3" = n3 ] && exit 2; exit 0\n' > "${WORK}/liveok"
    rn_wait_for_node() { return 0; }
    rn_wait_cluster_member() { return 0; }
    rn_running_kernel() { echo ""; }
    rn_sweep_cloudinit_orphans() { :; }
    rn_disable_maintenance() { return 0; }
    rn_wait_ha_settled() { return 0; }
    rn_ha_left_on_node() { :; }
    out="$(rn_live_unsafe_guests n1)"
    [[ -z "${out}" ]] && pass "a haCpu-host guest is not a live-unsafe move" || fail "host guest listed as unsafe: ${out}"
    # haCpu common, but its target n3 has another vendor: moved the same way.
    echo '{"vmname":"network"}' > "${CONFIG_DIR}/network.json"
    echo '{"nodes":[{"node":"n1","vendor":"AuthenticAMD"},{"node":"n3","vendor":"GenuineIntel"}]}' > "${CONFIG_DIR}/cluster-cpu.json"
    out="$(rn_live_unsafe_guests n1)"
    if [[ -z "${out}" ]]; then pass "a common guest bound for another vendor is not a live move"; else fail "cross-vendor guest listed as unsafe: ${out}"; fi
    if [[ "$(rn_host_guests n1)" == "vm:110 network n3" ]]; then pass "…it is moved by stop and start"; else fail "cross-vendor guest not moved cold: '$(rn_host_guests n1)'"; fi
    echo '{"nodes":[{"node":"n1","vendor":"AuthenticAMD"},{"node":"n3","vendor":"AuthenticAMD"}]}' > "${CONFIG_DIR}/cluster-cpu.json"
    if [[ -z "$(rn_host_guests n1)" ]]; then pass "one vendor: a common guest is left to the live drain"; else fail "same-vendor common guest moved cold"; fi
    rm -f "${CONFIG_DIR}/cluster-cpu.json"
    if [[ -z "$(rn_host_guests n1)" ]]; then pass "no inventory: a common guest is left to the live drain"; else fail "common guest moved cold without an inventory"; fi
    echo '{"vmname":"network","haCpu":"host"}' > "${CONFIG_DIR}/network.json"
    rc=0; reboot_one_node n1 >/dev/null 2>&1 || rc=$?
    order="$(grep -E 'relocate|--state|node-maintenance enable|^reboot$' "${LOG}" | sed 's/ha-manager //; s/crm-command //' | awk '!seen[$0]++' | tr '\n' ';')"
    [[ ${rc} -eq 0 && "${order}" == "set vm:110 --state stopped;node-maintenance enable n1;relocate vm:110 n3;set vm:110 --state started;reboot;relocate vm:110 n1;" ]] \
        && pass "host guest: stopped, node in maintenance, moved and started, rebooted, relocated back" \
        || fail "host guest sequence rc=${rc}: ${order}"
    echo "${PASS} ${FAIL}" > "${WORK}/sub.counts"
)
read -r _p _f < "${WORK}/sub.counts" && PASS=${_p} && FAIL=${_f}

# ── the update window (RN_COLD_MOVE_OK=1): a guest that cannot move live is
# moved by stop, move, start, and the node is then drained; never the
# controller's own VM, which cannot stop itself.
(
    . "${SCRIPT_DIR}/reboot-node-lib.sh"
    LOG="${WORK}/c.log"; : > "${LOG}"; MOVED="${WORK}/moved"; : > "${MOVED}"
    sleep() { :; }
    rn_ha_active_count() { echo 2; }
    rn_quorate_without() { :; }   # three votes: a node may leave
    rn_latest_kernel()   { echo ""; }
    rn_node_fqdn()       { echo "$1"; }
    rn_host_guests()     { :; }
    havm_ha_services_on_node() { :; }
    rn_node_ssh() { shift; printf '%s\n' "$*" >> "${LOG}"; return 0; }
    rn_cold_move_off() { awk 'NF {print $1, $3}' >> "${MOVED}"; }
    # Unsafe until it has been moved.
    rn_live_unsafe_guests() { [[ -s "${MOVED}" ]] || echo "vm:110 network → n3"; }
    rn_wait_for_node() { return 1; }

    rc=0; RN_COLD_MOVE_OK=1 reboot_one_node n1 >/dev/null 2>&1 || rc=$?
    [[ "$(cat "${MOVED}")" == "vm:110 n3" ]] && pass "in the window, an unsafe guest is moved by stop, move, start" \
                                           || fail "cold move: moved '$(cat "${MOVED}")'"
    grep -qx 'reboot' "${LOG}" && pass "…and the node is then drained and rebooted" || fail "no reboot after the cold move"

    : > "${LOG}"; : > "${MOVED}"
    rc=0; RN_COLD_MOVE_OK=1 RN_CICD_VMID=110 reboot_one_node n1 >"${WORK}/c.out" 2>&1 || rc=$?
    [[ ${rc} -eq 3 && ! -s "${MOVED}" ]] && pass "the controller's own VM is never stopped: deferred (3)" \
                                         || fail "cicd guest: rc=${rc} moved='$(cat "${MOVED}")'"
    grep -q 'relocate vm:110 n3' "${WORK}/c.out" && pass "…with the command to move it once by hand" || fail "no hand command: $(cat "${WORK}/c.out")"

    : > "${LOG}"; : > "${MOVED}"
    rc=0; reboot_one_node n1 >/dev/null 2>&1 || rc=$?
    [[ ${rc} -eq 3 && ! -s "${MOVED}" ]] && pass "outside the window nothing is moved" || fail "outside the window: rc=${rc}"
    echo "${PASS} ${FAIL}" > "${WORK}/sub.counts"
)
read -r _p _f < "${WORK}/sub.counts" && PASS=${_p} && FAIL=${_f}

# ── a cold move under a STRICT node-affinity rule: the CRM allows only the
# highest-priority available node, so a plain relocate off that node is refused.
# fake_pve plays ha-manager and pvesh for one guest, vm:110, whose rule is
# n1:2,n3:1 strict; "available" means online and not in maintenance.
(
    . "${SCRIPT_DIR}/reboot-node-lib.sh"
    F="${WORK}/fake"; mkdir -p "${F}"
    reset_fake() { echo n1 > "${F}/where"; echo running > "${F}/st"; : > "${F}/maint"; : > "${F}/log"; : > "${F}/sleeps"; }
    allowed() {   # the strict rule's pick: n1 unless it is in maintenance
        if grep -qx n1 "${F}/maint"; then echo n3; else echo n1; fi
    }
    fake_pve() {
        printf '%s\n' "$*" >> "${F}/log"
        case "$*" in
            "ha-manager crm-command relocate vm:110 "*)
                local t="${*##* }"
                [[ "${FAKE_BROKEN:-0}" == 1 ]] && return 0          # accepted, never happens
                if [[ "$(allowed)" != "${t}" ]]; then
                    [[ "${FAKE_REFUSE:-sync}" == sync ]] || return 0  # dropped by the CRM later
                    echo "service 'vm:110' is not allowed on node '${t}'"; return 255
                fi
                echo "${t}" > "${F}/where" ;;
            "ha-manager set vm:110 --state stopped") [[ "${FAKE_NOSTOP:-0}" == 1 ]] || echo stopped > "${F}/st" ;;
            "ha-manager set vm:110 --state started") echo running > "${F}/st" ;;
            "ha-manager crm-command node-maintenance enable "*)  echo "${*##* }" >> "${F}/maint" ;;
            "ha-manager crm-command node-maintenance disable "*) sed -i.bak "/^${*##* }\$/d" "${F}/maint" ;;
            *"--type vm"*) echo "[{\"type\":\"qemu\",\"vmid\":110,\"node\":\"$(cat "${F}/where")\",\"status\":\"$(cat "${F}/st")\"}]" ;;
        esac
        return 0
    }
    rn_node_ssh() { shift; fake_pve "$@"; }
    havm_ha_services() { echo "vm:110 $(cat "${F}/where") started"; }
    sleep() { echo . >> "${F}/sleeps"; }
    rn_node_fqdn() { echo "$1"; }
    sleeps() { wc -l < "${F}/sleeps" | tr -d ' '; }

    reset_fake; rc=0; rn_relocate n1 vm:110 n3 || rc=$?
    [[ ${rc} -eq 2 && "$(sleeps)" -eq 0 ]] && pass "strict rule: a refused relocate is noticed at once (rc 2)" \
                                           || fail "sync refusal: rc=${rc} after $(sleeps) polls"
    reset_fake; rc=0; RN_DRAIN_MAX=600 FAKE_REFUSE=async rn_relocate n1 vm:110 n3 || rc=$?
    [[ ${rc} -eq 2 && "$(sleeps)" -le 7 ]] && pass "a relocate the CRM silently drops is noticed within the grace period" \
                                           || fail "async refusal: rc=${rc} after $(sleeps) polls"
    reset_fake; rc=0; rn_relocate n3 vm:110 n1 || rc=$?
    [[ ${rc} -eq 0 ]] && pass "a relocate to the rule's preferred node goes through" || fail "allowed relocate: rc=${rc}"

    # The drain itself, in the update window: vm:110 cannot move live to n3.
    rn_ha_active_count()    { echo 2; }
    rn_quorate_without()    { [[ "${FAKE_NOQUORUM:-0}" != 1 ]]; }
    rn_host_guests()        { :; }
    rn_ha_left_on_node()    { :; }
    rn_live_unsafe_guests() { [[ "$(cat "${F}/where")" == n1 ]] && echo "vm:110 network → n3"; return 0; }

    reset_fake; rc=0; RN_COLD_MOVE_OK=1 rn_drain_node n1 >/dev/null 2>&1 || rc=$?
    order="$(grep -E 'relocate|--state|maintenance' "${F}/log" | sed 's/ha-manager //; s/crm-command //' | tr '\n' ';')"
    [[ ${rc} -eq 0 && "$(cat "${F}/where") $(cat "${F}/st")" == "n3 running" ]] \
        && pass "strict rule: the unsafe guest is stopped, moved and runs on n3; node drained" \
        || fail "strict cold move: rc=${rc} at $(cat "${F}/where") $(cat "${F}/st"); ${order}"
    [[ "${order}" == "set vm:110 --state stopped;node-maintenance enable n1;relocate vm:110 n3;set vm:110 --state started;set vm:110 --state started;" ]] \
        && pass "…in the order stop, maintenance, relocate, start" || fail "cold move order: ${order}"
    grep -qx n1 "${F}/maint" && pass "…and n1 stays in maintenance for its reboot" || fail "n1 not in maintenance after the drain"

    # Two votes: both nodes alive, but the one left would lose quorum.
    reset_fake; rc=0; FAKE_NOQUORUM=1 RN_COLD_MOVE_OK=1 rn_drain_node n1 >/dev/null 2>&1 || rc=$?
    [[ ${rc} -eq 3 && ! -s "${F}/maint" ]] && ! grep -qE 'relocate|--state' "${F}/log" \
        && pass "two votes: the node is left as it is, nothing moved, no maintenance (rc 3)" \
        || fail "no quorum without the node: rc=${rc}; $(tr '\n' ';' < "${F}/log")"

    # The move never happens: the guest must be started again, maintenance lifted.
    reset_fake; rc=0; RN_DRAIN_MAX=20 FAKE_BROKEN=1 RN_COLD_MOVE_OK=1 rn_drain_node n1 >/dev/null 2>&1 || rc=$?
    [[ ${rc} -eq 1 && "$(cat "${F}/st")" == running && ! -s "${F}/maint" ]] \
        && pass "a cold move that fails starts the guest again and lifts maintenance (rc 1)" \
        || fail "failed move: rc=${rc} st=$(cat "${F}/st") maint=$(tr '\n' ' ' < "${F}/maint")"

    # The guest never stops: maintenance is never enabled, and it is asked to run.
    reset_fake; rc=0; RN_STOP_MAX=10 FAKE_NOSTOP=1 RN_COLD_MOVE_OK=1 rn_drain_node n1 >/dev/null 2>&1 || rc=$?
    [[ ${rc} -eq 1 ]] && ! grep -q 'maintenance enable' "${F}/log" && grep -q 'set vm:110 --state started' "${F}/log" \
        && pass "a guest that does not stop: no maintenance, started request restored (rc 1)" \
        || fail "no-stop: rc=${rc}; $(tr '\n' ';' < "${F}/log")"

    # Back after the reboot: a strict rule that prefers where the guest is now
    # refuses the return; that is reported, not warned about as a failure.
    reset_fake; echo n3 > "${F}/where"; echo n3 >> "${F}/maint"
    rn_sweep_cloudinit_orphans() { :; }; rn_disable_maintenance() { return 0; }; rn_wait_ha_settled() { return 0; }
    # shellcheck disable=SC2034  # read by rn_undrain_node
    RN_MOVED="vm:110 network n3"
    out="$(rn_undrain_node n1 2>&1)"; rc=$?
    [[ ${rc} -eq 0 && "${out}" != *WARN* ]] && pass "undrain: a return the strict rule refuses is not a failure" \
                                           || fail "undrain refusal: rc=${rc} ${out}"
    echo "${PASS} ${FAIL}" > "${WORK}/sub.counts"
)
read -r _p _f < "${WORK}/sub.counts" && PASS=${_p} && FAIL=${_f}

# ── rn_quorate_without: corosync's votes, not the alive-LRM count — two nodes
# are both alive, yet the survivor of a reboot is not quorate (#835).
(
    . "${SCRIPT_DIR}/reboot-node-lib.sh"
    pvecm_out() {   # <total> <quorum> [qdevice]
        printf 'Votequorum information\n----------------------\nExpected votes:   %s\nHighest expected: %s\nTotal votes:      %s\nQuorum:           %s\n' "$1" "$1" "$1" "$2"
        printf 'Membership information\n----------------------\n    Nodeid      Votes Name\n0x00000001          1 10.0.0.10\n0x00000004          1 10.0.0.13 (local)\n'
        [[ -n "${3:-}" ]] && printf '0x00000000          1 Qdevice\n'
        return 0
    }
    rn_node_ssh() { pvecm_out ${PVECM}; }
    PVECM="4 3"; rn_quorate_without n4 && pass "4 of 4 votes, quorum 3: a reboot keeps quorum" || fail "4 nodes refused"
    PVECM="2 2"; rn_quorate_without n4 && fail "two nodes: a reboot would leave 1 of 2 — must refuse" || pass "two nodes: refused"
    PVECM="3 2 q"; rn_quorate_without n4 && pass "two nodes + QDevice: the third vote makes it safe" || fail "qdevice refused"
    rn_node_ssh() { :; }
    rn_quorate_without n4 && fail "no pvecm output must refuse" || pass "unreadable corosync: refused"
    echo "${PASS} ${FAIL}" > "${WORK}/sub.counts"
)
read -r _p _f < "${WORK}/sub.counts" && PASS=${_p} && FAIL=${_f}

# ── reboot_new_node: node add's reboot — only on a kernel gap, never with
# guests or without quorum, never touching HA maintenance.
(
    . "${SCRIPT_DIR}/reboot-node-lib.sh"
    LOG="${WORK}/n.log"
    sleep() { :; }
    rn_node_fqdn()       { echo "$1"; }
    rn_wait_for_node()   { return 0; }
    rn_wait_cluster_member() { return 0; }
    rn_quorate_without() { [[ "${QUORATE}" == 1 ]]; }
    rn_running_kernel()  { echo "${RUNNING}"; }
    rn_latest_kernel()   { echo "7.0.14-25-pve"; }
    rn_node_ssh() { shift; printf '%s\n' "$*" >> "${LOG}"; case "$*" in *"qm list"*) echo "${GUESTS}" ;; esac; return 0; }
    run() { : > "${LOG}"; rc=0; reboot_new_node n4 >/dev/null 2>&1 || rc=$?; }

    RUNNING=7.0.14-25-pve GUESTS=0 QUORATE=1; run
    [[ ${rc} -eq 0 ]] && ! grep -qx reboot "${LOG}" && pass "newest kernel already running: no reboot" || fail "no gap: rc=${rc} log=$(tr '\n' ';' < "${LOG}")"
    RUNNING=7.0.2-6-pve GUESTS=0 QUORATE=1; run
    [[ ${rc} -eq 0 ]] && grep -qx reboot "${LOG}" && pass "kernel gap, no guests, quorate: rebooted" || fail "gap: rc=${rc}"
    grep -q node-maintenance "${LOG}" && fail "HA maintenance must be left to node add" || pass "…and HA maintenance is left alone"
    RUNNING=7.0.2-6-pve GUESTS=1 QUORATE=1; run
    [[ ${rc} -eq 2 ]] && ! grep -qx reboot "${LOG}" && pass "a node with guests: refused (2)" || fail "guests: rc=${rc}"
    RUNNING=7.0.2-6-pve GUESTS=0 QUORATE=0; run
    [[ ${rc} -eq 2 ]] && ! grep -qx reboot "${LOG}" && pass "quorum would be lost: refused (2)" || fail "quorum: rc=${rc}"
    rn_wait_for_node() { return 1; }
    RUNNING=7.0.2-6-pve GUESTS=0 QUORATE=1; run
    [[ ${rc} -eq 1 ]] && pass "not back after the reboot: failed (1)" || fail "not back: rc=${rc}"
    echo "${PASS} ${FAIL}" > "${WORK}/sub.counts"
)
read -r _p _f < "${WORK}/sub.counts" && PASS=${_p} && FAIL=${_f}

# ── the firewall's WAN: a drain never sends the firewall to a node whose wan
# bridge has no port with a link, unless someone says the internet may go down.
(
    . "${SCRIPT_DIR}/reboot-node-lib.sh"
    # The probe over a fake sysfs: wan carries enp3s0 (no link) and a bond of two.
    SYS="${WORK}/sys"; mkdir -p "${SYS}/wan/brif"
    mkport() { mkdir -p "${SYS}/$1/device"; echo "$2" > "${SYS}/$1/carrier"; }
    probe() { RN_SYSFS_NET="${SYS}" bash -c "$(rn_wan_probe_script)"; }
    [[ "$(probe)" == noport ]] && pass "probe: a wan bridge with no port" || fail "probe empty: $(probe)"
    mkport enp3s0 0; ln -s ../../enp3s0 "${SYS}/wan/brif/enp3s0"
    [[ "$(probe)" == "nocarrier enp3s0" ]] && pass "probe: a port with no link" || fail "probe no carrier: $(probe)"
    mkport eno2 1; mkdir -p "${SYS}/bondw/bonding"; echo "eno2" > "${SYS}/bondw/bonding/slaves"; ln -s ../../bondw "${SYS}/wan/brif/bondw"
    [[ "$(probe)" == "ready eno2" ]] && pass "probe: a bond member with a link carries the WAN" || fail "probe bond: $(probe)"
    rm -rf "${SYS}/wan"
    [[ "$(probe)" == noport ]] && pass "probe: no wan bridge at all is no port" || fail "probe no bridge: $(probe)"

    [[ -z "$(rn_wan_why "ready enp3s0")" ]] && pass "why: ready says nothing" || fail "why ready"
    [[ "$(rn_wan_why noport)" == "its WAN bridge has no port" ]] && pass "why: no port, in plain words" || fail "why noport: $(rn_wan_why noport)"
    [[ "$(rn_wan_why "nocarrier enp3s0 eno2")" == "no cable with a link on enp3s0, eno2" ]] && pass "why: names the ports without a link" || fail "why nocarrier: $(rn_wan_why "nocarrier enp3s0 eno2")"
    [[ "$(rn_wan_why "")" == "it did not say whether it has a WAN cable" ]] && pass "why: no answer is not ready" || fail "why empty"
    rn_on_wan $'cores: 2\nnet0: virtio=AA,bridge=lan\nnet1: virtio=BB,bridge=wan,firewall=0' && pass "a NIC on wan marks the firewall" || fail "on wan"
    rn_on_wan $'net0: virtio=AA,bridge=lan\n[snap]\nnet1: virtio=BB,bridge=wan' && fail "a snapshot's NIC counted" || pass "…a snapshot's NIC does not"
    rn_on_wan $'net0: virtio=AA,bridge=wan2' && fail "bridge wan2 counted" || pass "…nor a bridge named wan2"

    # The drain: network (vm:110, on wan) on n1, rule n1:2,n3:1; spare (vm:120) not on wan.
    LOG="${WORK}/w.log"
    sleep() { :; }
    rn_ha_active_count() { echo 2; }
    rn_quorate_without() { :; }   # three votes: a node may leave
    rn_latest_kernel()   { echo ""; }
    rn_live_unsafe_guests() { :; }
    rn_host_guests()     { :; }
    rn_ha_left_on_node() { :; }
    rn_wait_for_node()   { return 1; }   # stop after the drain: the reboot is not under test
    havm_ha_services_on_node() { printf 'vm:110 %s started\nvm:120 %s started\n' "$2" "$2"; }
    WAN_RULES='[{"rule":"ha-network","type":"node-affinity","resources":"vm:110","nodes":"n1:2,n3:1"}]'
    rn_node_ssh() {
        local n="$1"; shift; local c="$*"; printf '%s %s\n' "${n}" "${c//$'\n'/ }" >> "${LOG}"
        case "$*" in
            *"/cluster/resources"*) echo '[{"type":"node","node":"n1","status":"online"},{"type":"node","node":"n3","status":"online"},
                                          {"type":"qemu","vmid":110,"name":"network","status":"running"},{"type":"qemu","vmid":120,"name":"spare","status":"running"}]' ;;
            *"/cluster/ha/rules"*)  echo "${WAN_RULES}" ;;
            *"/110.conf"*)          printf 'cores: 2\nnet0: virtio=AA,bridge=lan\nnet1: virtio=BB,bridge=wan\n' ;;
            *"/120.conf"*)          printf 'cores: 1\nnet0: virtio=CC,bridge=lan\n' ;;
            *"wan/brif"*)           echo "${WAN_OF[${n}]:-}" ;;
        esac
        return 0
    }
    declare -A WAN_OF
    drain() { : > "${LOG}"; rc=0; out="$(reboot_one_node "$1" 2>&1 </dev/null)" || rc=$?; }

    WAN_OF=([n1]="ready nic4" [n3]="ready enp3s0"); drain n1
    grep -q 'node-maintenance enable n1' "${LOG}" && pass "ready: the drain goes on" || fail "ready drain: rc=${rc} ${out}"
    grep -q '^n3 .*wan/brif' "${LOG}" && pass "…after asking the firewall's target n3 about its WAN" || fail "target not probed: $(tr '\n' ';' < "${LOG}")"
    [[ "$(grep -c 'wan/brif' "${LOG}")" -eq 1 ]] && pass "…and only for the firewall, not the other guest" || fail "probed $(grep -c 'wan/brif' "${LOG}") times"

    WAN_OF=([n1]="ready nic4" [n3]="noport"); drain n1
    [[ ${rc} -eq 3 ]] && ! grep -q 'node-maintenance enable' "${LOG}" && pass "standby with no wan port: refused (3), nothing moved" || fail "noport: rc=${rc}"
    [[ "${out}" == *"network (the firewall) would move to n3, but its WAN bridge has no port"* && "${out}" == *"the internet will be down"* ]] \
        && pass "…saying the internet will be down" || fail "noport wording: ${out}"

    WAN_OF=([n1]="ready nic4" [n3]="nocarrier enp3s0"); drain n1
    [[ ${rc} -eq 3 && "${out}" == *"no cable with a link on enp3s0"* ]] && pass "no cable on the standby's wan port: refused, naming it" || fail "nocarrier: rc=${rc} ${out}"

    RN_WAN_DOWN_OK=1 drain n1
    grep -q 'node-maintenance enable n1' "${LOG}" && [[ "${out}" == *"the internet may be down"* ]] \
        && pass "RN_WAN_DOWN_OK=1: goes on, saying so" || fail "override: rc=${rc} ${out}"

    WAN_OF=([n1]="noport" [n3]="ready enp3s0"); drain n3
    [[ ${rc} -eq 3 ]] && grep -q '^n1 .*wan/brif' "${LOG}" && pass "back from the standby: the preferred node is asked too" || fail "drain n3: rc=${rc}"

    WAN_OF=([n1]="ready nic4" [n3]="noport"); drain n3
    grep -q 'wan/brif' "${LOG}" && grep -q 'node-maintenance enable n3' "${LOG}" && pass "draining the node without WAN is no question when the target has it" || fail "drain n3 to ready n1: rc=${rc}"
    echo "${PASS} ${FAIL}" > "${WORK}/sub.counts"
)
read -r _p _f < "${WORK}/sub.counts" && PASS=${_p} && FAIL=${_f}

echo "  Results: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
