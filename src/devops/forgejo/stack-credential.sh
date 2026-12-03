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
#
# A write part, only where the site says so: when the module field
# stackWriteOrganisations names organisations for this manager
# ({"devops-manager": ["tappaas"]}), `issue` also makes `stack-<manager>-write`,
# no administrator, a member of each named organisation's Owners team, with a
# token of write:organization,write:repository,read:organization,read:repository,read:user, and
# adds it to the credential as `write` (the manager writes only with that).
# Putting it in the Owners teams takes an administrator's token: a throwaway
# administrator is made for it and deleted again, its token with it, whatever
# happens. `revoke` deletes the write account too.
#
# Repositories, where the site says so: the module field stackWriteRepositories
# names repositories for a manager ({"devops-manager": ["tappaas/TAPPaaS"]}).
# The write account becomes an admin collaborator on each, owner of no
# organisation for them. With organisations or repositories its token also
# carries write:repository (branch and tag protections). The write part lists
# both. The account is made again on every issue, so a repository no longer
# listed loses it then; revoke deletes it.
#
# An inventory part, for every manager: the forge's API lists only an
# account's own tokens, so `issue` also makes an ssh key for the manager whose
# line on the VM's stack-inventory user forces one command,
# forgejo-token-inventory (forgejo.nix): every token's account, name, scopes,
# made and last used, never a value or a hash. The private key and the VM's
# host key go into the credential as `inventory`; `revoke` removes the line.
# A VM without the inventory user (an older forgejo) gets no inventory part.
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
waccount="stack-${mgr}-write"
# The organisations the site lets this manager write in; none: no write part.
worgs="$(jq -r --arg m "${mgr}" '(.stackWriteOrganisations // {})[$m] // [] | .[]' "${cfg}" 2>/dev/null || true)"
for o in ${worgs}; do [[ "${o}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$ ]] || { echo "stackWriteOrganisations: ${o} is not an organisation's name" >&2; exit 2; }; done
# The repositories it may administer, <owner>/<repository>; none: no collaborator.
wrepos="$(jq -r --arg m "${mgr}" '(.stackWriteRepositories // {})[$m] // [] | .[]' "${cfg}" 2>/dev/null || true)"
for r in ${wrepos}; do [[ "${r}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,39}/[A-Za-z0-9._-]{1,100}$ ]] || { echo "stackWriteRepositories: ${r} is not <owner>/<repository>" >&2; exit 2; }; done
# The write token's scopes: write:organization for owners, write:repository for either.
wscopes="${worgs:+write:organization,}write:repository,read:organization,read:repository,read:user"
# The throwaway administrator's: what putting the account in teams and on repositories takes.
tscopes="write:organization,read:organization${wrepos:+,write:repository}"
api="${FORGEJO_API:-http://${host}:3000/api/v1}" # FORGEJO_API: tests
# Where the forge is published, as forgejo.nix decides it: none while it has no public name.
public="$(jq -r '(.config["network:proxy"].proxyDomain // .proxyDomain // "") as $d
  | if $d != "" and (.proxyPublished != false) then "https://\($d)" else "" end' "${cfg}")"
on_vm() { ${STACK_CRED_SSH:-ssh} -o BatchMode=yes -o ConnectTimeout=20 "tappaas@${host}" "$@"; }

# The manager's inventory key: its line on stack-inventory replaced, the private
# key and the VM's host key printed as JSON on stdout. Non-zero: no inventory.
inventory_key() {
  local d pub hostkey
  d="$(mktemp -d)"
  ssh-keygen -q -t ed25519 -N '' -C "stack-${mgr}-inventory" -f "${d}/k" >/dev/null 2>&1 || { rm -rf "${d}"; return 1; }
  pub="$(cat "${d}/k.pub")"
  on_vm 'bash -s' <<EOSH >/dev/null || { rm -rf "${d}"; return 1; }
set -euo pipefail
id stack-inventory >/dev/null 2>&1 || { echo "no stack-inventory user on ${host}" >&2; exit 1; }
f=/var/lib/stack-inventory/.ssh/authorized_keys
{ sudo grep -v ' stack-${mgr}-inventory\$' "\$f" 2>/dev/null || true
  echo 'restrict,command="sudo -n /run/current-system/sw/bin/forgejo-token-inventory" ${pub}'; } | sudo tee "\$f.new" >/dev/null
sudo chown stack-inventory:stack-inventory "\$f.new"; sudo chmod 0600 "\$f.new"; sudo mv "\$f.new" "\$f"
EOSH
  hostkey="$(${STACK_CRED_KEYSCAN:-ssh-keyscan} -t ed25519 -T 10 "${host}" 2>/dev/null | grep -v '^#' | head -1)"
  [[ -n "${hostkey}" ]] || { rm -rf "${d}"; return 1; }
  jq -cn --rawfile k "${d}/k" --arg h "${host}" --arg hk "${hostkey}" \
    '{kind: "ssh-user", host: $h, port: 22, user: "stack-inventory", key: $k, hostKey: $hk, contract: "forgejo-token-inventory/1"}'
  rm -rf "${d}"
}

# The write account gone, for certain: an owner of an organisation is deleted
# only with --purge (Forgejo refuses a plain delete of a member of an Owners
# team), and a delete that did not happen is said, never passed over.
delete_write_account() {
  on_vm 'bash -s' <<EOSH
sudo forgejo-admin admin user delete --purge --username ${waccount} >/dev/null 2>&1 || true
if sudo forgejo-admin admin user list | awk 'NR>1 {print \$2}' | grep -qx '${waccount}'; then
  echo "${waccount} could not be deleted on ${host}" >&2; exit 1
fi
EOSH
}

# The write account, an owner of the organisations named, and its token on stdout.
issue_write() {
  local tmp ttoken wtoken
  tmp="tappaas-tmp-$(od -An -N4 -tx4 /dev/urandom | tr -d ' \n')"
  # Made again, so a reissue starts clean: the old one, an owner, deleted for certain first.
  delete_write_account || return 1
  # The account and a throwaway administrator's token.
  ttoken="$(on_vm 'bash -s' <<EOSH | tail -1 | tr -d '[:space:]'
set -euo pipefail
sudo forgejo-admin admin user create --username ${waccount} --email ${waccount}@noreply.invalid --random-password --must-change-password=false >/dev/null
sudo forgejo-admin admin user create --username ${tmp} --email ${tmp}@noreply.invalid --random-password --must-change-password=false --admin >/dev/null
sudo forgejo-admin admin user generate-access-token --username ${tmp} --token-name ${tmp} --scopes ${tscopes} --raw
EOSH
)" || ttoken=""
  local rc=0
  wtoken="$(write_owner "${ttoken}")" || rc=1
  # Whatever happened, the throwaway administrator goes, its token with it.
  on_vm "sudo forgejo-admin admin user delete --username ${tmp} >/dev/null 2>&1 || true" >/dev/null 2>&1 || true
  [[ ${rc} -eq 0 ]] || return 1
  printf '%s\n' "${wtoken}"
}

# With the throwaway administrator's token: the write account in each named
# organisation's Owners team and an admin collaborator on each named
# repository; then its own token, on stdout.
write_owner() {
  local ttoken="$1" o id wtoken
  [[ "${ttoken}" =~ ^[0-9a-f]{40}$ ]] || { echo "could not make ${waccount} on ${host}" >&2; return 1; }
  for o in ${worgs}; do
    id="$(curl -sf --max-time 20 -H "Authorization: token ${ttoken}" "${api}/orgs/${o}/teams?limit=50" | jq -r '[.[] | select(.name == "Owners") | .id][0] // empty')" || id=""
    [[ -n "${id}" ]] || { echo "${o} has no Owners team on ${host}" >&2; return 1; }
    curl -sf --max-time 20 -X PUT -H "Authorization: token ${ttoken}" "${api}/teams/${id}/members/${waccount}" >/dev/null \
      || { echo "could not make ${waccount} an owner of ${o}" >&2; return 1; }
  done
  for r in ${wrepos}; do
    curl -sf --max-time 20 -X PUT -H "Authorization: token ${ttoken}" -H 'Content-Type: application/json' \
      -d '{"permission":"admin"}' "${api}/repos/${r}/collaborators/${waccount}" >/dev/null \
      || { echo "could not make ${waccount} an admin of ${r} (is the repository there?)" >&2; return 1; }
  done
  wtoken="$(on_vm "sudo forgejo-admin admin user generate-access-token --username ${waccount} --token-name ${waccount} --scopes ${wscopes} --raw" | tail -1 | tr -d '[:space:]')" || wtoken=""
  [[ "${wtoken}" =~ ^[0-9a-f]{40}$ ]] || { echo "${host} made no token for ${waccount}" >&2; return 1; }
  printf '%s\n' "${wtoken}"
}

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
    inventory="$(inventory_key)" || { inventory=""; echo "${host}: no token inventory for ${mgr} (no stack-inventory user there yet?)" >&2; }
    wtoken=""
    if [[ -n "${worgs}${wrepos}" ]]; then
      wtoken="$(issue_write)" || { delete_write_account || echo "remove ${waccount} on ${host} by hand: forgejo-admin admin user delete --purge --username ${waccount}" >&2; exit 1; }
    else
      # No organisations or repositories named (any more): no write account left behind.
      delete_write_account || exit 1
    fi
    jq -cn --arg i "${inst}" --arg u "http://${host}:3000" --arg v "token ${token}" --arg a "${account}" \
      --arg s "${scopes}" --arg p "${public}" --arg wv "${wtoken}" --arg wa "${waccount}" --arg ws "${wscopes}" \
      --arg wo "${worgs}" --arg wr "${wrepos}" --arg inv "${inventory}" \
      '{credential: 1, instance: $i, module: "forgejo", kind: "api-key", url: $u,
        header: "Authorization", value: $v, account: $a, tokenName: $a,
        scopes: ($s | split(",")), publicUrl: (if $p == "" then null else $p end), contract: "forgejo-reader/1"}
       + (if $wv == "" then {} else {write: {value: ("token " + $wv), header: "Authorization", account: $wa, tokenName: $wa,
            scopes: ($ws | split(",")), organisations: ($wo | split("\n") | map(select(. != ""))),
            repositories: ($wr | split("\n") | map(select(. != ""))), contract: "forgejo-writer/1"}} end)
       + (if $inv == "" then {} else {inventory: ($inv | fromjson)} end)'
    ;;
  revoke)
    delete_write_account || { echo "could not remove ${waccount} on ${host}" >&2; exit 1; }
    on_vm "f=/var/lib/stack-inventory/.ssh/authorized_keys; [ -f \"\$f\" ] || exit 0; sudo grep -v ' stack-${mgr}-inventory\$' \"\$f\" | sudo tee \"\$f.new\" >/dev/null; sudo chown stack-inventory:stack-inventory \"\$f.new\"; sudo chmod 0600 \"\$f.new\"; sudo mv \"\$f.new\" \"\$f\"" \
      || echo "could not remove ${mgr}'s inventory key on ${host}" >&2
    on_vm "sudo forgejo-admin admin user delete --username ${account} >/dev/null 2>&1 || true" \
      || { echo "could not reach ${host} to remove ${account}" >&2; exit 1; }
    ;;
  *) echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2 ;;
esac
