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

# ── Who is "the site" for the VM's Caddy ──────────────────────────────────────
# From outside the site the VM serves only reads of the paths the proxy opens to
# the internet. caddy.env tells its Caddy which hop to believe (the networks of
# the VM's own zone, where the proxy's interface is) and which callers are the
# site (the route's own access list on the proxy, IPv4 and IPv6). Not published:
# whoever reaches the VM is the site, its firewall decides.
MODNAME="${1:-artifact-keeper}"
trusted="$(vm "ip -j addr show scope global" 2>/dev/null | python3 -c '
import ipaddress, json, sys
nets = []
for i in json.load(sys.stdin):
    # The VM own network only, not the Docker bridges.
    if i.get("ifname", "").startswith(("docker", "br-", "veth")):
        continue
    for a in i.get("addr_info", []):
        # `ip -j` also lists entries without an address (lifetimes only).
        if "local" not in a or "prefixlen" not in a:
            continue
        n = str(ipaddress.ip_interface(a["local"] + "/" + str(a["prefixlen"])).network)
        if n not in nets: nets.append(n)
print(" ".join(nets))' 2>/dev/null || true)"
# The route's catch-all handler on the proxy ("TAPPaaS: <module>") and the
# access list attached to it. Proxy unreadable: caddy.env is left as it is.
site=""
if _caddy="$(caddy-manager list --json --no-ssl-verify 2>/dev/null)" && [[ -n "${_caddy}" ]]; then
    site="$(jq -r --arg d "TAPPaaS: ${MODNAME}" '
        . as $c | [.handlers[]? | select(.description == $d)] as $h
        | if ($h | length) == 0 then "unpublished"
          else ([$c.accessLists[]? | select(.uuid == $h[0].access_list_uuid)][0].client_ips // [] | join(" "))
          end' <<<"${_caddy}" 2>/dev/null || true)"
    case "${site}" in
        unpublished) site="0.0.0.0/0 ::/0" ;;
        # A route open to the internet in full is the operator's choice: the
        # VM does not narrow it (it cannot tell the site from the internet
        # without the route's list). Open only the download paths instead.
        "")          warn "  ${MODNAME} is open to the internet in full (no access list on the proxy): the web UI, sign-in and the API too — open only the download paths (proxyAccess) and leave proxyAllowedZones unset"
                     site="0.0.0.0/0 ::/0" ;;
    esac
else
    warn "  the proxy's routes could not be read: the site's networks on the VM are left as they were"
fi
[[ -n "${trusted}" ]] || warn "  could not read the VM's own networks: the proxy's hop is not trusted, every caller counts as outside the site"
want="$(printf 'AK_TRUSTED_PROXIES=%s\nAK_SITE_NETWORKS=%s\n' "${trusted}" "${site}")"
if [[ -n "${site}" && "$(vm "sudo cat /var/lib/artifact-keeper/caddy.env" 2>/dev/null)" != "${want}" ]]; then
    if printf '%s\n' "${want}" | vm "sudo install -m 0644 /dev/stdin /var/lib/artifact-keeper/caddy.env && sudo systemctl restart caddy"; then
        info "  ${GN}✓${CL} The site's networks set on the VM: ${site}"
    else
        warn "  could not write the site's networks to the VM (caddy.env)"
    fi
fi

# ── Repositories (artifactKeeperRepositories) ─────────────────────────────────
# Created when missing, visibility brought to what is declared, group grants
# added. Nothing is ever deleted. Then: every public repository, so none is
# public by accident.
REPOS="$(get_config_value 'artifactKeeperRepositories' '[]')"
[[ "$(jq -r 'type' <<<"${REPOS}" 2>/dev/null)" == array ]] || { warn "  artifactKeeperRepositories is not a list — ignored"; REPOS='[]'; }
_out="$(vm "sudo bash -s" -- "$(base64 -w0 <<<"${REPOS}")" <<'REMOTE' 2>/dev/null || true
set -uo pipefail
want="$(base64 -d <<<"$1")"
p=$(cat /var/lib/artifact-keeper/secrets/admin)
t=$(curl -sf -H 'content-type: application/json' -d "{\"username\":\"admin\",\"password\":\"$p\"}" http://localhost/api/v1/auth/login | jq -r .access_token)
[ -n "$t" ] && [ "$t" != null ] || { echo "nologin - -"; exit 0; }
api() { curl -s -o /tmp/ak-api.json -w '%{http_code}' -H "Authorization: Bearer $t" -H 'content-type: application/json' "$@"; }
n=$(jq length <<<"$want")
for ((i = 0; i < n; i++)); do
  r=$(jq -c ".[$i]" <<<"$want")
  key=$(jq -r .key <<<"$r"); vis=$(jq -r '.visibility // "private"' <<<"$r")
  code=$(api "http://localhost/api/v1/repositories/$key")
  if [ "$code" = 404 ]; then
    body=$(jq -c --arg v "$vis" '{key, name: (.name // .key), description: (.description // null), format: (.format // "generic"), repo_type: "local", visibility: $v}' <<<"$r")
    code=$(api -X POST -d "$body" http://localhost/api/v1/repositories)
    echo "created $key $code $(jq -r '.message // empty' /tmp/ak-api.json | tr ' ' _)"
    [ "${code#2}" != "$code" ] || continue
    api "http://localhost/api/v1/repositories/$key" >/dev/null
  elif [ "$code" != 200 ]; then
    echo "unreadable $key $code"; continue
  fi
  repo=$(cat /tmp/ak-api.json); rid=$(jq -r .id <<<"$repo")
  if [ "$(jq -r .visibility <<<"$repo")" != "$vis" ]; then
    code=$(api -X PATCH -d "{\"visibility\":\"$vis\"}" "http://localhost/api/v1/repositories/$key")
    echo "visibility $key $code $vis"
  fi
  for kind in read write; do
    acts=$([ $kind = read ] && echo '["read"]' || echo '["read","write"]')
    while IFS= read -r g; do
      [ -n "$g" ] || continue
      api "http://localhost/api/v1/groups?search=$(jq -rn --arg g "$g" '$g|@uri')&per_page=100" >/dev/null
      gid=$(jq -r --arg g "$g" '.items[]? | select(.name == $g) | .id' /tmp/ak-api.json | head -1)
      [ -n "$gid" ] || { echo "nogroup $key ${g// /_}"; continue; }
      api "http://localhost/api/v1/permissions?target_type=repository&target_id=$rid&principal_type=group&principal_id=$gid&per_page=100" >/dev/null
      have=$(jq -c '[.items[]?.actions[]] | unique' /tmp/ak-api.json)
      [ "$(jq -n --argjson h "${have:-[]}" --argjson w "$acts" '$w - $h | length')" = 0 ] && continue
      code=$(api -X POST -d "{\"principal_type\":\"group\",\"principal_id\":\"$gid\",\"target_type\":\"repository\",\"target_id\":\"$rid\",\"actions\":$acts}" http://localhost/api/v1/permissions)
      echo "grant $key $code ${g// /_}:$kind"
    done < <(jq -r --arg k "${kind}Groups" '.[$k] // [] | .[]' <<<"$r")
  done
done
for pg in $(seq 1 20); do
  api "http://localhost/api/v1/repositories?per_page=100&page=$pg" >/dev/null
  [ "$(jq '.items | length' /tmp/ak-api.json 2>/dev/null)" -gt 0 ] 2>/dev/null || break
  jq -r '.items[] | select(.visibility == "public") | "public \(.key) -"' /tmp/ak-api.json
done
rm -f /tmp/ak-api.json
REMOTE
)"
declared_public="$(jq -r '.[] | select(.visibility == "public") | .key' <<<"${REPOS}" 2>/dev/null)"
while read -r _what _key _code _rest; do
    case "${_what}" in
        created)    [[ "${_code}" == 2* ]] && info "  ${GN}✓${CL} Repository ${_key} created" \
                                           || warn "  could not create repository ${_key} (HTTP ${_code}${_rest:+: ${_rest//_/ }})" ;;
        visibility) [[ "${_code}" == 2* ]] && info "  ${GN}✓${CL} Repository ${_key} is ${_rest}" \
                                           || warn "  could not make repository ${_key} ${_rest} (HTTP ${_code})" ;;
        grant)      _g="${_rest%:*}"; _g="${_g//_/ }"
                    [[ "${_code}" == 2* ]] && info "  ${GN}✓${CL} Repository ${_key}: ${_g} may ${_rest##*:}" \
                                           || warn "  could not let ${_g} ${_rest##*:} ${_key} (HTTP ${_code})" ;;
        nogroup)    info "  Repository ${_key}: group ${_code//_/ } appears after one of its members signs in; the grant follows at the next update" ;;
        unreadable) warn "  repository ${_key} cannot be read (HTTP ${_code})" ;;
        nologin)    warn "  the built-in admin could not sign in on the VM: repositories not checked" ;;
        public)     if grep -qxF -- "${_key}" <<<"${declared_public}"; then
                        debug "  public repository ${_key} (declared)"
                    else
                        warn "  repository ${_key} is public, not declared so: anyone in the site's zones reads it without signing in"
                    fi ;;
    esac
done <<<"${_out}"

URL="$(vm "sudo sed -n 's/^AK_EXTERNAL_URL=//p' /run/artifact-keeper/backend.env" 2>/dev/null || true)"
if [[ "$(vm "sudo grep -c '^OIDC_ISSUER=' /run/artifact-keeper/backend.env" 2>/dev/null)" == 1 ]]; then
    install_note "  Open ${URL:-http://${HOST}} — Sign in with Authentik"
else
    install_note "  Open ${URL:-http://${HOST}} — not published, so no Authentik sign-in: the built-in admin (password in /var/lib/artifact-keeper/secrets/admin on the VM)"
fi
