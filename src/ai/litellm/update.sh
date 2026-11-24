#!/usr/bin/env bash
#
# TAPPaaS Identity VM update
#
# Update VM and applies module specific updates
#
# Usage: ./update.sh <vmname>
# Example: ./update.sh test-nixos
#

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Get imageType to determine post-install steps
VMNAME="$(get_config_value 'vmname' "$1")"
VMID="$(get_config_value 'vmid')"
NODE="$(get_config_value 'node' "$(get_node_hostname 0)")"
ZONE0NAME="$(get_config_value 'zone0' 'mgmt')"
HANODE="$(get_config_value 'HANode' "$(get_default_ha_node "$NODE")")"

# The summary below is for the first install (install_note); an update keeps it
# as detail (DEVELOP.md, "Output").
debug "*** Starting litellm update"
install_note "${BOLD}Post-Install Configuration${CL}"
install_note "  VM: ${VMNAME} (VMID: ${VMID})"

# ── Environment owner + public URL → LiteLLM (#503) ──────────────────────────
#
# Two values the VM cannot work out for itself:
#   * the environment owner, who becomes the LiteLLM proxy_admin (the VM has no
#     access to people data)
#   * the module's public URL, which LiteLLM needs as PROXY_BASE_URL so the SSO
#     redirect_uri points at the real host instead of localhost
#
# Chain: <module>.environment -> environments/<env>.json .ownerOrg
#        -> people org .owner -> user .primaryEmail
debug "Environment owner + public URL"

_VM_HOST="${VMNAME}.${ZONE0NAME}.internal"
_SSH_OPTS="-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes"

_env="$(get_config_value 'environment' '')"
_owner_org="$(get_variant_config "${_env}" 2>/dev/null | jq -r '.ownerOrg // empty' 2>/dev/null || true)"
[[ -z "${_owner_org}" ]] && _owner_org="$(jq -r '.owner // empty' /home/tappaas/config/site.json 2>/dev/null || true)"

_owner_user=""
if [[ -n "${_owner_org}" ]]; then
    _owner_user="$(identity-manager org show "${_owner_org}" 2>/dev/null \
        | awk -F': *' '/^[[:space:]]*owner:/{print $2; exit}' | tr -d '[:space:]')"
fi

_owner_email=""
if [[ -n "${_owner_user}" ]]; then
    _owner_email="$(identity-manager user show "${_owner_user}" 2>/dev/null \
        | awk -F': *' '/^[[:space:]]*primaryEmail:/{print $2; exit}' | tr -d '[:space:]')"
fi

# Public URL: the platform's one derivation of the module's public name (#715).
_proxy_domain="$(module_public_domain "${VMNAME}" "${_env}" \
    "$(read_module_config "${VMNAME}" 2>/dev/null || echo '{}')")"

if [[ -z "${_owner_email}" && -z "${_proxy_domain}" ]]; then
    warn "  Neither an environment owner nor a public URL could be resolved — skipping"
else
    [[ -n "${_owner_email}" ]] && debug "  Owner: ${BL}${_owner_user}${CL} <${_owner_email}>"
    [[ -n "${_proxy_domain}" ]] && debug "  Public URL: ${BL}https://${_proxy_domain}${CL}"

    # These are Type=oneshot with RemainAfterExit, so `start` after boot is a
    # silent no-op: they are restarted, but only when what they read changed.
    _units=""
    if printf 'LITELLM_OWNER_EMAIL=%s\nLITELLM_PUBLIC_URL=%s\n' \
            "${_owner_email}" "${_proxy_domain:+https://${_proxy_domain}}" \
        | ssh ${_SSH_OPTS} "tappaas@${_VM_HOST}" \
            "{ [ -d /etc/secrets ] || sudo install -d -m 700 /etc/secrets; } && \
             sudo install -m600 -o root -g root /dev/stdin /etc/secrets/litellm-owner.env" 2>/dev/null \
        && _units="$(restart_units_on_change "${_VM_HOST}" \
            litellm-integrations.service litellm-register-vllm.service litellm-seed-admin.service)"
    then
        debug "  ${_units//$'\n'/; }"
        if [[ "${_units}" == *RAN* ]]; then
            debug "  ${GN}✓${CL} owner + public URL applied (admin promoted, vLLM model registered)"
        else
            debug "  ${GN}✓${CL} owner, public URL and vLLM registration unchanged — nothing re-run"
        fi
    else
        warn "  Could not apply owner/public URL on ${_VM_HOST} (is the VM up?)"
    fi
fi

install_note "${BOLD}Installation Complete${CL}"
install_note "  VM: ${VMNAME} (VMID: ${VMID})"
install_note "  Node: ${NODE}"
install_note "  Zone: ${ZONE0NAME}"
if [[ -n "${HANODE}" ]]; then
    install_note "  HA Node: ${HANODE}"
fi
