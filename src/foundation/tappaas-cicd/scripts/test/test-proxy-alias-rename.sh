#!/usr/bin/env bash
# shellcheck disable=SC2034  # globals set here are read by the sourced access-list.sh
# test-proxy-alias-rename.sh — a module renamed with its old name as alias, then
# renamed back, keeps no stale redirect (hrossen, 30 Nov 2026). The primary
# takes over the Caddy domain 'old', so the alias domain prune misses it; the
# '<desc>@old' redirect handler must still go. caddy-manager is a stateful stub.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACL="${HERE}/../../../network/services/proxy/access-list.sh"
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL: $1 (got '$2', want '$3')"; fi; }

info() { :; }; debug() { :; }; warn() { echo "WARN: $*" >> "${W}/warn"; }
die() { echo "DIE: $*" >> "${W}/warn"; exit 1; }
BL=""; CL=""; : "${BL}${CL}"
get_config_value() { echo "${2:-}"; }
normalize_module_config() { cat; }
public_a_record() { return 0; }
cert_refid_for_env() { echo "REF"; }

mkdir -p "${W}/bin"
# State: domains.tsv "<name>\t<desc>", handlers.tsv "<desc>\t<domain>\t<target>".
# add-domain/add-handler upsert (domain by name, handler by description), as the
# real caddy-manager does; prune-domains also drops the domain's handlers.
cat > "${W}/bin/caddy-manager" <<'STUB'
#!/usr/bin/env bash
D="${STATE}/domains.tsv"; H="${STATE}/handlers.tsv"; touch "$D" "$H"
[ "${2:-}" = "--help" ] && exit 0
cmd="$1"; shift
desc=""; prefix=""; target=""; keep=()
pos="${1:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --description) desc="$2"; shift 2 ;;
    --description-prefix) prefix="$2"; shift 2 ;;
    --keep) keep+=("$2"); shift 2 ;;
    --redir) target="redir:$2"; shift 2 ;;
    --upstream) target="up:$2"; shift 2 ;;
    *) shift ;;
  esac
done
kept() { local k; for k in "${keep[@]+"${keep[@]}"}"; do [ "$k" = "$1" ] && return 0; done; return 1; }
case "${cmd}" in
  list) cut -f1 "$D" | sed 's/^/  /; s/$/ [x]/' ;;
  add-domain)
    grep -v "^${pos}	" "$D" > "$D.n"; printf '%s\t%s\n' "${pos}" "${desc}" >> "$D.n"; mv "$D.n" "$D" ;;
  add-handler)
    awk -F'\t' -v d="${desc}" '$1 != d' "$H" > "$H.n"; printf '%s\t%s\t%s\n' "${desc}" "${pos}" "${target}" >> "$H.n"; mv "$H.n" "$H" ;;
  prune-domains)
    : > "$D.n"
    while IFS=$'\t' read -r n d; do
      if [ "${d#"${prefix}"}" != "$d" ] && ! kept "$n"; then
        echo "Deleted stale domain: $n"
        awk -F'\t' -v n="$n" '$2 != n' "$H" > "$H.n"; mv "$H.n" "$H"
      else printf '%s\t%s\n' "$n" "$d" >> "$D.n"; fi
    done < "$D"; mv "$D.n" "$D" ;;
  prune-handlers)
    : > "$H.n"
    while IFS=$'\t' read -r d n t; do
      if [ "${d#"${prefix}"}" != "$d" ] && ! kept "$d"; then echo "  Handler '$d' deleted (no longer declared)"
      else printf '%s\t%s\t%s\n' "$d" "$n" "$t" >> "$H.n"; fi
    done < "$H"; mv "$H.n" "$H" ;;
esac
exit 0
STUB
chmod +x "${W}/bin/caddy-manager"
export PATH="${W}/bin:${PATH}" STATE="${W}"
# shellcheck source=../../../network/services/proxy/access-list.sh disable=SC1091
. "${ACL}"
run_caddy() { caddy-manager "$@"; }
proxy_register_dns() { :; }  # inside DNS is test-proxy-inside-dns.sh's

DESC="TAPPaaS: forgejo"; MODULE=forgejo; ENVIRONMENT=hrossen; VCFG='{}'
# converge <primary> <aliases-json> — what install/update-service do for a module:
# the primary domain and handler, then the aliases.
converge() {
    CHANGES_MADE=false
    caddy-manager add-domain "$1" --description "${DESC}"
    caddy-manager add-handler "$1" --upstream forgejo.srv.internal --description "${DESC}"
    JSON="{\"proxyAliases\":$2}"
    proxy_add_aliases "${DESC}" "$1" "tappaas.org" wildcard
}
handler_on() { awk -F'\t' -v n="$1" '$2 == n {print $1 " -> " $3}' "${W}/handlers.tsv" | sort | paste -sd'|' -; }

converge forgejo.tappaas.hrossen.dk '[]'
ck "before: one route, no redirect" "$(handler_on forgejo.tappaas.hrossen.dk)" "TAPPaaS: forgejo -> up:forgejo.srv.internal"

converge forgejo.tappaas.org '["forgejo.tappaas.hrossen.dk"]'
ck "renamed: the old name redirects to the new" "$(handler_on forgejo.tappaas.hrossen.dk)" \
   "TAPPaaS: forgejo@forgejo.tappaas.hrossen.dk -> redir:https://forgejo.tappaas.org"
ck "renamed: the new name is the route" "$(handler_on forgejo.tappaas.org)" "TAPPaaS: forgejo -> up:forgejo.srv.internal"

converge forgejo.tappaas.hrossen.dk '[]'
ck "renamed back: the old name is the route again, no stale redirect" \
   "$(handler_on forgejo.tappaas.hrossen.dk)" "TAPPaaS: forgejo -> up:forgejo.srv.internal"
ck "renamed back: the retired redirect counts as a change" "${CHANGES_MADE}" "true"

converge forgejo.tappaas.hrossen.dk '["www.tappaas.org"]'
converge forgejo.tappaas.hrossen.dk '["www.tappaas.org"]'
ck "a declared alias keeps its redirect" "$(handler_on www.tappaas.org)" \
   "TAPPaaS: forgejo@www.tappaas.org -> redir:https://forgejo.tappaas.hrossen.dk"
ck "a converge with nothing to retire is no change" "${CHANGES_MADE}" "false"
ck "no warnings" "$(cat "${W}/warn" 2>/dev/null)" ""

echo "test-proxy-alias-rename: ${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
