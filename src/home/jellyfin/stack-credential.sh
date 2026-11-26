#!/usr/bin/env bash
# stack-credential.sh issue|revoke <instance> <manager> — a credential for one
# Stack manager (ADR-054 D5): a Jellyfin API key named `stack:<manager>`, which
# `issue` prints as JSON for the manager's credentials/ on env-control, and
# `revoke` deletes. Jellyfin cannot scope a key: it is admin-equivalent, but
# dedicated to that manager and revocable. module-manager runs it on the
# mothership; nothing is kept here.
#
# The key is made through Jellyfin's own API (/Auth/Keys) with the module's
# TAPPaaS key, read from the VM for this call only.
set -euo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" >/dev/null 2>&1 || true

verb="${1:-}" inst="${2:-}" mgr="${3:-}"
[[ -n "${verb}" && -n "${inst}" && -n "${mgr}" ]] || { echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2; }
[[ "${mgr}" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || { echo "${mgr}: not a manager's name" >&2; exit 2; }
cfg="${CONFIG_DIR:-/home/tappaas/config}/${inst}.json"
[[ -f "${cfg}" ]] || { echo "no config for ${inst}" >&2; exit 1; }
vm="$(jq -r '.vmname // empty' "${cfg}")"; vm="${vm:-${inst}}"
zone="$(jq -r '.zone0 // "srv"' "${cfg}")"
host="${vm}.${zone}.internal"
api="http://${host}:8096"
app="stack:${mgr}"

admin="$(ssh -o BatchMode=yes -o ConnectTimeout=20 "tappaas@${host}" "sudo cat /var/lib/jellyfin-tappaas/api-key" 2>/dev/null)" \
  || { echo "could not read ${host}'s TAPPaaS key" >&2; exit 1; }
[[ -n "${admin}" ]] || { echo "${host} has no TAPPaaS key yet (jellyfin's policy service makes it)" >&2; exit 1; }
j() { curl -sf --max-time 20 -H "Authorization: MediaBrowser Token=\"${admin}\"" "$@"; }
keys() { j "${api}/Auth/Keys" | jq -c --arg a "${app}" '[.Items[]? | select(.AppName == $a) | .AccessToken]'; }

case "${verb}" in
  issue)
    # A reissue starts clean: the manager's old keys go first.
    for k in $(keys | jq -r '.[]'); do j -X DELETE "${api}/Auth/Keys/${k}" >/dev/null || true; done
    j -X POST "${api}/Auth/Keys?app=$(jq -rn --arg a "${app}" '$a|@uri')" >/dev/null \
      || { echo "${host} refused to make a key for ${mgr}" >&2; exit 1; }
    key="$(keys | jq -r '.[0] // empty')"
    [[ -n "${key}" ]] || { echo "${host} made no key named ${app}" >&2; exit 1; }
    jq -cn --arg i "${inst}" --arg u "${api}" --arg v "MediaBrowser Token=\"${key}\"" \
      '{credential: 1, instance: $i, module: "jellyfin", kind: "api-key", url: $u,
        header: "Authorization", value: $v, contract: "jellyfin-admin/1"}'
    ;;
  revoke)
    for k in $(keys | jq -r '.[]'); do j -X DELETE "${api}/Auth/Keys/${k}" >/dev/null || true; done
    ;;
  *) echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2 ;;
esac
