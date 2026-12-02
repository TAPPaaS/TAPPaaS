#!/usr/bin/env bash
#
# TAPPaaS Firewall Proxy Service - Test
#
# Verifies that a module's Caddy reverse proxy is configured and working.
# Called by test-module.sh for any module that depends on network:proxy.
#
# Tests:
#   1. Caddy domain entry exists for the module
#   2. Caddy handler entry exists, on the declared proxyPort AND scheme
#   3. HTTPS endpoint responds (curl from tappaas-cicd)
#   2c/2d. the route's access list, and each proxyAccess path handle's
#   6. the published name has its own inside DNS record (no wildcard)
#   Deep mode:
#   4. TLS certificate is valid and not expired
#   5. Upstream is reachable from the firewall
#
# Checks 1 and 2 are the DRIFT check: `module-manager reconcile` reports this
# service's state from this script's exit code alone (the manifest is entirely
# apply:"reconcile", so the generic differ compares nothing). They therefore fail
# hard whenever a vhost is expected and absent — see VHOST_EXPECTED below for
# what "expected" means, and #580 for the false green that came of gating them on
# whether public TLS happened to be configured.
#
# Usage: test-service.sh <module-name>
#
# Env:
#   TAPPAAS_TEST_DEEP=1        run the deep checks (4, 5)
#   TAPPAAS_TEST_CADDY_LIST    file with a recorded `caddy-manager list` output
#                              to use instead of querying the firewall (#580
#                              regression fixtures; unset in production)
#   TAPPAAS_TEST_HTTPS_CODE    stands in for Check 3's HTTP status (#555 fixtures)
#   TAPPAAS_TEST_ACME_STATUS   file with a recorded `acme-manager status` output
#                              (#555 fixtures; empty file = the store is silent)
#
# Exit codes:
#   0  All checks passed (or firewallType=NONE / no domain for the env → skip)
#   1  One or more checks failed
#   2  Fatal error
#

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

MODULE="${1:-}"
if [[ -z "${MODULE}" ]]; then
    echo "Usage: $0 <module-name>"
    exit 2
fi

readonly CONFIG_DIR="/home/tappaas/config"
readonly MODULE_JSON="${CONFIG_DIR}/${MODULE}.json"
readonly SYSTEM_CONFIG="${CONFIG_DIR}/configuration.json"
# ADR-007 P8: deployed config is network.json (fresh) or firewall.json (legacy, not
# yet migrated). Resolve network first, fall back to firewall. The OPNsense HOST
# (FIREWALL_FQDN) is intentionally unchanged — the host rename is deferred.
if [[ -f "${CONFIG_DIR}/network.json" ]]; then
    readonly FIREWALL_JSON="${CONFIG_DIR}/network.json"
else
    readonly FIREWALL_JSON="${CONFIG_DIR}/firewall.json"
fi

if [[ ! -f "${MODULE_JSON}" ]]; then
    error "Module config not found: ${MODULE_JSON}"
    exit 2
fi

# Check firewallType — if NONE, skip all tests
FIREWALL_TYPE="opnsense"
if [[ -f "${FIREWALL_JSON}" ]]; then
    FIREWALL_TYPE=$(jq -r '.firewallType // "opnsense"' "${FIREWALL_JSON}")
fi

DEEP="${TAPPAAS_TEST_DEEP:-0}"
PASS=0
FAIL=0

pass() { info "    ${GN}✓${CL} $1"; PASS=$((PASS + 1)); }
fail() { error "    ✗ $1"; FAIL=$((FAIL + 1)); }

# Resolve proxy domain and upstream
VMNAME=$(get_config_value 'vmname' '')
if [[ -z "${VMNAME}" ]]; then
    VMNAME="${MODULE}"
fi

ZONE="${TAPPAAS_ZONE0_OVERRIDE:-$(get_config_value 'zone0' 'mgmt')}"  # override: issue #196
_ENV=$(get_config_value 'environment' '' 2>/dev/null || echo '')
TAPPAAS_DOMAIN=$(jq -r '.domain // empty' <<<"$(get_variant_config "${_ENV}" 2>/dev/null || echo '{}')")
# Legacy fallback: configuration.json is retired (ADR-007) and absent on a fresh
# install; guard with -f + `|| true` so a missing file cannot abort under set -e.
if [[ -z "${TAPPAAS_DOMAIN}" && -f "${SYSTEM_CONFIG}" ]]; then
    TAPPAAS_DOMAIN=$(jq -r '.tappaas.domain // empty' "${SYSTEM_CONFIG}" 2>/dev/null) || TAPPAAS_DOMAIN=""
fi

# The one derivation, shared with install-service (#715): update, test and
# delete must name exactly what install published, or they act on another route.
PROXY_DOMAIN="$(module_public_domain "${VMNAME}" "${_ENV:-}" "${JSON}")"

PROXY_PORT=$(get_config_value 'proxyPort' '80')
UPSTREAM="${VMNAME}.${ZONE}.internal"

# Caddy runs on the OPNsense firewall and listens on *:443 (all interfaces).
# tappaas-cicd sits on the internal mgmt zone (10.0.0.0/24); the module's public
# domain resolves to the firewall's WAN IP, but OPNsense does not NAT-hairpin by
# default, so connecting to the WAN IP from inside times out (#138). Pin HTTPS
# checks to the firewall's internal address (with --resolve, preserving SNI so
# Caddy serves the correct vhost) instead of relying on public DNS.
FIREWALL_FQDN="firewall.mgmt.internal"
FIREWALL_IP=$(getent hosts "${FIREWALL_FQDN}" 2>/dev/null | awk '{print $1}' | head -1)
if [[ -z "${FIREWALL_IP}" ]]; then
    FIREWALL_IP=$(dig +short A "${FIREWALL_FQDN}" 2>/dev/null | head -1)
fi

# Is this service exposed to the internet, or internal-only? proxyAllowedZones
# containing "internet" means public. An internal-only service may legitimately
# have no working public TLS cert yet (e.g. the DNS-01 provider credentials are
# not configured), so a failing HTTPS check is a warning for it — not a hard
# failure that should block the install.
PROXY_PUBLIC=0
if read_module_config "${MODULE}" | jq -e '(.proxyAllowedZones // []) | index("internet")' >/dev/null 2>&1; then
    PROXY_PUBLIC=1
fi

# The refid the proxy binds (dns01 mode), resolved by the SAME cascade proxy
# install/update uses: env config, then cert-refids.json, then legacy
# configuration.json. A recorded refid is evidence that a cert exists; a missing
# one is not evidence that none does — acme-setup.sh can issue the cert and fail
# before recording it (#540), which left every HTTPS check in that environment
# unable to fail (#555). public_cert_state asks the certificate itself.
TLS_CERT_REFID="$(jq -r '.tlsCertRefid // ""' <<<"$(get_variant_config "${_ENV}" 2>/dev/null || echo '{}')" 2>/dev/null || echo '')"
if [[ -z "${TLS_CERT_REFID}" ]]; then
    _env_name="${_ENV:-$(default_environment_name 2>/dev/null || echo '')}"
    [[ -n "${_env_name}" ]] && TLS_CERT_REFID="$(cert_refid_for_env "${_env_name}" 2>/dev/null || echo '')"
fi
if [[ -z "${TLS_CERT_REFID}" && -f "${SYSTEM_CONFIG}" ]]; then
    TLS_CERT_REFID="$(jq -r '.tappaas.tlsCertRefid // ""' "${SYSTEM_CONFIG}" 2>/dev/null || echo '')"
fi

# Echoes issued | none | unknown for the environment's wildcard cert, read from
# OPNsense by `acme-manager status`. TAPPAAS_TEST_ACME_STATUS names a file with a
# recorded status output (empty file = the probe failed), for offline fixtures.
public_cert_state() {
    local out rc=0
    if [[ -n "${TAPPAAS_TEST_ACME_STATUS:-}" ]]; then
        out="$(cat "${TAPPAAS_TEST_ACME_STATUS}" 2>/dev/null)" || out=""
        [[ -n "${out}" ]] || rc=2
        grep -q '^no certificate' <<<"${out}" && rc=1
    elif [[ -z "${TAPPAAS_DOMAIN}" ]] || ! command -v acme-manager &>/dev/null; then
        rc=2; out=""
    else
        out="$(timeout 30 acme-manager --no-ssl-verify status --domain "${TAPPAAS_DOMAIN}" 2>/dev/null)" || rc=$?
    fi
    if [[ "${rc}" -eq 0 ]] && grep -qE '^statusCode *: *200\b' <<<"${out}"; then
        echo issued
    elif [[ "${rc}" -eq 0 ]] && grep -qE '^statusCode *:' <<<"${out}"; then
        echo none       # configured, never issued
    elif [[ "${rc}" -eq 1 ]] && grep -q '^no certificate' <<<"${out}"; then
        echo none
    elif [[ -n "${TLS_CERT_REFID}" ]]; then
        echo issued     # the store did not answer; the recorded refid still counts
    else
        echo unknown
    fi
}

# Should this module have a reverse-proxy vhost AT ALL? This mirrors
# update-service.sh's own early exits, so the test expects a vhost in exactly the
# cases the updater would have created one:
#
#   firewallType=NONE               → updater prints manual instructions, exit 0
#   no domain for the environment   → updater skips the reconcile entirely, exit 0
#                                     (it tests TAPPAAS_DOMAIN, before proxyDomain
#                                     is applied — so this does too, or a module
#                                     with an explicit proxyDomain in a
#                                     domain-less environment fails for a vhost
#                                     nothing ever creates)
#
# Anything else and the updater ran `caddy-manager add-domain` + `add-handler`
# UNCONDITIONALLY. A missing cert refid only decides whether --custom-certificate
# is passed; it never decides whether the vhost exists. Checks 1 and 2 used to
# downgrade a missing domain/handler to a warning whenever no refid resolved,
# which made a declared-but-never-provisioned proxy report healthy forever —
# `no drift` for a module with zero domains and zero handlers (#580). Check 3
# grades a dead endpoint by public_cert_state, where it is about public TLS.
VHOST_EXPECTED=1
[[ -z "${TAPPAAS_DOMAIN}" ]] && VHOST_EXPECTED=0
#   not published (#778)            → per-service, and the one resolver says it
#                                     has no public
#                                     record (split-horizon-target exit 3): the
#                                     updater WITHDRAWS the route. Here a vhost
#                                     must be ABSENT — one still present is drift.
UNPUBLISHED=0
if [[ "${VHOST_EXPECTED}" -eq 1 && -n "${PROXY_DOMAIN}" ]] && command -v network-manager >/dev/null 2>&1; then
    _T_DNS_MODE="$(jq -r '.dnsMode // "per-service"' <<<"$(get_variant_config "${_ENV:-}" 2>/dev/null || echo '{}')")"
    case "$(get_config_value 'proxyTls' '')" in
        dns01)  _T_DNS_MODE="wildcard" ;;
        http01) _T_DNS_MODE="per-service" ;;
    esac
    if [[ "${_T_DNS_MODE}" == "per-service" ]]; then
        _t_rc=0
        network-manager split-horizon-target "${PROXY_DOMAIN}" >/dev/null 2>&1 || _t_rc=$?
        [[ ${_t_rc} -eq 3 ]] && { UNPUBLISHED=1; VHOST_EXPECTED=0; }
    fi
fi

# `caddy-manager list` renders one line per entry:
#   Domains:   "  <fqdn padded 40> [enabled]  (<description>)  uuid=…"
#   Handlers:  "  -> <scheme>://<upstream>:<port padded 5>  [enabled]  (<desc>)  uuid=…"
# Match those shapes rather than grepping the whole blob for a bare substring: an
# unanchored needle also hits a DESCRIPTION, and an unescaped FQDN is a regex
# whose dots match anything, so "a.b.org" matched "axbxorg" and any longer
# domain ending in it.
re_quote() { sed 's/[.[\*^$()+?{|]/\\&/g' <<<"$1"; }
PROXY_DOMAIN_RE="$(re_quote "${PROXY_DOMAIN}")"
UPSTREAM_RE="$(re_quote "${UPSTREAM}")"

info "  ${BOLD}network:proxy tests for ${BL}${MODULE}${CL}"
info "    Domain: ${PROXY_DOMAIN:-unknown}"

if [[ "${FIREWALL_TYPE}" == "NONE" ]]; then
    info "    firewallType=NONE — skipping proxy tests"
    exit 0
fi

# Verify caddy-manager is available
if ! command -v caddy-manager &>/dev/null; then
    error "    caddy-manager CLI not found"
    exit 2
fi

# Get caddy-manager listing once.
#
# TAPPAAS_TEST_CADDY_LIST names a FILE holding a recorded `caddy-manager list`
# output, which then stands in for the live firewall. It exists so the drift
# check can be exercised in BOTH directions offline — a module whose vhost is
# present must report clean, one whose vhost is absent must report drift — which
# is what #580 asked for and what nothing could assert while the only source of
# truth was the real OPNsense. Mirrors the firewall-type NONE-mode trick the
# auto-pinhole fixtures in network/test.sh already use.
#
# Opt-in and unset everywhere in production; the live path below is unchanged.
if [[ -n "${TAPPAAS_TEST_CADDY_LIST:-}" ]]; then
    caddy_list=$(cat "${TAPPAAS_TEST_CADDY_LIST}" 2>/dev/null) || true
    info "    (fixture listing: ${TAPPAAS_TEST_CADDY_LIST})"
else
    caddy_list=$(caddy-manager list --no-ssl-verify 2>/dev/null) || true
fi

# ── Test 1: Domain exists in Caddy ──────────────────────────────────

info "  Check 1: Caddy domain entry"
if [[ "${VHOST_EXPECTED}" -eq 0 ]]; then
    # No domain resolvable for this environment, so update-service.sh skipped the
    # reconcile and there is no vhost to find. Check nothing rather than pass
    # falsely — an empty needle makes `grep -q ""` match every line, which used to
    # report a meaningless "Domain '' exists in Caddy".
    if [[ "${UNPUBLISHED}" -eq 1 ]]; then
        if grep -qE "^[[:space:]]+${PROXY_DOMAIN_RE}[[:space:]]+\[" <<<"${caddy_list}"; then
            fail "${PROXY_DOMAIN} is not published (no public DNS record) but Caddy still serves it — run update to withdraw it"
        else
            pass "${PROXY_DOMAIN} is not published (no public DNS record) — no route, as expected"
        fi
    else
        warn "    No domain for this environment — updater skips the reconcile, no vhost expected"
    fi
elif grep -qE "^[[:space:]]+${PROXY_DOMAIN_RE}[[:space:]]+\[" <<<"${caddy_list}"; then
    pass "Domain '${PROXY_DOMAIN}' exists in Caddy"
else
    fail "Domain '${PROXY_DOMAIN}' not found in Caddy — module declares network:proxy but has no vhost ('module-manager reconcile ${MODULE} --apply' creates it)"
fi

# A domain with this module's exact description but another name is a route
# left from an earlier domain: still public, served blank (#809). proxyRoutes
# carry "<description>#<name>", so the closing paren keeps them out.
if [[ "${VHOST_EXPECTED}" -eq 1 || "${UNPUBLISHED}" -eq 1 ]]; then
    _own_re="$(re_quote "(TAPPaaS: ${MODULE})")"
    _stale="$(grep -E "^[[:space:]]+[^-[:space:]][^[:space:]]*[[:space:]]+\[[^]]*\][[:space:]]+${_own_re}" <<<"${caddy_list}" \
        | awk -v keep="${PROXY_DOMAIN}" '$1 != keep {print $1}' | paste -sd' ' -)" || _stale=""
    if [[ -n "${_stale}" ]]; then
        fail "Caddy still serves ${_stale} for ${MODULE} — a route from an earlier domain (update retires it)"
    else
        pass "No route left from an earlier domain"
    fi
fi

# ── Test 1c: the certificate the domain is bound to ─────────────────
#
# update-service.sh binds the environment's certificate by refid (wildcard and
# local DNS modes) or none (per-service: Caddy's own ACME). The refid comes from
# environment state a rotation can change, so the binding is checked here with
# the apply's own rule (proxy_wildcard_tls), against the domain's record.
info "  Check 1c: Certificate binding"
# shellcheck source=access-list.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/access-list.sh"
if [[ "${VHOST_EXPECTED}" -ne 1 || -z "${PROXY_DOMAIN}" ]] \
   || ! grep -qE "^[[:space:]]+${PROXY_DOMAIN_RE}[[:space:]]+\[" <<<"${caddy_list}"; then
    info "    no domain — no certificate to check"
else
    _c_mode="$(jq -r '.dnsMode // "per-service"' <<<"$(get_variant_config "${_ENV:-}" 2>/dev/null || echo '{}')")"
    case "$(get_config_value 'proxyTls' '')" in
        dns01)  _c_mode="wildcard" ;;
        http01) _c_mode="per-service" ;;
    esac
    _c_expect="" _c_rc=0
    if [[ "${_c_mode}" != "per-service" ]]; then
        _c_expect="${TLS_CERT_REFID}"
        if [[ "${_c_mode}" == "wildcard" ]]; then
            _c_dns=0
            [[ -n "${_c_expect}" ]] || { public_a_record "${PROXY_DOMAIN}" >/dev/null 2>&1 || _c_dns=$?; }
            _c_expect="$(proxy_wildcard_tls "${PROXY_DOMAIN}" "${TAPPAAS_DOMAIN}" "${_c_expect}" "${_c_dns}" "${_ENV:-}" 2>/dev/null)" || _c_rc=$?
        fi
    fi
    if [[ "${_c_rc}" -eq 3 ]]; then
        info "    not published (no certificate covers it, no public record) — Check 1 grades that"
    elif [[ -n "${TAPPAAS_TEST_CADDY_LIST:-}" && -z "${TAPPAAS_TEST_CADDY_CERT+x}" ]]; then
        info "    (fixture listing: certificate binding not checked)"
    elif [[ -z "${TAPPAAS_TEST_CADDY_CERT+x}" ]] && ! caddy-manager domain-certificate --help >/dev/null 2>&1; then
        warn "    certificate binding NOT verified — this caddy-manager has no domain-certificate (refresh-control-plane.sh)"
    else
        if [[ -n "${TAPPAAS_TEST_CADDY_CERT+x}" ]]; then
            _c_live="${TAPPAAS_TEST_CADDY_CERT}"; _c_ok=0
        else
            _c_ok=0; _c_live="$(caddy-manager domain-certificate "${PROXY_DOMAIN}" --no-ssl-verify 2>/dev/null)" || _c_ok=$?
        fi
        if [[ ${_c_ok} -ne 0 ]]; then
            warn "    could not read ${PROXY_DOMAIN}'s certificate from Caddy"
        elif [[ "${_c_live}" == "${_c_expect}" ]]; then
            if [[ -z "${_c_expect}" ]]; then pass "${PROXY_DOMAIN} gets its certificate from Caddy's own ACME (${_c_mode})"
            else pass "${PROXY_DOMAIN} is bound to the certificate ${_c_expect} (${_c_mode})"; fi
        else
            fail "${PROXY_DOMAIN} is bound to '${_c_live:-Caddy ACME}', not '${_c_expect:-Caddy ACME}' (${_c_mode}) — update binds it"
        fi
    fi
fi

# ── Test 1b: aliases (proxyAliases) ─────────────────────────────────
# Each declared alias is a Caddy domain "(TAPPaaS: <module>@<alias>)"; one without
# a public A record is not published on purpose. An alias route no longer
# declared is a leftover the next update retires.
mapfile -t _aliases < <(normalize_module_config < "${MODULE_JSON}" | jq -r '.proxyAliases // [] | .[]' 2>/dev/null)
_declared=" "
for _a in "${_aliases[@]+"${_aliases[@]}"}"; do
    _a="${_a,,}"; _declared+="${_a} "
    if grep -qE "^[[:space:]]+$(re_quote "${_a}")[[:space:]]+\[[^]]*\][[:space:]]+$(re_quote "(TAPPaaS: ${MODULE}@${_a})")" <<<"${caddy_list}"; then
        pass "Alias ${_a} redirects to ${PROXY_DOMAIN}"
    elif _r=0; public_a_record "${_a}" >/dev/null || _r=$?; [[ ${_r} -eq 1 ]]; then
        pass "Alias ${_a} has no public DNS record - not published, as expected"
    else
        fail "Alias ${_a} is declared but Caddy has no route for it (update creates it)"
    fi
done
_stale_alias="$( { grep -oE "\(TAPPaaS: $(re_quote "${MODULE}")@[^)]+\)" <<<"${caddy_list}" || true; } | sed -E 's/.*@([^)]+)\)/\1/' \
    | while read -r _x; do [[ "${_declared}" == *" ${_x} "* ]] || printf '%s ' "${_x}"; done)"
if [[ -n "${_stale_alias}" ]]; then
    fail "Caddy still redirects ${_stale_alias}for ${MODULE} - aliases no longer declared (update retires them)"
elif [[ ${#_aliases[@]} -gt 0 ]]; then
    pass "No alias route left that is no longer declared"
fi

# ── Test 2: Handler exists in Caddy ─────────────────────────────────

# The handler is checked with its port AND its upstream scheme. Matching the
# upstream host alone reported a handler clean whatever it actually did with it:
# a vhost generated as `reverse_proxy https://<host>:80` — TLS toward a port that
# speaks plain HTTP — passed, and so did Check 3, because the index page still
# comes back 200 while the application's payload 404s through the proxy. Port and
# scheme are the two ways a handler that EXISTS can still be unable to serve what
# it fronts, and both are now asserted against what the module declares.
#
# `list` still does not print which domain a handler is bound to, so that binding
# remains unverified here.
#
# The expected scheme comes from proxyUpstreamTls, read exactly as
# update-service.sh reads it (`== "true"` on the string), so the check and the
# applier cannot disagree about what the module asked for.
PROXY_UPSTREAM_TLS=$(get_config_value 'proxyUpstreamTls' 'false')
if [[ "${PROXY_UPSTREAM_TLS}" == "true" ]]; then
    EXPECT_SCHEME="https"
else
    EXPECT_SCHEME="http"
fi
EXPECT_UPSTREAM="${EXPECT_SCHEME}://${UPSTREAM}:${PROXY_PORT}"

info "  Check 2: Caddy handler entry"
if [[ "${VHOST_EXPECTED}" -eq 0 ]]; then
    if [[ "${UNPUBLISHED}" -eq 1 ]]; then
        info "    not published — no handler expected"
    else
        warn "    No domain for this environment — updater skips the reconcile, no handler expected"
    fi
else
    # The handler for THIS upstream, whatever scheme and port it happens to carry.
    # `|| true` is load-bearing: under `set -e` + `pipefail` a grep that matches
    # nothing makes this assignment fail and aborts the whole script — which is
    # exactly the "no handler at all" case this check exists to REPORT.
    # The scheme prefix is OPTIONAL in this match, deliberately. caddy-manager
    # only started rendering it alongside this change, and the two are deployed
    # by separate mechanisms — a mothership whose opnsense-controller has not
    # been rebuilt yet still emits the bare "-> host:port". Demanding the prefix
    # would turn a deploy-ordering gap into a red handler on every module. When
    # it is absent the port is still checked and the scheme is reported as NOT
    # verified, with the remedy — a check that quietly stopped checking is the
    # whole of #580.
    handler_line="$(grep -E "^[[:space:]]*-> ([a-z]+://)?${UPSTREAM_RE}:[0-9]+[[:space:]]" <<<"${caddy_list}" | head -1 || true)"
    if [[ -z "${handler_line}" ]]; then
        fail "Handler for '${EXPECT_UPSTREAM}' not found in Caddy — module declares network:proxy but has no handler"
    else
        got_scheme="$(sed -nE 's#^[[:space:]]*-> ([a-z]+)://.*#\1#p' <<<"${handler_line}")"
        got_port="$(sed -E 's#^[[:space:]]*-> ([a-z]+://)?[^:[:space:]]+:([0-9]+).*#\2#' <<<"${handler_line}")"
        if [[ "${got_port}" != "${PROXY_PORT}" ]]; then
            fail "Handler for '${UPSTREAM}' is on port ${got_port}, not the declared proxyPort ${PROXY_PORT}"
        elif [[ -z "${got_scheme}" ]]; then
            pass "Handler for '${UPSTREAM}:${PROXY_PORT}' exists in Caddy"
            warn "    upstream scheme NOT verified — this caddy-manager predates the scheme in \`list\`; rebuild opnsense-controller to check it (#580)"
        elif [[ "${got_scheme}" == "${EXPECT_SCHEME}" ]]; then
            pass "Handler for '${EXPECT_UPSTREAM}' exists in Caddy"
        else
            fail "Handler for '${UPSTREAM}:${PROXY_PORT}' proxies as ${got_scheme}://, not ${EXPECT_SCHEME}:// (proxyUpstreamTls=${PROXY_UPSTREAM_TLS}) — TLS toward a port that does not speak it serves the index and fails the payload"
        fi
    fi
fi

# ── Test 2c: The route's access list ────────────────────────────────
#
# What update-service.sh attaches to the handler: none for a route open to the
# internet, the shared deny-all list for `none`, else tappaas-<module> holding
# the networks of the zones it lets in. Computed with the apply's own helpers
# (access-list.sh), so the two cannot disagree; caddy-manager adds the zones'
# IPv6 networks itself, so only what the apply names is compared.
info "  Check 2c: Access list"
if [[ "${VHOST_EXPECTED}" -eq 1 ]]; then
    if [[ -f "${CONFIG_DIR}/zones.effective.json" \
          && ! "${CONFIG_DIR}/zones.json" -nt "${CONFIG_DIR}/zones.effective.json" ]]; then
        _zones_file="${CONFIG_DIR}/zones.effective.json"
    else
        _zones_file="${CONFIG_DIR}/zones.json"
    fi
    mapfile -t _acl_zones < <(proxy_access_zones "${MODULE_JSON}" "${_zones_file}")
    if ! _acl_expect="$(proxy_access_cidrs "${MODULE}" "${_zones_file}" "${_acl_zones[@]+"${_acl_zones[@]}"}" 2>/dev/null)"; then
        fail "proxyAllowedZones (${_acl_zones[*]:-none}) do not resolve to an access list — update refuses it too"
    else
        _acl_v="$(proxy_acl_verdict "${caddy_list}" "TAPPaaS: ${MODULE}" "tappaas-${MODULE}" "${_acl_expect}")"
        case "${_acl_v}" in
            ok)
                case "${_acl_expect}" in
                    internet) pass "Open to the internet, no access list — as declared" ;;
                    none)     pass "No one but the declared paths (tappaas-none attached)" ;;
                    *)        pass "Access list tappaas-${MODULE} lets in ${_acl_expect}" ;;
                esac ;;
            no-handler)   info "    no handler to check (Check 2 says why)" ;;
            attached:*)   fail "Access list ${_acl_v#attached:} is attached, but ${MODULE} is declared open to the internet" ;;
            detached)     fail "No access list is attached, but ${MODULE} lets in only ${_acl_zones[*]} — it is open to everyone" ;;
            wrong-list:*) fail "Access list ${_acl_v#wrong-list:} is attached; the apply attaches $([[ "${_acl_expect}" == none ]] && echo tappaas-none || echo "tappaas-${MODULE}")" ;;
            missing-list) fail "The attached access list does not exist in Caddy" ;;
            differs:*)    _d="${_acl_v#differs:}"; _miss="${_d%%|*}"; _extra="${_d#*|}"; _why=""
                          [[ -n "${_miss}" ]] && _why+=" it lacks ${_miss};"
                          [[ -n "${_extra}" ]] && _why+=" it also lets in ${_extra};"
                          fail "Access list tappaas-${MODULE} differs from the declared zones:${_why%;}" ;;
        esac
    fi
else
    info "    no route — no access list expected"
fi

# ── Test 2d: Path rules (proxyAccess) ───────────────────────────────
#
# Each declared path is its own handle, "TAPPaaS: <module> <path>", carrying
# the list of its rule's zones (tappaas-<module>:<zones>, or none when the rule
# lets the internet in); a path handle no longer declared is one update prunes.
info "  Check 2d: Path rules (proxyAccess)"
_rules="$(normalize_module_config < "${MODULE_JSON}" | jq -c '.proxyAccess // []' 2>/dev/null || echo '[]')"
if [[ "${VHOST_EXPECTED}" -ne 1 ]]; then
    info "    no route — no path rules expected"
elif [[ "$(jq 'length' <<<"${_rules}" 2>/dev/null || echo 0)" -eq 0 ]]; then
    info "    none declared"
fi
_declared_paths=" "
if [[ "${VHOST_EXPECTED}" -eq 1 ]]; then
    _n="$(jq 'length' <<<"${_rules}" 2>/dev/null || echo 0)"
    for (( _i = 0; _i < _n; _i++ )); do
        mapfile -t _rz < <(jq -r --argjson i "${_i}" '.[$i].zones | map(tostring) | sort | .[]' <<<"${_rules}")
        mapfile -t _rp < <(jq -r --argjson i "${_i}" '.[$i].paths[]' <<<"${_rules}")
        _lname="tappaas-${MODULE}:$(IFS=+; echo "${_rz[*]}")"
        if ! _rexp="$(proxy_access_cidrs "${MODULE}" "${_zones_file}" "${_rz[@]}" 2>/dev/null)"; then
            fail "A proxyAccess rule's zones (${_rz[*]}) do not resolve — update refuses it too"
            continue
        fi
        for _p in "${_rp[@]}"; do
            _declared_paths+="${_p} "
            _pv="$(proxy_acl_verdict "${caddy_list}" "TAPPaaS: ${MODULE} ${_p}" "${_lname}" "${_rexp}")"
            case "${_pv}" in
                ok)         pass "Path ${_p} lets in ${_rz[*]}" ;;
                no-handler) fail "Path ${_p} is declared but has no handle in Caddy (update creates it)" ;;
                differs:*)  fail "Path ${_p}: its access list ${_lname} differs from the rule's zones (${_pv#differs:})" ;;
                *)          fail "Path ${_p}: ${_pv} (expected list ${_lname}, from zones ${_rz[*]})" ;;
            esac
        done
    done
    _own_prefix="(TAPPaaS: ${MODULE} /"
    _left="$(grep -F -- "${_own_prefix}" <<<"${caddy_list}" | grep -E '^[[:space:]]*->' \
        | sed -E "s#.*\(TAPPaaS: $(re_quote "${MODULE}") (/[^)]*)\).*#\1#" \
        | while read -r _x; do [[ "${_declared_paths}" == *" ${_x} "* ]] || printf '%s ' "${_x}"; done)" || _left=""
    if [[ -n "${_left}" ]]; then
        fail "Caddy still has path handles ${_left}for ${MODULE} that are no longer declared (update prunes them)"
    elif [[ "${_n}" -gt 0 ]]; then
        pass "No path handle left that is no longer declared"
    fi
fi

# ── Test 2b: Additional routes (proxyRoutes, #597) ──────────────────
#
# Each declared route must have BOTH a domain (<name>.<domain>, or its own) and a handler on
# the same upstream host at the route's own port. This is what would catch
# proxyRoutes silently not publishing — or a route wrongly pruned by the
# primary's --keep. Same shape and cost as Checks 1/2, so it runs in fast mode
# too and works against the recorded TAPPAAS_TEST_CADDY_LIST fixture.
info "  Check 2b: Additional routes (proxyRoutes)"
routes_tsv="$(read_module_config "${MODULE}" | jq -rc --arg d "${TAPPAAS_DOMAIN}" '.proxyRoutes // [] | .[]
    | [(((.domain // "") | ascii_downcase) as $x | if $x != "" then $x else .name + "." + $d end), (.port|tostring)] | @tsv' 2>/dev/null || true)"
if [[ -z "${routes_tsv}" ]]; then
    info "    none declared"
elif [[ "${VHOST_EXPECTED}" -eq 0 ]]; then
    if [[ "${UNPUBLISHED}" -eq 1 ]]; then
        info "    not published — no routes expected"
    else
        warn "    No domain for this environment — updater skips the reconcile, no routes expected"
    fi
else
    while IFS=$'\t' read -r rfqdn rport; do
        [[ -z "${rfqdn}" ]] && continue
        rfqdn_re="$(re_quote "${rfqdn}")"
        if ! grep -qE "^[[:space:]]+${rfqdn_re}[[:space:]]+\[" <<<"${caddy_list}"; then
            fail "Route domain '${rfqdn}' not found in Caddy"
        elif grep -qE "^[[:space:]]*-> ([a-z]+://)?${UPSTREAM_RE}:${rport}[[:space:]]" <<<"${caddy_list}"; then
            pass "Route '${rfqdn}' -> ${UPSTREAM}:${rport} exists in Caddy"
        else
            fail "Route '${rfqdn}' handler on ${UPSTREAM}:${rport} not found in Caddy"
        fi
    done <<<"${routes_tsv}"
fi

# ── Test 3: HTTPS endpoint responds ─────────────────────────────────

info "  Check 3: HTTPS endpoint"
if [[ -z "${PROXY_DOMAIN}" ]]; then
    # An environment with no domains.primary (e.g. mgmt, which is internal-only
    # and reached at <vmname>.<zone>.internal) has no public name to test. Skip,
    # mirroring Checks 1 and 2 — a module that was never publicly exposed is not
    # a regression. Before #438 this branch was unreachable: the domain was read
    # from .variant, empty on foundation modules, so it fell back to the default
    # environment's domain. Reading .environment made "mgmt" explicit, and this
    # hard fail then blocked every mgmt module that depends on network:proxy.
    warn "    No domain configured for this environment — skipping HTTPS check"
elif [[ "${UNPUBLISHED}" -eq 1 ]]; then
    # Not published (#778): no route, so no endpoint and no certificate to grade.
    info "    not published — no HTTPS endpoint (reach it at ${UPSTREAM}:${PROXY_PORT})"
elif [[ -z "${FIREWALL_IP}" && -z "${TAPPAAS_TEST_HTTPS_CODE:-}" ]]; then
    # Without the firewall's internal IP we cannot reach Caddy without hitting
    # the un-hairpinned WAN IP, so skip rather than report a false failure.
    warn "    Cannot determine ${FIREWALL_FQDN} internal IP — skipping HTTPS check"
else
    # Connect to Caddy on the firewall's internal interface; --resolve keeps the
    # SNI/Host as the public domain so Caddy selects the right vhost and cert.
    # TAPPAAS_TEST_HTTPS_CODE stands in for the answer in offline fixtures.
    if [[ -n "${TAPPAAS_TEST_HTTPS_CODE:-}" ]]; then
        http_code="${TAPPAAS_TEST_HTTPS_CODE}"
    else
        http_code=$(curl -sk -o /dev/null -w '%{http_code}' \
            --max-time 10 --resolve "${PROXY_DOMAIN}:443:${FIREWALL_IP}" \
            "https://${PROXY_DOMAIN}/" 2>/dev/null) || true
    fi
    if [[ "${http_code}" =~ ^(200|301|302|303|307|308)$ ]]; then
        pass "HTTPS responding (status ${http_code})"
    elif [[ -n "${http_code}" && "${http_code}" != "000" ]]; then
        # Got a response but not a redirect/success — warn but pass
        pass "HTTPS responding (status ${http_code} — may require auth)"
    elif [[ "${PROXY_PUBLIC}" -eq 0 ]]; then
        # Internal-only service (cert may exist but it is not publicly exposed):
        # a missing/invalid public reachability must not block the install.
        warn "    HTTPS not responding (status: ${http_code:-timeout}) — internal-only service; not publicly exposed (warning, not a failure)"
    else
        case "$(public_cert_state)" in
            issued)
                fail "HTTPS not responding (status: ${http_code:-timeout}) — the public certificate is issued, so Caddy should serve it" ;;
            none)
                # Genuinely unconfigured: Caddy cannot serve valid public TLS yet.
                warn "    HTTPS not responding (status: ${http_code:-timeout}) — no issued public certificate (run acme-setup.sh); warning, not a failure" ;;
            *)
                warn "    HTTPS not responding (status: ${http_code:-timeout}) — NOT verified: the certificate store did not answer, so a missing cert cannot be told from a broken endpoint" ;;
        esac
    fi
fi

# ── Deep mode tests ─────────────────────────────────────────────────

if [[ "${DEEP}" -eq 1 ]]; then

    # Test 4: TLS certificate validity
    #
    # openssl is not installed on the minimal NixOS cicd (#138), so use curl's
    # %{certs} writeout (curl >= 7.88) to obtain the leaf certificate's expiry.
    # Connect via the firewall's internal IP for the same NAT-hairpin reason as
    # Check 3, keeping the public domain as SNI.
    info "  Check 4: TLS certificate"
    if [[ -z "${PROXY_DOMAIN}" ]]; then
        fail "Cannot check TLS — no proxy domain"
    elif [[ "${UNPUBLISHED}" -eq 1 ]]; then
        info "    not published — no certificate to check"
    elif [[ -z "${FIREWALL_IP}" ]]; then
        warn "    Cannot determine ${FIREWALL_FQDN} internal IP — skipping TLS check"
    else
        cert_info=$(curl -sk --max-time 10 \
            --resolve "${PROXY_DOMAIN}:443:${FIREWALL_IP}" \
            -w '%{certs}' -o /dev/null "https://${PROXY_DOMAIN}/" 2>/dev/null) || true
        # First "Expire date:" line is the leaf certificate.
        cert_expiry=$(echo "${cert_info}" | sed -n 's/^Expire date:[[:space:]]*//p' | head -1)

        if [[ -n "${cert_expiry}" ]]; then
            expiry_epoch=$(date -d "${cert_expiry}" +%s 2>/dev/null) || true
            now_epoch=$(date +%s)
            if [[ -n "${expiry_epoch}" && "${expiry_epoch}" -gt "${now_epoch}" ]]; then
                days_left=$(( (expiry_epoch - now_epoch) / 86400 ))
                pass "TLS certificate valid (expires in ${days_left} days)"
            else
                fail "TLS certificate expired or expiry unparseable"
            fi
        elif [[ "${PROXY_PUBLIC}" -eq 1 ]]; then
            fail "Could not retrieve TLS certificate"
        else
            warn "    Could not retrieve TLS certificate — internal-only service; public TLS cert/DNS-01 not configured yet (warning, not a failure)"
        fi
    fi

    # Test 5: Upstream reachable from firewall
    #
    # Reached with the scheme the module DECLARES, not a hardcoded http://. A
    # TLS-only backend — the OPNsense GUI on :8443 is the live case — answers
    # nothing on plain HTTP, so this check returned 000 and failed every module
    # with proxyUpstreamTls=true. Verified from the firewall: http:// -> 000,
    # https:// -> 200, same host and port. Deep-only, which is why it went
    # unnoticed; it is the same defect as Check 2 matching without the scheme
    # (#580), one check further down.
    info "  Check 5: Upstream reachability (${EXPECT_SCHEME}://)"
    upstream_code=$(ssh -o ConnectTimeout=10 -o BatchMode=yes -o LogLevel=ERROR \
        "root@${FIREWALL_FQDN}" \
        "curl -sk -o /dev/null -w '%{http_code}' --max-time 10 ${EXPECT_SCHEME}://${UPSTREAM}:${PROXY_PORT}/" \
        2>/dev/null) || true
    if [[ "${upstream_code}" =~ ^[2-4][0-9][0-9]$ ]]; then
        pass "Upstream reachable from firewall (status ${upstream_code})"
    else
        fail "Upstream unreachable from firewall (status: ${upstream_code:-timeout})"
    fi
fi

# ── Test 6: the name has its own inside record, and no wildcard answers for it
#
# Run on every check, not only deep: update-service.sh writes this record on
# every apply, so a check that skips it could not stand in for that apply.
#
# Inside DNS is one record per published name. A '*' record left from before
# answers every name below its domain with Caddy and hides the domain's MX,
# TXT and SOA records; the module's update replaces it with per-name records.
info "  Check 6: ${PROXY_DOMAIN} has its own inside DNS record"
ub_list="$(unbound-manager --no-ssl-verify list 2>/dev/null)" || ub_list=""
if [[ -z "${ub_list}" ]]; then
    warn "    Could not list Unbound host overrides — skipping"
elif [[ -z "${PROXY_DOMAIN}" || "${UNPUBLISHED}" -eq 1 ]]; then
    pass "Not published — no inside record expected"
else
    covering="$(unbound_wildcard_covers "${PROXY_DOMAIN%%.*}" "${PROXY_DOMAIN#*.}" 2>/dev/null || true)"
    if [[ -n "${covering}" ]]; then
        fail "A wildcard record *.${covering} still answers inside — update the module to replace it with per-name records"
    elif awk -v h="${PROXY_DOMAIN%%.*}" -v z="${PROXY_DOMAIN#*.}" \
            'NR>1 && tolower($1)==tolower(h) && tolower($2)==tolower(z) && $3=="A" {f=1} END{exit !f}' <<<"${ub_list}"; then
        pass "${PROXY_DOMAIN} has its own inside record"
    else
        fail "${PROXY_DOMAIN} has no inside record — inside clients resolve it publicly (update the module)"
    fi
fi

# ── Summary ─────────────────────────────────────────────────────────

info "  Results: ${GN}${PASS} passed${CL}, ${RD}${FAIL} failed${CL}"

if [[ "${FAIL}" -gt 0 ]]; then
    exit 1
fi
exit 0
