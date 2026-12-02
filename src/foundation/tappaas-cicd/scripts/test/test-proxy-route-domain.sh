#!/usr/bin/env bash
# test-proxy-route-domain.sh — a proxyRoutes entry with a `domain` is published
# on that full name instead of <name>.<environment domain>: its Caddy domain and
# handler, its path rules, its own inside record (from its own public one), its
# public record, its own certificate when the name is outside the environment's
# wildcard, and its removal. A plain entry is unchanged beside it.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACL="${HERE}/../../../network/services/proxy/access-list.sh"
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL: $1 (got '$2', want '$3')"; fi; }

info() { :; }; debug() { :; }; warn() { echo "WARN: $*" >> "${W}/warn"; }; error() { echo "ERR: $*" >> "${W}/err"; }
die() { echo "DIE: $*" >> "${W}/err"; exit 1; }
BL=""; CL=""; YW=""; GN=""; : "${BL}${CL}${YW}${GN}"
normalize_module_config() { cat; }
get_config_value() { echo "${2:-}"; }
mkdir -p "${W}/bin"
cat > "${W}/bin/caddy-manager" <<'STUB'
#!/usr/bin/env bash
[ "${2:-}" = "--help" ] && { echo "usage --message --path"; exit 0; }
echo "$*" >> "${STUBLOG}"
exit 0
STUB
cat > "${W}/bin/ca-manager" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == *--help* ]] && exit 0
echo "$*" >> "${STUBLOG}.ca"
exit 0
STUB
chmod +x "${W}/bin/caddy-manager" "${W}/bin/ca-manager"; export PATH="${W}/bin:${PATH}" STUBLOG="${W}/calls"
# shellcheck source=../../../network/services/proxy/access-list.sh disable=SC1091
. "${ACL}"
run_caddy() { caddy-manager "$@"; }
proxy_prune_domains() { echo "prune $*" >> "${W}/calls"; }
# The DMZ gateway for any published name; a name listed in ${W}/unpublished has none.
proxy_split_horizon_target() { grep -qxF "$1" "${W}/unpublished" 2>/dev/null && return 3; printf '10.6.0.1'; }
unbound_set_inside_name() { echo "inside $1 $2" >> "${W}/dns"; }
unbound_prune_host_override() { echo "prune-inside $1.$2" >> "${W}/dns"; }
public_a_record_everywhere() { return 0; }

echo '{"mgmt":{"ip":"10.0.0.0/24"}}' > "${W}/zones.json"
MODULE=subs; ZONES_FILE="${W}/zones.json"; PROXY_PORT=8080
ACL_ARGS=(); CADDY_DOMAIN_ARGS=()
JSON='{"proxyRoutes":[
  {"name":"admin","port":9090},
  {"name":"licence","domain":"Licence.Example.net","port":8081,"proxyAllowedZones":["none"],
   "proxyAccess":[{"paths":["/api/licence/v1/*"],"zones":["internet"],"identityGate":false,"description":"signed calls"}]}]}'
( proxy_add_routes "TAPPaaS: subs" env.example.org subs.srv.internal per-service ) || echo "add_routes failed" >> "${W}/err"

ck "the plain route keeps <name>.<domain>" "$(grep -c '^add-domain admin.env.example.org --description TAPPaaS: subs#admin' "${W}/calls")" "1"
ck "a route with a domain is published on that name (lower case)" "$(grep -c '^add-domain licence.example.net --description TAPPaaS: subs#licence' "${W}/calls")" "1"
ck "…its handler goes to the module on the route's port" "$(grep '^add-handler licence.example.net --upstream subs.srv.internal --port 8081 ' "${W}/calls" | grep -vc -- '--path')" "1"
ck "…no name is made from its label" "$(grep -c 'licence.env.example.org' "${W}/calls" "${W}/dns" 2>/dev/null | awk -F: '{s+=$NF} END {print s+0}')" "0"
ck "…its path rule is on its own name" "$(grep -c 'licence.example.net' <<<"$(grep -i 'api/licence/v1' "${W}/calls")")" "1"
ck "…the sweep keeps both names" "$(grep '^prune --description-prefix TAPPaaS: subs#' "${W}/calls" | grep -o -- '--keep [^ ]*' | tr '\n' ' ')" "--keep admin.env.example.org --keep licence.example.net "
ck "inside DNS: each name gets its record" "$(sort "${W}/dns" | tr '\n' ';')" "inside admin.env.example.org 10.6.0.1;inside licence.example.net 10.6.0.1;"
ck "no errors" "$(cat "${W}/err" 2>/dev/null)" ""

# Under the environment's wildcard, a name outside it gets its own certificate.
: > "${W}/calls"; rm -f "${W}/dns" "${W}/warn"
CADDY_DOMAIN_ARGS=(--custom-certificate wc-refid)
( proxy_add_routes "TAPPaaS: subs" env.example.org subs.srv.internal wildcard ) || echo "add_routes failed" >> "${W}/err"
ck "wildcard: a name inside the domain binds the environment's certificate" "$(grep -c '^add-domain admin.env.example.org .*--custom-certificate wc-refid' "${W}/calls")" "1"
ck "…a name outside it does not" "$(grep '^add-domain licence.example.net ' "${W}/calls" | grep -c -- '--custom-certificate')" "0"
CADDY_DOMAIN_ARGS=()

# A name with no public record: no inside record, and a warning that says why.
: > "${W}/calls"; rm -f "${W}/dns" "${W}/warn"; echo licence.example.net > "${W}/unpublished"
( proxy_add_routes "TAPPaaS: subs" env.example.org subs.srv.internal per-service ) || echo "add_routes failed" >> "${W}/err"
ck "unpublished own name: its stale inside record goes" "$(grep -c '^prune-inside licence.example.net' "${W}/dns")" "1"
ck "…and the operator is told" "$(grep -c 'licence.example.net has no public DNS record' "${W}/warn" 2>/dev/null)" "1"
rm -f "${W}/unpublished"

# A malformed domain stops the install before anything is written.
: > "${W}/calls"; rm -f "${W}/err"
JSON='{"proxyRoutes":[{"name":"bad","domain":"not a name","port":7000}]}'
( proxy_add_routes "TAPPaaS: subs" env.example.org subs.srv.internal per-service ) 2>/dev/null
ck "a malformed domain stops the install" "$(grep -c "DIE: Invalid proxyRoutes domain 'not a name'" "${W}/err" 2>/dev/null)" "1"
ck "…before any domain is written" "$(grep -c '^add-domain' "${W}/calls")" "0"

# The public records name the route's own domain.
rm -f "${W}/calls.ca"
JSON='{"proxyRoutes":[{"name":"admin","port":9090},{"name":"licence","domain":"licence.example.net","port":8081}]}'
proxy_public_records subs subs.env.example.org env.example.org per-service
ck "public records: the primary, the plain route and the route's own name" "$(cat "${W}/calls.ca")" "record converge --owner subs subs.env.example.org admin.env.example.org licence.example.net"

# Unpublish removes the route's own inside record, not one made from its label.
rm -f "${W}/dns"; : > "${W}/calls"
proxy_unpublish subs subs.env.example.org env.example.org "${JSON}" 2>/dev/null
ck "unpublish prunes each route's inside record by its name" \
   "$(grep -E '^prune-inside (admin|licence)' "${W}/dns" | sort | tr '\n' ';')" "prune-inside admin.env.example.org;prune-inside licence.example.net;"

echo "test-proxy-route-domain: ${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
