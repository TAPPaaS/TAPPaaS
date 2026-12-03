#!/usr/bin/env bash
# stack-credential.sh issue|revoke <instance> <manager> — a credential for one
# Stack manager (ADR-054 D5): a Woodpecker user `stack-<manager>` of its own,
# with a token. `issue` prints it as JSON for the manager's credentials/ on
# env-control; `revoke` deletes the user and with it the token. module-manager
# runs it on the mothership; nothing is kept here.
#
# What it gives: the user is a Woodpecker administrator, because only an
# administrator can list every repository switched on, their secrets (by name,
# never a value) and crons, and the server's own secrets. Woodpecker has no
# read-only administrator: the manager only reads with it (contract
# woodpecker-reader/1), but the token could change what an administrator can.
#
# Woodpecker makes users only when someone signs in through the forge, and has
# no command line for users or tokens. So the user is a row put in Woodpecker's
# database on the VM (sqlite3), with a random hash, and its token is minted
# here: a JWT signed with that hash, as Woodpecker signs a user's personal
# token, with python3 (the mothership has no node or openssl). The hash
# travels on ssh's and python3's stdin, never on a command line; issue checks
# that Woodpecker takes the token before printing it, and removes the user if
# not. The token's format is Woodpecker's (2 and 3: claim user-id); a
# Woodpecker that changes it refuses the token, and issue says so.
#
# A write part, only where the site says so: when the module field
# stackWriteManagers names this manager (["devops-manager"]), `issue` also
# makes a second administrator `stack-<manager>-write` with a token of its own
# and hands it over as the credential's `write` part (contract
# woodpecker-writer/1, purpose write), which module-manager puts in its own
# file <instance>-write.json: the manager writes (repositories' secrets, crons)
# only with that one, and its reads stay with the reader. A manager not named
# (any more) has no write user left; `revoke` removes both users.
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
login="stack-${mgr}"
wlogin="stack-${mgr}-write"
# Whether the site lets this manager write: it is named in stackWriteManagers.
write="$(jq -r --arg m "${mgr}" 'if ((.stackWriteManagers // []) | index($m)) != null then "yes" else "" end' "${cfg}" 2>/dev/null || true)"
url="${WOODPECKER_URL:-http://${host}:8000}" # WOODPECKER_URL: tests
db="${WOODPECKER_DB:-/var/lib/private/woodpecker-server/woodpecker.sqlite}"
on_vm() { ${STACK_CRED_SSH:-ssh} -o BatchMode=yes -o ConnectTimeout=20 "tappaas@${host}" "$@"; }

# SQL on stdin against Woodpecker's database, as root, the database's owner
# kept on any file sqlite makes beside it (the server runs as its own user).
remote_sql() {
  cat <<EOSH
set -euo pipefail
db='${db}'
# the database is in /var/lib/private (root only): every look at it is sudo
sudo test -f "\$db" || { echo "no Woodpecker database at \$db on ${host}" >&2; exit 1; }
command -v sqlite3 >/dev/null || { echo "no sqlite3 on ${host}" >&2; exit 1; }
sudo sqlite3 -batch -bail "\$db" <<'EOSQL'
.timeout 10000
$1
EOSQL
for f in "\$db-wal" "\$db-shm" "\$db-journal"; do sudo test -e "\$f" && sudo chown "\$(sudo stat -c %u:%g "\$db")" "\$f"; done
exit 0
EOSH
}

# Remove the users named (logins, each 'quoted'), with their tokens.
remove_users() {
  remote_sql "DELETE FROM users WHERE login IN ($1);" | on_vm 'bash -s'
}

# A Woodpecker user token: HS256 over the claims, keyed with the user's hash.
# The hash goes on python3's stdin (printf is a builtin): on no command line.
mint() {
  printf '%s\n%s\n%s\n' "$1" "$2" "$3" | python3 -c '
import base64, hashlib, hmac, json, sys
key, uid, login = sys.stdin.read().split("\n")[:3]
b = lambda x: base64.urlsafe_b64encode(json.dumps(x, separators=(",", ":")).encode()).rstrip(b"=").decode()
h = b({"alg": "HS256", "typ": "JWT"}) + "." + b({"type": "user", "user-id": uid, "text": login})
sig = base64.urlsafe_b64encode(hmac.new(key.encode(), h.encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
sys.stdout.write(h + "." + sig)'
}

# make_user <login>: the user made again, an administrator with a new random
# hash (so its old token no longer works), and its token checked with
# Woodpecker; the token on stdout. Non-zero: no user left behind.
make_user() {
  local u="$1" hash id token seen
  hash="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
  [[ "${hash}" =~ ^[0-9a-f]{64}$ ]] || { echo "no random hash" >&2; return 1; }
  # Its forge token never expires here (expiry 2100): Woodpecker does not try to refresh one it never had.
  id="$(remote_sql "BEGIN IMMEDIATE;
DELETE FROM users WHERE login = '${u}';
INSERT INTO users (forge_id, forge_remote_id, login, access_token, refresh_token, expiry, email, avatar, admin, hash, org_id)
  VALUES (COALESCE((SELECT MIN(forge_id) FROM users WHERE forge_id > 0), 1), 'tappaas-${u}', '${u}', '', '', 4102444800, '${u}@noreply.invalid', '', 1, '${hash}', 0);
COMMIT;
SELECT id FROM users WHERE login = '${u}';" | on_vm 'bash -s' | tail -1 | tr -d '[:space:]')" || id=""
  [[ "${id}" =~ ^[0-9]+$ ]] || { echo "could not make ${u} in Woodpecker on ${host}" >&2; return 1; }
  token="$(mint "${hash}" "${id}" "${u}")"; hash=""
  seen="$(curl -sf --max-time 20 -H "Authorization: Bearer ${token}" "${url}/api/user" | jq -r '"\(.login) \(.admin)"' 2>/dev/null)" || seen=""
  if [[ "${seen}" != "${u} true" ]]; then
    remove_users "'${u}'" >/dev/null 2>&1 || true
    echo "Woodpecker on ${host} did not take ${u}'s token${seen:+ (it saw ${seen})}: its token format may have changed; no credential issued" >&2
    return 1
  fi
  printf '%s\n' "${token}"
}

case "${verb}" in
  issue)
    command -v python3 >/dev/null || { echo "python3 is needed to make the token" >&2; exit 1; }
    # Made again, so a reissue starts clean: a new hash, and the old token no longer works.
    token="$(make_user "${login}")" || exit 1
    wtoken=""
    if [[ -n "${write}" ]]; then
      wtoken="$(make_user "${wlogin}")" || { remove_users "'${login}'" >/dev/null 2>&1 || true; exit 1; }
    else
      # Not named (any more): no write user left behind.
      remove_users "'${wlogin}'" >/dev/null || { echo "could not remove ${wlogin} in Woodpecker on ${host}" >&2; exit 1; }
    fi
    jq -cn --arg i "${inst}" --arg u "http://${host}:8000" --arg v "Bearer ${token}" --arg a "${login}" \
      --arg wv "${wtoken}" --arg wa "${wlogin}" \
      '{credential: 1, instance: $i, module: "woodpecker", kind: "api-key", url: $u,
        header: "Authorization", value: $v, account: $a, contract: "woodpecker-reader/1"}
       + (if $wv == "" then {} else {parts: {write: {credential: 1, instance: $i, module: "woodpecker", purpose: "write",
            kind: "api-key", url: $u, header: "Authorization", value: ("Bearer " + $wv), account: $wa, tokenName: $wa,
            contract: "woodpecker-writer/1"}}} end)'
    ;;
  revoke)
    remove_users "'${login}', '${wlogin}'" >/dev/null || { echo "could not remove ${login} and ${wlogin} in Woodpecker on ${host}" >&2; exit 1; }
    ;;
  *) echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2 ;;
esac
