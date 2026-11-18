#!/usr/bin/env bash
# TAPPaaS Module: artifact-keeper — Update
#
# The NixOS configuration is built and applied by templates:nixos (update-os.sh)
# before this runs: it brings the containers to the pinned images and assembles
# the backend's environment (sign-in). This waits for Artifact Keeper to answer,
# makes the Authentik users in artifactKeeperAdmins administrators once they
# have signed in, and says where it is.
#
# Sourced by install.sh. Usage: ./update.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

VMNAME="$(get_config_value 'vmname' "${1:-artifact-keeper}")"
ZONE0NAME="$(get_config_value 'zone0' 'srv')"
HOST="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 -o BatchMode=yes)
vm() { ssh "${SSH_OPTS[@]}" "tappaas@${HOST}" "$@"; }

debug "  artifact-keeper: waiting for the backend on ${HOST}"
# A first start pulls two images and runs the database migrations.
for _i in $(seq 1 120); do
    [[ "$(vm "curl -sf --max-time 5 http://localhost/health | jq -r .status" 2>/dev/null)" == "healthy" ]] && break
    [[ ${_i} -eq 120 ]] && { warn "  Artifact Keeper is not healthy after 10 minutes — journalctl -u docker-artifact-keeper-backend on the VM"; exit 0; }
    sleep 5
done
info "  ${GN}✓${CL} Artifact Keeper answers on ${HOST}"

# Administrators: Authentik users become administrators once they exist, i.e.
# after their first sign-in. The built-in admin (break-glass) does the change.
mapfile -t ADMINS < <(get_config_value 'artifactKeeperAdmins' '[]' | jq -r '.[]?' 2>/dev/null)
if [[ ${#ADMINS[@]} -gt 0 ]]; then
    _out="$(vm "sudo bash -s" -- "${ADMINS[@]}" <<'REMOTE' 2>/dev/null || true
set -euo pipefail
p=$(cat /var/lib/artifact-keeper/secrets/admin)
t=$(curl -sf -H 'content-type: application/json' -d "{\"username\":\"admin\",\"password\":\"$p\"}" http://localhost/api/v1/auth/login | jq -r .access_token)
users=$(curl -sf -H "Authorization: Bearer $t" "http://localhost/api/v1/users?per_page=500")
for u in "$@"; do
  row=$(jq -c --arg u "$u" '.items[] | select(.username == $u)' <<<"$users")
  if [ -z "$row" ]; then echo "waiting $u"; continue; fi
  [ "$(jq -r .is_admin <<<"$row")" = true ] && { echo "already $u"; continue; }
  id=$(jq -r .id <<<"$row")
  code=$(curl -s -o /dev/null -w '%{http_code}' -X PATCH -H "Authorization: Bearer $t" -H 'content-type: application/json' \
         -d '{"is_admin":true}' "http://localhost/api/v1/users/$id")
  echo "set $u $code"
done
REMOTE
)"
    while read -r _what _who _code; do
        case "${_what}" in
            set)     [[ "${_code}" == 2* ]] && info "  ${GN}✓${CL} ${_who} is an Artifact Keeper administrator" \
                                            || warn "  could not make ${_who} an administrator (HTTP ${_code})" ;;
            waiting) info "  ${_who} becomes an administrator at the next update after their first sign-in" ;;
        esac
    done <<<"${_out}"
fi

URL="$(vm "sudo sed -n 's/^AK_EXTERNAL_URL=//p' /run/artifact-keeper/backend.env" 2>/dev/null || true)"
if [[ "$(vm "sudo grep -c '^OIDC_ISSUER=' /run/artifact-keeper/backend.env" 2>/dev/null)" == 1 ]]; then
    install_note "  Open ${URL:-http://${HOST}} — Sign in with Authentik"
else
    install_note "  Open ${URL:-http://${HOST}} — not published, so no Authentik sign-in: the built-in admin (password in /var/lib/artifact-keeper/secrets/admin on the VM)"
fi
