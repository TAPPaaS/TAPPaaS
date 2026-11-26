#!/usr/bin/env bash
# stack-credential.sh issue|revoke <instance> <manager> — a credential for one
# Stack manager (ADR-054 D5): a dedicated Nextcloud account `stack-<manager>` in
# the `admin` group, whose login `issue` prints as JSON for the manager's
# credentials/ on env-control. `revoke` deletes the account. Admin-equivalent,
# dedicated to that manager and revocable. module-manager runs it on the
# mothership; nothing is kept here.
#
# The login password, not an app password: Nextcloud asks for a password
# confirmation before an administrator's change (groups, team folders, quotas),
# and a request with an app password can never confirm one; a request with the
# account's own password is one. The password is random, travels on ssh's
# stdin to the VM, is never on a command line, and is handed on only to the
# manager's credentials/ file.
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
account="stack-${mgr}"
on_vm() { ssh -o BatchMode=yes -o ConnectTimeout=20 "tappaas@${host}" "$@"; }

case "${verb}" in
  issue)
    pass="$(head -c 32 /dev/urandom | base64 | tr -d '/+=\n' | head -c 40)"
    # The account, made again if it is there so a reissue starts clean, in
    # admin; occ reads the login password from NC_PASS.
    printf '%s\n' "${pass}" | on_vm "sudo sh -c '
      read -r NC_PASS; export NC_PASS
      nextcloud-occ user:delete ${account} >/dev/null 2>&1 || true
      nextcloud-occ user:add --password-from-env --display-name \"TAPPaaS ${mgr}\" ${account} >/dev/null &&
      nextcloud-occ group:adduser admin ${account} >/dev/null
    '" || { echo "could not make ${account} on ${host}" >&2; exit 1; }
    basic="$(printf '%s:%s' "${account}" "${pass}" | base64 | tr -d '\n')"
    # How a person's Nextcloud id follows from their Authentik user name: user_oidc
    # uses the provider "authentik" and its uniqueUid (fixed when the provider was
    # made: 0, the user name itself; 1, sha256 of "<provider id>_0_<user name>").
    oidc="null"
    pid="$(on_vm "sudo nextcloud-occ user_oidc:provider --output=json" 2>/dev/null \
      | jq -r '.[]? | select(.identifier == "authentik") | .id' 2>/dev/null || true)"
    if [[ "${pid}" =~ ^[0-9]+$ ]]; then
      uu="$(on_vm "sudo nextcloud-occ config:app:get user_oidc provider-${pid}-uniqueUid" 2>/dev/null | tr -d '[:space:]' || true)"
      oidc="$(jq -cn --argjson p "${pid}" --arg u "${uu:-1}" '{provider: $p, uniqueUid: ($u == "1")}')"
    fi
    jq -cn --arg i "${inst}" --arg u "http://${host}" --arg v "Basic ${basic}" --arg a "${account}" --argjson o "${oidc}" \
      '{credential: 1, instance: $i, module: "nextcloud", kind: "api-key", url: $u,
        header: "Authorization", value: $v, account: $a, contract: "nextcloud-admin/1", oidc: $o}'
    ;;
  revoke)
    on_vm "sudo nextcloud-occ user:delete ${account} >/dev/null 2>&1 || true" \
      || { echo "could not reach ${host} to remove ${account}" >&2; exit 1; }
    ;;
  *) echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2 ;;
esac
