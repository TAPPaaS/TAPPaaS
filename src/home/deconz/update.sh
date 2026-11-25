#!/usr/bin/env bash
#
# TAPPaaS deCONZ module — update / post-install
#
# Updates the VM and applies module-specific steps (ConBee II USB passthrough).
#
# Usage: ./update.sh <vmname>
#

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

VMNAME="$(get_config_value 'vmname' "${1:-}")"
VMID="$(get_config_value 'vmid')"
NODE="$(get_config_value 'node' "$(get_node_hostname 0)")"
ZONE0NAME="$(get_config_value 'zone0' 'srvHome')"

# ── FOUNDATION-CANDIDATE: usb-passthrough → cluster:vm / Create-TAPPaaS-VM.sh ──
# Module-local ConBee II USB attach (option 1). The engine has no usb field for
# cluster:vm yet, so the module attaches the stick itself — engine UNTOUCHED,
# mirroring the hass 0.2.0 module-local qm pattern (CONFIG-disk).
# PROMOTE to foundation when a 2nd USB module appears: add a `usb` field to the
# cluster:vm schema (module-fields.json) + emit this qm-set inside
# Create-TAPPaaS-VM.sh, then delete this block. Find all candidates:
#   grep -rn FOUNDATION-CANDIDATE
# Idempotent (set only when usb0 is not already the stick). Single ConBee -> vendor:product stable.
CONBEE_USB="1cf1:0030"   # dresden elektronik ConBee II — verify: lsusb / qm config <id>
# DECONZ_SKIP_USB=1 -> phase-0 smoke deploy: bring up the VM + service WITHOUT
# grabbing the ConBee (which is still on the live VM 200 / ZHA). Production
# Zigbee stays untouched; deCONZ runs with no coordinator until the cutover.
# The module runs on the controller VM, which has no qm: the stick is attached
# through the node the VM runs on — found in the cluster's view, which answers
# from any node, the configured one asked first.
SSH_OPTS=(-n -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR)
vm_node() {
  local n row
  # shellcheck disable=SC2046  # one name per word
  for n in "${NODE}" $(get_all_node_hostnames 2>/dev/null); do
    row="$(ssh "${SSH_OPTS[@]}" "root@${n}.mgmt.internal" "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
      | jq -r --argjson id "${VMID}" '.[] | select(.vmid == $id and .type == "qemu") | .node' 2>/dev/null)" || row=""
    [[ -n "${row}" ]] && { echo "${row}"; return 0; }
  done
  return 1
}
# shellcheck disable=SC2029  # VMID expands client-side, intentionally
if [[ "${DECONZ_SKIP_USB:-0}" == "1" ]]; then
  warn "DECONZ_SKIP_USB=1 — skipping ConBee USB attach (smoke/no-coordinator deploy). Production Zigbee untouched."
elif ! USB_NODE="$(vm_node)"; then
  warn "  deCONZ: VM ${VMID} was not found on the cluster — the ConBee II is not attached"
elif ! USB_CFG="$(ssh "${SSH_OPTS[@]}" "root@${USB_NODE}.mgmt.internal" "qm config ${VMID}" 2>/dev/null)"; then
  warn "  deCONZ: could not read VM ${VMID}'s config on ${USB_NODE} — the ConBee II is not checked"
elif grep -q "^usb0:.*${CONBEE_USB}" <<< "${USB_CFG}"; then
  debug "  ${GN}✓${CL} deCONZ: ConBee II (${CONBEE_USB}) attached to VM ${VMID} as usb0"
else
  debug "  Attaching ConBee II (${CONBEE_USB}) to VM ${VMID} on ${USB_NODE} as usb0…"
  if ssh "${SSH_OPTS[@]}" "root@${USB_NODE}.mgmt.internal" "qm set ${VMID} -usb0 host=${CONBEE_USB}" >/dev/null 2>&1; then
    # The device binds on the VM's next start (or at once, where USB hotplug
    # takes it); deCONZ (services.deconz.device) then finds it at /dev/serial/by-id.
    info "  ${GN}✓${CL} deCONZ: ConBee II (${CONBEE_USB}) attached to VM ${VMID} as usb0 — it binds at the VM's next start if deCONZ does not see it now"
  else
    warn "  deCONZ: could not attach the ConBee II (${CONBEE_USB}) to VM ${VMID} on ${USB_NODE} — set it by hand there: qm set ${VMID} -usb0 host=${CONBEE_USB}"
  fi
fi
# ──────────────────────────────────────────────────────────────────────────────

debug "  ${VMNAME} (VMID ${VMID}) on ${NODE}, zone ${ZONE0NAME}"
install_note "  Pair devices + create scenes in Phoscon: http://${VMNAME}.${ZONE0NAME}.internal:8080"
install_note "  HA: add the deCONZ integration -> host ${VMNAME}.${ZONE0NAME}.internal, port 8080 (ws 8443)."
