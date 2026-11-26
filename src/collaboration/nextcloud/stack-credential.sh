#!/usr/bin/env bash
# stack-credential.sh issue|revoke <instance> <manager> — a credential for one
# Stack manager (ADR-054 D5): a dedicated Nextcloud account `stack-<manager>` in
# the `admin` group, and an app password for it, which `issue` prints as JSON
# for the manager's credentials/ on env-control. `revoke` deletes the account,
# and with it every app password it had. Admin-equivalent, dedicated to that
# manager and revocable. module-manager runs it on the mothership; nothing is
# kept here.
#
# The account's login password is random, travels on ssh's stdin, is never on a
# command line and never stored: the app password is the only thing handed on.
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
    # The account (made again if it is there, so a reissue starts clean), in
    # admin, and one app password; occ reads the login password from NC_PASS.
    out="$(printf '%s\n' "${pass}" | on_vm "sudo sh -c '
      read -r NC_PASS; export NC_PASS
      nextcloud-occ user:delete ${account} >/dev/null 2>&1 || true
      nextcloud-occ user:add --password-from-env --display-name \"TAPPaaS ${mgr}\" ${account} >/dev/null &&
      nextcloud-occ group:adduser admin ${account} >/dev/null &&
      nextcloud-occ user:auth-tokens:add --password-from-env --name tappaas-${mgr} ${account}
    '")" || { echo "could not make ${account} on ${host}" >&2; exit 1; }
    token="$(awk '/app password:/ {getline; print; exit}' <<<"${out}" | tr -d '[:space:]')"
    [[ -n "${token}" ]] || { echo "${host} printed no app password for ${account}" >&2; exit 1; }
    basic="$(printf '%s:%s' "${account}" "${token}" | base64 | tr -d '\n')"
    jq -cn --arg i "${inst}" --arg u "http://${host}" --arg v "Basic ${basic}" --arg a "${account}" \
      '{credential: 1, instance: $i, module: "nextcloud", kind: "api-key", url: $u,
        header: "Authorization", value: $v, account: $a, contract: "nextcloud-admin/1"}'
    ;;
  revoke)
    on_vm "sudo nextcloud-occ user:delete ${account} >/dev/null 2>&1 || true" \
      || { echo "could not reach ${host} to remove ${account}" >&2; exit 1; }
    ;;
  *) echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2 ;;
esac
