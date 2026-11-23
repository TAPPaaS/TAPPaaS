#!/usr/bin/env bash
#
# nat-common.sh — shared helpers for the network:nat service scripts.
#
# Sourced AFTER common-install-routines.sh, so it relies on:
#   - $JSON                 normalized module config (auto-loaded from $1)
#   - get_config_value()    flat config reader
#   - info/warn/error/die   logging functions
#
# A consuming module declares its port-forwards under the network:nat config
# block, which common-install-routines normalizes to a top-level `natRules`
# array:
#
#   "config": {
#     "network:nat": {
#       "natRules": [
#         { "externalPort": 2022, "internalPort": 22, "protocol": "TCP",
#           "description": "SSH" }
#       ]
#     }
#   }
#
# All rules for a module forward to that module's single internal target
# (its `ip`, or the DNS name <vmname>.<zone0>.internal).

# Emit each configured NAT rule as a compact JSON object, one per line.
nat_rules_json() {
    echo "${JSON}" | jq -c '(.natRules // [])[]'
}

# Count configured NAT rules.
nat_rule_count() {
    echo "${JSON}" | jq '(.natRules // []) | length'
}

# The module that is the control plane itself: an operator may expose its SSH
# to the internet as the way in, whatever zone it runs in.
readonly NAT_CONTROL_PLANE_MODULE="tappaas-cicd"

# nat_zone_check <module>
# A port forward brings the internet into the module's zone, so the zone must
# accept that: its pinhole-allowed-from lists `internet` (the dmz does). The
# control plane is the one exception. Dies with what to change; prints nothing
# when the forward is allowed. Read from the effective zones when present.
nat_zone_check() {
    local module="$1" zone zones_file
    [[ "${module}" == "${NAT_CONTROL_PLANE_MODULE}" ]] && return 0
    zone="$(echo "${JSON}" | jq -r '.zone0 // empty')"
    [[ -n "${zone}" ]] || die "${module} has natRules but no zone0 — cannot tell which zone the forward reaches"
    zones_file="${CONFIG_DIR}/zones.effective.json"
    [[ -f "${zones_file}" ]] || zones_file="${CONFIG_DIR}/zones.json"
    if jq -e --arg z "${zone}" '.[$z]["pinhole-allowed-from"] // [] | index("internet")'             "${zones_file}" >/dev/null 2>&1; then
        return 0
    fi
    error "Port forwards for ${module} refused: it runs in zone '${zone}', which does not accept"
    error "  traffic from the internet (its pinhole-allowed-from does not list 'internet')."
    error "  Port forwards reach the dmz only. Install ${module} in the dmz, remove its natRules,"
    error "  or — if '${zone}' is meant to be internet-facing — add 'internet' to it:"
    error "  network-manager modify ${zone} --set 'pinhole-allowed-from=[..., \"internet\"]'"
    die "network:nat: ${module}'s port forwards are not allowed into zone '${zone}'"
}

# Resolve the internal target IP for the module:
#   1. explicit `ip` field (static reservation), else
#   2. DNS resolution of <vmname>.<zone0>.internal
# Echoes the IP on success; returns 1 if it cannot be resolved.
nat_resolve_target() {
    local module="$1" vmname zone ip host
    ip=$(get_config_value 'ip' '')
    if [[ -n "${ip}" && "${ip}" != "null" ]]; then
        echo "${ip}"
        return 0
    fi
    vmname=$(get_config_value 'vmname' '')
    [[ -z "${vmname}" ]] && vmname="${module}"
    zone=$(get_config_value 'zone0' '')
    [[ -z "${zone}" ]] && return 1
    host="${vmname}.${zone}.internal"
    command -v dig &>/dev/null || return 1
    # A guest cluster:vm has just created registers its name only after its first
    # DHCP lease, and network:nat can run before templates:nixos waits for that:
    # coturn's install failed here on a name that resolved seconds later. Wait for
    # it (NAT_DNS_WAIT seconds, default 60), as coturn does for its consumers.
    local waited=0 limit="${NAT_DNS_WAIT:-60}"
    while :; do
        ip=$(dig +short A "${host}" 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1)
        if [[ -n "${ip}" ]]; then
            echo "${ip}"
            return 0
        fi
        (( waited < limit )) || return 1
        sleep 5; waited=$((waited + 5))
    done
}

# Build the idempotency description for a rule (module + rule JSON object).
# Uses the rule's own `description` if present, else "<protocol> <externalPort>".
# Always prefixed with "TAPPaaS: <module> " so cleanup-by-prefix works.
nat_rule_description() {
    local module="$1" rule_json="$2" desc proto ext
    desc=$(echo "${rule_json}" | jq -r '.description // ""')
    if [[ -n "${desc}" ]]; then
        echo "TAPPaaS: ${module} - ${desc}"
        return 0
    fi
    proto=$(echo "${rule_json}" | jq -r '.protocol // "TCP"')
    ext=$(echo "${rule_json}" | jq -r '.externalPort')
    echo "TAPPaaS: ${module} ${proto} ${ext}"
}

# Field accessors for a single rule JSON object.
nat_rule_external_port() { echo "$1" | jq -r '.externalPort'; }
nat_rule_protocol()      { echo "$1" | jq -r '.protocol // "TCP"'; }
# internalPort defaults to externalPort when omitted.
nat_rule_internal_port() { echo "$1" | jq -r '.internalPort // .externalPort'; }

# Delete every port-forward whose description starts with "TAPPaaS: <module>".
# Best-effort; echoes the number of rules removed. Applies once at the end.
nat_purge_module_rules() {
    local module="$1" prefix uuids uuid count=0
    prefix="TAPPaaS: ${module}"
    uuids=$(nat-manager list-rules --no-ssl-verify --json --search "${prefix}" 2>/dev/null \
        | jq -r --arg p "${prefix}" '.[] | select(.description | startswith($p)) | .uuid') || return 0
    for uuid in ${uuids}; do
        if nat-manager delete-rule --no-ssl-verify --uuid "${uuid}" --no-apply >/dev/null 2>&1; then
            count=$((count + 1))
        fi
    done
    if [[ "${count}" -gt 0 ]]; then
        nat-manager apply --no-ssl-verify >/dev/null 2>&1 || true
    fi
    echo "${count}"
}

# ── A module whose mail a satellite relays (mail-relay, ADR-010 §8.4.11) ──────
# A satellite with the mail-relay role names the modules it carries in
# mailRelay.modules. Their forwards land on the satellite tunnel's interface
# (SAT_<NAME>, which the satellite module assigns), addressed to the tunnel's
# home end, and reply through its gateway (SAT_<NAME>_GW) — not on the WAN.
# opnsense_controller/satellite_relay.py derives the same names for
# rules-manager. TAPPAAS_RELAY_EXCLUDE lists satellite instances to ignore (one
# being taken down).
#
# A relayed module never falls back to the WAN: it is relayed when its natVia is
# "satellite" (the satellite sets it on the modules it names) or a satellite's
# config names it, and while no satellite tunnel is ready for it — none names
# it, it is not wired yet, or it is being taken down — its forwards are HELD:
# none at all, rather than on the home line.

# nat_relay_named <module> — every satellite instance whose mail-relay names the
# module, one per line, an excluded one too.
nat_relay_named() {
    local module="$1" f
    for f in "${CONFIG_DIR}"/*.json; do
        [[ -f "${f}" ]] || continue
        jq -e --arg m "${module}" '((.roles // []) | index("mail-relay")) and ((.mailRelay.modules // []) | index($m))' \
            "${f}" >/dev/null 2>&1 && basename "${f}" .json
    done
    return 0
}

# nat_relay_satellite <module> — the instance of the satellite relaying the
# module, or nothing. Dies when two satellites name it.
nat_relay_satellite() {
    local module="$1" inst found=""
    while IFS= read -r inst; do
        [[ -n "${inst}" ]] || continue
        [[ " ${TAPPAAS_RELAY_EXCLUDE:-} " == *" ${inst} "* ]] && continue
        [[ -z "${found}" ]] || die "${module} is relayed by more than one satellite (${found}, ${inst}) — name it in one mailRelay.modules only"
        found="${inst}"
    done < <(nat_relay_named "${module}")
    printf '%s' "${found}"
}

# nat_relay_marked — rc 0 when the loaded module config ($JSON) says natVia
# "satellite": its forwards arrive through a satellite or not at all.
nat_relay_marked() {
    [[ "$(echo "${JSON}" | jq -r '.natVia // "wan"' 2>/dev/null)" == satellite ]]
}

# nat_relay_iface <satellite-instance> / nat_relay_gw <satellite-instance> —
# the tunnel's interface description and gateway, from the satellite's name.
nat_relay_iface() {
    local name n
    name="$(jq -r '.name // empty' "${CONFIG_DIR}/$1.json" 2>/dev/null)"
    n="$(tr '[:lower:]' '[:upper:]' <<< "${name:-$1}" | tr -c 'A-Z0-9\n' '_')"
    printf 'SAT_%s' "${n:0:24}"
}
nat_relay_gw() { printf '%s_GW' "$(nat_relay_iface "$1")"; }
# The tunnel's home end, where the satellite delivers the relayed ports.
nat_relay_dest() { printf '%s' "${SAT_HOME_ADDR:-10.255.0.1}"; }

# nat_relay_iface_present <interface-description> — rc 0 when OPNsense has the
# tunnel assigned as that interface (nat-manager resolves it).
nat_relay_iface_present() {
    command -v nat-manager >/dev/null 2>&1 || return 1
    nat-manager resolve-interface --no-ssl-verify --name "$1" >/dev/null 2>&1
}

# nat_where <module> — sets NAT_IFACE, NAT_DEST, NAT_REPLY_TO and NAT_VIA (a
# label for messages): the WAN, or the relaying satellite's tunnel. For a
# relayed module with no tunnel ready, NAT_HOLD says why and NAT_VIA is "held":
# the caller creates no forward at all.
# shellcheck disable=SC2034  # read by the service scripts that source this
nat_where() {
    local module="$1" sat named
    NAT_HOLD=""
    sat="$(nat_relay_satellite "${module}")" || exit 1
    named="$(nat_relay_named "${module}" | paste -sd' ' -)"
    if [[ -n "${sat}" ]]; then
        NAT_IFACE="$(nat_relay_iface "${sat}")"
        NAT_DEST="$(nat_relay_dest)"
        NAT_REPLY_TO="$(nat_relay_gw "${sat}")"
        NAT_VIA="satellite ${sat}"
        nat_relay_iface_present "${NAT_IFACE}" \
            || NAT_HOLD="satellite ${sat} has no tunnel interface ${NAT_IFACE} on the firewall yet (it is wired by: module-manager module update ${sat})"
    elif [[ -n "${named}" ]]; then
        NAT_HOLD="satellite ${named// /, } is being taken down"
    elif nat_relay_marked; then
        NAT_HOLD="its natVia is satellite, and no satellite relays it (name it in a satellite's mailRelay.modules, or --set natVia=wan to forward it on the WAN)"
    else
        NAT_IFACE="wan"; NAT_DEST="wanip"; NAT_REPLY_TO=""; NAT_VIA="WAN"
    fi
    if [[ -n "${NAT_HOLD}" ]]; then
        NAT_IFACE=""; NAT_DEST=""; NAT_REPLY_TO=""; NAT_VIA="held"
    fi
    return 0
}

# ── natDomain: the forwarded ports' public name, inside the site ────────────
# Inside DNS is one record per published name, and everything else resolves
# publicly. A module that serves another protocol than HTTP names its public
# name in natDomain; inside the site that name resolves to the module's own
# address, so the name (and its certificate) works from inside and outside. The
# record's description marks it as this module's, so only its own is removed.

nat_inside_desc() { printf 'TAPPaaS: %s natDomain' "$1"; }

# nat_inside_name_value — the module's natDomain, lower-case, no trailing dot.
nat_inside_name_value() {
    local n
    n="$(echo "${JSON}" | jq -r '.natDomain // empty')"
    n="${n,,}"
    printf '%s' "${n%.}"
}

# nat_prune_inside_name <module> [<keep-fqdn>]
# Remove this module's natDomain records, except <keep-fqdn>.
nat_prune_inside_name() {
    local module="$1" keep="${2:-}" desc h z
    desc="$(nat_inside_desc "${module}")"
    command -v unbound-manager >/dev/null 2>&1 || return 0
    while read -r h z; do
        [[ -n "${h}" ]] || continue
        [[ "${h}.${z}" == "${keep}" ]] && continue
        unbound_prune_owned "${h}" "${z}" "${desc}"
        info "  ${module}: inside name ${h}.${z} removed"
    done < <(unbound-manager --no-ssl-verify list 2>/dev/null | awk -v d="${desc}" '
        NR > 1 {
            s = $0
            for (i = 0; i < 4; i++) sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+/, "", s)
            sub(/[[:space:]]+$/, "", s)
            if (s == d && $3 == "A") print tolower($1), tolower($2)
        }')
}

# nat_inside_name <module> <target-ip>
# Point the module's natDomain at <target-ip> inside the site (or remove its
# record when it has none). Warns and goes on when it cannot: the forwards do
# not depend on it.
nat_inside_name() {
    local module="$1" target="$2" name vmname proxied
    if [[ -f "${FIREWALL_JSON:-}" && "$(jq -r '.firewallType // "opnsense"' "${FIREWALL_JSON}" 2>/dev/null)" == "NONE" ]]; then
        name="$(nat_inside_name_value)"
        [[ -n "${name}" ]] && warn "  ${module}: no OPNsense — point ${name} at ${target} in your inside DNS yourself"
        return 0
    fi
    name="$(nat_inside_name_value)"
    nat_prune_inside_name "${module}" "${name}"
    [[ -n "${name}" ]] || return 0
    if [[ ! "${name}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
        warn "  ${module}: natDomain '${name}' is not a host name — no inside name"
        return 0
    fi
    proxied="$(echo "${JSON}" | jq -r '(.dependsOn // []) | index("network:proxy") // empty')"
    if [[ -n "${proxied}" ]]; then
        vmname="$(get_config_value 'vmname' "${module}")"
        if [[ "$(module_public_domain "${vmname}" "$(get_config_value 'environment' '')" "${JSON}")" == "${name}" ]]; then
            warn "  ${module}: natDomain ${name} is also its reverse-proxy name, which points at the proxy — give the forwarded ports a name of their own"
            return 0
        fi
    fi
    if [[ ! "${target}" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
        warn "  ${module}: no IPv4 address for ${name} (target '${target}') — no inside name"
        return 0
    fi
    if ! command -v unbound-manager >/dev/null 2>&1; then
        warn "  unbound-manager not on PATH — register manually: ${name} -> ${target}"
        return 0
    fi
    if unbound_set_inside_name "${name}" "${target}" "$(nat_inside_desc "${module}")"; then
        debug "  inside DNS ${name} -> ${target} (Unbound)"
    else
        warn "  ${module}: could not register ${name} -> ${target} in Unbound — register manually:"
        warn "    unbound-manager --no-ssl-verify add '${name%%.*}' '${name#*.}' '${target}'"
    fi
}
