#!/usr/bin/env bash
# stack-credential.sh issue|revoke <instance> <manager> — a credential for one
# Stack manager (ADR-054 D5): a dedicated Home Assistant administrator
# `stack-<manager>` and a long-lived access token of its own, which `issue`
# prints as JSON for the manager's credentials/ on env-control; `revoke` deletes
# the user, and with it its tokens. Admin-equivalent (Home Assistant has only
# administrators and users), dedicated and revocable. module-manager runs it on
# the mothership; nothing is kept here.
#
# As the module's own config service does: Home Assistant's address from the
# node's QEMU agent, the owner's token from the appliance's secret store (qm
# guest exec, no SSH into HAOS), the changes over its WebSocket API. The new
# user signs in once (the login flow) to mint its own token: an owner cannot
# mint a token for someone else.
set -euo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" >/dev/null 2>&1 || true
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

verb="${1:-}" inst="${2:-}" mgr="${3:-}"
[[ -n "${verb}" && -n "${inst}" && -n "${mgr}" ]] || { echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2; }
[[ "${mgr}" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || { echo "${mgr}: not a manager's name" >&2; exit 2; }
cfg="${CONFIG_DIR:-/home/tappaas/config}/${inst}.json"
[[ -f "${cfg}" ]] || { echo "no config for ${inst}" >&2; exit 1; }
vmid="$(jq -r '.vmid // empty' "${cfg}")"
node="$(jq -r '.node // empty' "${cfg}")"
[[ -n "${vmid}" && -n "${node}" ]] || { echo "${inst} names no vmid or node" >&2; exit 1; }
nodefq="${node}.mgmt.internal"
account="stack-${mgr}"

ha_ip="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "root@${nodefq}" "qm agent ${vmid} network-get-interfaces" 2>/dev/null \
  | jq -r '[.[]?."ip-addresses"[]? | select(."ip-address-type" == "ipv4") | ."ip-address" | select(startswith("127.") or startswith("172.") | not)][0] // empty')"
[[ -n "${ha_ip}" ]] || { echo "cannot find Home Assistant's address (VM ${vmid} on ${node})" >&2; exit 1; }
owner="$(ssh -o BatchMode=yes -o LogLevel=ERROR "root@${nodefq}" \
  "qm guest exec ${vmid} -- bash -c $(printf '%q' "grep '^HA_TOKEN=' /mnt/data/tappaas/hass.env | cut -d= -f2-")" 2>/dev/null \
  | jq -r '."out-data" // empty' | tr -d '\r\n')"
[[ -n "${owner}" ]] || { echo "no owner token in ${inst}'s secret store" >&2; exit 1; }
ws() { HA_TOKEN="${owner}" bash "${HERE}/lib/ha-ws.sh" "${ha_ip}" "$1"; }
user_id() { ws '{"type":"config/auth/list"}' | jq -r --arg n "${account}" '[.[]? | select(.name == $n) | .id][0] // empty'; }

case "${verb}" in
  issue)
    # A reissue starts clean.
    old="$(user_id)"; [[ -z "${old}" ]] || ws "{\"type\":\"config/auth/delete\",\"user_id\":\"${old}\"}" >/dev/null
    uid="$(ws "{\"type\":\"config/auth/create\",\"name\":\"${account}\",\"group_ids\":[\"system-admin\"],\"local_only\":false}" | jq -r '.user.id // empty')"
    [[ -n "${uid}" ]] || { echo "Home Assistant made no user ${account}" >&2; exit 1; }
    pass="$(head -c 32 /dev/urandom | base64 | tr -d '/+=\n' | head -c 40)"
    ws "$(jq -cn --arg u "${uid}" --arg n "${account}" --arg p "${pass}" '{type: "config/auth_provider/homeassistant/create", user_id: $u, username: $n, password: $p}')" >/dev/null \
      || { echo "Home Assistant gave ${account} no password" >&2; exit 1; }
    # Its own sign-in: the login flow, then the code for an access token.
    base="http://${ha_ip}:8123"; client="${base}/"
    flow="$(curl -sf --max-time 20 -X POST "${base}/auth/login_flow" -H 'Content-Type: application/json' \
      -d "$(jq -cn --arg c "${client}" '{client_id: $c, handler: ["homeassistant", null], redirect_uri: ($c + "?auth_callback=1")}')" | jq -r '.flow_id // empty')"
    code="$(curl -sf --max-time 20 -X POST "${base}/auth/login_flow/${flow}" -H 'Content-Type: application/json' \
      -d "$(jq -cn --arg c "${client}" --arg n "${account}" --arg p "${pass}" '{client_id: $c, username: $n, password: $p}')" | jq -r '.result // empty')"
    access="$(curl -sf --max-time 20 -X POST "${base}/auth/token" -d grant_type=authorization_code -d "code=${code}" -d "client_id=${client}" | jq -r '.access_token // empty')"
    [[ -n "${access}" ]] || { echo "${account} could not sign in to Home Assistant" >&2; exit 1; }
    llat="$(HA_ACCESS_TOKEN="${access}" bash "${HERE}/lib/ha-llat.sh" "${ha_ip}" "tappaas-${mgr}" 3650)"
    [[ -n "${llat}" ]] || { echo "Home Assistant minted no token for ${account}" >&2; exit 1; }
    jq -cn --arg i "${inst}" --arg u "${base}" --arg v "Bearer ${llat}" --arg a "${account}" \
      '{credential: 1, instance: $i, module: "hass", kind: "api-key", url: $u,
        header: "Authorization", value: $v, account: $a, contract: "hass-admin/1"}'
    ;;
  revoke)
    old="$(user_id)"; [[ -z "${old}" ]] || ws "{\"type\":\"config/auth/delete\",\"user_id\":\"${old}\"}" >/dev/null \
      || { echo "could not remove ${account} from Home Assistant" >&2; exit 1; }
    ;;
  *) echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2 ;;
esac
