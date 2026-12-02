#!/usr/bin/env bash
#
# TAPPaaS network:proxy — shared access-list helper (issue #206)
#
# Sourced by install-service.sh, update-service.sh and delete-service.sh. Resolves a module's
# `proxyAllowedZones` to an os-caddy access list that restricts which client
# networks may reach the proxied service, and (de)provisions it via
# caddy-manager. The caller attaches the result to its handler with
#   caddy-manager add-handler ... --access-list "<name>"
#
# proxyAllowedZones semantics:
#   - absent  → internal default: every Active "Service" zone plus home, work,
#               mgmt and the netbird overlay (NOT the internet) — zero-trust-by-
#               default. netbird (#367) admits WireGuard tunnel peers, which reach
#               Caddy with their own overlay source IP.
#   - a list  → exactly those zones. Include the literal "internet" to publish
#               the service publicly (no restriction); include "netbird" to keep
#               tunnel access on a service that otherwise narrows its zones.
#
# Expects the caller to provide info()/warn()/error() and have caddy-manager in
# PATH. All progress output goes to stderr so stdout carries only the resolved
# access-list name (empty = unrestricted/public).

# run_caddy <caddy-manager args...> — run caddy-manager with its (noisy) stdout
# routed to [Debug] (shown only when TAPPAAS_DEBUG=1). On failure the captured
# output is surfaced on stderr so real errors stay visible. Returns caddy's rc.
run_caddy() {
    local _out _rc _cl
    # Capture without tripping `set -e` on a non-zero caddy exit (bare
    # `x=$(cmd)` would abort before we can inspect $?).
    _out="$(caddy-manager "$@" 2>&1)" && _rc=0 || _rc=$?
    if [[ ${_rc} -ne 0 ]]; then
        if [[ -n "${_out}" ]]; then printf '%s\n' "${_out}" >&2; fi
        return "${_rc}"
    fi
    if [[ -n "${_out}" ]]; then
        # >&2 is LOAD-BEARING: this file's callers command-substitute the
        # resolved access-list name from stdout, and debug() prints to stdout —
        # without the redirect, TAPPAAS_DEBUG=1 leaks these lines INTO the
        # captured name, and the handler creation then fails with
        # "Access list '<multiline garbage>' not found" (broke the logging
        # module's proxy on the ADR-007 virgin-install test).
        while IFS= read -r _cl; do debug "  ${_cl}"; done <<<"${_out}" >&2
    fi
    return 0
}

# proxy_prune_domains <caddy-manager prune-domains args...> — prune stale routes
# AND the per-service Unbound override of every name pruned. The one prune path
# for install, update and unpublish: update had none, so an old domain stayed in
# Caddy after a proxyDomain change, and the override kept the name resolving (#809).
#
# Only an override carrying the same description is removed: the old name may
# since have been taken by something else (coturn's "turn" is one), and its
# record must survive this module letting the name go.
# proxy_wildcard_covers <domain> <env-domain>
# True when the environment's wildcard certificate (*.<env-domain> plus the bare
# apex, as acme-setup.sh issues it) is valid for <domain>. A wildcard matches one
# label only: *.example.com does not cover a.test.example.com.
proxy_wildcard_covers() {
    local domain="${1,,}" env_domain="${2,,}"
    [[ -n "${env_domain}" ]] || return 1
    [[ "${domain}" == "${env_domain}" || "${domain#*.}" == "${env_domain}" ]]
}

# proxy_wildcard_tls <domain> <env-domain> <refid> <dns-rc> [<env>]
# Wildcard mode's decision, shared by install and update. Prints the refid to
# bind, or nothing, on stdout (callers capture it); every message goes to stderr. Returns 0 to publish, 3 when the name must not be published:
# no certificate covers it and it has no public A record (<dns-rc> 1 from
# public_a_record), so Caddy would fall back to HTTP-01 and retry an order the CA
# can never complete. With a public record and no wildcard, Caddy's own HTTP-01
# certificate works, and the route stays.
proxy_wildcard_tls() {
    local domain="$1" env_domain="$2" refid="$3" dns_rc="$4" env="${5:-}"
    if [[ -n "${refid}" ]] && ! proxy_wildcard_covers "${domain}" "${env_domain}"; then
        warn "  TLS: the wildcard *.${env_domain} does not cover ${domain}" >&2
        refid=""
    fi
    if [[ -n "${refid}" ]]; then
        printf '%s' "${refid}"
        return 0
    fi
    if [[ "${dns_rc}" == "1" ]]; then
        warn "${domain} has no certificate (no wildcard covers it) and no public DNS A record — not published" >&2
        [[ -n "${env}" ]] && warn "  issue the environment's wildcard: environment-manager reconcile '${env}' --apply" >&2
        return 3
    fi
    debug "  TLS: no wildcard covers ${domain} — Caddy requests its own certificate (HTTP-01)" >&2
    [[ -n "${env}" ]] && debug "       issue the environment's wildcard: environment-manager reconcile '${env}' --apply" >&2
    return 0
}

proxy_prune_domains() {
    local _out _rc _fqdn _desc="" _prefix=0 _i
    local -a _args=("$@")
    for ((_i = 0; _i < ${#_args[@]}; _i++)); do
        case "${_args[_i]}" in
            --description) _desc="${_args[_i + 1]:-}" ;;
            --description-prefix) _desc="${_args[_i + 1]:-}"; _prefix=1 ;;
        esac
    done
    _out="$(caddy-manager prune-domains "$@" 2>&1)" && _rc=0 || _rc=$?
    if [[ ${_rc} -ne 0 ]]; then
        [[ -n "${_out}" ]] && printf '%s\n' "${_out}" >&2
        return "${_rc}"
    fi
    while IFS= read -r _fqdn; do
        [[ -n "${_fqdn}" ]] || continue
        info "  Retired stale reverse-proxy route ${_fqdn}" >&2
        proxy_unbound_prune_owned "${_fqdn%%.*}" "${_fqdn#*.}" "${_desc}" "${_prefix}" >&2
    done < <(sed -n 's/^Deleted stale domain: //p' <<<"${_out}")
    return 0
}

# proxy_unbound_prune_owned <host> <zone> <description> <prefix:0|1>
# Delete the Unbound override <host>.<zone> if its description is <description>
# (or starts with it, when prefix=1). See unbound_prune_owned.
proxy_unbound_prune_owned() {
    unbound_prune_owned "$@"
}

# proxy_cidr_kind <entry> — "cidr" for a well-formed IPv4 or IPv6 network
# (a.b.c.d/n, n ≤ 32; or hex groups with ':' and /n, n ≤ 128), "bad" for an entry
# that tries to be one and is malformed, "" for anything else (a zone name).
# Pure; the caller decides what a "bad" means (a hard error, like #419).
proxy_cidr_kind() {
    local e="$1" a b c d n
    if [[ "${e}" == */* || "${e}" =~ ^[0-9.]+$ || "${e}" == *:* ]]; then
        if [[ "${e}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$ ]]; then
            a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]} c=${BASH_REMATCH[3]} d=${BASH_REMATCH[4]} n=${BASH_REMATCH[5]}
            (( 10#$a <= 255 && 10#$b <= 255 && 10#$c <= 255 && 10#$d <= 255 && 10#$n <= 32 )) && { echo cidr; return; }
        elif [[ "${e}" =~ ^[0-9a-fA-F:]+/([0-9]{1,3})$ && "${e}" == *:* ]]; then
            n=${BASH_REMATCH[1]}
            (( 10#$n <= 128 )) && [[ "${e}" != *:::* ]] && { echo cidr; return; }
        fi
        echo bad
        return
    fi
    echo ""
}

# proxy_access_zones <module_json> <zones_file> — the zones (or networks) a
# module's route lets in, one per line: its proxyAllowedZones, else the default
# internal zones. Shared by the apply and test-service.sh, so the check asks for
# exactly what the apply writes.
proxy_access_zones() {
    local module_json="$1" zones_file="$2"
    local -a zones=()
    # Normalize to flat form so this works whether module_json is flat or Pattern A (#207).
    mapfile -t zones < <(normalize_module_config < "${module_json}" 2>/dev/null | jq -r '.proxyAllowedZones // [] | .[]' 2>/dev/null)
    if [[ ${#zones[@]} -eq 0 && -f "${zones_file}" ]]; then
        # mgmt and netbird are always included (both state=Manual, not Active):
        # mgmt is the control plane; netbird is the WireGuard admin overlay whose
        # peers terminate on OPNsense with their own 100.70.x.x source (issue #367)
        # — without it tunnel peers are 403'd by Caddy. Plus every Active Service
        # zone and the home/work client zones.
        mapfile -t zones < <(jq -r '
            to_entries[]
            | select(
                .key == "mgmt"
                or .key == "netbird"
                or (.value.state == "Active"
                    and (.value.type == "Service" or .key == "home" or .key == "work"))
              )
            | .key' "${zones_file}" 2>/dev/null)
    fi
    [[ ${#zones[@]} -eq 0 ]] || printf '%s\n' "${zones[@]}"
}

# proxy_resolve_access_list <module> <module_json> <zones_file> <description>
# Echoes the access-list name to attach (empty string when public). Returns
# non-zero on a hard error (caller should die).
proxy_resolve_access_list() {
    local module="$1" module_json="$2" zones_file="$3" description="$4"
    local al_name="tappaas-${module}"
    local -a zones=()
    mapfile -t zones < <(proxy_access_zones "${module_json}" "${zones_file}")
    debug "  Access: ${BL}${zones[*]:-none}${CL}" >&2
    proxy_zone_access_list "${module}" "${al_name}" "${zones_file}" "${description}" "${zones[@]}"
}

# proxy_access_cidrs <module> <zones_file> <zone|network>... — what a route's
# access list holds: `internet` (no list), `none` (the shared deny-all list), or
# the networks it allows, comma-separated: each zone's IPv4 network (mgmt brings
# the admin VPN's), and every network named directly. caddy-manager adds each
# zone's IPv6 network itself. Returns non-zero, saying why on stderr, on an
# unknown zone, a malformed network, `none` combined with anything, or nothing.
proxy_access_cidrs() {
    local module="$1" zones_file="$2"
    shift 2
    local -a zones=("$@")
    local z

    # `none` (ADR-023 D3): no one, except through the route's path rules.
    for z in "${zones[@]}"; do
        [[ "${z}" == "none" ]] || continue
        if [[ ${#zones[@]} -ne 1 ]]; then
            error "proxyAllowedZones for '${module}': 'none' means no one — it cannot be combined with ${zones[*]}" >&2
            return 1
        fi
        printf 'none'
        return 0
    done
    # Internet exposure → no restriction.
    for z in "${zones[@]}"; do
        [[ "${z}" == "internet" ]] && { printf 'internet'; return 0; }
    done

    # Resolve zone names → CIDRs from zones.json.
    #
    # An UNRESOLVABLE ENTRY IS A HARD ERROR (issue #419). This used to warn and
    # continue, so a module with a stale zone name deployed "successfully" while
    # silently granting access to FEWER zones than it declared — e.g. hass with
    # proxyAllowedZones ["mgmt","home"] on a system where 'home' had been renamed
    # away installed clean and locked every private-zone client out of Home
    # Assistant. A reduced allow-list is a security-relevant divergence from the
    # declared intent, and the operator must be told, not left to discover it.
    # An entry may also be a network itself (#656): a provider's published
    # caller range, for an endpoint one cloud service must reach. It goes into
    # the same remote_ip list as the zones' networks. A malformed one is refused
    # like an unknown zone — a typo must not widen or empty the list.
    local cidrs="" cidr
    local -a unresolved=() malformed=()
    for z in "${zones[@]}"; do
        case "$(proxy_cidr_kind "${z}")" in
            cidr) cidrs="${cidrs:+${cidrs},}${z}"; continue ;;
            bad)  malformed+=("${z}"); continue ;;
        esac
        cidr=$(jq -r --arg z "${z}" '.[$z].ip // empty' "${zones_file}" 2>/dev/null)
        if [[ -z "${cidr}" ]]; then
            unresolved+=("${z}")
            continue
        fi
        cidrs="${cidrs:+${cidrs},}${cidr}"
        # The admin VPN is how an operator reaches mgmt from outside it, and the
        # firewall already gives its peers mgmt: a list with mgmt takes them too.
        if [[ "${z}" == "mgmt" && " ${zones[*]} " != *" admin "* ]]; then
            cidr=$(jq -r '.admin.ip // empty' "${zones_file}" 2>/dev/null)
            [[ -z "${cidr}" ]] || cidrs="${cidrs},${cidr}"
        fi
    done

    if [[ ${#malformed[@]} -gt 0 ]]; then
        error "proxyAllowedZones for '${module}' has ${#malformed[@]} malformed network(s): ${malformed[*]}" >&2
        error "  Write a network as a.b.c.d/n (IPv4) or x:y::/n (IPv6) — refused rather than guessed." >&2
        return 1
    fi

    if [[ ${#unresolved[@]} -gt 0 ]]; then
        error "proxyAllowedZones for '${module}' names ${#unresolved[@]} zone(s) that do not resolve in ${zones_file}: ${unresolved[*]}" >&2
        error "  A partial allow-list would silently grant access to fewer zones than declared, so this is refused." >&2
        error "  Fix the module's proxyAllowedZones, or check the zone name against:" >&2
        error "    network-manager list" >&2
        return 1
    fi

    if [[ -z "${cidrs}" ]]; then
        error "proxyAllowedZones for '${module}' resolved to no networks — refusing to create an empty allow-list (it would block everything)" >&2
        return 1
    fi
    printf '%s' "${cidrs}"
}

# proxy_acl_verdict <caddy-list> <description> <list-name> <expected> — does the
# route's handler (the one described exactly "<description>") carry the access
# list the apply gives it? <expected> is proxy_access_cidrs' answer; <caddy-list>
# is `caddy-manager list`. Prints one word:
#   ok                the right list, attached, holding what it should
#   no-handler        no handler with that description (Check 2 reports it)
#   attached:<name>   a list is attached, but the route is open to the internet
#   detached          no list attached, but the route is restricted
#   wrong-list:<name> another list is attached than <list-name> (tappaas-none for `none`)
#   missing-list      the attached list does not exist
#   differs:<missing>|<extra>  the list lacks <missing>, or holds <extra> (IPv4,
#                     or an IPv6 network named directly; caddy-manager adds the
#                     zones' own IPv6 networks, so those are not counted)
proxy_acl_verdict() {
    local list="$1" desc="$2" al_name="$3" expected="$4"
    local handler acl want line live
    handler="$(grep -F -- "(${desc})" <<<"${list}" | grep -E '^[[:space:]]*->' | grep -vF -- "(${desc} " | head -1 || true)"
    [[ -n "${handler}" ]] || { printf 'no-handler'; return 0; }
    # The flag bracket holds every applied setting, e.g. [http1 acl:<list>].
    acl="$(sed -nE 's/.*\[([^]]* )?acl:([^] ]+)( [^]]*)?\].*/\2/p' <<<"${handler}")"
    if [[ "${expected}" == internet ]]; then
        if [[ -n "${acl}" ]]; then printf 'attached:%s' "${acl}"; else printf 'ok'; fi
        return 0
    fi
    [[ -n "${acl}" ]] || { printf 'detached'; return 0; }
    want="${al_name}"; [[ "${expected}" == none ]] && want=tappaas-none
    [[ "${acl}" == "${want}" ]] || { printf 'wrong-list:%s' "${acl}"; return 0; }
    line="$(awk -v n="${acl}" '$1 == n && $2 != "" {print; exit}' <<<"${list}")"
    [[ -n "${line}" ]] || { printf 'missing-list'; return 0; }
    [[ "${expected}" == none ]] && { printf 'ok'; return 0; }
    live="$(sed -nE 's/.*remote_ip ([^[:space:]]+).*/\1/p' <<<"${line}")"
    local missing="" extra="" c
    for c in ${expected//,/ }; do
        [[ ",${live}," == *",${c},"* ]] || missing="${missing:+${missing},}${c}"
    done
    for c in ${live//,/ }; do
        [[ ",${expected}," == *",${c},"* ]] && continue
        [[ "${c}" == *:* ]] && continue      # a zone's IPv6 network, added by caddy-manager
        extra="${extra:+${extra},}${c}"
    done
    if [[ -n "${missing}${extra}" ]]; then printf 'differs:%s|%s' "${missing}" "${extra}"; else printf 'ok'; fi
}

# proxy_zone_access_list <module> <list-name> <zones_file> <description> <zone|network>...
# The access list for one route: `internet` → no restriction (the list is
# deleted, '' echoed); otherwise every zone's network and every named network in
# one remote_ip list called <list-name>, whose name is echoed. Returns non-zero on
# a hard error (an unknown zone, a malformed network, an empty result).
proxy_zone_access_list() {
    local module="$1" al_name="$2" zones_file="$3" description="$4"
    shift 4
    local cidrs
    cidrs="$(proxy_access_cidrs "${module}" "${zones_file}" "$@")" || return 1

    if [[ "${cidrs}" == none ]]; then
        # One shared inverted list for every such route; never deleted per module.
        run_caddy add-accesslist tappaas-none --clients "0.0.0.0/0,::/0" --invert \
            --matcher remote_ip --response-code 403 \
            --message "${TAPPAAS_ACCESS_DENIED_MESSAGE:-This address only serves the paths it publishes.}" \
            --description "TAPPaaS: no one (routes that publish only some paths)" \
            --no-ssl-verify >/dev/null || { error "Failed to create the shared deny-all list tappaas-none" >&2; return 1; }
        printf '%s' tappaas-none
        return 0
    fi
    if [[ "${cidrs}" == internet ]]; then
        # Internet exposure → no restriction; drop any prior allow-list.
        debug "  '${module}' is exposed to the ${BL}internet${CL} — no access restriction" >&2
        caddy-manager delete-accesslist "${al_name}" --no-ssl-verify >/dev/null 2>&1 || true
        printf ''
        return 0
    fi

    debug "  Access list ${BL}${al_name}${CL}: allow only ${BL}${cidrs}${CL}" >&2

    # Guard 1: caddy-manager binary must be present — if it's missing entirely
    # that is a hard error (the whole proxy service is broken, not just access lists).
    if ! command -v caddy-manager >/dev/null 2>&1; then
        error "  caddy-manager not found in PATH — cannot create access list" >&2
        return 1
    fi

    # Guard 2: add-accesslist is only available in caddy-manager >= 2.x.
    # If the subcommand is absent, degrade gracefully: warn and skip the
    # restriction rather than aborting the entire proxy install.
    local al_help
    if ! al_help="$(caddy-manager add-accesslist --help 2>/dev/null)"; then
        warn "  caddy-manager does not support 'add-accesslist' — zone restriction skipped." >&2
        warn "  Update caddy-manager to enable per-domain IP allow-lists." >&2
        printf ''
        return 0
    fi

    # A 403 with no body is a blank page, and a blank page is indistinguishable
    # from the service being down — which is what every list on every estate
    # served until now (#696). The text deliberately does NOT name the allowed
    # zones: this body is served to whoever was refused, and the zone names are
    # internal topology. An operator who wants the specifics sets
    # TAPPAAS_ACCESS_DENIED_MESSAGE, or passes --message by hand.
    #
    # Same graceful degrade as Guard 2, one release narrower: the binary is
    # rebuilt from this repo, but a converge can run against a manager from
    # before the flag existed, and an unrecognised argument would fail the whole
    # proxy install for the sake of a sentence.
    local -a msg_arg=()
    if [[ "${al_help}" == *--message* ]]; then
        # No apostrophe in the default: inside "${var:-word}" bash takes it as
        # an opening quote and swallows the rest of the file.
        msg_arg=(--message "${TAPPAAS_ACCESS_DENIED_MESSAGE:-Access to this service is limited to approved networks. Connect from an allowed network, or over the site VPN, and try again.}")
    else
        warn "  caddy-manager has no --message — blocked clients will get an empty 403 body." >&2
    fi

    if ! run_caddy add-accesslist "${al_name}" \
            --clients "${cidrs}" \
            --matcher remote_ip \
            --response-code 403 \
            "${msg_arg[@]}" \
            --description "${description} (allowed zones)" \
            --no-ssl-verify; then
        error "Failed to create/update Caddy access list ${al_name}" >&2
        return 1
    fi

    printf '%s' "${al_name}"
}

# proxy_split_horizon_target <domain> [zones_file]
#
# Echo the split-horizon DNS target for a published name. This is a THIN
# WRAPPER — the rule lives in one place, `network-manager split-horizon-target`
# (ADR-021 D5), and every writer calls it rather than re-deriving the address.
#
# It used to derive the address here, from the module's primary authorized
# CLIENT zone (#504, ADR-005 §6), while acme-setup.sh and environment-manager
# each derived it from a SERVICE zone. Three transcriptions of one rule, and on
# a live site they disagreed (#577). ADR-021 D2 replaced the rule itself: the
# answer is the DMZ gateway, for every caller, always — reachability is the
# firewall's caddy-reach rule (D3) and authorization is Caddy's ACL plus the
# identity gate, neither of which belongs in a DNS answer.
#
# stdout carries only the IP. Exit code is the interface, and callers MUST tell
# the two failures apart (ADR-021 R3):
#   0  published    → stdout is the address to register
#   3  unpublished  → no public DNS for this name: no cert, nothing to serve.
#                     A supported configuration, NOT an error.
#   1  error        → the site cannot express an answer (e.g. no dmz zone).
proxy_split_horizon_target() {
    local domain="$1" zones_file="${2:-}"
    local -a args=(split-horizon-target "${domain}")
    [[ -n "${zones_file}" ]] && args+=(--zones "${zones_file}")

    # stdout is the address; network-manager writes its diagnostics to stderr.
    # For 0 and 3 they are detail — the caller reports the outcome in its own
    # words — so they go to [Debug]; an error's diagnostics pass through as-is.
    # Captured without tripping `set -e` on the exits that are the contract.
    local out rc=0 err
    err="$(mktemp)"
    out="$(network-manager "${args[@]}" 2>"${err}")" || rc=$?
    if [[ ${rc} -eq 0 || ${rc} -eq 3 ]]; then
        # >&2: this function's stdout is the address its callers capture.
        while IFS= read -r _l; do debug "  ${_l}" >&2; done < "${err}"
    else
        cat "${err}" >&2
    fi
    rm -f "${err}"
    [[ ${rc} -eq 0 ]] && printf '%s' "${out}"
    return ${rc}
}

# proxy_unbound_add <host> <domain> <ip> <description>
#
# Register a name's own inside record (see unbound_set_inside_name): a wildcard
# record it lies below, from a site before per-name DNS, is replaced first.
proxy_unbound_add() {
    unbound_set_inside_name "$1.$2" "$3" "$4"
}

# proxy_register_dns <fqdn> <description>
#
# Give a published name its own inside record, pointing at the DMZ gateway
# (from the one resolver), whatever the environment's dnsMode: inside DNS is one
# record per published name, and everything else is answered by public DNS.
# Returns 0 written, 3 the name is not published (its record, if any, removed),
# 1 failed (warned). Uses $ZONES_FILE when set.
proxy_register_dns() {
    local fqdn="$1" desc="$2" gw rc=0
    gw="$(proxy_split_horizon_target "${fqdn}" "${ZONES_FILE:-}")" || rc=$?
    case ${rc} in
        0)
            if proxy_unbound_add "${fqdn%%.*}" "${fqdn#*.}" "${gw}" "${desc}"; then
                debug "  ${GN}✓${CL} inside DNS ${fqdn} -> ${gw} (Unbound)"
                return 0
            fi
            warn "  Could not register ${fqdn} in Unbound — register manually:"
            warn "    unbound-manager --no-ssl-verify add '${fqdn%%.*}' '${fqdn#*.}' '${gw}'"
            return 1 ;;
        3)
            # Not published: its record is "none" — remove one that is there, so
            # a caller gets NXDOMAIN rather than a Caddy holding no certificate.
            unbound_prune_host_override "${fqdn%%.*}" "${fqdn#*.}"
            return 3 ;;
        *)
            warn "  Could not derive the inside address for ${fqdn} — register DNS manually"
            return 1 ;;
    esac
}

# proxy_public_records <module> <primary-fqdn> <env-domain> <dns_mode>
#
# Public DNS (experimental): under per-service, the module's names — the primary,
# each proxyRoutes name and each proxyAliases entry — get their public A/AAAA
# records through the DNS provider registered for their domain
# (`ca-manager record converge`). With no provider, or one without a record
# driver, ca-manager says the records are made by hand and nothing else changes.
# A new record is waited for at every authoritative server (up to 2 minutes:
# Simply.com publishes its zones in batches, ~35 s seen, and to its servers one
# after another), so the public check, the published verdict and Caddy's
# HTTP-01 that follow see it, whichever server they ask. Never fails the caller.
# Reads $JSON.
proxy_public_records() {
    local module="$1" primary="$2" env_domain="$3" dns_mode="$4" out rc=0 n
    [[ "${dns_mode}" == "per-service" ]] || return 0
    command -v ca-manager >/dev/null 2>&1 || return 0
    ca-manager record converge --help >/dev/null 2>&1 || return 0
    local -a names=("${primary}")
    while IFS= read -r n; do [[ -n "${n}" ]] && names+=("${n}"); done < <(jq -r --arg d "${env_domain}" \
        '(.proxyRoutes // [] | .[] | ((.domain // "") | ascii_downcase) as $x | if $x != "" then $x else .name + "." + $d end),
         (.proxyAliases // [] | .[] | ascii_downcase)' <<<"${JSON:-null}" 2>/dev/null)
    out="$(ca-manager record converge --owner "${module}" "${names[@]}" 2>&1)" || rc=$?
    # rc 3: no provider or driver, or no public address — the records are by hand,
    # which the public check below reports if the name has none.
    if [[ ${rc} -eq 3 ]]; then _ca_relay debug "${out}"; return 0; fi
    _ca_relay info "${out}"
    [[ ${rc} -eq 1 ]] && warn "  public DNS for ${module} not fully written (see above) — the public check below decides what is published"
    # Every name with a new A record is waited for, not only the primary: a new
    # route next to a hand-made primary was ordered from the CA before Simply had
    # published it, and the CA's NXDOMAIN sent Caddy to its fallback issuer.
    local -a fresh=() waiting=()
    local n
    mapfile -t fresh < <(sed 's/\x1b\[[0-9;]*m//g' <<<"${out}" | sed -n 's/^.*✓ public \([^ ]*\) A .*$/\1/p' | sort -u)
    [[ ${#fresh[@]} -gt 0 ]] || return 0
    local i
    for i in $(seq 1 24); do
        waiting=()
        for n in "${fresh[@]}"; do public_a_record_everywhere "${n}" >/dev/null 2>&1 || waiting+=("${n}"); done
        [[ ${#waiting[@]} -eq 0 ]] && return 0
        sleep 5
    done
    warn "  the authoritative servers do not answer the new record of ${waiting[*]} yet"
    return 0
}

# proxy_public_records_remove <module> — the module's public records go (only
# the ones TAPPaaS made). Never fails the caller.
proxy_public_records_remove() {
    local module="$1" out
    command -v ca-manager >/dev/null 2>&1 || return 0
    ca-manager record converge --help >/dev/null 2>&1 || return 0
    out="$(ca-manager record converge --owner "${module}" 2>&1)" \
        || warn "  could not remove the public DNS records of ${module} (ca-manager record list)"
    _ca_relay info "${out}"
    return 0
}

# _ca_relay <info|debug> <output> — ca-manager's lines in the caller's log: its
# warnings stay warnings, the rest at the given level.
_ca_relay() {
    local level="$1" l
    [[ -n "$2" ]] || return 0
    while IFS= read -r l; do
        l="$(sed 's/\x1b\[[0-9;]*m//g' <<<"${l}")"
        case "${l}" in
            "[Warning] "*) warn "${l#\[Warning\] }" ;;
            *) "${level}" "${l}" ;;
        esac
    done <<<"$2"
}

# proxy_add_routes <description> <domain> <upstream> [<dns_mode>]
#
# Publish the module's additional proxyRoutes (#597). Each {name, port} entry in
# the module config becomes a route <name>.<domain> → <upstream>:<port> with its
# own description "<description>#<name>" (the primary keeps the bare
# "<description>"). Handlers are keyed by description, so a distinct one per route
# is what stops route N from overwriting route 1's handler.
#
# An entry with a `domain` (a full name) is published on that name instead of
# <name>.<domain>: a name in another domain, as the primary's proxyDomain can be.
# It gets its own inside record and public record like any route; outside the
# environment's domain the environment's wildcard does not cover it, so Caddy
# gets its certificate by HTTP-01, which needs the name's public record.
#
# A route may declare its own proxyAllowedZones (ADR-023 D2, #643): it then gets
# its own access list, tappaas-<module>#<route>. Without one it inherits the
# module's access list (ACL_ARGS), as before. Routes take TLS/domain settings
# (CADDY_DOMAIN_ARGS) from the caller, and the proxyUpstream* upstream flags from
# the module config. Each route FQDN also gets its own inside record, like the
# primary. Finally any previously-published route no
# longer declared is swept (prefix prune) — an empty proxyRoutes removes them all.
#
# Reads the module config from $JSON. Uses caller globals: MODULE, MODULE_JSON,
# ZONES_FILE, ACL_ARGS, CADDY_DOMAIN_ARGS.
proxy_add_routes() {
    local description="$1" domain="$2" upstream="$3"

    # Upstream flags, re-derived from the module config so a route gets them even
    # in code paths (update) that do not build them for the primary handler.
    local -a tls_args=() http1_args=() preserve_args=()
    [[ "$(get_config_value 'proxyUpstreamTls' 'false')" == "true" ]] && tls_args=(--upstream-tls)
    [[ "$(get_config_value 'proxyUpstreamHttp1' 'false')" == "true" ]] && http1_args=(--upstream-http1)
    [[ "$(get_config_value 'proxyPreserveHost' 'false')" == "true" ]] && preserve_args=(--preserve-host)

    # The split-horizon gateway is the same for every route (same module/zones);
    # resolved once, on the first route that needs it — a module without
    # proxyRoutes never asks. An unpublished domain (rc 3) leaves gw empty and
    # the per-route override below is skipped, as for the primary handler.
    local gw="" gw_looked=0

    local -a keep_fqdns=() keep_lists=() route_acl_args=() route_zones=()
    # Lists the routes' path rules keep (tappaas-<module>#<route>:<zones>): they
    # share the route lists' prefix, so the route-list prune below must keep them.
    PATH_RULE_LISTS=()
    local name port zones_json access_json own_domain fqdn route_desc route_acl reg_rc
    local -a route_domain_args=()
    # Fields joined by US (\x1f), not tab: bash merges consecutive tabs, so an
    # absent zones field (empty) would shift the rules into its place.
    while IFS=$'\x1f' read -r name port zones_json access_json own_domain; do
        [[ -z "${name}" ]] && continue
        # A malformed entry is a config error — fail loudly rather than push
        # broken config to Caddy.
        if [[ ! "${name}" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]]; then
            die "Invalid proxyRoutes name '${name}' (must be a DNS label)"
        fi
        if [[ ! "${port}" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
            die "Invalid proxyRoutes port '${port}' for '${name}' (must be 1-65535)"
        fi
        if [[ -n "${own_domain}" && ! "${own_domain}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
            die "Invalid proxyRoutes domain '${own_domain}' for '${name}' (must be a full host name)"
        fi
        fqdn="${own_domain:-${name}.${domain}}"
        route_desc="${description}#${name}"
        route_domain_args=("${CADDY_DOMAIN_ARGS[@]+"${CADDY_DOMAIN_ARGS[@]}"}")
        if [[ "${fqdn}" != *".${domain}" && ${#route_domain_args[@]} -gt 0 ]]; then
            debug "  ${fqdn} is outside ${domain}: its own certificate by HTTP-01, not the environment's"
            route_domain_args=()
        fi

        # This route's own zones, or the module's list.
        route_acl_args=("${ACL_ARGS[@]+"${ACL_ARGS[@]}"}")
        if [[ -n "${zones_json}" ]]; then
            mapfile -t route_zones < <(jq -r '.[]' <<< "${zones_json}")
            [[ ${#route_zones[@]} -gt 0 ]] || die "proxyRoutes '${name}': proxyAllowedZones is empty — leave it out to inherit the module's, or name who may reach it"
            route_acl="$(proxy_zone_access_list "${MODULE}" "tappaas-${MODULE}#${name}" "${ZONES_FILE}" "${route_desc}" "${route_zones[@]}")" \
                || die "proxyRoutes '${name}': its proxyAllowedZones cannot be resolved (see above)"
            route_acl_args=()
            if [[ -n "${route_acl}" ]]; then
                route_acl_args=(--access-list "${route_acl}")
                # Only the module's own lists are pruned; tappaas-none is shared.
                [[ "${route_acl}" == "tappaas-${MODULE}#"* ]] && keep_lists+=(--keep "${route_acl}")
            fi
            # The #643 trap: a second name for the SAME port, more open than the
            # primary, publishes the whole app under that name.
            if [[ "${port}" == "${PROXY_PORT:-}" && ${#ACL_ARGS[@]} -gt 0 && -z "${route_acl}" ]]; then
                warn "  proxyRoutes '${name}' serves the primary port ${port} to the internet while the module itself is restricted — the whole app is public under ${fqdn}"
            fi
        fi
        keep_fqdns+=(--keep "${fqdn}")
        debug "  Additional route: ${BL}${fqdn}${CL} -> ${BL}${upstream}:${port}${CL} (${route_desc})"

        if [[ -n "${own_domain}" ]]; then
            # A name of its own: its inside record follows its own public one,
            # as the primary's does (none while it has no public record).
            reg_rc=0
            proxy_register_dns "${fqdn}" "${route_desc}" || reg_rc=$?
            [[ ${reg_rc} -eq 3 ]] && warn "    ${fqdn} has no public DNS record: no certificate until it has one"
        else
            if (( ! gw_looked )); then
                gw="$(proxy_split_horizon_target "${domain}" "${ZONES_FILE}" || true)"
                gw_looked=1
            fi
            if [[ -n "${gw}" ]]; then
                proxy_unbound_add "${name}" "${domain}" "${gw}" "${route_desc}" \
                    || warn "    Could not register ${fqdn} in Unbound (register manually)"
            else
                warn "    No inside address for ${fqdn} — register DNS manually"
            fi
        fi

        run_caddy add-domain "${fqdn}" \
            --description "${route_desc}" \
            "${route_domain_args[@]+"${route_domain_args[@]}"}" \
            --no-ssl-verify || die "Failed to create Caddy domain ${fqdn}"

        run_caddy add-handler "${fqdn}" \
            --upstream "${upstream}" \
            --port "${port}" \
            --description "${route_desc}" \
            "${route_acl_args[@]+"${route_acl_args[@]}"}" \
            "${tls_args[@]+"${tls_args[@]}"}" \
            "${http1_args[@]+"${http1_args[@]}"}" \
            "${preserve_args[@]+"${preserve_args[@]}"}" \
            --no-ssl-verify || die "Failed to create Caddy handler ${fqdn}"

        # This route's path rules (ADR-023), against its own zones or the module's.
        proxy_add_path_rules "${MODULE}" "${route_desc}" "${fqdn}" "${upstream}" "${port}" \
            "tappaas-${MODULE}#${name}" "${access_json:-[]}" "${zones_json:-$(jq -c '.proxyAllowedZones // null' <<< "${JSON}")}" \
            -- "${tls_args[@]+"${tls_args[@]}"}" "${http1_args[@]+"${http1_args[@]}"}" "${preserve_args[@]+"${preserve_args[@]}"}"
    done < <(echo "${JSON}" | jq -rc '.proxyRoutes // [] | .[]
        | [.name, (.port|tostring), (if .proxyAllowedZones == null then "" else (.proxyAllowedZones|tojson) end),
           ((.proxyAccess // [])|tojson), ((.domain // "") | ascii_downcase)] | join("\u001f")')

    # Sweep any route this module previously published but no longer declares.
    # Empty keep list (no proxyRoutes) removes every "<description>#*" route.
    debug "  Pruning undeclared routes for ${MODULE} (prefix '${description}#')..."
    proxy_prune_domains --description-prefix "${description}#" \
        "${keep_fqdns[@]+"${keep_fqdns[@]}"}" \
        --no-ssl-verify || warn "Could not prune undeclared routes for ${MODULE} (non-fatal)"
    # …and the access lists of routes that no longer declare their own zones.
    # After the handlers above, so none still points at what is deleted.
    local l
    for l in "${PATH_RULE_LISTS[@]+"${PATH_RULE_LISTS[@]}"}"; do keep_lists+=(--keep "${l}"); done
    proxy_prune_route_lists "${MODULE}" "${keep_lists[@]+"${keep_lists[@]}"}"
}

# proxy_add_aliases <description> <canonical-fqdn> <env-domain> <dns_mode>
#
# Publish the module's proxyAliases: other names (www.<x>, an apex, an old name)
# that answer with a redirect to the canonical proxyDomain, path and query kept.
# Each alias is its own Caddy domain with description "<description>@<alias>"
# (the '@' keeps them apart from proxyRoutes' '#' and path handles' ' '), so the
# prefix prune at the end removes any alias no longer declared.
#
# TLS: the environment's certificate when it covers the alias (wildcard, local),
# otherwise Caddy's own HTTP-01 certificate - which needs a public A record, so an
# alias without one is not published (warned, skipped), as for the primary.
# An alias below the environment's domain gets its own inside record, like the
# primary; any other alias (an apex, another domain) gets none — a record at a
# domain itself would hide its MX and TXT records — so inside the site it is
# reached by proxyDomain.
#
# Reads $JSON, $VCFG and $ENVIRONMENT; sets CHANGES_MADE=true when it adds or
# removes an alias route.
proxy_add_aliases() {
    local description="$1" canonical="$2" env_domain="$3" dns_mode="$4"
    local -a keep=() tls_args=()
    local alias refid="" rc existing out
    mapfile -t _aliases < <(echo "${JSON}" | jq -r '.proxyAliases // [] | .[]')
    if [[ ${#_aliases[@]} -gt 0 ]]; then
        refid="$(jq -r '.tlsCertRefid // ""' <<<"${VCFG:-"{}"}" 2>/dev/null || true)"
        [[ -z "${refid}" ]] && refid="$(cert_refid_for_env "${ENVIRONMENT:-$(default_environment_name)}" 2>/dev/null || true)"
        existing="$(caddy-manager list --no-ssl-verify 2>/dev/null || true)"
    fi
    for alias in "${_aliases[@]+"${_aliases[@]}"}"; do
        alias="${alias,,}"
        [[ "${alias}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] \
            || die "Invalid proxyAliases entry '${alias}' (must be a full host name, e.g. www.example.org)"
        [[ "${alias}" == "${canonical,,}" ]] && die "proxyAliases '${alias}' is the module's own proxyDomain"
        tls_args=()
        if [[ "${dns_mode}" != "per-service" && -n "${refid}" ]] && proxy_wildcard_covers "${alias}" "${env_domain}"; then
            tls_args=(--custom-certificate "${refid}")
        else
            rc=0; public_a_record "${alias}" >/dev/null || rc=$?
            if [[ ${rc} -eq 1 ]]; then
                warn "  alias ${alias} has no public DNS A record - not published (create the record, then update the module)"
                continue
            fi
        fi
        keep+=(--keep "${alias}")
        grep -qE "^[[:space:]]+${alias//./\\.}[[:space:]]+\[" <<<"${existing}" || CHANGES_MADE=true
        debug "  Alias: ${BL}${alias}${CL} -> https://${canonical}"
        run_caddy add-domain "${alias}" --description "${description}@${alias}" \
            "${tls_args[@]+"${tls_args[@]}"}" --no-ssl-verify || die "Failed to create Caddy domain ${alias}"
        run_caddy add-handler "${alias}" --redir "https://${canonical}" \
            --description "${description}@${alias}" --no-ssl-verify || die "Failed to create the redirect for ${alias}"
        if [[ -n "${env_domain}" && "${alias}" == *".${env_domain,,}" ]]; then
            proxy_register_dns "${alias}" "${description}@${alias}" || true
        fi
    done
    debug "  Pruning undeclared aliases for ${MODULE:-?} (prefix '${description}@')..."
    out="$(caddy-manager prune-domains --description-prefix "${description}@" "${keep[@]+"${keep[@]}"}" --no-ssl-verify 2>&1)" \
        || { warn "Could not prune undeclared aliases (non-fatal)"; return 0; }
    while IFS= read -r alias; do
        [[ -n "${alias}" ]] || continue
        info "  Retired alias ${alias}"
        CHANGES_MADE=true  # shellcheck disable=SC2034  # read by the caller
    done < <(sed -n 's/^Deleted stale domain: //p' <<<"${out}")
    # A redirect handler can outlive its alias domain: rename a module back
    # (proxyDomain=old, alias old dropped) and the primary takes over the Caddy
    # domain 'old', so the domain prune above no longer sees it — but the
    # '<description>@old' redirect stays on it and sends 'old' to the new name.
    # Prune the alias handlers too, keeping the declared ones.
    if caddy-manager prune-handlers --help >/dev/null 2>&1; then
        local -a keep_h=()
        local k
        for ((k = 1; k < ${#keep[@]}; k += 2)); do keep_h+=(--keep "${description}@${keep[k]}"); done
        out="$(caddy-manager prune-handlers --description-prefix "${description}@" \
            "${keep_h[@]+"${keep_h[@]}"}" --no-ssl-verify 2>&1)" \
            || { warn "Could not prune stale alias redirects (non-fatal)"; return 0; }
        while IFS= read -r alias; do
            [[ -n "${alias}" ]] || continue
            info "  Retired the redirect ${alias}"
            # shellcheck disable=SC2034  # read by the caller
            CHANGES_MADE=true
        done < <(sed -n "s/^  Handler '\(.*\)' deleted.*/\1/p" <<<"${out}")
    fi
    return 0
}

# proxy_path_rules_check <rules-json> — validate a route's proxyAccess (ADR-023
# D2). Prints the problems, one per line; empty output means valid. Pure.
proxy_path_rules_check() {
    jq -r '
        if type != "array" then "proxyAccess must be a list of {paths, zones} rules"
        else
          (.[] | select(type != "object") | "a rule must be an object with paths and zones"),
          (.[] | select(type == "object") |
             (if ((.paths // []) | length) == 0 then "a rule has no paths" else empty end),
             (if ((.zones // []) | length) == 0 then "a rule has no zones — delete it instead" else empty end),
             (if ((.zones // []) | index("none")) != null then "none inside a rule admits no one — delete the rule instead" else empty end),
             (if .identityGate == false and (((.description // "") | tostring | gsub("^\\s+|\\s+$"; "")) | length) == 0
                then "a rule with identityGate false needs a description: who calls these paths and why they cannot sign in" else empty end),
             ((.paths // [])[] | tostring |
                if (startswith("/") | not) then "path \(.) must start with /"
                elif test("\\s") then "path \(.) contains whitespace"
                elif . == "/" or . == "/*" then "path \(.) is the whole route — set the route'"'"'s proxyAllowedZones instead"
                else empty end)),
          ([.[] | select(type == "object") | (.paths // [])[]] | group_by(.) | map(select(length > 1) | .[0])[]
             | "path \(.) is in two rules")
        end' <<< "$1"
}

# proxy_add_path_rules <module> <route-desc> <fqdn> <upstream> <port> <list-base>
#                      <rules-json> <route-zones-json> [-- <upstream flags>...]
# A route's path rules (proxyAccess, ADR-023 D1/D4): one handle per path, before
# the route's catch-all, with the rule's own access list (none for internet) —
# never a domain-level list (invariant I1). The handle's forward-auth follows the
# route's catch-all unless the rule says identityGate false. Path handles and
# rule lists no longer declared are pruned. Rule lists are named from their
# content, <list-base>:<zones sorted, joined by +>, so reordering rules churns
# nothing. Dies on an invalid rule.
proxy_add_path_rules() {
    local module="$1" route_desc="$2" fqdn="$3" upstream="$4" port="$5" base="$6" rules="$7" rzones_json="$8"
    shift 8; [[ "${1:-}" == "--" ]] && shift
    local -a up_args=("$@")
    [[ -n "${rules}" && "${rules}" != "null" ]] || rules="[]"

    local problems
    problems="$(proxy_path_rules_check "${rules}")"
    [[ -z "${problems}" ]] || die "proxyAccess on ${fqdn}: ${problems//$'\n'/; }"

    local n; n="$(jq 'length' <<< "${rules}")"
    if (( n > 0 )) && ! caddy-manager add-handler --help 2>/dev/null | grep -q -- '--path'; then
        die "proxyAccess on ${fqdn} needs a caddy-manager with add-handler --path — rebuild it (refresh-control-plane.sh)"
    fi

    local -a keep_desc=() keep_lists=() rzones=() rpaths=() acl_args=() gate_args=()
    local i path acl lname gate desc
    for (( i = 0; i < n; i++ )); do
        mapfile -t rzones < <(jq -r --argjson i "${i}" '.[$i].zones | map(tostring) | sort | .[]' <<< "${rules}")
        mapfile -t rpaths < <(jq -r --argjson i "${i}" '.[$i].paths[]' <<< "${rules}")
        gate="$(jq -r --argjson i "${i}" '.[$i].identityGate | if . == false then "off" else "route" end' <<< "${rules}")"
        if [[ -n "${rzones_json}" && "${rzones_json}" != "null" ]] \
           && [[ "$(jq -c 'map(tostring) | sort' <<< "${rzones_json}")" == "$(printf '%s\n' "${rzones[@]}" | jq -R . | jq -sc .)" ]]; then
            warn "  proxyAccess on ${fqdn}: a rule's zones equal the route's own — it changes nothing"
        fi
        lname="${base}:$(IFS=+; echo "${rzones[*]}")"
        acl="$(proxy_zone_access_list "${module}" "${lname}" "${ZONES_FILE}" "${route_desc} paths" "${rzones[@]}")" \
            || die "proxyAccess on ${fqdn}: a rule's zones cannot be resolved (see above)"
        acl_args=(); [[ -n "${acl}" ]] && { acl_args=(--access-list "${acl}"); keep_lists+=(--keep "${acl}"); PATH_RULE_LISTS+=("${acl}"); }
        gate_args=(--forward-auth-like "${route_desc}"); [[ "${gate}" == "off" ]] && gate_args=(--no-forward-auth)
        for path in "${rpaths[@]}"; do
            desc="${route_desc} ${path}"
            keep_desc+=(--keep "${desc}")
            debug "  Path rule: ${BL}${fqdn}${path}${CL} → ${acl:-anyone}${gate:+ (gate: ${gate})}"
            run_caddy add-handler "${fqdn}" --upstream "${upstream}" --port "${port}" \
                --description "${desc}" --path "${path}" \
                "${acl_args[@]+"${acl_args[@]}"}" "${gate_args[@]}" \
                "${up_args[@]+"${up_args[@]}"}" \
                --no-ssl-verify || die "Failed to create the path handle ${fqdn}${path}"
        done
    done

    # Prune what is no longer declared — the handles first, so no list is in use.
    if caddy-manager prune-handlers --help >/dev/null 2>&1; then
        caddy-manager prune-handlers --description-prefix "${route_desc} " \
            "${keep_desc[@]+"${keep_desc[@]}"}" --no-ssl-verify >/dev/null \
            || warn "Could not prune undeclared path handles of ${fqdn} (non-fatal)"
        caddy-manager prune-accesslists --name-prefix "${base}:" \
            "${keep_lists[@]+"${keep_lists[@]}"}" --no-ssl-verify >/dev/null \
            || warn "Could not prune undeclared path-rule lists of ${fqdn} (non-fatal)"
    fi
}

# proxy_prune_route_lists <module> [--keep <list>]... — delete the module's
# per-route access lists (tappaas-<module>#*) that are not kept. Non-fatal; a
# caddy-manager without the verb is reported, not failed.
proxy_prune_route_lists() {
    local module="$1"; shift
    if ! caddy-manager prune-accesslists --help >/dev/null 2>&1; then
        debug "  caddy-manager has no prune-accesslists — per-route lists not pruned" >&2
        return 0
    fi
    caddy-manager prune-accesslists --name-prefix "tappaas-${module}#" "$@" --no-ssl-verify >/dev/null \
        || warn "Could not prune undeclared route access lists for ${module} (non-fatal)"
}

# proxy_unpublish <module> <proxy-domain> <environment-domain> <module-json>
#
# Removes everything network:proxy publishes for a module: its handler, access
# list, domain, extra proxyRoutes, aliases, and their inside DNS records. The
# one removal path — delete-service uses it to delete a module, install/update
# to withdraw one that is not published
# (#778): a per-service name with no public A record gets no certificate, so a
# Caddy route for it only makes Caddy fail ACME on every reload (and spend Let's
# Encrypt's failed-validation allowance) while serving no one. Every step is
# idempotent; a step that fails warns and the rest still run. The caller runs
# `caddy-manager reconfigure` afterwards.
# _caddy_detail <caddy-manager args…> — caddy-manager's own progress lines
# ("Handler … not found — nothing to delete", "Deleting handler …") are detail
# on every update of an unpublished module: debug. On failure they are printed.
_caddy_detail() {
    local out rc=0
    out="$(caddy-manager "$@" 2>&1)" || rc=$?
    if (( rc != 0 )); then
        [[ -n "${out}" ]] && printf '%s\n' "${out}" >&2
        return "${rc}"
    fi
    if [[ -n "${out}" ]]; then debug "  caddy-manager ${1}: ${out//$'\n'/; }"; fi
    return 0
}

proxy_unpublish() {
    local module="$1" domain="$2" env_domain="$3" json="$4"
    local desc="TAPPaaS: ${module}"
    _caddy_detail delete-handler --description "${desc}" --no-ssl-verify \
        || warn "Could not delete handler for ${module}"
    # Its path handles (ADR-023), then the lists its path rules used.
    if caddy-manager prune-handlers --help >/dev/null 2>&1; then
        caddy-manager prune-handlers --description-prefix "${desc} " --no-ssl-verify >/dev/null \
            || warn "Could not delete the path handles of ${module}"
        caddy-manager prune-accesslists --name-prefix "tappaas-${module}:" --no-ssl-verify >/dev/null \
            || warn "Could not delete the path-rule lists of ${module}"
    fi
    # The handler first, so nothing references the access list any more.
    caddy-manager delete-accesslist "tappaas-${module}" --no-ssl-verify >/dev/null 2>&1 || true
    if [[ -n "${domain}" ]]; then
        _caddy_detail delete-domain "${domain}" --no-ssl-verify \
            || warn "Could not delete domain ${domain}"
        unbound_prune_host_override "${domain%%.*}" "${domain#*.}"
        # A route from an earlier domain shares the description, not the name.
        proxy_prune_domains --description "${desc}" --keep "${domain}" --no-ssl-verify \
            || warn "Could not delete earlier-domain routes for ${module}"
    else
        warn "Cannot determine proxy domain for ${module} — manual cleanup may be needed"
    fi
    proxy_prune_domains --description-prefix "${desc}#" --no-ssl-verify \
        || warn "Could not delete additional routes for ${module}"
    proxy_prune_domains --description-prefix "${desc}@" --no-ssl-verify \
        || warn "Could not delete the aliases of ${module}"
    proxy_prune_route_lists "${module}"
    proxy_public_records_remove "${module}"
    if [[ -n "${json}" && -n "${env_domain}" ]]; then
        local _rfqdn
        while IFS= read -r _rfqdn; do
            [[ -z "${_rfqdn}" ]] && continue
            unbound_prune_host_override "${_rfqdn%%.*}" "${_rfqdn#*.}"
        done < <(echo "${json}" | jq -r --arg d "${env_domain}" \
            '.proxyRoutes // [] | .[] | ((.domain // "") | ascii_downcase) as $x | if $x != "" then $x else .name + "." + $d end')
    fi
    return 0
}
