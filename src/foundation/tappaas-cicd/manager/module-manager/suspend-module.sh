#!/usr/bin/env bash
#
# TAPPaaS module suspend / resume (#428)
#
# Suspend pauses a module and keeps everything else: its guest is stopped, its
# config, backups, DNS and published route stay. The config records
# `"suspended": true`, which takes the module out of the nightly update and makes
# the health check report it as suspended rather than down. The nightly update
# still patches it (#890): after every other module it is resumed, updated and
# suspended again, when it fits on its node. --no-update keeps it out of that
# too (`"suspendedNoUpdate": true`), for a module stopped because it is broken.
# Resume starts it again and clears both marks.
#
# Stopping is done the way that stays stopped:
#   - an HA guest through the CRM (ha-vm-lib), which then keeps it stopped —
#     a failover or a node reboot does not bring it back;
#   - any other guest with `onboot` cleared, so a node reboot does not start it.
# Resume reverses both (onboot 1, as TAPPaaS creates every guest). A guest that
# already runs (started by hand) is not started again; the marks are cleared.
# Both apply the alert rules and the controller's route probes again: a
# suspended guest is in neither, so it raises no HostSilent and is not probed.
#
# Usage: suspend-module.sh <module> [--resume | --no-update]
#
# Exit: 0 done (or already so), 1 refused or failed.

set -euo pipefail

# shellcheck source=../../lib/common-install-routines.sh disable=SC1091
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
if [[ -r /home/tappaas/bin/ha-vm-lib.sh ]]; then
    # shellcheck source=../../lib/ha-vm-lib.sh disable=SC1091
    . /home/tappaas/bin/ha-vm-lib.sh
else
    _SELF="$(readlink -f "${BASH_SOURCE[0]}")"
    # shellcheck source=../../lib/ha-vm-lib.sh disable=SC1091
    . "$(dirname "${_SELF}")/../../lib/ha-vm-lib.sh"
fi

MODULE=""
RESUME=0
NO_UPDATE=0
for a in "$@"; do
    case "${a}" in
        --resume) RESUME=1 ;;
        --no-update) NO_UPDATE=1 ;;
        -h|--help) echo "Usage: $0 <module> [--resume | --no-update]"; exit 0 ;;
        -*) die "unknown option '${a}'" ;;
        *) MODULE="${a}" ;;
    esac
done
[[ -n "${MODULE}" ]] || die "Usage: $0 <module> [--resume | --no-update]"
[[ "${RESUME}" == 1 && "${NO_UPDATE}" == 1 ]] && die "--no-update is a suspend option, not a resume one"

CFG="${CONFIG_DIR:-/home/tappaas/config}/${MODULE}.json"
[[ -f "${CFG}" ]] || die "module '${MODULE}' is not installed (no ${CFG})"
JSON="$(normalize_module_config < "${CFG}")"
field() { jq -r --arg f "$1" '.[$f] // empty | tostring' <<< "${JSON}"; }

case "$(field kind)" in
    machine) die "'${MODULE}' is a machine: TAPPaaS does not switch machines on and off" ;;
esac
case "$(field status | tr '[:upper:]' '[:lower:]')" in
    archived|external) die "'${MODULE}' is $(field status): it has no lifecycle to pause" ;;
esac
VMID="$(field vmid)"
[[ -n "${VMID}" ]] || die "'${MODULE}' has no vmid — nothing to suspend"
TYPE=vm
jq -e '(.dependsOn // []) | index("cluster:lxc") != null' <<< "${JSON}" >/dev/null && TYPE=lxc
CLI=qm; [[ "${TYPE}" == lxc ]] && CLI=pct
SUSPENDED="$(field suspended)"

# Where the guest is now (it may have failed over).
NODE=""
for n in $(get_all_node_hostnames); do
    NODE="$(ssh -n -o BatchMode=yes -o ConnectTimeout=5 "root@${n}.mgmt.internal" \
        "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
        | jq -r --argjson v "${VMID}" '.[] | select(.vmid == $v) | .node' 2>/dev/null || true)"
    [[ -n "${NODE}" ]] && break
done
[[ -n "${NODE}" ]] || die "guest ${VMID} of '${MODULE}' is not on the cluster"
FQDN="${NODE}.mgmt.internal"
RID="$(havm_resource_id "${TYPE}" "${VMID}")"
HA=0; havm_is_ha_managed "${FQDN}" "${RID}" && HA=1

# What watches the guest follows the mark: a suspended guest leaves the alert
# rules' host lists (a stopped guest is silent by design) and the controller's
# probes of its published routes; a resumed one rejoins them. Both are applied
# again here. Best effort: the suspend or resume itself is done, and the next
# update of logging or the controller applies them anyway.
refresh_watchers() {
    local cfgdir="${CONFIG_DIR:-/home/tappaas/config}" ar src mt
    [[ -f "${cfgdir}/logging.json" ]] || return 0
    ar="${TAPPAAS_ALERT_RULES:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../scripts/tappaas-alert-rules.py}"
    src="$(jq -r '(.moduleSource // .location // "") | if type == "string" then (sub("/+$"; "") | split("/") | last) // "" else "" end' "${CFG}" 2>/dev/null)"
    if [[ -f "${ar}" ]] && ! python3 -I "${ar}" apply "${src:-${MODULE}}" --config-dir "${cfgdir}" >/dev/null 2>&1; then
        warn "  the alert rules were not applied again — they follow at the next update of logging (or: tappaas-alert-rules.py apply ${src:-${MODULE}})"
    fi
    mt="${TAPPAAS_METRICS_TARGET:-${TAPPAAS_BIN:-/home/tappaas/bin}/tappaas-metrics-target.sh}"
    if [[ -x "${mt}" && -f "${cfgdir}/tappaas-cicd.json" ]] && ! "${mt}" guest tappaas-cicd apply >/dev/null 2>&1; then
        warn "  the controller's route probes were not applied again — they follow at its next update (or: tappaas-metrics-target.sh guest tappaas-cicd apply)"
    fi
    return 0
}

if [[ "${RESUME}" == "0" ]]; then
    info "${BOLD}Suspending ${MODULE}${CL} (${TYPE} ${VMID} on ${NODE})"
    [[ "${SUSPENDED}" == "true" ]] && info "  already marked suspended — making sure the guest is stopped"
    if [[ "${HA}" == "0" ]]; then
        ssh -n "root@${FQDN}" "${CLI} set ${VMID} --onboot 0" >/dev/null \
            || die "could not clear onboot on ${VMID} — not suspending (a node reboot would start it)"
    fi
    havm_stop "${FQDN}" "${VMID}" "${TYPE}" "${STOP_TIMEOUT:-180}" \
        || die "${VMID} did not stop — '${MODULE}' is not suspended"
    if [[ "${NO_UPDATE}" == 1 ]]; then _mark='.suspended = true | .suspendedNoUpdate = true'; else _mark='.suspended = true | del(.suspendedNoUpdate)'; fi
    jq_module_write "${MODULE}" "${_mark}" || die "stopped, but could not mark '${MODULE}' suspended in its config"
    refresh_watchers
    info "  ${GN}✓${CL} ${MODULE} suspended: stopped$([[ "${HA}" == 1 ]] && echo ", held stopped by HA" || echo ", onboot off"); config, backups and its route are kept"
    [[ "${NO_UPDATE}" == 1 ]] && info "  kept out of the nightly update's patch pass (--no-update)"
    info "  Resume with: module-manager resume ${MODULE}"
else
    info "${BOLD}Resuming ${MODULE}${CL} (${TYPE} ${VMID} on ${NODE})"
    if [[ "${HA}" == "0" ]]; then
        ssh -n "root@${FQDN}" "${CLI} set ${VMID} --onboot 1" >/dev/null || warn "  could not set onboot on ${VMID} — set it by hand"
    fi
    havm_start "${FQDN}" "${VMID}" "${TYPE}" "${START_TIMEOUT:-180}" \
        || die "${VMID} did not start — '${MODULE}' stays marked suspended"
    jq_module_write "${MODULE}" 'del(.suspended) | del(.suspendedNoUpdate)' || die "started, but could not clear the suspended mark of '${MODULE}'"
    refresh_watchers
    info "  ${GN}✓${CL} ${MODULE} resumed"
fi
