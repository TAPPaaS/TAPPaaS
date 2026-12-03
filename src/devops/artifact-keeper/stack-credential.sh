#!/usr/bin/env bash
# stack-credential.sh issue|revoke <instance> <manager> — a credential for one
# Stack manager (ADR-054 D5): an Artifact Keeper service account
# `svc-stack-<manager>`, an administrator, with one token `stack-<manager>`.
# `issue` prints it as JSON for the manager's credentials/ on env-control;
# `revoke` deletes the account and with it every token it holds.
# module-manager runs it on the mothership; nothing is kept here.
#
# What it gives: an administrator, because Artifact Keeper (1.12) lets only an
# administrator make service accounts, their tokens and grants, and has no
# narrower role for that. A token is an administrator's only when its account
# is one AND it carries the `admin` scope; the token has that scope and no
# repository limit (a limited one would pass its limit on to every token it
# makes). It expires after 90 days; a reissue before then makes a new one.
#
# Why a service account and not the module's own admin: the token is the
# account's, so the built-in admin's tokens are never touched, the store's
# audit names the manager, and revoking deletes the account and its tokens
# without the admin losing anything. The account is promoted with
# PATCH /api/v1/users/<id> {is_admin: true}, as an administrator promotes a
# person.
#
# Made on the VM with the module's built-in admin
# (/var/lib/artifact-keeper/secrets/admin), signed in ONCE per run: Artifact
# Keeper locks an account after a burst of sign-ins. The password goes on no
# command line (printf into jq's stdin), the sign-in's and the token's values
# only into a 0600 header file curl reads (-H @file), and the new token comes
# back on ssh's stdout only.
#
# Issue replaces, new before old: an account already there is kept, a new
# token is made and checked (it lists the service accounts, an administrator's
# call), and only then are the account's other tokens revoked. A token the
# store refuses is revoked again and the old ones stay. So the module says
# stackCredential.replaces, and a reissue does not revoke first.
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
name="stack-${mgr}"
account="svc-${name}"
days=90
base="${AK_LOCAL_URL:-http://localhost}" # the API as seen on the VM; AK_LOCAL_URL: tests
secret="${AK_ADMIN_SECRET:-/var/lib/artifact-keeper/secrets/admin}" # tests
on_vm() { ${STACK_CRED_SSH:-ssh} -o BatchMode=yes -o ConnectTimeout=20 "tappaas@${host}" "$@"; }

# The script run on the VM as root: sign in once, then the verb's calls.
# api <method> <path> [<body>] prints the body and, last line, the HTTP code.
remote() {
  cat <<EOSH
set -euo pipefail
B='${base}'
hf="\$(mktemp)"; trap 'rm -f "\$hf"' EXIT
test -r '${secret}' || { echo "no admin secret at ${secret} on ${host}" >&2; exit 1; }
t="\$(printf '%s' "\$(cat '${secret}')" | jq -Rsc '{username: "admin", password: .}' \\
  | curl -s --max-time 20 -H 'content-type: application/json' --data-binary @- "\$B/api/v1/auth/login" | jq -r '.access_token // empty')"
[ -n "\$t" ] || { echo "Artifact Keeper on ${host} refused the admin's sign-in (locked for a while after many sign-ins?)" >&2; exit 1; }
printf 'Authorization: Bearer %s\n' "\$t" > "\$hf"; t=""
api() {
  if [ -n "\${3:-}" ]; then
    printf '%s' "\$3" | curl -s --max-time 20 -w '\n%{http_code}' -X "\$1" -H @"\$hf" -H 'content-type: application/json' --data-binary @- "\$B\$2"
  else
    curl -s --max-time 20 -w '\n%{http_code}' -X "\$1" -H @"\$hf" "\$B\$2"
  fi
}
ok() { [ "\$(printf '%s\n' "\$1" | tail -1 | cut -c1)" = 2 ]; }
body() { printf '%s\n' "\$1" | sed '\$d'; }
r="\$(api GET /api/v1/service-accounts)"; ok "\$r" || { echo "could not list the service accounts on ${host}" >&2; exit 1; }
id="\$(body "\$r" | jq -r --arg a '${account}' '[(if type == "array" then . else .items end)[] | select(.username == \$a) | .id][0] // empty')"
$1
EOSH
}

case "${verb}" in
  issue)
    out="$(remote "
if [ -z \"\$id\" ]; then
  r=\"\$(api POST /api/v1/service-accounts '{\"name\":\"${name}\",\"description\":\"TAPPaaS: the Stack manager ${mgr}, issued by the site (stack-credential.sh)\"}')\"
  ok \"\$r\" || { echo \"could not make the service account ${account} on ${host}\" >&2; exit 1; }
  id=\"\$(body \"\$r\" | jq -r '.id // empty')\"
fi
[ -n \"\$id\" ] || { echo \"${host} made ${account} and did not say its id\" >&2; exit 1; }
ok \"\$(api PATCH \"/api/v1/users/\$id\" '{\"is_admin\":true}')\" || { echo \"could not make ${account} an administrator on ${host}\" >&2; exit 1; }
r=\"\$(api POST \"/api/v1/service-accounts/\$id/tokens\" '{\"name\":\"${name}\",\"scopes\":[\"admin\"],\"expires_in_days\":${days},\"description\":\"TAPPaaS Stack manager ${mgr}\"}')\"
ok \"\$r\" || { echo \"${host} made no token for ${account}\" >&2; exit 1; }
new=\"\$(body \"\$r\")\"; r=\"\"
nid=\"\$(printf '%s' \"\$new\" | jq -r '.id // empty')\"
# The new token, checked with an administrator's call, before any old one goes.
nf=\"\$(mktemp)\"; trap 'rm -f \"\$hf\" \"\$nf\"' EXIT
printf '%s' \"\$new\" | jq -r '\"Authorization: Bearer \" + (.token // \"\")' > \"\$nf\"
c=\"\$(curl -s -o /dev/null --max-time 20 -w '%{http_code}' -H @\"\$nf\" \"\$B/api/v1/service-accounts\")\"
if [ \"\$c\" != 200 ]; then
  [ -n \"\$nid\" ] && api DELETE \"/api/v1/service-accounts/\$id/tokens/\$nid\" >/dev/null || true
  echo \"Artifact Keeper on ${host} did not take ${account}'s new token as an administrator's (HTTP \$c): no credential issued, the old one kept\" >&2; exit 1
fi
r=\"\$(api GET \"/api/v1/service-accounts/\$id/tokens\")\"
for o in \$(body \"\$r\" | jq -r --arg n \"\$nid\" '(if type == \"array\" then . else .items end)[] | select(.id != \$n) | .id'); do
  ok \"\$(api DELETE \"/api/v1/service-accounts/\$id/tokens/\$o\")\" || echo \"could not revoke ${account}'s old token \$o on ${host}\" >&2
done
printf '%s' \"\$new\" | jq -c '{id, token, expires_at}'
" | on_vm 'sudo bash -s' | tail -1)" || out=""
    token="$(jq -r '.token // empty' <<<"${out}" 2>/dev/null)" || token=""
    expires="$(jq -r '.expires_at // empty' <<<"${out}" 2>/dev/null)" || expires=""
    out=""
    [[ -n "${token}" ]] || { echo "could not issue ${account}'s token on ${host}" >&2; exit 1; }
    jq -cn --arg i "${inst}" --arg u "http://${host}" --arg v "Bearer ${token}" --arg a "${account}" \
      --arg n "${name}" --arg e "${expires}" \
      '{credential: 1, instance: $i, module: "artifact-keeper", kind: "api-key", url: $u,
        header: "Authorization", value: $v, account: $a, tokenName: $n, scopes: ["admin"],
        expiresAt: (if $e == "" then null else $e end), contract: "artifact-keeper-admin/1"}'
    ;;
  revoke)
    remote "
[ -n \"\$id\" ] || exit 0
ok \"\$(api DELETE \"/api/v1/service-accounts/\$id\")\" || { echo \"could not delete ${account} on ${host}\" >&2; exit 1; }
" | on_vm 'sudo bash -s' >/dev/null || { echo "could not remove ${account} on ${host}" >&2; exit 1; }
    ;;
  *) echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2 ;;
esac
