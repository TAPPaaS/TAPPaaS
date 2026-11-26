#!/usr/bin/env bash
# stack-credential.sh issue|revoke <instance> <manager> — a credential for one
# Stack manager (ADR-054 D5): an Immich API key named `stack:<manager>`, owned
# by the install's administrator, with only the permissions a household manager
# uses (people and their quota, albums and their sharing, shared links,
# partners, libraries). `issue` prints it as JSON for the manager's
# credentials/ on env-control; `revoke` deletes it. module-manager runs it on the
# mothership; nothing is kept here.
#
# Immich makes keys only for a signed-in user, so the key is written as Immich
# writes it: a row in api_key holding sha256 of the secret, through the VM's
# peer-authenticated Postgres. The SQL travels on ssh's stdin: the secret is on
# no command line.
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
name="stack:${mgr}"
psql_vm() { ssh -o BatchMode=yes -o ConnectTimeout=20 "tappaas@${host}" "sudo -u postgres psql -d immich -v ON_ERROR_STOP=1 -tA"; }

PERMS="'user.read','adminUser.read','adminUser.update','album.read','album.share','albumUser.create','albumUser.update','albumUser.delete','partner.read','partner.create','partner.delete','sharedLink.read','sharedLink.create','sharedLink.delete','library.read','server.about'"

case "${verb}" in
  issue)
    secret="$(head -c 32 /dev/urandom | base64 | tr -d '/+=\n')"
    out="$(psql_vm <<SQL
DELETE FROM api_key WHERE name = '${name}';
INSERT INTO api_key (name, key, "userId", permissions)
  SELECT '${name}', sha256(convert_to('${secret}', 'UTF8')), id, ARRAY[${PERMS}]::character varying[]
  FROM "user" WHERE "isAdmin" AND "deletedAt" IS NULL ORDER BY "createdAt" LIMIT 1
  RETURNING 'made';
SQL
)" || { echo "could not write ${name} into ${host}'s database" >&2; exit 1; }
    [[ "${out}" == *made* ]] || { echo "${host} has no administrator to own ${name}" >&2; exit 1; }
    jq -cn --arg i "${inst}" --arg u "http://${host}:2283" --arg v "${secret}" \
      '{credential: 1, instance: $i, module: "immich", kind: "api-key", url: $u,
        header: "x-api-key", value: $v, contract: "immich-admin/1"}'
    ;;
  revoke)
    psql_vm <<<"DELETE FROM api_key WHERE name = '${name}';" >/dev/null \
      || { echo "could not reach ${host} to remove ${name}" >&2; exit 1; }
    ;;
  *) echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2 ;;
esac
