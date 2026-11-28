#!/usr/bin/env bash
# stack-credential.sh issue|revoke <instance> <manager> — a credential for one
# Stack manager (ADR-054 D5): a dedicated Forgejo account `stack-<manager>`
# with a token that can only read. `issue` prints it as JSON for the manager's
# credentials/ on env-control; `revoke` deletes the account and with it the
# token. module-manager runs it on the mothership; nothing is kept here.
#
# What it gives: the account is a site administrator, because only an
# administrator can list every account and organisation and read the branch
# protections, push mirrors and webhooks of every repository. Its token carries
# read scopes only (read:admin, read:organization, read:repository,
# read:user), so nothing can be changed with it; read:admin also shows what
# else an administrator reads (accounts' e-mail addresses, the forge's
# cron tasks). The account's password is random and never kept: it signs in
# with the token alone.
#
# Made with Forgejo's own command line on the VM (forgejo-admin); the token is
# made there and comes back on ssh's stdout, on no command line.
set -euo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" >/dev/null 2>&1 || true

verb="${1:-}" inst="${2:-}" mgr="${3:-}"
[[ -n "${verb}" && -n "${inst}" && -n "${mgr}" ]] || { echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2; }
[[ "${mgr}" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || { echo "${mgr}: not a manager's name" >&2; exit 2; }
cfg="${CONFIG_DIR:-/home/tappaas/config}/${inst}.json"
[[ -f "${cfg}" ]] || { echo "no config for ${inst}" >&2; exit 1; }
vm="$(jq -r '.vmname // empty' "${cfg}")"; vm="${vm:-${inst}}"
zone="$(jq -r '.zone0 // "srvWork"' "${cfg}")"
host="${vm}.${zone}.internal"
account="stack-${mgr}"
scopes="read:admin,read:organization,read:repository,read:user"
# Where the forge is published, as forgejo.nix decides it: none while it has no public name.
public="$(jq -r '(.config["network:proxy"].proxyDomain // .proxyDomain // "") as $d
  | if $d != "" and (.proxyPublished != false) then "https://\($d)" else "" end' "${cfg}")"
on_vm() { ssh -o BatchMode=yes -o ConnectTimeout=20 "tappaas@${host}" "$@"; }

case "${verb}" in
  issue)
    # The account, made again if it is there so a reissue starts clean (its
    # old token goes with it); its random password is thrown away.
    token="$(on_vm "sudo sh -c '
      forgejo-admin admin user delete --username ${account} >/dev/null 2>&1 || true
      forgejo-admin admin user create --username ${account} --email ${account}@noreply.invalid \
        --random-password --must-change-password=false --admin >/dev/null &&
      forgejo-admin admin user generate-access-token --username ${account} --token-name ${account} \
        --scopes ${scopes} --raw
    '" | tail -1 | tr -d '[:space:]')" || { echo "could not make ${account} on ${host}" >&2; exit 1; }
    [[ "${token}" =~ ^[0-9a-f]{40}$ ]] || { echo "${host} made no token for ${account}" >&2; exit 1; }
    jq -cn --arg i "${inst}" --arg u "http://${host}:3000" --arg v "token ${token}" --arg a "${account}" \
      --arg s "${scopes}" --arg p "${public}" \
      '{credential: 1, instance: $i, module: "forgejo", kind: "api-key", url: $u,
        header: "Authorization", value: $v, account: $a, tokenName: $a,
        scopes: ($s | split(",")), publicUrl: (if $p == "" then null else $p end), contract: "forgejo-reader/1"}'
    ;;
  revoke)
    on_vm "sudo forgejo-admin admin user delete --username ${account} >/dev/null 2>&1 || true" \
      || { echo "could not reach ${host} to remove ${account}" >&2; exit 1; }
    ;;
  *) echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2 ;;
esac
