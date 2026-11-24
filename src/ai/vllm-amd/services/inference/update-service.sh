#!/usr/bin/env bash
#
# TAPPaaS vLLM-AMD Inference Service - Update (the converge)
#
# Hands a consuming module everything it needs to reach this vLLM instance, and
# is the same entry point install-service.sh execs (#495).
#
# Before #503 this was a no-op placeholder: the cross-zone pinhole was
# synthesised by rules-manager, but nothing ever told the consumer WHERE vLLM is
# or WHICH model it serves. For LiteLLM that meant an empty model list — the
# dependency was declared, the firewall was open, and the wiring was still a
# manual step through the LiteLLM UI.
#
# Writes /etc/secrets/vllm-inference.env on the consumer:
#   VLLM_BASE_URL   OpenAI-compatible endpoint
#   VLLM_MODEL_ID   the model id vLLM actually serves (read live, not guessed)
#   VLLM_API_KEY    bearer token, or the literal "none" — see below
#
# AUTH (#812): vLLM requires a bearer token. The provider's update.sh keeps it in
# the LXC (/opt/vllm/vllm.env); this reads it from there through the Proxmox
# node, so the key is never stored on the mothership. Before the provider has
# run its update there is no key yet, and VLLM_API_KEY is the literal "none".
#
# Usage: update-service.sh <module-name>
#

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

MODULE="${1:-}"
[[ -n "${MODULE}" ]] || die "Usage: $0 <module-name>"

readonly CONFIG_DIR="/home/tappaas/config"
readonly CONSUMER_JSON="${CONFIG_DIR}/${MODULE}.json"
[[ -f "${CONSUMER_JSON}" ]] || die "Consumer config not found: ${CONSUMER_JSON}"

# Resolve the vllm-amd provider for THIS consumer's environment (#438).
CONSUMER_ENV="$(jq -r '.environment // empty' "${CONSUMER_JSON}" 2>/dev/null || true)"
PROVIDER_MODULE="$(resolve_provider_module vllm-amd "${CONSUMER_ENV}")"
readonly PROVIDER_JSON="${CONFIG_DIR}/${PROVIDER_MODULE}.json"
[[ -f "${PROVIDER_JSON}" ]] || die "vllm-amd config not found: ${PROVIDER_JSON}"

VLLM_VMNAME="$(jq -r '.vmname' "${PROVIDER_JSON}")"
VLLM_ZONE="$(jq -r '.zone0' "${PROVIDER_JSON}")"
VLLM_PORT="$(jq -r '.vllm.port // 8000' "${PROVIDER_JSON}")"
VLLM_VMID="$(jq -r '.vmid' "${PROVIDER_JSON}")"
VLLM_KEY=""
_vllm_node="$(ssh -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
    "root@tappaas1.mgmt.internal" "pvesh get /cluster/resources --type vm --output-format json 2>/dev/null" \
    | jq -r --argjson id "${VLLM_VMID}" '.[] | select(.vmid==$id) | .node' 2>/dev/null || true)"
if [[ -n "${_vllm_node}" ]]; then
    VLLM_KEY="$(ssh -n -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
        "root@${_vllm_node}.mgmt.internal" \
        "pct exec ${VLLM_VMID} -- sed -n 's/^VLLM_API_KEY=//p' /opt/vllm/vllm.env 2>/dev/null" 2>/dev/null \
        | head -1 || true)"
fi
if [[ -z "${VLLM_KEY}" ]]; then
    warn "  vLLM's API key could not be read from LXC ${VLLM_VMID} — consumers get 'none' until vllm-amd is updated"
    VLLM_KEY="none"
fi
VLLM_HOST="${VLLM_VMNAME}.${VLLM_ZONE}.internal"
VLLM_BASE_URL="http://${VLLM_HOST}:${VLLM_PORT}/v1"

CONSUMER_VMNAME="$(jq -r '.vmname' "${CONSUMER_JSON}")"
CONSUMER_ZONE="$(jq -r '.zone0' "${CONSUMER_JSON}")"
CONSUMER_HOST="${CONSUMER_VMNAME}.${CONSUMER_ZONE}.internal"

debug "vllm-amd:inference update-service for ${BL}${MODULE}${CL}"
debug "  provider: ${VLLM_HOST}:${VLLM_PORT}  consumer: ${CONSUMER_HOST}"

# ── Read the served model id LIVE ────────────────────────────────────────────
# vLLM serves whatever model it was started with; the id is not recorded in the
# module JSON, and guessing it produces a model entry that resolves nothing.
AUTH_HDR=()
[[ "${VLLM_KEY}" != "none" ]] && AUTH_HDR=(-H "Authorization: Bearer ${VLLM_KEY}")

MODELS_JSON="$(curl -sS --max-time 20 "${AUTH_HDR[@]}" "${VLLM_BASE_URL}/models" 2>/dev/null || true)"
MODEL_ID="$(jq -r '(.data // [])[0].id // empty' <<<"${MODELS_JSON}" 2>/dev/null || true)"

if [[ -z "${MODEL_ID}" ]]; then
    warn "  vLLM at ${VLLM_BASE_URL} served no model list — is the container up?"
    warn "  Writing endpoint anyway; re-converge once vLLM is serving to pick up the model id."
    MODEL_ID=""
else
    debug "  ${GN}✓${CL} vLLM serves model ${BL}${MODEL_ID}${CL}"
fi

# ── Publish to the consumer ──────────────────────────────────────────────────
CONTENT="$(printf 'VLLM_BASE_URL=%s\nVLLM_MODEL_ID=%s\nVLLM_API_KEY=%s\n' \
    "${VLLM_BASE_URL}" "${MODEL_ID}" "${VLLM_KEY}")"

if printf '%s\n' "${CONTENT}" | ssh -o BatchMode=yes -o ConnectTimeout=15 \
        -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR "tappaas@${CONSUMER_HOST}" \
        "{ [ -d /etc/secrets ] || sudo install -d -m 700 /etc/secrets; } && \
         sudo install -m600 -o root -g root /dev/stdin /etc/secrets/vllm-inference.env"
then
    debug "  ${GN}✓${CL} wrote /etc/secrets/vllm-inference.env on ${CONSUMER_HOST}"
else
    # Warn, don't die: this hook runs during a CONSUMER's reconcile --apply (it
    # depends on vllm-amd:inference), and a die here is fatal to that reconcile —
    # fatal_with_rollback would roll back the consumer's own update for a
    # transient SSH blip to vllm-amd's host, unrelated to the consumer's
    # convergence. The write self-heals on the next reconcile, so degrade
    # gracefully — matching the model-discovery warn-and-continue above. (#512)
    warn "  failed to write /etc/secrets/vllm-inference.env on ${CONSUMER_HOST} (is the VM up?)"
    warn "  skipping consumer re-apply; will self-heal on the next reconcile"
    exit 0
fi

# Let the consumer re-apply immediately when it ships a hook for it (LiteLLM
# registers the model from this file). Absent or failing hook is not fatal here:
# the consumer's own converge runs it too.
# Only when the file (or anything else they read) changed: restart_units_on_change.
_hooks="$(ssh -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
    "tappaas@${CONSUMER_HOST}" \
    "systemctl list-unit-files --no-legend litellm-integrations.service litellm-register-vllm.service" 2>/dev/null \
    | awk '{print $1}' | grep -xE 'litellm-integrations\.service|litellm-register-vllm\.service' || true)"
# shellcheck disable=SC2086  # one unit name per word
[[ -z "${_hooks}" ]] || restart_units_on_change "${CONSUMER_HOST}" ${_hooks} >/dev/null 2>&1 || true

debug "  ${GN}✓${CL} vllm-amd:inference wired for ${MODULE}"
