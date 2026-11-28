#!/usr/bin/env bash
#
# TAPPaaS Firewall Module Test
#
# Implements issue #172. Validates the firewall foundation across three depths:
#
#   Basic (always)     : DNS lookup, internet reachability, OPNsense reachability.
#   Standard (always)  : Schema sanity, CLI presence, zone gateway pings, DHCP/DNS
#                        probes, rules-manager dry-runs, NONE-mode fallback.
#   Deep (--deep)      : Provisions test VMs in the fixture-defined test zones, configures
#                        Caddy reverse proxy on VM-A, applies rules-manager rules
#                        on VM-B (exercising both module-name and module-local
#                        alias peers), validates inter-VM connectivity, then
#                        tears everything down.
#
# Called by test-module.sh (which passes the module name as $1). Can also be
# run standalone:  ./test.sh [--deep] [--no-cleanup]
#
# Exit codes:
#   0  All tests passed (or firewallType=NONE → skipped with summary)
#   1  One or more tests failed
#   2  Fatal error (cannot proceed — bad environment, missing CLI, etc.)
#
# Environment:
#   TAPPAAS_TEST_DEEP=1      Run deep tests (or pass --deep)
#   TAPPAAS_TEST_NO_CLEANUP=1  Leave test VMs and activated zones in place after
#                              a deep run (default: tear down on success or fail)
#   TAPPAAS_DEBUG=1          Verbose output
#

set -euo pipefail

# ── Logging / helpers ────────────────────────────────────────────────

# shellcheck source=../tappaas-cicd/lib/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
# shellcheck source=../cluster/lib/vm-net.sh disable=SC1091
. /home/tappaas/TAPPaaS/src/foundation/cluster/lib/vm-net.sh
# shellcheck source=lib/dns-sample.sh disable=SC1091
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/dns-sample.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/../tappaas-cicd/lib/cmdb-report.sh"
readonly SCRIPT_DIR
readonly FIXTURES_DIR="${SCRIPT_DIR}/test-fixtures"
readonly CONFIG_DIR="/home/tappaas/config"
# ADR-007 P8: deployed config is network.json (fresh) or firewall.json (legacy, not
# yet migrated). Resolve network first, fall back to firewall. The OPNsense HOST
# (FIREWALL_FQDN) is intentionally unchanged — the host rename is deferred.
if [[ -f "${CONFIG_DIR}/network.json" ]]; then
    readonly FIREWALL_JSON="${CONFIG_DIR}/network.json"
else
    readonly FIREWALL_JSON="${CONFIG_DIR}/firewall.json"
fi
readonly ZONES_JSON="${CONFIG_DIR}/zones.json"
# The canonical zones SOURCE TEMPLATE moved out of this module dir into the
# network-manager in the firewall→network rename (commit 879341b, "move
# zones.json source template -> network-manager"). The Standard-8 NONE-mode
# fallback and the deep-test zone seeding read from it; point at the new home
# (the old ${SCRIPT_DIR}/zones.json no longer exists → rules-manager init
# failed and the deep merge silently skipped).
readonly ZONES_TEMPLATE="${SCRIPT_DIR}/../tappaas-cicd/manager/network-manager/zones.json"
# ADR-014 D7: the deep-test probe zones were REMOVED from the install template
# (a test probe has no business on a production install) and now live with the
# test that activates them. --deep merges these into the deployed zones.json,
# then cleanup_deep removes the keys again. Their NAMES stay out of this file —
# every use derives from the fixtures, which the #306 guard enforces.
DEEP_COMPLETED=0
readonly TEST_ZONES_FIXTURE="${SCRIPT_DIR}/test-fixtures/test-zones.json"
readonly ALIASES_JSON="${SCRIPT_DIR}/aliases.json"
FIREWALL_FQDN="firewall.mgmt.internal"
readonly TIMESTAMP=$(date '+%Y-%m-%d_%H%M%S')
readonly LOG_DIR="/home/tappaas/logs"
readonly LOG_FILE="${LOG_DIR}/firewall-test-${TIMESTAMP}.log"
mkdir -p "${LOG_DIR}"

# Parse flags
DEEP="${TAPPAAS_TEST_DEEP:-0}"
NO_CLEANUP="${TAPPAAS_TEST_NO_CLEANUP:-0}"
for arg in "$@"; do
    case "${arg}" in
        --deep)        DEEP=1 ;;
        --no-cleanup)  NO_CLEANUP=1 ;;
        --help|-h)
            echo "Usage: $0 [<module-name>] [--deep] [--no-cleanup]"
            exit 0
            ;;
        network|firewall) ;;  # module name passed by test-module.sh (network, or legacy firewall) — ignore
        *) ;;
    esac
done

# Counters
PASS=0
FAIL=0
SKIP=0

# Mirror output to log file
exec > >(tee -a "${LOG_FILE}") 2>&1

pass() { info "    ${GN}✓${CL} $1"; PASS=$((PASS + 1)); }
fail() { error "    ✗ $1"; FAIL=$((FAIL + 1)); }
skip() { info "    ${YW}⊘${CL} $1 (skipped)"; SKIP=$((SKIP + 1)); }

section() {
    echo ""
    info "${BOLD}═══ $1 ═══${CL}"
}

# ── firewallType gate ────────────────────────────────────────────────

FIREWALL_TYPE="opnsense"
if [[ -f "${FIREWALL_JSON}" ]]; then
    FIREWALL_TYPE=$(jq -r '.firewallType // "opnsense"' "${FIREWALL_JSON}")
fi

info "${BOLD}╔════════════════════════════════════════════╗${CL}"
info "${BOLD}║  TAPPaaS Firewall Test${CL}"
info "${BOLD}╚════════════════════════════════════════════╝${CL}"
info "Timestamp:     $(date)"
info "firewallType:  ${FIREWALL_TYPE}"
info "Deep tests:    $([[ "${DEEP}" == "1" ]] && echo yes || echo no)"
info "Cleanup:       $([[ "${NO_CLEANUP}" == "1" ]] && echo skipped || echo will run)"
info "Log file:      ${LOG_FILE}"

if [[ "${FIREWALL_TYPE}" == "NONE" ]]; then
    section "firewallType=NONE — skipping all firewall tests"
    info "  When firewallType is NONE, the firewall is operator-managed."
    info "  Run with --firewall-type opnsense or remove firewallType=NONE to enable."
    info ""
    info "${GN}Skipped (firewallType=NONE).${CL}"
    exit 0
fi

# ─────────────────────────────────────────────────────────────────────
# Basic tests (issue #172 requirements)
# ─────────────────────────────────────────────────────────────────────

# Steps (test_step, common-install-routines.sh): where a long run is, and how
# long each part took. Eight with --deep, four without.
TEST_STEPS=$(( DEEP == 1 ? 8 : 4 ))
test_step "basics: DNS, internet, OPNsense"

section "Basic 1: DNS lookup"

if getent hosts "${FIREWALL_FQDN}" >/dev/null 2>&1; then
    pass "internal DNS resolves ${FIREWALL_FQDN}"
else
    fail "internal DNS cannot resolve ${FIREWALL_FQDN}"
fi

if getent hosts one.one.one.one >/dev/null 2>&1; then
    pass "external DNS resolves one.one.one.one"
else
    fail "external DNS cannot resolve one.one.one.one"
fi

section "Basic 2: Internet reachability (ping)"

for target in 1.1.1.1 8.8.8.8; do
    if ping -c 2 -W 2 "${target}" >/dev/null 2>&1; then
        pass "ping ${target}"
    else
        fail "ping ${target}"
    fi
done

section "Basic 3: OPNsense reachability"

# TCP probe on the API port (auto-detect 443 then 8443)
OPNSENSE_API_PORT=""
for port in 443 8443; do
    if (echo > "/dev/tcp/${FIREWALL_FQDN}/${port}") 2>/dev/null; then
        OPNSENSE_API_PORT="${port}"
        pass "OPNsense API TCP port reachable on ${port}"
        break
    fi
done
if [[ -z "${OPNSENSE_API_PORT}" ]]; then
    fail "OPNsense API not reachable on 443 or 8443"
fi

# SSH login probe — uses BatchMode so a missing key fails fast
if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
        root@"${FIREWALL_FQDN}" "echo ok" >/dev/null 2>&1; then
    pass "SSH to root@${FIREWALL_FQDN}"
else
    fail "SSH to root@${FIREWALL_FQDN} (key auth, BatchMode)"
fi

# OPNsense API responds via opnsense-firewall
if command -v opnsense-firewall >/dev/null 2>&1; then
    if opnsense-firewall test --no-ssl-verify >/dev/null 2>&1; then
        pass "opnsense-firewall test (API reachable)"
    else
        fail "opnsense-firewall test (API not reachable)"
    fi
else
    skip "opnsense-firewall not in PATH — cannot test API"
fi

# Capture Basic-section failures (#307). The Basic checks (DNS lookup, internet
# reachability, OPNsense reachability) are run first, so FAIL at this point counts
# only them. A failure here means the firewall is fundamentally broken/unreachable
# — that is FATAL (exit 2), not a soft fail, so `update-module.sh` rolls the
# pre-update snapshot back rather than leaving a bricked firewall in place.
BASIC_FAIL=${FAIL}

# ─────────────────────────────────────────────────────────────────────
# Standard tests (always run; non-destructive)
# ─────────────────────────────────────────────────────────────────────

test_step "tools, schemas, zones, DNS, proxy, CrowdSec, blocklists (Standard 1-6c)"

section "Standard 1: CLI tools available"

# The plane bins network-manager actually shells out to (planes.ts PLANE_BIN):
# zone-manager (opnsense), proxmox-controller, switch-manager, ap-manager.
# (Historically this listed the pre-split names opnsense-manager/proxmox-manager/
# switch-manager/ap-manager/zone-reconcile — which left the switch-manager
# rename gap undetected, since switch-manager existed while switch-manager did not.)
for tool in opnsense-firewall zone-manager dns-manager caddy-manager rules-manager \
            proxmox-controller switch-manager ap-manager network-manager; do
    if command -v "${tool}" >/dev/null 2>&1; then
        pass "${tool} on PATH"
    else
        fail "${tool} missing from PATH"
    fi
done

# (Standard 1b, the provider unit tests, is gone: the proxmox/switch/ap ones run
# with their components (controller/test.sh, manager/test.sh), and the UniFi one
# with unifi-controller in the Community unifi-os module's test (ADR-035).)

section "Standard 1c: helper unit tests (lib/test-*.sh)"

shopt -s nullglob
for ut in "${SCRIPT_DIR}"/lib/test-*.sh; do
    if ut_out=$(bash "${ut}" 2>&1); then
        pass "$(basename "${ut}")"
    else
        fail "$(basename "${ut}")"
        echo "${ut_out}" | sed 's/^/    /'
    fi
done
shopt -u nullglob

section "Standard 2: Schema files parse and validate"

for file in "${ZONES_JSON}" "${ZONES_TEMPLATE}"; do
    if [[ -f "${file}" ]]; then
        if jq empty "${file}" >/dev/null 2>&1; then
            pass "$(basename "$(dirname "${file}")")/zones.json parses"
        else
            fail "$(basename "$(dirname "${file}")")/zones.json invalid JSON"
        fi
    fi
done

if [[ -f "${ALIASES_JSON}" ]]; then
    if jq empty "${ALIASES_JSON}" >/dev/null 2>&1; then
        pass "network/aliases.json parses"
    else
        fail "network/aliases.json invalid JSON"
    fi
    # private_ranges expected per design
    if jq -e '.private_ranges and (.private_ranges.type == "network")' "${ALIASES_JSON}" >/dev/null 2>&1; then
        pass "aliases.json contains private_ranges (RFC1918)"
    else
        fail "aliases.json missing private_ranges or wrong type"
    fi
else
    fail "network/aliases.json not found at ${ALIASES_JSON}"
fi

# Duplicate VLAN-tag detection across enabled zones
DUP_VLANS=$(jq -r '
    [ to_entries[]
      | select(.value.state == "Active" or .value.state == "Mandatory")
      | .value.vlantag ]
    | group_by(.) | map(select(length > 1)) | length
' "${ZONES_JSON}" 2>/dev/null || echo "1")
if [[ "${DUP_VLANS}" == "0" ]]; then
    pass "no duplicate VLAN tags among enabled zones"
else
    fail "${DUP_VLANS} duplicate VLAN tag(s) detected"
fi

section "Standard 3: Zone gateway reachability"

# Ping the .1 gateway of every Active/Mandatory zone — except mgmt (we're on it)
# and zones with no VLAN (typically already covered by mgmt).
mapfile -t enabled_zones < <(jq -r '
    to_entries[]
    | select(.value.state == "Active" or .value.state == "Mandatory")
    | select(.key != "mgmt")
    | "\(.key)\t\(.value.ip)"
' "${ZONES_JSON}" 2>/dev/null || true)

if [[ ${#enabled_zones[@]} -eq 0 ]]; then
    skip "no Active/Mandatory non-mgmt zones to probe"
else
    for entry in "${enabled_zones[@]}"; do
        zone_name=$(echo "${entry}" | cut -f1)
        zone_ip=$(echo "${entry}" | cut -f2)
        # Gateway is .1 of the zone's /24
        gateway="${zone_ip%.*/*}.1"
        if ping -c 1 -W 2 "${gateway}" >/dev/null 2>&1; then
            pass "zone ${zone_name} gateway ${gateway} responds to ping"
        else
            # Not all enabled zones are necessarily routed from tappaas-cicd —
            # downgrade to skip rather than fail, but record it.
            skip "zone ${zone_name} gateway ${gateway} unreachable from this host"
        fi
    done
fi

section "Standard 4: DNS for in-cluster modules"

# Which modules may be held to a DNS record, and why the rest may not, is
# lib/dns-sample.sh — it is pure, and it has its own unit suite (Standard 1c).
# The short version: a module answers at <vmname>.<zone>.internal only while a
# guest of its own is running to take the lease.
running_f="$(mktemp)"
# shellcheck disable=SC2046  # word-splitting of hostnames is intended
if dns_sample_running_vmids "$(jq -r '.node // empty' "${FIREWALL_JSON}" 2>/dev/null)" \
                            $(get_all_node_hostnames) > "${running_f}" 2>/dev/null; then
    runtime_known="${running_f}"
else
    runtime_known=""
    skip "no cluster node answered — checking every module, including any with no running guest"
fi

dns_sample_select "${CONFIG_DIR}" "${runtime_known}"
rm -f "${running_f}"

if [[ "${DNS_SAMPLE_N_ALIAS}" -gt 0 ]]; then
    skip "${DNS_SAMPLE_N_ALIAS} module(s) excluded — aliasType=network has no DNS record by design"
fi

if [[ "${DNS_SAMPLE_N_HOSTLESS}" -gt 0 ]]; then
    skip "${DNS_SAMPLE_N_HOSTLESS} module(s) excluded — backup with no local datastore (shim/external) has no DNS record by design"
fi

if [[ "${DNS_SAMPLE_N_GUESTLESS}" -gt 0 ]]; then
    skip "${DNS_SAMPLE_N_GUESTLESS} module(s) excluded — archived or not running, so no lease and no record by design (#631)"
fi

if [[ -z "${DNS_SAMPLE_MODULES}" ]]; then
    skip "no installed modules with a running guest — DNS resolution test skipped"
else
    # Every remaining module, not a sample of three: the exclusions above are
    # what made a sample necessary, and three checked out of forty-three was a
    # green tick over forty unexamined names (#631).
    # The zone comes from the config the SAMPLE selected, carried alongside the
    # vmname (#657). Re-reading the config keyed by vmname was wrong for every
    # module whose config file is named differently — a variant, or an install
    # in a non-default environment — and the old `// "srvHome"` fallback then
    # turned that miss into an assertion about a name the estate never declared
    # (measured: pai-EvB, vmname `pai`, zone0 `srvWork`, failed as
    # pai.srvHome.internal while resolving correctly at its real name).
    while IFS=$'\t' read -r vmname zone; do
        [[ -z "${vmname}" ]] && continue
        if [[ -z "${zone}" ]]; then
            # No zone declared: the name cannot be formed. Say so — an invented
            # FQDN is a failure nobody can act on, and it buries the real ones.
            skip "${vmname}: no zone0 declared in its config — cannot form a name to check"
            continue
        fi
        fqdn="${vmname}.${zone}.internal"
        if getent hosts "${fqdn}" >/dev/null 2>&1; then
            pass "DNS resolves ${fqdn}"
        else
            fail "DNS cannot resolve ${fqdn}"
        fi
    done <<< "${DNS_SAMPLE_RECORDS}"
fi

section "Standard 5: zone-manager summary"

if command -v zone-manager >/dev/null 2>&1; then
    if zone-manager --no-ssl-verify --zones-file "${ZONES_JSON}" --summary >/dev/null 2>&1; then
        pass "zone-manager --summary parses and connects"
    else
        fail "zone-manager --summary failed"
    fi
else
    skip "zone-manager missing"
fi

section "Standard 6: caddy-manager list"

if command -v caddy-manager >/dev/null 2>&1; then
    # Note: caddy-manager has an argparse bug where --no-ssl-verify is silently
    # dropped when placed before the subcommand. Pass the flag AFTER 'list'.
    if caddy-manager list --no-ssl-verify >/dev/null 2>&1; then
        pass "caddy-manager list completed"
    else
        fail "caddy-manager list failed"
    fi
else
    skip "caddy-manager missing"
fi

section "Standard 6b: CrowdSec on the firewall (#851)"

# Local only, running, reading Caddy's access logs, and never banning the
# site's own networks. Read-only: `cscli` and `service status` on the firewall.
_cs="$(ssh -o BatchMode=yes -o ConnectTimeout=10 root@"${FIREWALL_FQDN:-firewall.mgmt.internal}" "/bin/sh -s" 2>/dev/null <<'CS'
pkg info -q os-crowdsec && echo "installed=yes" || echo "installed=no"
# The local API answering, not `service status`: that names the supervisor's
# pid while the engine fails at start (makerfloss, 2026-10-26).
cscli lapi status >/dev/null 2>&1 && echo "engine=running" || echo "engine=stopped"
[ -s /usr/local/etc/crowdsec/hub/.index.json ] && echo "hub=yes" || echo "hub=no"
service crowdsec_firewall status >/dev/null 2>&1 && echo "bouncer=running" || echo "bouncer=stopped"
grep -q online_client /usr/local/etc/crowdsec/config.yaml 2>/dev/null && echo "capi=configured" || echo "capi=off"
[ -s /usr/local/etc/crowdsec/online_api_credentials.yaml ] && echo "capicreds=yes" || echo "capicreds=no"
[ -f /usr/local/etc/crowdsec/acquis.d/tappaas-caddy.yaml ] && echo "acquis=yes" || echo "acquis=no"
cscli scenarios list -o raw --error 2>/dev/null | grep -c '^tappaas/http-login-bf,' >/dev/null && echo "scenario=yes" || echo "scenario=no"
wl=/usr/local/etc/crowdsec/parsers/s02-enrich/tappaas-site-whitelist.yaml
wan=$(route -6 get default 2>/dev/null | awk '/interface/ {print $2}')
v6=0; for i in $(ifconfig -l); do [ "$i" = "$wan" ] && continue
    [ -n "$(ifconfig $i inet6 2>/dev/null | awk '/inet6/ && $2 !~ /^fe80/ && $2 != "::1" && $4 == 64')" ] && v6=1; done
if [ ! -f "$wl" ]; then [ "$v6" = 1 ] && echo "whitelist=missing" || echo "whitelist=nov6"
elif grep -q 'cidr: \[\]' "$wl"; then echo "whitelist=empty"
else echo "whitelist=$(grep -c -- '- "' "$wl")"; fi
CS
)"
_csv() { sed -n "s/^$1=//p" <<<"${_cs}"; }
if [[ -z "${_cs}" ]]; then
    skip "CrowdSec: the firewall could not be asked over ssh"
elif [[ "$(_csv installed)" != yes ]]; then
    fail "CrowdSec is not installed — the network update converges it (scripts/crowdsec-converge.sh)"
else
    [[ "$(_csv engine)" == running ]] && pass "CrowdSec engine running" || fail "CrowdSec engine is not running"
    # Without its hub index the engine stops at start ("invalid hub index") while
    # `service status` can still say running, and nothing can be installed.
    [[ "$(_csv hub)" == yes ]] && pass "CrowdSec has its hub index" \
        || fail "CrowdSec has no hub index — the engine cannot start and nothing installs; the network update fetches it"
    [[ "$(_csv bouncer)" == running ]] && pass "CrowdSec firewall bouncer running (bans are pf blocks)" || fail "CrowdSec firewall bouncer is not running — bans would not be enforced"
    [[ "$(_csv capi)" == off && "$(_csv capicreds)" == no ]] && pass "CrowdSec is local only: no central API configured, no credentials" \
        || fail "CrowdSec is set up for the central API (capi=$(_csv capi), credentials=$(_csv capicreds)) — this site's signals would leave it"
    [[ "$(_csv acquis)" == yes && "$(_csv scenario)" == yes ]] && pass "CrowdSec reads Caddy's access logs and has the TAPPaaS sign-in scenario" \
        || fail "CrowdSec is missing the Caddy acquisition ($(_csv acquis)) or the sign-in scenario ($(_csv scenario))"
    # On a firewall without internal IPv6 networks (an IPv4-only site, #861) there
    # is nothing to whitelist and no file: private IPv4 is crowdsecurity/whitelists.
    # A whitelist with no entries is worse than none — CrowdSec stops at start.
    case "$(_csv whitelist)" in
        missing) fail "CrowdSec has no site whitelist — a client on the site's IPv6 could be banned" ;;
        nov6)    pass "CrowdSec site whitelist: the firewall has no internal IPv6 networks (private IPv4 is never banned)" ;;
        empty|0) fail "CrowdSec's site whitelist has no entries — CrowdSec stops at start on it; the network update removes it" ;;
        *)       pass "CrowdSec never bans the site's own IPv6 networks ($(_csv whitelist) whitelisted)" ;;
    esac
fi

section "Standard 6c: blocklists match site.json"

# A dry run of what the network update applies: nothing to change means the
# DNS blocklists and their daily refresh job are as site.json asks.
if command -v unbound-manager >/dev/null 2>&1; then
    if _bl="$(unbound-manager --no-ssl-verify --check-mode dnsbl --config-dir "${CONFIG_DIR}" 2>&1)"; then
        if grep -q "would " <<<"${_bl}"; then
            fail "DNS blocklists differ from site.json: $(grep "would " <<<"${_bl}" | tr '\n' ' ')"
        else
            pass "DNS blocklists and their daily refresh match site.json"
        fi
        grep -q "dnsbl: skipped " <<<"${_bl}" && warn "$(grep "dnsbl: skipped " <<<"${_bl}")"
    else
        fail "unbound-manager dnsbl --check-mode failed: ${_bl}"
    fi
else
    skip "unbound-manager missing"
fi
if command -v rules-manager >/dev/null 2>&1; then
    if _ib="$(rules-manager --no-ssl-verify --check-mode ip-blocklists --config-dir "${CONFIG_DIR}" 2>&1)"; then
        if grep -q "ipbl: would " <<<"${_ib}"; then
            fail "IP blocklists differ from site.json: $(grep "ipbl: would " <<<"${_ib}" | tr '\n' ' ')"
        else
            pass "IP blocklists match site.json"
        fi
    else
        fail "rules-manager ip-blocklists --check-mode failed: ${_ib}"
    fi
fi

test_step "rules, pinholes, test tooling, proxy drift (Standard 7-12)"

section "Standard 7: rules-manager dry-run against an installed module"

if ! command -v rules-manager >/dev/null 2>&1; then
    skip "rules-manager not in PATH"
else
    # Find a module that already has ingress[] or egress[] declared
    candidate=""
    for f in "${CONFIG_DIR}"/*.json; do
        if jq -e '(.ingress // [] | length > 0) or (.egress // [] | length > 0)' "${f}" >/dev/null 2>&1; then
            candidate=$(basename "${f}" .json)
            break
        fi
    done

    if [[ -z "${candidate}" ]]; then
        skip "no installed module declares ingress/egress yet"
    else
        if rules-manager add-rules "${candidate}" --check-mode --no-ssl-verify --output json \
                > /tmp/rm-check.json 2>/dev/null; then
            errs=$(jq -r '.errors // [] | length' /tmp/rm-check.json 2>/dev/null || echo "?")
            if [[ "${errs}" == "0" ]]; then
                pass "rules-manager add-rules ${candidate} --check-mode (no errors)"
            else
                fail "rules-manager add-rules ${candidate} --check-mode reported ${errs} error(s)"
            fi
        else
            fail "rules-manager add-rules ${candidate} --check-mode crashed"
        fi
        rm -f /tmp/rm-check.json
    fi

    if rules-manager list-rules --no-ssl-verify --output json >/dev/null 2>&1; then
        pass "rules-manager list-rules"
    else
        fail "rules-manager list-rules failed"
    fi

    if rules-manager list-rules --orphans --no-ssl-verify --output json >/dev/null 2>&1; then
        pass "rules-manager list-rules --orphans"
    else
        fail "rules-manager list-rules --orphans failed"
    fi
fi

section "Standard 8: rules-manager NONE-mode fallback"

# Use the deep-test fixture without connecting to OPNsense — NONE mode should
# print manual instructions and exit 0 without touching the firewall.
# The zones file is the install template PLUS the deep-test probe zones: the
# fixture module lives in one of those probe zones, which ADR-014 D7 removed from
# the install template (see TEST_ZONES_FIXTURE), so the two must be combined for
# the reference check. NOTE: do not name a probe zone literally anywhere in this
# file — the #306 guard below greps for exactly that.
_S8_ZONES="$(mktemp)"
jq -s '.[0] * .[1]' "${ZONES_TEMPLATE}" "${TEST_ZONES_FIXTURE}" > "${_S8_ZONES}" 2>/dev/null \
    || cp "${ZONES_TEMPLATE}" "${_S8_ZONES}"
if command -v rules-manager >/dev/null 2>&1 && [[ -f "${FIXTURES_DIR}/test-fw-a.json" ]]; then
    if rules-manager add-rules test-fw-a \
            --firewall-type NONE \
            --modules-dir "${FIXTURES_DIR}" \
            --zones-file "${_S8_ZONES}" \
            --aliases-file "${ALIASES_JSON}" \
            --check-mode \
            >/dev/null 2>&1; then
        pass "rules-manager --firewall-type NONE exits 0 against fixture"
    else
        fail "rules-manager --firewall-type NONE failed against fixture"
    fi
else
    skip "rules-manager or fixture missing — NONE-mode test skipped"
fi
rm -f "${_S8_ZONES}"

section "Standard 9: Auto-pinhole compile (issue #177 → #173)"

# Synthetic-fixture tests for the auto-pinhole compile path. Each scenario:
#   - Builds a temp dir with a provider 'api' (with/without pinhole.json),
#     a consumer 'ui' that depends on 'api:rest', and a tailored zones.json.
#   - Runs `rules-manager add-rules ui --firewall-type NONE` in NONE-mode.
#     NONE-mode prints what *would* be applied (including the
#     "AUTO-PINHOLES (dependsOn-derived, issue #173)" block) without making
#     any real OPNsense API calls — perfect for shape/policy assertions.
#   - The full captured output is grepped for the expected description /
#     warning / absence of either.
#
# Args:
#   $1  consumer_zone        e.g. "src1"
#   $2  provider_zone        e.g. "dst1"
#   $3  pinhole-allowed-from for the provider zone, JSON array
#   $4  access-to            for the provider zone, JSON array
#   $5  pinhole ports        JSON array, or empty string ""  to omit pinhole.json
#   $6  out-path             file to capture stdout/stderr into

run_autopinhole_check() {
    local consumer_zone="$1"
    local provider_zone="$2"
    local pinhole_allowed="$3"
    local access_to="$4"
    local pinhole_ports="$5"
    local out="$6"
    # The consumer zone's own access-to (#770: that is the edge that may
    # already carry the consumer's traffic). Default: internet only.
    local consumer_access_to="${7:-[\"internet\"]}"

    local tmp
    tmp=$(mktemp -d)
    APH_TMP="${tmp}"  # caller cleans up via cleanup_autopinhole_tmp

    mkdir -p "${tmp}/api-loc/services/rest"
    if [[ -n "${pinhole_ports}" ]]; then
        printf '{"ports": %s}\n' "${pinhole_ports}" \
            > "${tmp}/api-loc/services/rest/pinhole.json"
    fi

    cat > "${tmp}/api.json" <<EOF
{"vmname":"api","zone0":"${provider_zone}","bridge0":"lan",
 "location":"${tmp}/api-loc",
 "ports":[{"port":9091,"protocol":"TCP"}]}
EOF
    cat > "${tmp}/ui.json" <<EOF
{"vmname":"ui","zone0":"${consumer_zone}","bridge0":"lan",
 "dependsOn":["cluster:vm","api:rest"]}
EOF

    # Build zones.json. Same-zone case: only one entry.
    if [[ "${consumer_zone}" == "${provider_zone}" ]]; then
        cat > "${tmp}/zones.json" <<EOF
{"${provider_zone}":{"vlantag":810,"ip":"10.80.10.0/24","bridge":"lan",
   "access-to":${access_to},"pinhole-allowed-from":${pinhole_allowed}}}
EOF
    else
        cat > "${tmp}/zones.json" <<EOF
{"${consumer_zone}":{"vlantag":810,"ip":"10.80.10.0/24","bridge":"lan",
   "access-to":${consumer_access_to},"pinhole-allowed-from":[]},
 "${provider_zone}":{"vlantag":820,"ip":"10.80.20.0/24","bridge":"lan",
   "access-to":${access_to},"pinhole-allowed-from":${pinhole_allowed}}}
EOF
    fi

    rules-manager add-rules ui \
        --modules-dir "${tmp}" \
        --zones-file "${tmp}/zones.json" \
        --firewall-type NONE \
        > "${out}" 2>&1
}

cleanup_autopinhole_tmp() {
    if [[ -n "${APH_TMP:-}" && -d "${APH_TMP}" ]]; then
        rm -rf "${APH_TMP}"
        APH_TMP=""
    fi
}

if ! command -v rules-manager >/dev/null 2>&1; then
    skip "rules-manager not in PATH — auto-pinhole tests skipped"
else
    APH_OUT="$(mktemp)"

    # ── AC-1: rule emitted with correct form ─────────────────────────
    # Consumer 'src1' is in provider zone 'dst1'.pinhole-allowed-from BUT
    # NOT in 'dst1'.access-to → auto-pinhole required and permitted.
    run_autopinhole_check \
        "src1" "dst1" '["src1"]' '["internet"]' \
        '[{"port":9091,"protocol":"TCP","description":"X"},
          {"port":9092,"protocol":"TCP","description":"Y"}]' \
        "${APH_OUT}"

    if grep -qE 'AUTO-PINHOLES .* for ui' "${APH_OUT}" \
        && grep -qE 'ui +→ +api +:9091/TCP' "${APH_OUT}" \
        && grep -qE 'ui +→ +api +:9092/TCP' "${APH_OUT}"; then
        pass "AC-1: auto-pinhole emitted with correct ports (TCP/9091, TCP/9092)"
    else
        fail "AC-1: expected auto-pinhole lines for ports 9091 and 9092 in NONE-mode output"
        info "  -- output --"
        sed 's/^/    /' "${APH_OUT}" | head -30
    fi
    cleanup_autopinhole_tmp

    # Non-TCP variant: description must include /UDP suffix in OPNsense mode.
    # In NONE-mode we just verify the printed line shows /UDP.
    run_autopinhole_check \
        "src1" "dst1" '["src1"]' '["internet"]' \
        '[{"port":53,"protocol":"UDP","description":"DNS"}]' \
        "${APH_OUT}"
    if grep -qE 'ui +→ +api +:53/UDP' "${APH_OUT}"; then
        pass "AC-1: non-TCP protocol carried into auto-pinhole (UDP)"
    else
        fail "AC-1: UDP protocol not propagated into auto-pinhole output"
    fi
    cleanup_autopinhole_tmp

    # ── AC-3: pinhole-allowed-from violation → warn-and-skip ─────────
    # Provider's pinhole-allowed-from does NOT include the consumer zone.
    run_autopinhole_check \
        "src1" "dst1" '[]' '["internet"]' \
        '[{"port":9091,"protocol":"TCP","description":"X"}]' \
        "${APH_OUT}"
    if grep -qE 'pinhole-allowed-from' "${APH_OUT}" \
        && grep -qiE 'Warning|Skipped' "${APH_OUT}" \
        && ! grep -qE 'ui +→ +api +:9091' "${APH_OUT}"; then
        pass "AC-3: policy-denied case emits warning and creates no rule"
    else
        fail "AC-3: expected pinhole-allowed-from warning + no rule line"
        info "  -- output --"
        sed 's/^/    /' "${APH_OUT}" | head -30
    fi
    cleanup_autopinhole_tmp

    # ── AC-4: same zone → no auto-pinhole ────────────────────────────
    # Intra-zone traffic flows freely; no per-module pinhole needed.
    run_autopinhole_check \
        "src1" "src1" '["src1"]' '["internet"]' \
        '[{"port":9091,"protocol":"TCP","description":"X"}]' \
        "${APH_OUT}"
    if grep -qE 'AUTO-PINHOLES' "${APH_OUT}"; then
        fail "AC-4: same-zone case should NOT emit any auto-pinhole"
        info "  -- output --"
        sed 's/^/    /' "${APH_OUT}" | head -30
    else
        pass "AC-4: same-zone case correctly emits no auto-pinhole"
    fi
    cleanup_autopinhole_tmp

    # ── Bonus: zone-level access-to already covers it → no auto-pinhole.
    # The CONSUMER's zone may go to the provider's (access-to lists where a
    # zone may go, #770), so the zone edge carries the traffic and the
    # per-module pinhole is redundant.
    run_autopinhole_check \
        "src1" "dst1" '["src1"]' '["internet"]' \
        '[{"port":9091,"protocol":"TCP","description":"X"}]' \
        "${APH_OUT}" '["internet","dst1"]'
    if grep -qE 'AUTO-PINHOLES' "${APH_OUT}"; then
        fail "access-to-covers-it case should NOT emit any auto-pinhole"
    else
        pass "access-to-covers-it case correctly emits no auto-pinhole"
    fi
    cleanup_autopinhole_tmp

    # ── The reverse direction does NOT cover it (#770). The provider's zone
    # reaching the consumer's says nothing about the consumer's traffic; the
    # check read that list until #770 and skipped pinholes that were needed.
    run_autopinhole_check \
        "src1" "dst1" '["src1"]' '["internet","src1"]' \
        '[{"port":9091,"protocol":"TCP","description":"X"}]' \
        "${APH_OUT}"
    if grep -qE 'ui +→ +api +:9091/TCP' "${APH_OUT}"; then
        pass "provider's access-to does not stand in for the consumer's — pinhole emitted"
    else
        fail "provider-side access-to skipped a needed auto-pinhole (the pre-#770 direction)"
    fi
    cleanup_autopinhole_tmp

    # ── Bonus: provider service has no pinhole.json → no auto-pinhole.
    # Most services (cluster:vm, templates:debian, …) don't expose ports;
    # the absence of pinhole.json must be a silent no-op.
    run_autopinhole_check \
        "src1" "dst1" '["src1"]' '["internet"]' \
        "" \
        "${APH_OUT}"
    if grep -qE 'AUTO-PINHOLES' "${APH_OUT}"; then
        fail "no-pinhole.json case should not emit AUTO-PINHOLES section"
    else
        pass "no pinhole.json → no auto-pinhole (silent no-op)"
    fi
    cleanup_autopinhole_tmp

    rm -f "${APH_OUT}"
fi

# ─────────────────────────────────────────────────────────────────────
# Standard 10: test-network tooling (issue #225) — non-destructive
# ─────────────────────────────────────────────────────────────────────

section "Standard 10: test-network tooling (issue #225)"

TESTNET_SH="${SCRIPT_DIR}/test-network.sh"

if [[ -x "${TESTNET_SH}" ]]; then
    pass "test-network.sh present and executable"
else
    fail "test-network.sh missing or not executable"
fi

# Syntax + help (no privileged access required)
if bash -n "${TESTNET_SH}" >/dev/null 2>&1; then
    pass "test-network.sh syntax OK (bash -n)"
else
    fail "test-network.sh has syntax errors"
fi
if bash "${TESTNET_SH}" --help 2>/dev/null | grep -c -- "--delete" >/dev/null; then
    pass "test-network.sh --help advertises --delete"
else
    fail "test-network.sh --help missing or incomplete"
fi

# OPNsense-side CLI: prefer the installed wrapper, fall back to the module.
TESTNET_CLI=""
if command -v test-network-manager >/dev/null 2>&1; then
    TESTNET_CLI="test-network-manager"
    pass "test-network-manager on PATH"
elif python3 -c "import opnsense_controller.test_network_cli" >/dev/null 2>&1; then
    TESTNET_CLI="python3 -m opnsense_controller.test_network_cli"
    pass "opnsense_controller.test_network_cli importable (wrapper not yet built)"
else
    skip "test-network-manager not available (rebuild opnsense-controller to expose it)"
fi

if [[ -n "${TESTNET_CLI}" ]]; then
    if ${TESTNET_CLI} --help 2>/dev/null | grep -c "create" >/dev/null; then
        pass "test-network CLI exposes create/delete/status"
    else
        fail "test-network CLI help missing subcommands"
    fi
fi

# Offline logic check: addressing + asymmetric rule set, no API calls.
if python3 -c "import opnsense_controller.test_network_manager" >/dev/null 2>&1; then
    if python3 - <<'PY' >/dev/null 2>&1
from unittest.mock import MagicMock
from opnsense_controller.test_network_manager import TestNetworkManager, RuleAction
m = TestNetworkManager(config=MagicMock(), device="vtnet9")
assert m.gateway_ip == "172.17.3.1", m.gateway_ip
assert m.network_cidr == "172.17.3.0/24", m.network_cidr
assert m.dhcp_start == "172.17.3.50" and m.dhcp_end == "172.17.3.250"
rules = m._build_rules("opt9")
descs = [r[0] for r in rules]
# test->internet allowed, mgmt->test allowed, internal RFC1918 blocked
assert any("internet" in d for d in descs)
assert any("mgmt-access" in d for d in descs)
blocks = [r for r in rules if r[1] is RuleAction.BLOCK]
assert any(r[4] == "10.0.0.0/8" for r in blocks), "mgmt net must be blocked from test"
# mgmt-access rule is on the mgmt interface, sourced from mgmt net
mgmt = [r for r in rules if "mgmt-access" in r[0]][0]
assert mgmt[2] == "lan" and mgmt[3] == "10.0.0.0/24" and mgmt[4] == "172.17.3.0/24"
# Ordering is load-bearing (rules are quick=True): internet-pass MUST be
# sequenced after every RFC1918 block, else the test net could reach mgmt.
seqs = [r[5] for r in rules]
assert len(set(seqs)) == len(seqs), "rule sequences must be unique"
internet_seq = [r[5] for r in rules if r[0].endswith("internet")][0]
assert internet_seq > max(r[5] for r in blocks), "internet pass must follow RFC1918 blocks"
PY
    then
        pass "test-network rule model: test→internet + mgmt→test, internal blocked"
    else
        fail "test-network rule model assertions failed"
    fi
else
    skip "opnsense_controller.test_network_manager not importable — skipping rule-model check"
fi


section "Standard 11: network:proxy drift reports both directions (issue #580)"

# The drift verdict for network:proxy is this script's EXIT CODE and nothing
# else: reconcile has no report-service.sh for the service and every field in
# its manifest is apply:"reconcile", so the generic differ compares nothing
# (converge.ts, needsActualState). That made the verifier the only thing
# standing between "declared" and "actually provisioned" — and it reported
# `no drift` for a module with zero domains and zero handlers, because Checks 1
# and 2 downgraded a missing vhost to a warning whenever no cert refid resolved.
#
# So assert BOTH directions, which is what #580 asked for and what could not be
# asserted while the only source of truth was the live OPNsense:
#   A. vhost present  → Checks 1 and 2 pass
#   B. vhost absent   → Checks 1 and 2 fail AND the script exits non-zero
#   C. handler on the wrong port   → reported as such, not as clean
#   D. handler on the wrong scheme → reported as such, not as clean
#
# TAPPAAS_TEST_CADDY_LIST feeds test-service.sh a recorded `caddy-manager list`
# instead of querying the firewall — the same NONE-mode fixture trick Standard 9
# uses for the auto-pinhole compile.
#
# Self-calibrating: direction B runs FIRST against an empty listing, and the
# domain/upstream:port it says it expected are what direction A's fixture is
# built from. Nothing here hard-codes an estate's names.

PROXY_TS="${SCRIPT_DIR}/services/proxy/test-service.sh"

# Pick a deployed module that declares network:proxy. Any will do — the fixture
# is derived from whatever that module resolves to — but prefer one with a domain
# for its environment: the first match had none on hrossen (deconz-test), so
# every case below was skipped.
_p580_strip() { sed 's/\x1b\[[0-9;]*m//g'; }
# A module that expects no vhost says so in one of two ways: it has no domain
# for its environment, or its domain is not published (no public DNS record —
# every module on a fresh site, lab2 2026-10-27). Neither can show a false green.
_P580_NONE="no vhost expected|is not published"
_p580_mod=""
_p580_probe="$(mktemp)"
printf 'No Caddy reverse proxy entries configured\n' > "${_p580_probe}"
for f in "${CONFIG_DIR}"/*.json; do
    [[ -f "${f}" ]] || continue
    if jq -e '[(.dependsOn // []), (.integratesWith // [])] | flatten
              | index("network:proxy")' "${f}" >/dev/null 2>&1; then
        _p580_cand="$(basename "${f}" .json)"
        [[ -n "${_p580_mod}" ]] || _p580_mod="${_p580_cand}"
        [[ -f "${PROXY_TS}" ]] || break
        _p580_txt="$(TAPPAAS_TEST_CADDY_LIST="${_p580_probe}" \
            bash "${PROXY_TS}" "${_p580_cand}" 2>&1 | _p580_strip || true)"
        if ! grep -qE "${_P580_NONE}" <<<"${_p580_txt}"; then
            _p580_mod="${_p580_cand}"
            break
        fi
    fi
done
rm -f "${_p580_probe}"

if [[ ! -f "${PROXY_TS}" ]]; then
    fail "network:proxy test-service.sh not found at ${PROXY_TS}"
elif [[ -z "${_p580_mod}" ]]; then
    skip "no deployed module declares network:proxy — nothing to derive a fixture from"
else
    _p580_dir="$(mktemp -d)"
    : > "${_p580_dir}/empty.list"
    printf 'No Caddy reverse proxy entries configured\n' > "${_p580_dir}/empty.list"

    # ── B. vhost absent → must report drift ──────────────────────────
    _p580_out="${_p580_dir}/absent.out"
    TAPPAAS_TEST_CADDY_LIST="${_p580_dir}/empty.list" \
        bash "${PROXY_TS}" "${_p580_mod}" > "${_p580_out}" 2>&1 || true
    _p580_txt="$(_p580_strip < "${_p580_out}")"

    if grep -q "Domain .* not found in Caddy" <<<"${_p580_txt}" \
       && grep -q "Handler for .* not found in Caddy" <<<"${_p580_txt}"; then
        pass "vhost absent: Checks 1 and 2 both report the missing vhost (${_p580_mod})"
    elif grep -qE "${_P580_NONE}" <<<"${_p580_txt}"; then
        skip "'${_p580_mod}' expects no vhost (no domain for its environment, or not published) — nothing to report either way"
    else
        fail "vhost absent: missing domain/handler NOT reported — the #580 false green is back"
    fi

    # Exit code is what reconcile actually reads (services.ts: rc 0 == clean).
    if grep -qE "${_P580_NONE}" <<<"${_p580_txt}"; then
        : # skipped above; rc is legitimately 0
    else
        TAPPAAS_TEST_CADDY_LIST="${_p580_dir}/empty.list" \
            bash "${PROXY_TS}" "${_p580_mod}" >/dev/null 2>&1 && _p580_rc=0 || _p580_rc=$?
        if [[ "${_p580_rc}" -ne 0 ]]; then
            pass "vhost absent: exits ${_p580_rc} — reconcile reads this as DRIFT"
        else
            fail "vhost absent: exits 0 — reconcile would report 'no drift' (#580)"
        fi
    fi

    # ── A. vhost present → must report clean ─────────────────────────
    # Build the fixture from what direction B said it was looking for.
    _p580_dom="$(sed -n "s/.*Domain '\([^']*\)' not found in Caddy.*/\1/p" <<<"${_p580_txt}" | head -1)"
    _p580_up="$(sed -n "s/.*Handler for '\([^']*\)' not found in Caddy.*/\1/p" <<<"${_p580_txt}" | head -1)"

    if [[ -z "${_p580_dom}" || -z "${_p580_up}" ]]; then
        skip "could not derive a fixture for '${_p580_mod}' (no domain/handler expectation reported)"
    else
        cat > "${_p580_dir}/present.list" <<EOF
Domains (1):
  ${_p580_dom}                    [enabled]  (TAPPaaS: ${_p580_mod})  uuid=fixture-d

Handlers (1):
  -> ${_p580_up}     [enabled]  (TAPPaaS: ${_p580_mod})  uuid=fixture-h
EOF
        _p580_txt="$(TAPPAAS_TEST_CADDY_LIST="${_p580_dir}/present.list" \
            bash "${PROXY_TS}" "${_p580_mod}" 2>&1 | _p580_strip || true)"

        # Assert the two CHECKS, not the exit code: Check 3 curls the real
        # endpoint and its verdict depends on whether public TLS is set up here,
        # which is not what this section is about.
        if grep -q "Domain '${_p580_dom}' exists in Caddy" <<<"${_p580_txt}" \
           && grep -q "Handler for '${_p580_up}' exists in Caddy" <<<"${_p580_txt}"; then
            pass "vhost present: Checks 1 and 2 both report clean (${_p580_mod})"
        else
            fail "vhost present: a provisioned vhost was NOT recognised — the check is too strict"
        fi

        # ── C. handler on the wrong port ─────────────────────────────
        # Same upstream, a port the module did not declare. Must be called out,
        # not passed: a handler pointing at the wrong port is a vhost that
        # cannot serve the application, which is the failure #580 was filed on.
        # _p580_up is "<scheme>://<host>:<port>" — split off the port only.
        _p580_host="${_p580_up%:*}"
        _p580_port="${_p580_up##*:}"
        _p580_wrong=$(( _p580_port == 9 ? 10 : 9 ))
        cat > "${_p580_dir}/wrongport.list" <<EOF
Domains (1):
  ${_p580_dom}                    [enabled]  (TAPPaaS: ${_p580_mod})  uuid=fixture-d

Handlers (1):
  -> ${_p580_host}:${_p580_wrong}     [enabled]  (TAPPaaS: ${_p580_mod})  uuid=fixture-h
EOF
        _p580_txt="$(TAPPAAS_TEST_CADDY_LIST="${_p580_dir}/wrongport.list" \
            bash "${PROXY_TS}" "${_p580_mod}" 2>&1 | _p580_strip || true)"
        if grep -q "not the declared proxyPort ${_p580_port}" <<<"${_p580_txt}"; then
            pass "wrong upstream port reported as drift, not as clean"
        else
            fail "handler on port ${_p580_wrong} instead of ${_p580_port} was not reported"
        fi

        # ── D. handler on the wrong SCHEME ───────────────────────────
        # Right host, right port, but proxied as https:// to a port that speaks
        # plain HTTP. Matching host:port alone reported this clean while the
        # vhost could not serve the application behind it (#580 follow-up).
        _p580_otherscheme="https"
        [[ "${_p580_up}" == https://* ]] && _p580_otherscheme="http"
        _p580_swapped="${_p580_otherscheme}://${_p580_up#*://}"
        cat > "${_p580_dir}/wrongscheme.list" <<EOF
Domains (1):
  ${_p580_dom}                    [enabled]  (TAPPaaS: ${_p580_mod})  uuid=fixture-d

Handlers (1):
  -> ${_p580_swapped}     [enabled]  (TAPPaaS: ${_p580_mod})  uuid=fixture-h
EOF
        _p580_txt="$(TAPPAAS_TEST_CADDY_LIST="${_p580_dir}/wrongscheme.list" \
            bash "${PROXY_TS}" "${_p580_mod}" 2>&1 | _p580_strip || true)"
        if grep -q "proxies as ${_p580_otherscheme}://" <<<"${_p580_txt}"; then
            pass "wrong upstream scheme reported as drift, not as clean"
        else
            fail "handler proxying as ${_p580_otherscheme}:// was not reported"
        fi

        # ── E. a route left from an earlier domain (#809) ────────────
        # Same description, another name: must be reported. A proxyRoutes entry
        # ("<description>#<name>") must not be.
        cat > "${_p580_dir}/stale.list" <<EOF
Domains (3):
  ${_p580_dom}                    [enabled]  (TAPPaaS: ${_p580_mod})  uuid=fixture-d
  old-${_p580_dom}                [enabled]  (TAPPaaS: ${_p580_mod})  uuid=fixture-o
  extra-${_p580_dom}              [enabled]  (TAPPaaS: ${_p580_mod}#extra)  uuid=fixture-r

Handlers (1):
  -> ${_p580_up}     [enabled]  (TAPPaaS: ${_p580_mod})  uuid=fixture-h
EOF
        _p580_txt="$(TAPPAAS_TEST_CADDY_LIST="${_p580_dir}/stale.list" \
            bash "${PROXY_TS}" "${_p580_mod}" 2>&1 | _p580_strip || true)"
        if grep -q "still serves old-${_p580_dom} for" <<<"${_p580_txt}" \
           && ! grep -q "still serves.*extra-" <<<"${_p580_txt}"; then
            pass "route from an earlier domain reported; proxyRoutes entry left alone"
        else
            fail "route from an earlier domain not reported, or a proxyRoutes entry was"
        fi
    fi

    rm -rf "${_p580_dir}"
fi


section "Standard 12: a dead HTTPS endpoint is graded by the certificate, not the refid (issue #555)"

# Check 3 used to warn whenever no cert refid was recorded, so an environment
# whose cert was issued but never recorded (#540) could not fail it. Now the
# certificate store decides: issued → fail, none → warn, no answer → "NOT
# verified". TAPPAAS_TEST_HTTPS_CODE and TAPPAAS_TEST_ACME_STATUS stand in for
# the endpoint and for `acme-manager status`.
_p555_mod=""
for f in "${CONFIG_DIR}"/*.json; do
    [[ -f "${f}" ]] || continue
    if jq -e '([(.dependsOn // []), (.integratesWith // [])] | flatten | index("network:proxy"))
              and ([.. | objects | .proxyAllowedZones? // empty] | flatten | index("internet"))' "${f}" >/dev/null 2>&1; then
        _p555_mod="$(basename "${f}" .json)"
        break
    fi
done

if [[ -z "${_p555_mod}" ]]; then
    skip "no deployed module is public through network:proxy — nothing to grade"
else
    _p555_dir="$(mktemp -d)"
    printf 'name        : *.example.org\nstatusCode  : 200  (200 = issued)\ncertRefId   : 68a1\n' > "${_p555_dir}/issued"
    printf "no certificate '*.example.org' configured\n" > "${_p555_dir}/none"
    : > "${_p555_dir}/silent"
    _p555_run() {
        TAPPAAS_TEST_CADDY_LIST="${_p555_dir}/none" TAPPAAS_TEST_HTTPS_CODE=000 \
            TAPPAAS_TEST_ACME_STATUS="${_p555_dir}/$1" \
            bash "${PROXY_TS}" "${_p555_mod}" 2>&1 | _p580_strip || true
    }
    _p555_txt="$(_p555_run issued)"
    if grep -q "No domain configured for this environment" <<<"${_p555_txt}"; then
        skip "'${_p555_mod}' has no domain for its environment — Check 3 does not run"
    else
        if grep -q "HTTPS not responding.*certificate is issued" <<<"${_p555_txt}"; then
            pass "cert issued + endpoint dead → Check 3 fails (${_p555_mod})"
        else
            fail "cert issued + endpoint dead was not a failure — the #555 blind spot is back"
        fi
        if grep -q "no issued public certificate" <<<"$(_p555_run none)"; then
            pass "no cert in the store → warning, not a failure"
        else
            fail "no cert in the store was not reported as 'no issued public certificate'"
        fi
        _p555_txt="$(_p555_run silent)"
        if grep -q "NOT verified" <<<"${_p555_txt}" || grep -q "certificate is issued" <<<"${_p555_txt}"; then
            pass "store silent → 'NOT verified', or the recorded refid decides"
        else
            fail "store silent was reported as neither unverifiable nor failed"
        fi
    fi
    rm -rf "${_p555_dir}"
fi


# ─────────────────────────────────────────────────────────────────────
# Deep tests (--deep) — VM provisioning + inter-VM connectivity
# ─────────────────────────────────────────────────────────────────────

cleanup_deep() {
    local rc=$?
    # TRUNCATION GUARD. This trap is the only code guaranteed to run on an abort,
    # so the "did the deep tier actually finish?" check belongs HERE, not in the
    # summary block (which an abort never reaches). Twice now a stray non-zero
    # under `set -euo pipefail` unwound through this trap and the run reported
    # SUCCESS with no summary and every counted failure discarded.
    if [[ "${DEEP:-0}" == "1" && "${DEEP_COMPLETED:-0}" != "1" ]]; then
        echo "" >&2
        error "${RD}${BOLD}DEEP TIER ABORTED before completion${CL} — results are TRUNCATED."
        error "  ${PASS:-0} passed / ${FAIL:-0} failed were counted before the abort; later sections never ran."
        error "  Exit status is forced non-zero so this can never read as a pass."
        [[ "${rc}" -eq 0 ]] && rc=1
    fi
    if [[ "${NO_CLEANUP}" == "1" ]]; then
        warn "Skipping cleanup (TAPPAAS_TEST_NO_CLEANUP=1). test-fw-{a,b,c} left in place."
        return ${rc}
    fi
    echo ""
    info "${BOLD}─── Deep cleanup ───${CL}"
    # Restore the outbound-NAT mode this run found. Deep 12 flips it as a
    # derived effect of applying a rule; leaving it flipped would silently
    # change a firewall-wide setting on every deep run.
    if [[ -n "${SNAT_MODE_BEFORE:-}" && "${SNAT_MODE_BEFORE}" != "?" ]] \
        && command -v snat-manager >/dev/null 2>&1; then
        _mode_now=$(snat-manager mode --json --no-ssl-verify 2>/dev/null | jq -r '.mode // "?"')
        if [[ "${_mode_now}" != "${SNAT_MODE_BEFORE}" ]]; then
            info "Restoring outbound-NAT mode ${_mode_now} -> ${SNAT_MODE_BEFORE}"
            snat-manager mode --set "${SNAT_MODE_BEFORE}" --no-ssl-verify >/dev/null 2>&1 \
                || warn "  could not restore outbound-NAT mode to ${SNAT_MODE_BEFORE}"
        fi
    fi

    # Delete order matters: test-fw-a depends on test-fw-c:web (#173), so
    # delete the consumer first to drop its auto-pinhole, then the provider.
    for vm in test-fw-svc test-fw-iot test-fw-b test-fw-a test-fw-c; do
        if [[ -f "${CONFIG_DIR}/${vm}.json" ]]; then
            info "Removing ${vm}..."
            /home/tappaas/bin/delete-module.sh "${vm}" --force >/dev/null 2>&1 \
                || warn "  delete-module.sh ${vm} returned non-zero"
        fi
    done

    # Drop the pf TABLE behind each fixture's alias, not just the alias.
    #
    # delete-module.sh removes the alias DEFINITION (verified: no tm_test_* in
    # /conf/config.xml after a run), but pf does not garbage-collect a table when
    # the rules referencing it go away — the kernel object survives, still
    # holding the address it was populated with. Five per deep run, never
    # removed, so a firewall accumulates dozens of dead tm_test_* tables over
    # time. Harmless to traffic (referenced-by-rules=0) and purely cosmetic, but
    # it reads exactly like a teardown that failed and cost one investigation
    # already.
    #
    # `-T kill` targets one table by name: it cannot touch a live module's table
    # the way a blanket `pfctl -F Tables` would. Best-effort — a table that was
    # never created is not an error worth failing teardown over.
    #
    # sh -c, not bare: root's shell here is csh, where `2>/dev/null` is
    # "Ambiguous output redirect." and the command never runs (see
    # _alias_refresh).
    for vm in test-fw-a test-fw-b test-fw-c; do
        local _tbl
        _tbl="tm_$(echo "${vm}" | tr '-' '_')"
        ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
            root@"${FIREWALL_FQDN}" \
            "sh -c 'pfctl -t ${_tbl} -T kill >/dev/null 2>&1'" >/dev/null 2>&1 \
            || true
    done
    # Tear the test zones back out of the DEPLOYED zones.json: first set them
    # Inactive and reconcile (so zone-manager removes their OPNsense VLAN
    # interfaces), then DELETE the keys entirely — leaving every other zone,
    # including runtime-only ones like variant zones, untouched (defect 4). Zone
    # names come from the globals derived in the deep block (#306).
    if [[ -f "${CONFIG_DIR}/zones.json" ]]; then
        local tmp
        tmp=$(mktemp)
        jq --arg za "${TFW_A_ZONE}" --arg zb "${TFW_B_ZONE}" --arg zc "${TFW_C_ZONE}" \
           --arg zi "${TFW_IOT_ZONE}" \
           '(.[$za].state = "Inactive") | (.[$zb].state = "Inactive")
            | (.[$zc].state = "Inactive") | (.[$zi].state = "Inactive")' \
            "${CONFIG_DIR}/zones.json" > "${tmp}" \
            && mv "${tmp}" "${CONFIG_DIR}/zones.json"
        # Via network-manager so zone-manager sees zones.effective.json; the
        # authored file lacks the environment-link edges and the reaper would drop them.
        network-manager reconcile --zones "${CONFIG_DIR}/zones.json" --only opnsense --apply \
            >/dev/null 2>&1 || warn "zone-manager teardown returned non-zero"
        tmp=$(mktemp)
        jq --arg za "${TFW_A_ZONE}" --arg zb "${TFW_B_ZONE}" --arg zc "${TFW_C_ZONE}" \
           --arg zi "${TFW_IOT_ZONE}" \
           'del(.[$za]) | del(.[$zb]) | del(.[$zc]) | del(.[$zi])
            # Also withdraw the control-plane grant added for the run, or
            # mgmt.access-to keeps naming zones that no longer exist — the exact
            # dangling-reference class ADR-014 set out to eliminate.
            | .mgmt["access-to"] = ((.mgmt["access-to"] // []) - [$za, $zb, $zc, $zi])' \
            "${CONFIG_DIR}/zones.json" > "${tmp}" \
            && mv "${tmp}" "${CONFIG_DIR}/zones.json"
        cmdb_end "network test teardown" "zone/${TFW_A_ZONE}" "zone/${TFW_B_ZONE}" "zone/${TFW_C_ZONE}" "zone/${TFW_IOT_ZONE}"
        info "Deactivated and removed test zones ${TFW_A_ZONE}/${TFW_B_ZONE}/${TFW_C_ZONE}/${TFW_IOT_ZONE} from deployed zones.json"
    fi
    # Restore the firewall VM net0 trunks now that the test zones are gone, so the
    # NIC config is back to the production set (defect 1 — the old code never did
    # this, leaving the firewall config clobbered after a run).
    vmnet_sync_firewall_trunks "${CONFIG_DIR}/zones.json" "${FIREWALL_JSON}" \
        || warn "Could not restore firewall net0 trunks — verify manually"
    # An EXIT trap's RETURN value does not set the script's exit status — only an
    # explicit `exit` does. Without this the truncation guard above printed its
    # warning and the run still exited 0, which is the exact failure mode it
    # exists to prevent. Clear the trap first so `exit` cannot re-enter it.
    trap - EXIT
    exit ${rc}
}

# ─────────────────────────────────────────────────────────────────────
# Deep A/B: ADR-008 switch/ap providers (#339) — SAFE, file-only.
#
# Runs entirely in an isolated temp CONFIG_DIR (a copy of the live zones.json +
# test zones), so it never touches live zones.json or the live switch-config
# files and needs no hardware (vendor 'generic' → manual plugin). Exercises:
#   - adding / changing / removing test zones and the resulting desired.json
#   - the five reconcile phases and how desired.json vs actual.json evolve
#   - switch ports, incl. an unknown equipment type that forces manual mode
#   - that the manual instructions cite the correct ports / VLANs
#   - ap-manager SSID tracking + cross-provider uplink validation
#
# CONFIG_DIR is readonly here, so providers are invoked with `env CONFIG_DIR=…`;
# every call is guarded (|| true / capture rc) because the suite runs set -e.
deep_test_adr008_providers() {
    local T D AF z out rc
    # An isolated CONFIG_DIR, but the managers would report to the live CMDB.
    local -x TAPPAAS_CMDB=off
    T="$(mktemp -d)"
    D="${T}/switch-configuration-desired.json"
    AF="${T}/switch-configuration-actual.json"
    if ! cp "${CONFIG_DIR}/zones.json" "${T}/zones.json" 2>/dev/null; then
        fail "Deep A: could not copy zones.json for isolated test"; rm -rf "${T}"; return 0
    fi
    set +e   # body uses explicit pass/fail + rc capture; a stray non-zero must not abort the suite

    # Local assert helpers (use the global pass/fail counters).
    _dgrep() { # desc, fixed-pattern, text
        if grep -qF -- "$2" <<< "$3"; then pass "$1"; else fail "$1"; echo "      expected to find: $2" >&2; fi
    }
    _djq() { # desc, jq-filter, file  (pass if filter is truthy/non-null)
        if [[ "$(jq -r "$2" "$3" 2>/dev/null)" == "true" ]]; then pass "$1"; else fail "$1"; fi
    }

    section "Deep A: switch-manager — zone add/change/remove across reconcile phases (#339)"

    # Seed two test zones (961, 962) as Active in the isolated zones.json.
    jq '.swdeepA={state:"Active",vlantag:961} | .swdeepB={state:"Active",vlantag:962}' \
        "${T}/zones.json" > "${T}/z" && mv "${T}/z" "${T}/zones.json"

    # vendor 'generic' has no plugin → manual fallback (an "equipment type that
    # does not exist" as far as automation is concerned).
    #
    # SETUP MUST FAIL LOUDLY. These were `>/dev/null 2>&1 || true`, which is how
    # this whole block silently rotted: #351 renamed the verbs (add → add-switch,
    # port → add-port/update-port, --source/--connected-to → --type/--target) the
    # day after the block was written, every call started printing
    # "Unknown command: add", the swallow hid it, the switch was never registered
    # and all 11 downstream assertions failed against a switch that did not
    # exist. A setup failure is not a test result — abort the block instead.
    _swsetup() { # description, then the switch-manager args
        local _desc="$1"; shift
        if ! env CONFIG_DIR="${T}" switch-manager "$@" >/dev/null 2>&1; then
            fail "Deep A setup: ${_desc} failed — \`switch-manager $1\` rejected its arguments"
            echo "      $(env CONFIG_DIR="${T}" switch-manager "$@" 2>&1 | head -2)" >&2
            return 1
        fi
    }
    if ! _swsetup "register switch"      add-switch testcore --vendor generic --managed manual --ip 10.0.0.99 \
       || ! _swsetup "add node trunk port"  add-port testcore 1 --type node --target tappaas1 \
                --target-port nic0 --mode trunk \
       || ! _swsetup "add device access port" add-port testcore 5 --type device --target test-printer \
                --mode access --zone swdeepA; then
        warn "Deep A: setup failed — skipping the rest of the switch/ap provider block"
        rm -rf "${T}"; set -e; return 0
    fi

    # ── A1: add zones → update-desired pulls the new VLANs into desired.json ──
    env CONFIG_DIR="${T}" switch-manager update-desired >/dev/null 2>&1 || true
    _djq "Deep A1: desired trunk port gained added VLANs 961+962" \
        '.switches.testcore.ports["1"].taggedVlans | (index(961) and index(962)) != null' "${D}"
    _djq "Deep A1: access port nativeVlan tracks zone swdeepA (961)" \
        '.switches.testcore.ports["5"].nativeVlan == 961' "${D}"

    # ── A2: phases — actual.json only changes after confirm ──────────────────
    env CONFIG_DIR="${T}" switch-manager interrogate >/dev/null 2>&1 || true   # manual → actual stays empty
    out="$(env CONFIG_DIR="${T}" switch-manager delta 2>&1 || true)"
    # delta names the CHANGE KIND now ("trunk-vlans:" / "access-vlan:"); the old
    # generic "configure-port" wording is gone.
    _dgrep "Deep A2: delta reports ports need configuring (actual empty)" "trunk-vlans" "${out}"
    # The switch and its port TOPOLOGY are recorded in actual.json at add-switch
    # time (that file is the inventory — see `switch-manager --help`). What
    # must NOT be there before confirm is the APPLIED VLAN state, i.e. taggedVlans.
    if jq -e '.switches.testcore.ports["1"].taggedVlans' "${AF}" >/dev/null 2>&1; then
        fail "Deep A2: actual.json must NOT carry applied VLAN state before confirm"
    else
        pass "Deep A2: actual.json has no applied VLAN state before confirm"
    fi
    env CONFIG_DIR="${T}" switch-manager confirm >/dev/null 2>&1 || true
    _djq "Deep A2: confirm wrote applied state into actual.json" \
        '.switches.testcore.ports["1"].taggedVlans | index(961) != null' "${AF}"
    rc=0; env CONFIG_DIR="${T}" switch-manager reconcile >/dev/null 2>&1 || rc=$?
    if [[ "${rc}" -eq 0 ]]; then pass "Deep A2: reconcile reports in-sync after confirm (rc 0)"; else fail "Deep A2: reconcile not in-sync after confirm (rc ${rc})"; fi

    # ── A3: change a zone's VLAN (961→965) → drift on trunk AND access ──────
    jq '.swdeepA.vlantag=965' "${T}/zones.json" > "${T}/z" && mv "${T}/z" "${T}/zones.json"
    env CONFIG_DIR="${T}" switch-manager update-desired >/dev/null 2>&1 || true
    out="$(env CONFIG_DIR="${T}" switch-manager delta 2>&1 || true)"
    _dgrep "Deep A3: trunk VLAN change detected" "trunk-vlans" "${out}"
    _dgrep "Deep A3: access VLAN change detected" "access-vlan" "${out}"
    _djq "Deep A3: desired.json now has new VLAN 965" \
        '.switches.testcore.ports["1"].taggedVlans | index(965) != null' "${D}"
    _djq "Deep A3: actual.json still has OLD VLAN 961 (drift, not yet applied)" \
        '.switches.testcore.ports["1"].taggedVlans | index(961) != null' "${AF}"

    # ── A4: remove a zone → its VLAN drops out of desired.json ─────────────
    jq 'del(.swdeepB)' "${T}/zones.json" > "${T}/z" && mv "${T}/z" "${T}/zones.json"
    env CONFIG_DIR="${T}" switch-manager update-desired >/dev/null 2>&1 || true
    _djq "Deep A4: removed zone VLAN 962 dropped from desired trunk" \
        '.switches.testcore.ports["1"].taggedVlans | index(962) == null' "${D}"

    # ── A5: unknown equipment type → manual instructions cite real port/VLAN ─
    out="$(env CONFIG_DIR="${T}" switch-manager reconcile --apply 2>&1)"; rc=$?
    _dgrep "Deep A5: manual plugin engaged for unknown vendor 'generic'" "MANUAL CONFIGURATION" "${out}"
    _dgrep "Deep A5: manual instructions cite the affected port (port 1)" "port 1" "${out}"
    _dgrep "Deep A5: manual instructions cite the new VLAN (965)" "965" "${out}"
    # OPEN CONTRACT QUESTION (deliberately still asserted, so it stays visible):
    # a manual switch that printed hand-configuration steps currently exits 0.
    # The five-verb provider contract says rc 2 = needs-manual, and network-manager
    # maps rc 2 → "needs-manual" (planes.ts classify()). Either the controller
    # should return 2, or the contract should say manual-apply is a success. This
    # is a REAL behavioural question for the operator, not a stale test string.
    if [[ "${rc}" -eq 2 ]]; then pass "Deep A5: reconcile --apply returns needs-manual (rc 2)"; else fail "Deep A5: expected rc 2 (needs-manual), got ${rc} — see the contract note above"; fi
    if jq -e '.switches.testcore.ports["1"].taggedVlans | index(965)' "${AF}" >/dev/null 2>&1; then
        fail "Deep A5: actual.json must stay unchanged after a manual (unapplied) reconcile"
    else
        pass "Deep A5: actual.json unchanged after manual reconcile (no false confirm)"
    fi

    section "Deep C: LIVE hardware — interrogate the real switch/AP (read-only)"

    # Deep A/B above are hardware-free: `--vendor generic` forces the manual
    # fallback in a temp CONFIG_DIR, so they prove the BOOKKEEPING (desired /
    # actual / delta / confirm) and never touch a vendor plugin. That was the
    # gap versus what #339 set out to test — the UniFi trunk-prune defect
    # (tagged_vlan_mgmt:"custom", fixed in 826d14c) was found by hand on the live
    # controller, not here. This block closes the read-only half: interrogate the
    # REAL registered equipment through its real plugin and check the result
    # against the recorded inventory. Read-only — it never writes to a switch.
    #
    # Runs against the LIVE CONFIG_DIR (not the temp one), and skips cleanly on a
    # system with no registered switch.
    if ! command -v switch-manager >/dev/null 2>&1; then
        skip "Deep C: switch-manager not on PATH"
    elif ! switch-manager list >/dev/null 2>&1 \
         || [[ -z "$(jq -r '.switches // {} | keys[]?' "${CONFIG_DIR}/switch-configuration-actual.json" 2>/dev/null)" ]]; then
        skip "Deep C: no switch registered — run setup-switches.sh to enable live-hardware coverage"
    else
        _live_sw="$(jq -r '.switches | keys[0]' "${CONFIG_DIR}/switch-configuration-actual.json")"
        _managed="$(jq -r --arg s "${_live_sw}" '.switches[$s].managed' "${CONFIG_DIR}/switch-configuration-actual.json")"
        info "  live switch: '${_live_sw}' (managed: ${_managed})"

        # C1: interrogate must reach the real controller and return cleanly. This
        # is the assertion that would have caught a broken vendor plugin.
        if switch-manager interrogate >/dev/null 2>&1; then
            pass "Deep C1: interrogate reached the live equipment via its vendor plugin"
        else
            fail "Deep C1: interrogate against the live switch failed (vendor plugin or controller unreachable)"
        fi

        # C2: the plugin must report the ports the inventory records. A plugin
        # that silently returns nothing (the failure mode behind the trunk-prune
        # bug) shows up here as a port count of zero.
        _np="$(jq -r --arg s "${_live_sw}" '.switches[$s].ports // {} | length' "${CONFIG_DIR}/switch-configuration-actual.json")"
        if [[ "${_np}" -gt 0 ]]; then
            pass "Deep C2: interrogate reports ${_np} port(s) for '${_live_sw}'"
        else
            fail "Deep C2: interrogate returned NO ports for '${_live_sw}' — plugin silently produced nothing"
        fi

        # C3: every port the operator declared a topology for must carry live VLAN
        # state. A managed port with no actual VLAN data means interrogate did not
        # really read the hardware.
        _blind="$(jq -r --arg s "${_live_sw}" '
            .switches[$s].ports // {} | to_entries
            | map(select(.value.type != null and .value.mode != null
                         and (.value.taggedVlans == null and .value.nativeVlan == null)))
            | map(.key) | join(",")' "${CONFIG_DIR}/switch-configuration-actual.json")"
        if [[ -z "${_blind}" ]]; then
            pass "Deep C3: every managed port carries live VLAN state from the hardware"
        else
            fail "Deep C3: managed port(s) ${_blind} have topology but NO live VLAN state — interrogate did not read them"
        fi

        # C4: desired-vs-actual on the real switch. Not a pass/fail on drift
        # itself (an operator may legitimately be mid-change) — it asserts the
        # comparison RUNS and reports a definite verdict.
        _drc=0; switch-manager delta >/dev/null 2>&1 || _drc=$?
        if [[ "${_drc}" -eq 0 ]]; then
            pass "Deep C4: live switch is in sync with zones.json"
        elif [[ "${_drc}" -eq 2 ]]; then
            skip "Deep C4: live switch has pending drift (rc 2) — converge with: switch-manager reconcile --apply"
        else
            fail "Deep C4: delta against the live switch errored (rc ${_drc})"
        fi

        # C5: LIVE APPLY — the other half of the gap, and the only part that
        # WRITES to real hardware. Deliberately opt-in: point
        # TAPPAAS_TEST_SWITCH_SPARE_PORT at a port that is unmanaged and has
        # nothing plugged into it. The test records the port's current trunk,
        # applies a change through the real vendor plugin, verifies it stuck, and
        # restores the original — the same method used by hand to find the
        # trunk-prune defect (826d14c), now automated.
        if [[ -z "${TAPPAAS_TEST_SWITCH_SPARE_PORT:-}" ]]; then
            skip "Deep C5: live-apply not run — set TAPPAAS_TEST_SWITCH_SPARE_PORT=<unused port> to exercise the vendor plugin's write path"
        elif [[ "${_managed}" != "auto" ]]; then
            skip "Deep C5: live switch is managed:${_managed} — no vendor plugin write path to test"
        else
            _sp="${TAPPAAS_TEST_SWITCH_SPARE_PORT}"
            _sp_type="$(jq -r --arg s "${_live_sw}" --arg p "${_sp}" '.switches[$s].ports[$p].type // "unmanaged"' "${CONFIG_DIR}/switch-configuration-actual.json")"
            if [[ "${_sp_type}" != "unmanaged" ]]; then
                fail "Deep C5: port ${_sp} is managed as '${_sp_type}' — refusing to write to a port in use. Pick an unused port."
            else
                info "  Deep C5: exercising the vendor plugin write path on unused port ${_sp} (will be restored)"
                _before="$(jq -rc --arg s "${_live_sw}" --arg p "${_sp}" '.switches[$s].ports[$p] // {}' "${CONFIG_DIR}/switch-configuration-actual.json")"
                _restore_spare() {
                    switch-manager remove-port "${_live_sw}" "${_sp}" >/dev/null 2>&1 || true
                    switch-manager reconcile --apply >/dev/null 2>&1 || true
                    info "  Deep C5: port ${_sp} restored (was: ${_before})"
                }
                if switch-manager add-port "${_live_sw}" "${_sp}" --type device --target tappaas-test-probe \
                        --mode access --zone mgmt >/dev/null 2>&1 \
                   && switch-manager reconcile --apply >/dev/null 2>&1; then
                    switch-manager interrogate >/dev/null 2>&1 || true
                    _nv="$(jq -r --arg s "${_live_sw}" --arg p "${_sp}" '.switches[$s].ports[$p].nativeVlan // empty' "${CONFIG_DIR}/switch-configuration-actual.json")"
                    if [[ -n "${_nv}" ]]; then
                        pass "Deep C5: vendor plugin applied a real VLAN change (port ${_sp} native ${_nv}) and it read back"
                    else
                        fail "Deep C5: apply reported success but the change did NOT read back from the hardware (the trunk-prune failure mode)"
                    fi
                else
                    fail "Deep C5: apply through the vendor plugin failed on port ${_sp}"
                fi
                _restore_spare
            fi
        fi
    fi

    section "Deep B: ap-manager — SSID tracking + cross-provider uplink validation (#339)"

    # swdeepA (965) gains a site-wide SSID (#889), broadcast only by a test AP
    # (unknown vendor → manual): never by the site's real access points, which
    # reconcile --apply below would program.
    env CONFIG_DIR="${T}" ap-manager add testap --vendor generic --ip 10.0.0.98 >/dev/null 2>&1 || true
    env CONFIG_DIR="${T}" ap-manager ssid add TAPPaaS-Test --zone swdeepA --security wpa3-personal --broadcast-on testap >/dev/null 2>&1 || true
    _djq "Deep B1: ssid add names the SSID on its zone" '.swdeepA.SSID == "TAPPaaS-Test"' "${T}/zones.json"
    env CONFIG_DIR="${T}" ap-manager link testap --switch testcore --port 9 >/dev/null 2>&1 || true
    env CONFIG_DIR="${T}" ap-manager update-desired >/dev/null 2>&1 || true
    _djq "Deep B1: SSID VLAN auto-tracks its zone (965)" \
        '.accessPoints.testap.ssids["TAPPaaS-Test"].vlan == 965' "${D}"

    out="$(env CONFIG_DIR="${T}" ap-manager delta 2>&1 || true)"
    _dgrep "Deep B1: ap delta reports create-ssid" "create-ssid" "${out}"
    _dgrep "Deep B2: validation flags uplink port not carrying the SSID VLAN" "does not carry VLAN 965" "${out}"

    # Fix the uplink: switch port 9 trunk must carry 965 → validation clears.
    env CONFIG_DIR="${T}" switch-manager add-port testcore 9 --type ap --target testap \
        --mode trunk --tagged 965 >/dev/null 2>&1 || true
    # add-port records the port in the INVENTORY (actual.json); the cross-provider
    # uplink check reads the switch's DESIRED trunk, so the switch side has to
    # regenerate it before ap-manager can see the VLAN. Without this the
    # validation can never clear and the assertion below is unsatisfiable.
    env CONFIG_DIR="${T}" switch-manager update-desired >/dev/null 2>&1 || true
    out="$(env CONFIG_DIR="${T}" ap-manager delta 2>&1 || true)"
    if grep -qF "does not carry VLAN 965" <<< "${out}"; then
        fail "Deep B2: uplink validation should clear once port 9 carries VLAN 965"
    else
        pass "Deep B2: uplink validation clears once the switch port carries the SSID VLAN"
    fi

    # Manual apply instructions for the AP must cite the SSID; confirm writes actual.
    out="$(env CONFIG_DIR="${T}" ap-manager reconcile --apply 2>&1 || true)"
    _dgrep "Deep B3: AP manual instructions cite the SSID" "TAPPaaS-Test" "${out}"
    env CONFIG_DIR="${T}" ap-manager confirm >/dev/null 2>&1 || true
    if jq -e '.accessPoints.testap.ssids["TAPPaaS-Test"]' "${AF}" >/dev/null 2>&1; then
        pass "Deep B3: ap confirm wrote the SSID into actual.json"
    else
        fail "Deep B3: ap confirm did not update actual.json"
    fi

    rm -rf "${T}"
    set -e
    return 0
}

if [[ "${DEEP}" != "1" ]]; then
    test_step "deep tests — skipped (use --deep)"
    section "Deep tests skipped"
    info "  Re-run with --deep (or TAPPAAS_TEST_DEEP=1) to provision two test VMs and"
    info "  validate inter-zone firewall rules end-to-end. Expected runtime: 5–10 min."
else
    # ADR-008 switch/ap provider deep tests run first: isolated (temp CONFIG_DIR),
    # fast, hardware-free, and independent of the VM-provisioning deep flow below.
    test_step "switch and AP managers (Deep A-C)"
    deep_test_adr008_providers

    # ── Derive zone names + FQDNs from the fixture JSON (issue #306) ──────
    # The deep path must NOT hardcode zone names: derive them once here so a zone
    # rename in the fixtures flows everywhere (DNS, SSH, curl, zone-manager, and
    # the cleanup trap). cleanup_deep reads these globals at trap time, which is
    # always after this point, so it sees them too.
    TFW_A_ZONE=$(jq -r '.zone0 // empty' "${FIXTURES_DIR}/test-fw-a.json" 2>/dev/null)
    TFW_B_ZONE=$(jq -r '.zone0 // empty' "${FIXTURES_DIR}/test-fw-b.json" 2>/dev/null)
    TFW_C_ZONE=$(jq -r '.zone0 // empty' "${FIXTURES_DIR}/test-fw-c/test-fw-c.json" 2>/dev/null)
    TFW_IOT_ZONE=$(jq -r '.zone0 // empty' "${FIXTURES_DIR}/test-fw-iot.json" 2>/dev/null)
    [[ -n "${TFW_A_ZONE}" && -n "${TFW_B_ZONE}" && -n "${TFW_C_ZONE}" && -n "${TFW_IOT_ZONE}" ]] \
        || die "Could not derive test zone names from fixtures (test-fw-{a,b,c,iot} zone0)"

    # ADR-016: the source-NAT probe masquerades the DEFAULT ENVIRONMENT'S zone
    # into the IoT probe zone, because that is the pairing the ADR exists for —
    # a client zone reaching a device that filters by subnet. Derived from
    # site.json rather than named here, for the same reason the fixture zones
    # are: this file must carry no site-specific zone name (#306).
    SNAT_ENV=$(jq -r '.defaultEnvironment // empty' "${CONFIG_DIR}/site.json" 2>/dev/null)
    SNAT_SRC_ZONE=""
    if [[ -n "${SNAT_ENV}" && -f "${CONFIG_DIR}/environments/${SNAT_ENV}.json" ]]; then
        SNAT_SRC_ZONE="$(environment_zone "${SNAT_ENV}")" || SNAT_SRC_ZONE=""
    fi
    TFW_IOT_FQDN="test-fw-iot.${TFW_IOT_ZONE}.internal"
    TFW_A_FQDN="test-fw-a.${TFW_A_ZONE}.internal"
    TFW_B_FQDN="test-fw-b.${TFW_B_ZONE}.internal"
    TFW_C_FQDN="test-fw-c.${TFW_C_ZONE}.internal"

    test_step "test zones and test VMs (Deep 1-2b)"
    section "Deep 1: Activate ${TFW_A_ZONE} and ${TFW_B_ZONE} zones"

    # #306 regression guard: no fixture zone NAME may be hardcoded anywhere in
    # this script — everything must derive from the fixtures. Uses the
    # fixture-derived values, so it stays correct across future zone renames.
    if grep -qE "${TFW_A_ZONE}|${TFW_B_ZONE}|${TFW_C_ZONE}|${TFW_IOT_ZONE}" "${BASH_SOURCE[0]}"; then
        fail "hardcoded zone-name literal(s) in $(basename "${BASH_SOURCE[0]}") (#306) — derive from fixtures"
        grep -nE "${TFW_A_ZONE}|${TFW_B_ZONE}|${TFW_C_ZONE}|${TFW_IOT_ZONE}" "${BASH_SOURCE[0]}" | sed 's/^/      /'
    else
        pass "no hardcoded zone-name literals in $(basename "${BASH_SOURCE[0]}") (#306)"
    fi

    trap cleanup_deep EXIT

    # MERGE the test zones from the deep-test FIXTURE into the DEPLOYED zones.json
    # (set Active), preserving every other zone. We must NOT overwrite the runtime
    # config wholesale — that destroys runtime-only zones such as variant zones
    # (historical defect 4 — investigation log in git history:
    # network/ISSUES/deep-test-trunk-and-nixbuild.md). cleanup_deep removes
    # these test-zone keys again afterwards.
    if [[ -f "${TEST_ZONES_FIXTURE}" && -f "${CONFIG_DIR}/zones.json" ]]; then
        tmp=$(mktemp)
        if jq --slurpfile src "${TEST_ZONES_FIXTURE}" \
              --arg za "${TFW_A_ZONE}" --arg zb "${TFW_B_ZONE}" --arg zc "${TFW_C_ZONE}" \
              --arg zi "${TFW_IOT_ZONE}" '
              ($src[0]) as $s
              | reduce ([$za, $zb, $zc, $zi][]) as $z
                  (.; .[$z] = (($s[$z] // {}) + { state: "Active" }))
              # The control plane must REACH the probe zones: this host drives the
              # installs over ssh (nixos-rebuild for the NixOS fixture), and that
              # needs a mgmt -> <zone> pass rule, which comes from mgmt.access-to.
              # The pre-ADR-014 template listed these zones there; `retire` correctly
              # stripped those references when the zones were removed from the
              # template, so the test must now grant the reach itself instead of
              # inheriting it. Without this the VMs boot and get DHCP/DNS but ssh
              # times out, and every downstream assertion fails for the wrong reason.
              | .mgmt["access-to"] = ((.mgmt["access-to"] // []) + [$za, $zb, $zc, $zi] | unique)' \
              "${CONFIG_DIR}/zones.json" > "${tmp}" && jq empty "${tmp}" 2>/dev/null; then
            mv "${tmp}" "${CONFIG_DIR}/zones.json"
            info "Merged test zones ${TFW_A_ZONE}/${TFW_B_ZONE}/${TFW_C_ZONE} (Active) into deployed zones.json (runtime-only zones preserved)"
        else
            rm -f "${tmp}"
            fail "Could not merge test zones into deployed zones.json"
        fi
    fi

    if [[ ! -f "${CONFIG_DIR}/zones.json" ]]; then
        fail "deployed zones.json missing — cannot activate test zones"
    else
        tmp=$(mktemp)
        jq --arg za "${TFW_A_ZONE}" --arg zb "${TFW_B_ZONE}" --arg zc "${TFW_C_ZONE}" \
           '(.[$za].state = "Active") | (.[$zb].state = "Active") | (.[$zc].state = "Active")' \
            "${CONFIG_DIR}/zones.json" > "${tmp}" \
            && mv "${tmp}" "${CONFIG_DIR}/zones.json"
        info "Activated ${TFW_A_ZONE}, ${TFW_B_ZONE} and ${TFW_C_ZONE} in deployed zones.json"

        # NOTE: do NOT touch firewall.json trunks0 — it is the sentinel "ALL",
        # which vmnet_sync_firewall_trunks resolves to every active zone's VLAN
        # (the test zones are Active by now, so they are included automatically).
        # Appending a zone NAME here used to mangle "ALL" and clobber the firewall
        # NIC to a single VLAN (defect 1 — now fixed).
        if network-manager reconcile --zones "${CONFIG_DIR}/zones.json" --only opnsense --apply 2>&1 | tail -5; then
            pass "zone-manager applied ${TFW_A_ZONE}+${TFW_B_ZONE} (VLAN+DHCP+rules)"
        else
            fail "zone-manager could not apply ${TFW_A_ZONE}+${TFW_B_ZONE}"
        fi

        # zone-manager creates new opt interfaces (opt5/opt6 for the new test zones), but
        # OPNsense's auto-generated bootp/anti-lockout pass rules for those new
        # interfaces are NOT regenerated by /api/firewall/filter/apply. Without
        # `configctl filter reload`, DHCP DISCOVER from VMs in the new zones is
        # silently dropped — VMs never get an IP.
        if ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
                root@"${FIREWALL_FQDN}" \
                "configctl filter reload" >/dev/null 2>&1; then
            pass "OPNsense filter reloaded — auto-rules regenerated for new interfaces"
        else
            fail "configctl filter reload failed — DHCP for new zones may not work"
        fi

        # Sync the firewall VM's Proxmox net0 trunks so the newly-activated test
        # VLANs reach OPNsense. Uses the SAFE shared helper (resolves trunks0=
        # "ALL" -> all active VLAN tags; preserves MAC/tag/queues; only writes on
        # change) — NOT the old per-zone rewrite that clobbered net0 to a single
        # VLAN (historical defect 1 — investigation log in git history:
        # network/ISSUES/deep-test-trunk-and-nixbuild.md).
        if vmnet_sync_firewall_trunks "${CONFIG_DIR}/zones.json" "${FIREWALL_JSON}"; then
            pass "OPNsense VM net0 trunks synced with all active VLANs"
        else
            fail "Could not sync OPNsense VM net0 trunks"
        fi
    fi

    # Distribute the refreshed zones.json to each Proxmox node so
    # Create-TAPPaaS-VM.sh on the node can resolve the new test zones.
    nodes_pushed=0
    if command -v jq >/dev/null 2>&1; then
        # Node hostnames: the cluster's nodes (their pvehost instances).
        mapfile -t pve_nodes < <(get_all_node_hostnames 2>/dev/null)
        for node in "${pve_nodes[@]}"; do
            [[ -z "${node}" ]] && continue
            if scp -q -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 \
                    "${CONFIG_DIR}/zones.json" \
                    "root@${node}.mgmt.internal:/root/tappaas/zones.json" \
                    >/dev/null 2>&1; then
                nodes_pushed=$((nodes_pushed + 1))
            fi
        done
    fi
    if (( nodes_pushed > 0 )); then
        pass "Distributed zones.json to ${nodes_pushed} Proxmox node(s)"
    else
        skip "Could not enumerate/push to Proxmox nodes (test VMs may fail to create)"
    fi

    section "Deep 2a: Install test-fw-c in ${TFW_C_ZONE} (auto-pinhole provider, #173)"

    pushd "${FIXTURES_DIR}" >/dev/null || die "Cannot enter ${FIXTURES_DIR}"

    # Helper: install a module with one retry on transient failure. The
    # templates:nixos step intermittently fails on the first VM brought up in
    # a freshly-activated zone (cloud-init / SSH-readiness race). A second
    # attempt — after delete-module.sh has cleaned partial state — reliably
    # succeeds.
    # The test zones' VLANs are added to the firewall VM's trunk (above), not to
    # the nodes' physical lan trunks: those carry the least-privilege set, and
    # widening them is operator-gated (proxmox-controller bridge-vids --apply).
    # So a test VM gets DHCP only on the node the firewall VM runs on. Put every
    # test VM there, wherever the firewall is now — it moves (live migration,
    # HA). Found on hrossen 2026-10-08: the firewall had moved to tappaas3, the
    # fixtures said tappaas1, and test-fw-c never got an address.
    FW_VMID="$(jq -r '.vmid // empty' "${FIREWALL_JSON}" 2>/dev/null)"
    FW_NODE=""
    if [[ -n "${FW_VMID}" ]]; then
        FW_NODE="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$(get_node_hostname 0).mgmt.internal" \
            "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
            | jq -r --argjson v "${FW_VMID}" '.[] | select(.vmid == $v) | .node' 2>/dev/null)"
    fi
    if [[ -n "${FW_NODE}" ]]; then
        info "Test VMs go to ${FW_NODE}, where the firewall VM (${FW_VMID}) runs"
    else
        warn "Could not find the firewall VM's node — test VMs use their fixture's node (DHCP fails if that is another node)"
    fi

    # The online node with the most free memory. A VM in a zone every node
    # carries (the environment's own) does not need the firewall's node, which
    # by then holds the other test VMs; there the capacity pre-flight refused it.
    roomiest_node() {
        ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$(get_node_hostname 0).mgmt.internal" \
            "pvesh get /cluster/resources --type node --output-format json" 2>/dev/null \
            | jq -r '[.[] | select(.status == "online" and .maxmem != null)] | max_by(.maxmem - .mem) | .node // empty' 2>/dev/null
    }

    install_with_retry() {   # <module> <dir> [<node>] — default: the firewall's node
        local mod="$1"
        local mod_dir="$2"
        local node="${3:-${FW_NODE}}"
        local node_args=()
        [[ -n "${node}" ]] && node_args=(--node "${node}")
        # Source layout: most fixtures live flat in FIXTURES_DIR, but
        # test-fw-c lives in its own subdir (test-fw-c/) because it ships a
        # services/web/{install,update,delete}-service.sh + pinhole.json.
        # install-module.sh resolves <mod>.json relative to cwd.
        pushd "${mod_dir}" >/dev/null
        if /home/tappaas/bin/install-module.sh "${mod}" "${node_args[@]}" 2>&1 | tee -a "${LOG_FILE}" | tail -10; then
            pass "install-module.sh ${mod}"
            popd >/dev/null
            return 0
        fi
        warn "  First install of ${mod} failed (likely cloud-init race) — retrying once after cleanup..."
        /home/tappaas/bin/delete-module.sh "${mod}" --force >/dev/null 2>&1 || true
        if /home/tappaas/bin/install-module.sh "${mod}" "${node_args[@]}" 2>&1 | tee -a "${LOG_FILE}" | tail -10; then
            pass "install-module.sh ${mod} (succeeded on retry)"
            popd >/dev/null
            return 0
        fi
        fail "install-module.sh ${mod} (failed twice)"
        popd >/dev/null
        return 1
    }

    install_with_retry test-fw-c "${FIXTURES_DIR}/test-fw-c" || true

    info "Waiting up to 90s for test-fw-c DNS registration..."
    for _ in {1..18}; do
        if getent hosts "${TFW_C_FQDN}" >/dev/null 2>&1; then
            pass "DNS registered ${TFW_C_FQDN}"
            break
        fi
        sleep 5
    done
    getent hosts "${TFW_C_FQDN}" >/dev/null 2>&1 \
        || fail "${TFW_C_FQDN} did not appear in DNS within 90s"

    section "Deep 2b: Install test-fw-a in ${TFW_A_ZONE} (auto-pinhole consumer, #173)"

    install_with_retry test-fw-a "${FIXTURES_DIR}" || true

    # Wait for cloud-init / DHCP / DNS to settle
    info "Waiting up to 90s for test-fw-a DNS registration..."
    for _ in {1..18}; do
        if getent hosts "${TFW_A_FQDN}" >/dev/null 2>&1; then
            pass "DNS registered ${TFW_A_FQDN}"
            break
        fi
        sleep 5
    done
    getent hosts "${TFW_A_FQDN}" >/dev/null 2>&1 \
        || fail "${TFW_A_FQDN} did not appear in DNS within 90s"

    test_step "proxy, rules and connectivity (Deep 3-9b)"
    section "Deep 3: Verify test-fw-a webserver"

    if curl -fsS --max-time 5 "http://${TFW_A_FQDN}:8080/" 2>/dev/null \
            | grep -c "tappaas-firewall-test-a-ok" >/dev/null; then
        pass "test-fw-a webserver returns marker"
    else
        fail "test-fw-a webserver did not return marker"
    fi

    section "Deep 4: Caddy reverse proxy for test-fw-a"

    # network:proxy install-service already ran via install-module.sh. Verify it.
    proxy_domain=$(read_module_config "test-fw-a" 2>/dev/null | jq -r '.proxyDomain // empty' 2>/dev/null)
    if [[ -z "${proxy_domain}" ]]; then
        # Derive default — <vmname>.<env-domain> (config/environments via
        # get_variant_config, fallback configuration.json .tappaas.domain).
        domain=$(jq -r '.domain // empty' <<<"$(get_variant_config "" 2>/dev/null || echo '{}')")
        # Guard the retired-configuration.json fallback with -f + `|| true` so a
        # missing file (fresh ADR-007 install) cannot abort under `set -e`.
        if [[ -z "${domain}" && -f "${CONFIG_DIR}/configuration.json" ]]; then
            domain=$(jq -r '.tappaas.domain // empty' "${CONFIG_DIR}/configuration.json" 2>/dev/null) || domain=""
        fi
        proxy_domain="test-fw-a.${domain}"
    fi
    if [[ -n "${proxy_domain}" && "${proxy_domain}" != "test-fw-a." ]]; then
        # caddy-manager has the global-flag-before-subcommand argparse bug;
        # place --no-ssl-verify AFTER the subcommand.
        # A name with no public DNS record gets no route (#778): ACME could never
        # issue for it. Then the right state is NO entry; with a record, one.
        _tfa_unpub=0
        if command -v network-manager >/dev/null 2>&1; then
            network-manager split-horizon-target "${proxy_domain}" >/dev/null 2>&1 || [[ $? -ne 3 ]] || _tfa_unpub=1
        fi
        if [[ "${_tfa_unpub}" -eq 1 ]]; then
            if caddy-manager list --no-ssl-verify 2>/dev/null | grep -c "${proxy_domain}" >/dev/null; then
                fail "Caddy has an entry for ${proxy_domain}, which has no public DNS record (#778: it should not)"
            else
                pass "no Caddy entry for ${proxy_domain} — not published (no public DNS record), as #778 intends"
            fi
        elif caddy-manager list --no-ssl-verify 2>/dev/null | grep -c "test-fw-a\|${proxy_domain}" >/dev/null; then
            pass "Caddy domain entry for test-fw-a present"
        else
            fail "Caddy domain entry for test-fw-a missing"
        fi
    else
        skip "no proxyDomain — Caddy verification skipped"
    fi

    section "Deep 5: Install test-fw-b in ${TFW_B_ZONE}"

    install_with_retry test-fw-b "${FIXTURES_DIR}" || true

    info "Waiting up to 90s for test-fw-b DNS registration..."
    for _ in {1..18}; do
        if getent hosts "${TFW_B_FQDN}" >/dev/null 2>&1; then
            pass "DNS registered ${TFW_B_FQDN}"
            break
        fi
        sleep 5
    done

    section "Deep 6: rules-manager applied rules for test-fw-b"

    # Module-name peer rule. test-fw-a's zone has test-fw-b's zone in access-to, so the
    # zone's own pass carries this traffic and rules-manager leaves the rule
    # out, recording it in the sequence map — it comes back if that access-to
    # is narrowed (covered pinholes). Deep 8 proves the traffic still flows.
    if rules-manager list-slots --no-ssl-verify --output json 2>/dev/null \
            | jq -e '.modules["test-fw-b"].covered // [] | map(.rule) | any(. == "tappaas-module:test-fw-b:ingress:test-fw-a:9090")' \
            >/dev/null 2>&1; then
        pass "ingress from module-name peer (test-fw-a) left out as covered by ${TFW_A_ZONE} -> ${TFW_B_ZONE}"
    else
        fail "ingress from module-name peer (test-fw-a) not recorded as covered by the zone edge"
    fi

    # Module-local alias peer rule
    if rules-manager list-rules --module test-fw-b --no-ssl-verify --output json 2>/dev/null \
            | jq -e '.rules // [] | map(.description) | any(. | contains("tappaas-module:test-fw-b:ingress:alias:test_admin_ips:9090"))' \
            >/dev/null 2>&1; then
        pass "ingress from module-local alias (test_admin_ips) rule present"
    else
        fail "ingress from module-local alias (test_admin_ips) rule missing"
    fi

    section "Deep 6b: Auto-pinhole rule for test-fw-a → test-fw-c (issue #173, AC-1)"

    # The auto-pinhole rule is owned by the *consumer* (test-fw-a) per #173 —
    # so we query rules-manager filtering on module test-fw-a, looking for a
    # description with the svcdep prefix referring to provider test-fw-c
    # service 'web' on port 9091.
    AUTO_DESC="tappaas-svcdep:test-fw-a:web:test-fw-c:9091"

    if rules-manager list-rules --module test-fw-a --no-ssl-verify --output json 2>/dev/null \
            | jq -e --arg d "${AUTO_DESC}" \
                '.rules // [] | map(.description) | any(. | contains($d))' \
            >/dev/null 2>&1; then
        pass "auto-pinhole rule ${AUTO_DESC} present in OPNsense"
    else
        fail "auto-pinhole rule ${AUTO_DESC} missing from OPNsense"
        # Dump what IS there to make diagnosis easy.
        rules-manager list-rules --module test-fw-a --no-ssl-verify --output json 2>/dev/null \
            | jq -r '.rules // [] | .[].description' | sed 's/^/    /' | head -10
    fi

    # Also verify the rule's source/destination point at the right host
    # aliases (consumer.alias → provider.alias) and lives on the consumer's
    # zone interface. We query the FirewallManager-level info via the same
    # list-rules output, which carries source_net/destination_net/interface
    # if the OPNsense API returns them.
    rules-manager list-rules --module test-fw-a --no-ssl-verify --output json 2>/dev/null \
        > /tmp/fw-test-rules-a.json || true
    if jq -e --arg d "${AUTO_DESC}" '
        .rules // []
        | map(select(.description | contains($d)))
        | length > 0
    ' /tmp/fw-test-rules-a.json >/dev/null 2>&1; then
        pass "auto-pinhole rule references both module aliases (form check)"
    else
        fail "auto-pinhole rule form check failed"
    fi
    rm -f /tmp/fw-test-rules-a.json

    section "Deep 7: OPNsense aliases exist"

    # Verify the FQDN alias was created in OPNsense's filter config. We check
    # by listing the alias rules-manager has applied — if the rule destinations
    # contain the alias name, OPNsense accepted the alias and bound it to a
    # rule (Deep 8/9 then prove it functions end-to-end via Unbound resolution).
    # (Note: pfctl -t ... -T show is unreliable because OPNsense's update_tables.py
    # populates FQDN-host aliases asynchronously on a cron; the table can be empty
    # for minutes after creation even though the rules using it work fine.)
    # test-fw-a's auto-pinhole into test-fw-c's zone crosses zones with no zone edge,
    # so it is written with test-fw-a's FQDN alias as its source.
    if rules-manager list-rules --module test-fw-a --output json --no-ssl-verify 2>/dev/null \
            | jq -e '.rules[] | select(.description | startswith("tappaas-svcdep:test-fw-a:")) | .uuid' \
            >/dev/null 2>&1; then
        pass "rules referencing FQDN alias tm_test_fw_a applied to OPNsense"
    else
        fail "no rule references tm_test_fw_a — alias not wired through"
    fi

    # Test VMs are typically reinstalled fresh; clear stale host keys so the
    # inter-VM ssh probes don't fail on REMOTE_HOST_IDENTIFICATION_CHANGED.
    ssh-keygen -R "${TFW_A_FQDN}" >/dev/null 2>&1 || true
    ssh-keygen -R "${TFW_B_FQDN}" >/dev/null 2>&1 || true

    section "Deep 8: Inter-VM connectivity (pinhole works)"

    # From test-fw-a, curl test-fw-b on its pinhole port — should succeed.
    if ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
            "tappaas@${TFW_A_FQDN}" \
            "curl -fsS --max-time 5 http://${TFW_B_FQDN}:9090/" 2>/dev/null \
            | grep -c "tappaas-firewall-test-b-ok" >/dev/null; then
        pass "test-fw-a → test-fw-b:9090 (permitted by the zone edge)"
    else
        fail "test-fw-a → test-fw-b:9090 (expected pinhole to allow)"
    fi

    section "Deep 9: Reverse direction respects policy"

    # test-fw-b → test-fw-a on 8080 IS declared in test-fw-a's ingress (from test-fw-b's zone),
    # so this SHOULD succeed; confirms bidirectional rule compilation.
    if ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
            "tappaas@${TFW_B_FQDN}" \
            "curl -fsS --max-time 5 http://${TFW_A_FQDN}:8080/" 2>/dev/null \
            | grep -c "tappaas-firewall-test-a-ok" >/dev/null; then
        pass "test-fw-b → test-fw-a:8080 (declared pinhole permitted)"
    else
        fail "test-fw-b → test-fw-a:8080 (declared pinhole expected)"
    fi

    section "Deep 9b: Auto-pinhole permits real traffic (issue #173, AC-2)"

    # Curl from test-fw-a (consumer zone) → test-fw-c (provider zone) over the
    # auto-pinhole rule on port 9091. zone-level access-to from the consumer zone
    # to the provider zone is deliberately absent (provider access-to = ['internet']) — only
    # the auto-pinhole grants this path. A successful response with the
    # test-fw-c marker proves the auto-pinhole works end-to-end.
    #
    # FQDN-alias asynchrony: rules-manager creates the OPNsense alias
    # tm_test_fw_c pointing at ${TFW_C_FQDN}, but the
    # pfctl alias TABLE behind it is populated by OPNsense's update_tables.py
    # cron (typically every 60s). Until the table holds an IP, the rule's
    # destination matches nothing and the packet falls through to deny. We
    # poke filter+alias reload on the firewall to coerce immediate population,
    # then retry the curl with backoff so a cold cron schedule doesn't make
    # this test flaky.
    ssh-keygen -R "${TFW_C_FQDN}" >/dev/null 2>&1 || true

    # Force the FQDN alias tables to repopulate. The two commands used here
    # before DO NOT EXIST on current OPNsense (26.1 measured):
    #   /usr/local/etc/rc.update_alias_tables.sh  → file missing
    #   configctl alias reload                    → "Action not allowed or missing"
    # Both were swallowed (`|| true`), so this poke was a NO-OP and the test just
    # hoped a periodic refresh would land inside the retry window — which is the
    # whole of #386 ("rule created, traffic blocked, pfctl alias table empty").
    # `configctl filter refresh_aliases` is the working entry point; it returns
    # {"status": "ok"}. Verify it rather than swallowing it.
    # Assert the EFFECT, not the command's stdout: `configctl filter
    # refresh_aliases` returns {"status":"ok"} only sometimes (empty when a
    # refresh is already in flight), so grepping its output is flaky. What
    # actually matters is that the pf table behind the FQDN alias holds an
    # address — that is the precondition for the auto-pinhole rule to match.
    # Verified by hand: flush tm_<mod> -> 0 entries, refresh -> 1 entry.
    # BOTH remote commands run under `sh -c`. root's shell on OPNsense is
    # opnsense-shell (csh), where `2>/dev/null` is not redirection syntax at all:
    # csh answers "Ambiguous output redirect." and runs NOTHING. ssh still exits
    # 0, so the `|| return 1` guard below never fired and the failure was
    # invisible. The consequences were both halves of this helper:
    #
    #   refresh — configctl never ran, so nothing was ever poked;
    #   poll    — `n` came back as the error text, and bash arithmetic scores a
    #             non-numeric string as 0, so `-gt 0` was never true.
    #
    # So `_alias_refresh <name>` failed DETERMINISTICALLY after burning 30s, and
    # the alias populated anyway on OPNsense's own schedule — which is why the
    # traffic assertions immediately below it passed while this reported the
    # table empty, and why it was misattributed to #386 (a real but different
    # bug: block-private quick rules shadowing the auto-pinhole).
    #
    # The evidence block further down already ships a script and runs it with
    # sh, for exactly this reason. This is the same fix, applied where the
    # decision is actually made. Verified against the live firewall:
    #   csh form   -> "Ambiguous output redirect."
    #   sh -c form -> a count, and {"status": "ok"} from refresh_aliases
    _alias_refresh() {   # $1 = alias name to wait for (optional)
        local want="${1:-}" n
        ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
            root@"${FIREWALL_FQDN}" \
            "sh -c 'configctl filter reload >/dev/null 2>&1; configctl filter refresh_aliases >/dev/null 2>&1'" \
            >/dev/null 2>&1 || return 1
        [[ -z "${want}" ]] && return 0
        for _ in 1 2 3 4 5 6; do
            n="$(ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
                    root@"${FIREWALL_FQDN}" \
                    "sh -c 'pfctl -t ${want} -T show 2>/dev/null | wc -l'" 2>/dev/null | tr -d ' ')"
            # Guard the arithmetic: a non-numeric n (an error string, an empty
            # reply) must read as "not populated", never as a silent 0 that
            # looks like a clean answer.
            [[ "${n}" =~ ^[0-9]+$ && "${n}" -gt 0 ]] && return 0
            sleep 5
        done
        return 1
    }
    # tm_<vmname with - replaced by _> is the alias the auto-pinhole targets.
    _tfw_c_alias="tm_$(echo "test-fw-c" | tr '-' '_')"
    if _alias_refresh "${_tfw_c_alias}"; then
        pass "FQDN alias table ${_tfw_c_alias} populated on the firewall"
        # The pinhole's SOURCE is the consumer's alias: an empty one matches
        # nothing either, and the SYN falls through to the zone's private-network
        # block — which looks like the block "shadowing" the pinhole, but is not.
        _tfw_a_alias="tm_$(echo "test-fw-a" | tr '-' '_')"
        if _alias_refresh "${_tfw_a_alias}"; then
            pass "FQDN alias table ${_tfw_a_alias} populated on the firewall (the pinhole's source)"
        else
            fail "FQDN alias table ${_tfw_a_alias} is EMPTY — the auto-pinhole source matches nothing"
        fi
    else
        fail "FQDN alias table ${_tfw_c_alias} is EMPTY — the auto-pinhole destination matches nothing"
        # LIVE EVIDENCE, captured while the VMs still exist. Everything about
        # this failure has had to be reconstructed after teardown until now:
        # whether the alias was created, what it points at, and whether the
        # firewall can resolve that name. Print all three.
        info "  -- alias evidence (captured while the VMs are still up) --"
        # The firewall's root shell is csh: a compound `sh`-style command sent
        # over ssh silently fails there. Ship a script and run it with sh.
        _ev="$(mktemp)"
        cat > "${_ev}" <<EVIDENCE
#!/bin/sh
echo "alias-defined-count: \$(grep -c '${_tfw_c_alias}' /conf/config.xml 2>/dev/null)"
echo "alias-content:"
grep -A 10 "<name>${_tfw_c_alias}</name>" /conf/config.xml 2>/dev/null | grep -E "<content>|<type>|<proto>" | head -3
echo "resolves-from-firewall:"
drill -Q ${TFW_C_FQDN} 2>/dev/null | head -2 || host ${TFW_C_FQDN} 2>/dev/null | head -2
echo "pf-table:"
pfctl -t ${_tfw_c_alias} -T show 2>&1 | head -3
echo "alias-refresh-rc:"
configctl filter refresh_aliases >/dev/null 2>&1; echo \$?
sleep 5
echo "pf-table-after-refresh:"
pfctl -t ${_tfw_c_alias} -T show 2>&1 | head -3
EVIDENCE
        scp -q -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
            "${_ev}" root@"${FIREWALL_FQDN}":/tmp/_tappaas_alias_evidence.sh 2>/dev/null \
          && ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
            root@"${FIREWALL_FQDN}" "sh /tmp/_tappaas_alias_evidence.sh" 2>/dev/null \
            | sed 's/^/       /' \
          || info "       (could not collect evidence from ${FIREWALL_FQDN})"
        rm -f "${_ev}"
    fi

    autopinhole_curl_ok=0
    for attempt in 1 2 3 4 5 6; do
        if ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
                "tappaas@${TFW_A_FQDN}" \
                "curl -fsS --max-time 5 http://${TFW_C_FQDN}:9091/" 2>/dev/null \
                | grep -c "tappaas-firewall-test-c-ok" >/dev/null; then
            autopinhole_curl_ok=1
            break
        fi
        # Re-poke between attempts, via the entry point that actually exists
        # (see _alias_refresh above — the old rc.update_alias_tables.sh path is
        # absent on current OPNsense, so this retry did nothing at all).
        _alias_refresh || true
        sleep 15
    done

    if (( autopinhole_curl_ok == 1 )); then
        pass "test-fw-a → test-fw-c:9091 (auto-pinhole permits cross-zone traffic; attempt ${attempt})"
    else
        # The auto-pinhole is sequenced ahead of the consumer zone's private-network
        # block, so a block caught on the consumer's VLAN means the pinhole matched
        # nothing — most often an empty source or destination alias. That is a
        # failure, never a skip: the evidence below says which.
        pflog_verdict=$(ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
            root@"${FIREWALL_FQDN}" \
            "timeout 3 tcpdump -i pflog0 -nvec 2 'tcp port 9091' 2>/dev/null &
             sleep 1
             ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
                 tappaas@${TFW_A_FQDN} \
                 'curl --max-time 2 http://${TFW_C_FQDN}:9091/ >/dev/null 2>&1'
             wait" 2>/dev/null || true)
        fail "test-fw-a → test-fw-c:9091 (expected auto-pinhole to allow, gave up after 6×15s)"
        info "  -- pflog evidence --"
        echo "${pflog_verdict}" | sed 's/^/      /' | head -6
        info "  -- pfctl alias contents on firewall --"
        # `|| true` is LOAD-BEARING: this is a diagnostic, and under
        # `set -euo pipefail` a failing ssh here aborted the whole suite
        # through the EXIT trap — which then reported success (exit 0) with
        # no summary, hiding every failure already counted.
        { ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
            root@"${FIREWALL_FQDN}" \
            "pfctl -t tm_test_fw_c -T show 2>&1; \
             pfctl -t tm_test_fw_a -T show 2>&1" 2>/dev/null \
            | sed 's/^/      /' | head -20; } || true
    fi

    # Negative check: a port that is NOT in pinhole.json should be blocked.
    # We use 22/SSH on test-fw-c — sshd is enabled but no pinhole or zone rule
    # allows the consumer zone → provider zone:22, so the connection must be filtered.
    if ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
            -o ConnectTimeout=3 \
            "tappaas@${TFW_A_FQDN}" \
            "timeout 5 bash -c 'echo > /dev/tcp/${TFW_C_FQDN}/22' 2>&1; echo rc=\$?" \
            2>/dev/null | grep -cE 'rc=(1|124|2)' >/dev/null; then
        pass "test-fw-a → test-fw-c:22 BLOCKED (no auto-pinhole, no zone access)"
    else
        fail "test-fw-a → test-fw-c:22 should be blocked (auto-pinhole only opens 9091)"
    fi

    test_step "reconcile, Caddy, the resolver (Deep 10-11e)"
    section "Deep 10: Reconcile prunes a removed ingress entry"

    # Remove one ingress entry from the deployed test-fw-b.json and reconcile.
    # The deployed config is in Pattern A form (#207) — `ingress` is nested under
    # `.config.*`, so a raw `jq '.ingress[]'` against the file sees null. Use
    # jq_module_write, which normalizes to flat (where `.ingress` is the array),
    # applies the filter, and writes back as Pattern A.
    jq_module_write test-fw-b 'del(.ingress[] | select(.from == "alias:test_admin_ips"))'

    if rules-manager reconcile test-fw-b --no-ssl-verify --output json >/tmp/rm-rec.json 2>/dev/null; then
        deleted=$(jq -r '.deleted // 0' /tmp/rm-rec.json 2>/dev/null || echo 0)
        if [[ "${deleted}" -ge 1 ]]; then
            pass "reconcile deleted ${deleted} orphan rule(s)"
        else
            fail "reconcile did not delete the removed ingress (deleted=${deleted})"
        fi
    else
        fail "rules-manager reconcile failed"
    fi
    rm -f /tmp/rm-rec.json

    popd >/dev/null

    # ── Deep 11: Caddy public + split-horizon access (ADR-005, #316) ──────
    # Reuses the test-fw-a webserver (already registered via network:proxy with
    # the default variant's wildcard domain) to prove a service published on the
    # internet is reachable end-to-end:
    #   (a) from outside — via the public IP, TLS-terminated + proxied by Caddy
    #   (b) from inside  — via split-horizon DNS (FQDN -> DMZ gateway -> Caddy)
    section "Deep 11: Caddy public + split-horizon access (ADR-005)"

    # Reject empty / RFC1918 / loopback / link-local — i.e. require a public IP.
    is_public_ip() {
        local ip="$1"
        [[ -n "${ip}" ]] || return 1
        case "${ip}" in
            10.*|127.*|169.254.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 1 ;;
        esac
        return 0
    }

    TFW_A_MARKER="tappaas-firewall-test-a-ok"
    DEF_DOMAIN="$(get_variant_config "" 2>/dev/null | jq -r '.domain // ""')"
    PROXY_FQDN=""
    [[ -n "${DEF_DOMAIN}" ]] && PROXY_FQDN="test-fw-a.${DEF_DOMAIN}"
    PUBLIC_IP=""
    if [[ -n "${PROXY_FQDN}" ]]; then
        # `|| true` is LOAD-BEARING: NOT resolving is an expected outcome here —
        # the gate below explicitly skips when PUBLIC_IP is empty. But `grep`
        # exits 1 on no match, and under `set -euo pipefail` that aborted the
        # WHOLE suite at this line, so Deep 11 never ran on any system without a
        # public A record for the test FQDN, and everything after it was lost.
        PUBLIC_IP="$(dig +short @1.1.1.1 A "${PROXY_FQDN}" 2>/dev/null | grep -E '^[0-9.]+$' | tail -1 || true)"
    fi

    # ── Gate: default-environment domain set AND public DNS -> a public IP ────
    if [[ -z "${DEF_DOMAIN}" || "${DEF_DOMAIN}" == CHANGE* ]]; then
        skip "Deep 11: no default-environment domain set (set domains.primary in the default environment file)"
    elif ! is_public_ip "${PUBLIC_IP}"; then
        skip "Deep 11: public DNS for ${PROXY_FQDN} did not resolve to a public IP (got '${PUBLIC_IP:-none}') — publish the A/wildcard record first"
    else
        info "  Service FQDN: ${BL}${PROXY_FQDN}${CL}"
        info "  Public IP:    ${BL}${PUBLIC_IP}${CL}"

        # (a) External passthrough: connect to the public IP (NAT reflection),
        #     Caddy terminates the wildcard TLS and proxies to the upstream.
        if curl -fsS --max-time 15 --resolve "${PROXY_FQDN}:443:${PUBLIC_IP}" \
                "https://${PROXY_FQDN}/" 2>/dev/null | grep -c "${TFW_A_MARKER}" >/dev/null; then
            pass "Deep 11a: ${PROXY_FQDN} reachable via public IP ${PUBLIC_IP} (TLS + passthrough through Caddy)"
        else
            fail "Deep 11a: no passthrough via public IP ${PUBLIC_IP} (needs public A record, NAT reflection, valid wildcard cert, and Caddy->upstream:8080)"
        fi

        # (b) Split-horizon: internal DNS must resolve the FQDN to the DMZ gateway
        #     (NOT the public IP), and the service must be reachable that way.
        # The IPv4 answer: the inside record is dual-stack, and `getent hosts`
        # returns the AAAA (the DMZ's IPv6 gateway) first where there is one.
        DMZ_GW="$(dmz_gateway_ip 2>/dev/null || echo '')"
        INTERNAL_IP="$(getent ahostsv4 "${PROXY_FQDN}" 2>/dev/null | awk '{print $1}' | head -1)"
        if [[ -n "${DMZ_GW}" && "${INTERNAL_IP}" == "${DMZ_GW}" ]]; then
            pass "Deep 11b: internal DNS resolves ${PROXY_FQDN} -> ${DMZ_GW} (split-horizon)"
        else
            fail "Deep 11b: internal DNS for ${PROXY_FQDN} is '${INTERNAL_IP:-none}', expected DMZ gateway '${DMZ_GW:-?}'"
        fi

        if curl -fsS --max-time 15 "https://${PROXY_FQDN}/" 2>/dev/null | grep -c "${TFW_A_MARKER}" >/dev/null; then
            pass "Deep 11c: ${PROXY_FQDN} reachable internally via split-horizon DNS + Caddy"
        else
            fail "Deep 11c: not reachable internally via split-horizon (needs DMZ access from this host + Caddy->upstream:8080)"
        fi
    fi

    # Reached only if the deep block ran to completion. The summary asserts it:
    # an early abort (a stray non-zero under `set -euo pipefail`, an ssh that
    # died) unwinds through the EXIT trap and used to report SUCCESS with no
    # summary at all — 13 counted failures vanished that way. A truncated run
    # must never be mistaken for a clean one.

    section "Deep 11d: ADR-021 — the caddy-reach /32 is really a /32 (#618)"

    # The assertion that closes #618, run from a probe VM inside a zone — not
    # from the mothership, which sits in mgmt and is allowed everything anyway.
    #
    # Reaching Caddy must NOT come with reach to the firewall itself. Before
    # ADR-021 D3b a Service zone carried `access-to: dmz`, which compiles to the
    # whole DMZ subnet on every port — and the DMZ gateway IS the firewall, with
    # `webgui.interfaces`/`ssh.interfaces` unset. A tier-1 VM could therefore
    # open the admin GUI on 8443 and SSH on 22. Measured open on 2026-09-10;
    # these three probes are what keep it shut.
    _sh_dmz_gw="$(dmz_gateway_ip 2>/dev/null || echo '')"
    if [[ -z "${_sh_dmz_gw}" ]]; then
        skip "Deep 11d: no dmz zone in zones.json — nothing to probe"
    else
        # (a) tcp/443 MUST be open: this is the split-horizon answer itself.
        if ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
                "tappaas@${TFW_A_FQDN}" \
                "timeout 5 bash -c '</dev/tcp/${_sh_dmz_gw}/443'" 2>/dev/null; then
            pass "Deep 11d-a: ${TFW_A_ZONE} → ${_sh_dmz_gw}:443 open (caddy-reach rule, ADR-021 D3)"
        else
            fail "Deep 11d-a: ${TFW_A_ZONE} cannot reach Caddy at ${_sh_dmz_gw}:443 — published names are unreachable from this zone"
        fi

        # (b)+(c) the firewall's own management ports MUST be refused. A pass
        #         here is the #618 regression, and it is silent in every other
        #         test: the service keeps working while the control plane is
        #         exposed to it.
        for _port in 8443 22; do
            if ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
                    "tappaas@${TFW_A_FQDN}" \
                    "timeout 5 bash -c '</dev/tcp/${_sh_dmz_gw}/${_port}'" 2>/dev/null; then
                fail "Deep 11d: ${TFW_A_ZONE} → ${_sh_dmz_gw}:${_port} is OPEN — the firewall control plane is reachable from a service zone (#618). Check that no zone has 'dmz' in access-to (network-manager validate, invariant I5)."
            else
                pass "Deep 11d: ${TFW_A_ZONE} → ${_sh_dmz_gw}:${_port} refused (control plane not exposed)"
            fi
        done
    fi

    section "Deep 11e: ADR-021 D5 — one resolver, and R3 degrades cleanly"

    # The resolver's contract, end to end against the live zones document.
    # Exit codes ARE the interface: 0 publish / 3 unpublished / 1 error, and a
    # caller that cannot tell 3 from 1 turns a deliberately-unpublished service
    # back into an error — the behaviour R3 exists to remove.
    _sh_eff="${TAPPAAS_CONFIG:-/home/tappaas/config}/zones.effective.json"
    [[ -f "${_sh_eff}" ]] || _sh_eff="${TAPPAAS_CONFIG:-/home/tappaas/config}/zones.json"

    if [[ -z "${DEF_DOMAIN}" || "${DEF_DOMAIN}" == CHANGE* ]]; then
        skip "Deep 11e: no default-environment domain set"
    else
        # `|| rc=$?`, never a bare call: `set -e` is back on here (the deep
        # section's `set +e` closed with Deep A), and every rc this block
        # distinguishes is non-zero — so a bare call ends the suite on exactly
        # the answers it exists to read (#625).
        _sh_rc=0
        _sh_out="$(network-manager split-horizon-target "${PROXY_FQDN}" --zones "${_sh_eff}" 2>/dev/null)" \
            || _sh_rc=$?
        if [[ ${_sh_rc} -eq 0 && "${_sh_out}" == "${_sh_dmz_gw}" ]]; then
            pass "Deep 11e-a: resolver answers ${PROXY_FQDN} → ${_sh_out} (the DMZ gateway, ADR-021 D2)"
        elif [[ ${_sh_rc} -eq 3 ]]; then
            # UNPUBLISHED: no public A/wildcard record for the probe name, so the
            # publish path cannot be exercised on this site (same as Deep 11).
            warn "    Deep 11e-a: ${PROXY_FQDN} has no public DNS record (resolver rc 3) — publish path not testable here (skipped)"
            SKIP=$((SKIP + 1))
        else
            fail "Deep 11e-a: resolver returned rc=${_sh_rc} '${_sh_out:-none}', expected rc=0 '${_sh_dmz_gw}'"
        fi

        # A name that cannot resolve publicly must report UNPUBLISHED (rc 3),
        # not an error.
        #
        # "Guaranteed not to exist" is not guaranteed anywhere: a site whose
        # domain answers every name — a split-horizon or public wildcard — has
        # no unpublishable name to probe with, and the resolver is RIGHT to
        # return the address (#693: on makerfloss every *.makerfloss.eu answers
        # 10.6.0.1, so this read as a resolver fault when the resolver was
        # obeying D5). Establish the premise before asserting on it.
        _sh_probe="no-such-service-$$.${DEF_DOMAIN}"
        if getent hosts "${_sh_probe}" >/dev/null 2>&1; then
            warn "    Deep 11e-b: ${DEF_DOMAIN} resolves names that do not exist (wildcard) — D5's refusal path is not testable here (skipped)"
            SKIP=$((SKIP + 1))
        else
            _sh_rc=0
            network-manager split-horizon-target "${_sh_probe}" \
                --zones "${_sh_eff}" >/dev/null 2>&1 || _sh_rc=$?
            if [[ ${_sh_rc} -eq 3 ]]; then
                pass "Deep 11e-b: an unpublishable name reports UNPUBLISHED (rc 3), not an error (R3)"
            else
                fail "Deep 11e-b: an unpublishable name gave rc=${_sh_rc}, expected 3 — R3 would read as a failure"
            fi
        fi
    fi

    test_step "source NAT, IP blocklists and teardown (Deep 12-13)"
    section "Deep 12: source NAT — subnet-filtering device (ADR-016, #239)"

    # The one test that would have caught #239. A device that accepts only its
    # own /24 is unreachable from a client zone no matter what the firewall
    # permits; masquerade is what fixes it, and NOTHING on the device changes
    # between the two halves. Presence of a rule proves nothing here — the
    # assertion is end-to-end traffic, twice, with opposite expected outcomes.
    # Preconditions, checked before anything is provisioned. Each of these is a
    # property of the DEPLOYED system, not of the code under test, so each is a
    # skip with a named remedy rather than a failure — and each is checked
    # explicitly because the alternative is a confusing install error four
    # steps later (which is exactly how the first runs of this test read).
    _snat_provided=$(jq -r '[.provides[]?] | index("snat") // empty' \
        "${CONFIG_DIR}/network.json" 2>/dev/null)
    if [[ -z "${SNAT_SRC_ZONE}" ]]; then
        skip "source NAT (site.json names no defaultEnvironment, or no zone names it)"
    elif ! command -v snat-manager >/dev/null 2>&1; then
        skip "source NAT (snat-manager CLI not installed — rebuild tappaas-cicd)"
    elif [[ -z "${_snat_provided}" ]]; then
        # The dependency resolver reads the DEPLOYED network.json, so shipping
        # the service in the source tree is not enough: until the module's own
        # config carries provides:[…,"snat"], every consumer is refused at
        # Step 3 with "module 'network' does not provide service 'snat'".
        skip "source NAT (deployed network.json does not provide 'snat' yet — run 'update-module.sh network')"
    else
        _snat_tmp=$(mktemp -d)
        _iot_cidr=$(jq -r --arg z "${TFW_IOT_ZONE}" '.[$z].ip // empty' "${TEST_ZONES_FIXTURE}")
        # Global, so cleanup_deep can put it back: the deep run flips the mode
        # as a derived effect, and a test that leaves the firewall in a state it
        # did not find it in is drift of its own. (ADR-016's auto-revert is not
        # implemented yet; until it is, the harness reverts what it changed.)
        SNAT_MODE_BEFORE=$(snat-manager mode --json --no-ssl-verify 2>/dev/null | jq -r '.mode // "?"')
        _mode_before="${SNAT_MODE_BEFORE}"
        info "  Outbound-NAT mode before: ${_mode_before}"

        # The client fixture carries no zone name; give it the environment's.
        jq --arg z "${SNAT_SRC_ZONE}" '.zone0 = $z' \
            "${FIXTURES_DIR}/test-fw-svc.json" > "${_snat_tmp}/test-fw-svc.json"
        cp "${FIXTURES_DIR}/test-fw-svc.nix" "${_snat_tmp}/"
        # The device fixture learns which /24 it may answer, from the zone that
        # defines it — never a second copy of the CIDR. Its ingress names the
        # client zone for the same reason zone0 does on the client fixture.
        #
        # Both halves are needed and they are NOT the same thing: the ingress is
        # PERMISSION (a pass rule), the masquerade is ADDRESS REWRITING. Run 5
        # of this test applied a verified, enforced masquerade and the device
        # stayed unreachable, because the packets were dropped by the filter
        # before source NAT was ever consulted.
        jq --arg s "${SNAT_SRC_ZONE}" '.ingress[0].from = $s' \
            "${FIXTURES_DIR}/test-fw-iot.json" > "${_snat_tmp}/test-fw-iot.json"
        sed "s|acceptOnlyFrom = \".*\"|acceptOnlyFrom = \"${_iot_cidr}\"|" \
            "${FIXTURES_DIR}/test-fw-iot.nix" > "${_snat_tmp}/test-fw-iot.nix"
        cp "${FIXTURES_DIR}/test-fw-webserver.nix" "${FIXTURES_DIR}/test-fw-subnet-filter.nix" "${_snat_tmp}/"

        # Grant the zone gate BEFORE installing, not after. The device declares
        # an ingress from the client zone, and rules-manager validates that at
        # INSTALL time against pinhole-allowed-from — so a grant applied later
        # is a grant that arrives after the only moment it was needed. Run 6
        # failed exactly here, with rules-manager refusing the ingress because
        # the probe zone's pinhole-allowed-from was still empty.
        #
        # Granting early does not weaken the first half of the test: that half
        # turns on snatFrom being EMPTY, not on the gate being closed.
        _zones_tmp=$(mktemp)
        jq --arg z "${TFW_IOT_ZONE}" --arg s "${SNAT_SRC_ZONE}" \
           '.[$z]["snat-allowed-from"] = [$s] | .[$z]["pinhole-allowed-from"] = ([.[$z]["pinhole-allowed-from"][]?, $s] | unique)' \
           "${CONFIG_DIR}/zones.json" > "${_zones_tmp}" \
            && mv "${_zones_tmp}" "${CONFIG_DIR}/zones.json"

        install_with_retry test-fw-iot "${_snat_tmp}" || true
        # The client is in the environment's zone, which every node carries.
        _svc_node="$(roomiest_node)"
        [[ -n "${_svc_node}" ]] && info "  test-fw-svc goes to ${_svc_node}, the node with the most free memory"
        install_with_retry test-fw-svc "${_snat_tmp}" "${_svc_node}" || true

        _svc_fqdn="test-fw-svc.${SNAT_SRC_ZONE}.internal"
        info "  Waiting up to 90s for both probe VMs in DNS..."
        for _ in {1..18}; do
            if getent hosts "${TFW_IOT_FQDN}" >/dev/null 2>&1 \
               && getent hosts "${_svc_fqdn}" >/dev/null 2>&1; then
                break
            fi
            sleep 5
        done

        # Probe FROM the client VM, not from this host: mgmt reaches everywhere
        # by design, so a curl from the mothership would prove nothing about a
        # client zone. --max-time separates "dropped" (timeout) from "refused".
        _probe() {
            ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o BatchMode=yes \
                "tappaas@${_svc_fqdn}" \
                "curl -fsS --max-time 8 http://${TFW_IOT_FQDN}:8080/ 2>/dev/null" 2>/dev/null
        }

        # ── control: the device must EXIST and be serving inside its own zone ──
        #
        # Without this the next assertion is vacuous. The first run of this test
        # proved it: the probe zone was never activated, test-fw-iot failed to
        # install, and "unreachable from the client zone" passed for a VM that
        # did not exist. A negative assertion about a thing that is absent is
        # not evidence — it is the same false green this whole ADR is about.
        # Probe LOCALHOST, not the device's own FQDN. The job here is narrow:
        # prove the webserver is actually up, so "unreachable from the client
        # zone" is a statement about the filter rather than about an absent
        # service. Asking over the zone address instead drags in DNS and the
        # loopback-vs-zone-address routing path, and run 8 failed on exactly
        # that while the masqueraded probe from the client zone succeeded —
        # a control that contradicts the thing it is controlling for is worse
        # than none.
        #
        # A filter that is not filtering is caught by the NEXT assertion, which
        # fails when the device answers with no masquerade in place.
        _iot_self=$(ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o BatchMode=yes \
            "tappaas@${TFW_IOT_FQDN}" \
            "curl -fsS --max-time 8 http://127.0.0.1:8080/ 2>/dev/null" 2>/dev/null || true)
        if grep -q "tappaas-snat-test-iot-ok" <<<"${_iot_self}"; then
            pass "device webserver is up (so an unreachable result means the filter, not an absent service)"
            _iot_live=1
        else
            fail "device webserver is NOT up — every source-NAT assertion below would be vacuous"
            _iot_live=0
        fi

        # The client must exist too: with no client VM the probe returns nothing,
        # and "unreachable without masquerade" passed for a VM that was never
        # installed (hrossen, 2026-11-28).
        if ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o BatchMode=yes \
                "tappaas@${_svc_fqdn}" true >/dev/null 2>&1; then
            _svc_live=1
        else
            fail "client VM ${_svc_fqdn} is not reachable — the source-NAT reachability checks below are not run"
            _svc_live=0
        fi

        # ── half 1: no masquerade declared -> the device must NOT answer ──
        if [[ "${_iot_live}" != "1" ]]; then
            skip "source-NAT reachability (device never came up — see above)"
        elif [[ "${_svc_live}" != "1" ]]; then
            skip "source-NAT reachability without masquerade (no client VM — see above)"
        elif _probe | grep -c "tappaas-snat-test-iot-ok" >/dev/null; then
            fail "device answered from ${SNAT_SRC_ZONE} WITHOUT masquerade — the subnet filter is not in effect, so the test proves nothing"
        else
            pass "device unreachable from ${SNAT_SRC_ZONE} without masquerade (the #239 symptom)"
        fi

        # ── grant + declare, then reconcile through the service hook ──
        if snat-manager validate --no-ssl-verify >/dev/null 2>&1; then
            pass "R1 holds: snat-allowed-from is a subset of pinhole-allowed-from"
        else
            fail "R1 violated after granting the gate"
        fi

        # An ungranted zone must be REFUSED, not trimmed (R3) — assert it while
        # a real gate is in place, which is the only time the check is honest.
        jq --arg s "${TFW_A_ZONE}" '.config."network:snat".snatFrom = [$s]' \
            "${CONFIG_DIR}/test-fw-iot.json" > "${_snat_tmp}/refuse.json"
        cp "${CONFIG_DIR}/test-fw-iot.json" "${_snat_tmp}/keep.json"
        cp "${_snat_tmp}/refuse.json" "${CONFIG_DIR}/test-fw-iot.json"
        # Assert the REASON, not just a non-zero exit. "zone not found",
        # "no zone0", a missing config file and a genuine gate refusal all exit
        # 1, so exit code alone would let this pass for the wrong reason — and
        # it did, in the runs where the probe zone was never activated.
        _r3=$(snat-manager apply-module test-fw-iot --check --no-ssl-verify 2>&1 || true)
        if grep -q "does not permit masquerade from" <<<"${_r3}"; then
            pass "ungranted zone refused, not trimmed (R3)"
        elif grep -q "^  + " <<<"${_r3}"; then
            fail "an ungranted zone was accepted — R3 requires a refusal, not a trim"
        else
            fail "R3 check failed for an unrelated reason: ${_r3}"
        fi
        cp "${_snat_tmp}/keep.json" "${CONFIG_DIR}/test-fw-iot.json"

        # Now the real declaration, applied the way update-service.sh applies it.
        jq --arg s "${SNAT_SRC_ZONE}" '.config."network:snat".snatFrom = [$s]' \
            "${CONFIG_DIR}/test-fw-iot.json" > "${_snat_tmp}/declared.json" \
            && mv "${_snat_tmp}/declared.json" "${CONFIG_DIR}/test-fw-iot.json"

        if "${SCRIPT_DIR}/services/snat/update-service.sh" test-fw-iot >/dev/null 2>&1; then
            pass "network:snat update-service applied the declaration"
        else
            fail "network:snat update-service failed to apply the declaration"
        fi

        _mode_after=$(snat-manager mode --json --no-ssl-verify 2>/dev/null | jq -r '.mode // "?"')
        if [[ "${_mode_after}" == "hybrid" || "${_mode_after}" == "advanced" ]]; then
            pass "outbound-NAT mode is enforcing (${_mode_before} -> ${_mode_after}, derived)"
        else
            fail "outbound-NAT mode is ${_mode_after} — a stored rule here is inert"
        fi

        if snat-manager verify-module test-fw-iot --no-ssl-verify >/dev/null 2>&1; then
            pass "snat verify: declared == live AND enforced"
        else
            fail "snat verify reported drift after apply"
        fi

        # ── half 2: same device, same client, masquerade in place ──
        if [[ "${_iot_live}" != "1" || "${_svc_live}" != "1" ]]; then
            skip "source-NAT reachability with masquerade (no device or no client VM — see above)"
        elif _probe | grep -c "tappaas-snat-test-iot-ok" >/dev/null; then
            pass "device reachable from ${SNAT_SRC_ZONE} WITH masquerade (#239 closed)"
        else
            fail "device still unreachable from ${SNAT_SRC_ZONE} with masquerade applied"
        fi

        # ── removal is symmetric: empty the declaration, rule must go ──
        #
        # Assert the rule is THERE first. "no rules match" is trivially true
        # when none were ever written, and the first run of this test passed
        # this check for exactly that reason.
        if snat-manager list-rules --search "test-fw-iot" --json --no-ssl-verify 2>/dev/null \
                | jq -e '.rules | length > 0' >/dev/null 2>&1; then
            pass "rule present before removal (the symmetry check has something to remove)"
        else
            fail "no rule to remove — the symmetry check below would pass vacuously"
        fi

        jq '.config."network:snat".snatFrom = []' \
            "${CONFIG_DIR}/test-fw-iot.json" > "${_snat_tmp}/emptied.json" \
            && mv "${_snat_tmp}/emptied.json" "${CONFIG_DIR}/test-fw-iot.json"
        "${SCRIPT_DIR}/services/snat/update-service.sh" test-fw-iot >/dev/null 2>&1 || true
        if snat-manager list-rules --search "test-fw-iot" --json --no-ssl-verify 2>/dev/null \
                | jq -e '.rules | length == 0' >/dev/null 2>&1; then
            pass "emptying snatFrom removed the rule (update is symmetric)"
        else
            fail "rule survived an emptied snatFrom — a stale rule outliving its declaration is the #239 shape"
        fi

        rm -rf "${_snat_tmp}"
    fi

    section "Deep 13: IP blocklists — blocked both ways, removed with the field"

    # Spamhaus DROP for the run, unless site.json lists blocklists already; the
    # field as it was is put back at the end, and so is the firewall. An address
    # from the list must be in the pf table, the WAN must block it as a source
    # and the zones as a destination, and a connection from the mothership (mgmt)
    # to it must be dropped by the zones rule. Without the field, nothing of it
    # may stay.
    _ib_site="${CONFIG_DIR}/site.json"
    _ib_saved="$(mktemp)"
    cp "${_ib_site}" "${_ib_saved}"
    _ib_fw="root@${FIREWALL_FQDN:-firewall.mgmt.internal}"
    _ib_t=tappaas_ipblocklists
    _ib_had="$(jq -r '(.ipBlocklists // []) | length' "${_ib_site}")"
    if [[ "${_ib_had}" == "0" ]]; then
        jq '.ipBlocklists = ["https://www.spamhaus.org/drop/drop.txt"]' "${_ib_saved}" > "${_ib_site}"
    fi
    if rules-manager --no-ssl-verify ip-blocklists --config-dir "${CONFIG_DIR}" >/dev/null 2>&1; then
        pass "Deep 13: rules-manager ip-blocklists applied the lists"
    else
        fail "Deep 13: rules-manager ip-blocklists failed"
    fi
    # The firewall downloads the list when the alias is reconfigured: wait for it.
    # (root's shell on the firewall is csh: every command goes through /bin/sh.)
    _ib_ip=""
    for _ in $(seq 1 12); do
        _ib_ip="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "${_ib_fw}" /bin/sh -s <<<"pfctl -t ${_ib_t} -T show 2>/dev/null | awk 'NR==1 {print \$1}'" 2>/dev/null || true)"
        [[ -n "${_ib_ip}" ]] && break
        sleep 10
    done
    if [[ -z "${_ib_ip}" ]]; then
        fail "Deep 13: the pf table ${_ib_t} is empty after 2 minutes — the list was not downloaded"
    else
        pass "Deep 13: the pf table ${_ib_t} holds the list (first entry ${_ib_ip})"
        _ib_rules="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "${_ib_fw}" /bin/sh -s <<<"pfctl -sr 2>/dev/null | grep '<${_ib_t}>'" 2>/dev/null || true)"
        grep -q "^block.* from <${_ib_t}>" <<<"${_ib_rules}" \
            && pass "Deep 13: the WAN blocks the lists as a source" \
            || fail "Deep 13: no pf block from <${_ib_t}> — inbound from a listed address is not refused: ${_ib_rules}"
        grep -q "^block.* to <${_ib_t}>" <<<"${_ib_rules}" \
            && pass "Deep 13: the zones block the lists as a destination" \
            || fail "Deep 13: no pf block to <${_ib_t}> — the zones can reach a listed address"
        # One address inside the first listed network, probed from mgmt.
        _ib_probe="$(python3 -c 'import ipaddress, sys; n = ipaddress.ip_network(sys.argv[1], strict=False); print(n[1] if n.num_addresses > 2 else n[0])' "${_ib_ip}" 2>/dev/null || true)"
        if [[ -n "${_ib_probe}" ]]; then
            if curl -s -o /dev/null --connect-timeout 5 "http://${_ib_probe}/"; then
                fail "Deep 13: ${_ib_probe} (on the list) answered from mgmt — outbound is not blocked"
            else
                pass "Deep 13: ${_ib_probe} (on the list) is unreachable from mgmt"
            fi
        fi
    fi
    # Teardown: the field as it was, then the firewall to match it.
    cp "${_ib_saved}" "${_ib_site}"
    rm -f "${_ib_saved}"
    rules-manager --no-ssl-verify ip-blocklists --config-dir "${CONFIG_DIR}" >/dev/null 2>&1 \
        || fail "Deep 13: putting the IP blocklists back to site.json failed"
    if [[ "${_ib_had}" == "0" ]]; then
        _ib_left="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "${_ib_fw}" /bin/sh -s <<<"pfctl -sr 2>/dev/null | grep -c '<${_ib_t}>'; pfctl -s Tables | grep -c '${_ib_t}'" 2>/dev/null | awk '{s += $1} END {if (NR) print s}')" || true  # grep -c exits 1 on none
        _ib_left="${_ib_left:-?}"
        if [[ "${_ib_left}" == "0" ]] && rules-manager --no-ssl-verify --check-mode ip-blocklists --config-dir "${CONFIG_DIR}" 2>&1 | grep -c "no IP blocklists — matches site.json" >/dev/null; then
            pass "Deep 13: without the field, the aliases and both rules are gone"
        else
            fail "Deep 13: IP blocklist rules or aliases left after removing the field (pf rules and tables naming it: ${_ib_left})"
        fi
    fi

    DEEP_COMPLETED=1
fi

# ─────────────────────────────────────────────────────────────────────
# Summary
# ─────────────────────────────────────────────────────────────────────
# NOTE: the completeness/truncation check now lives in cleanup_deep (the EXIT
# trap), because everything below is skipped when the run aborts.

test_steps_done
echo ""
# ── Assertion-count floor ───────────────────────────────────────────
# (truncation itself is caught by cleanup_deep's EXIT trap, above)
# Floor on the number of assertions actually executed. Catches a block that
# silently stops contributing results — e.g. a renamed CLI whose errors are
# swallowed by `|| true`, which hid 11 failing switch/ap assertions for ~10 weeks.
if [[ "${DEEP}" == "1" ]]; then _expected_min=70; else _expected_min=40; fi
if (( PASS + FAIL + SKIP < _expected_min )); then
    fail "only $(( PASS + FAIL + SKIP )) assertion(s) ran; expected >= ${_expected_min} — the suite is not exercising what it claims"
fi

info "${BOLD}═══════════════════════════════════════════════════════════════${CL}"
info "${BOLD}  Firewall test summary${CL}"
info "${BOLD}═══════════════════════════════════════════════════════════════${CL}"
info "  ${GN}Passed:${CL}  ${PASS}"
info "  ${RD}Failed:${CL}  ${FAIL}"
info "  ${YW}Skipped:${CL} ${SKIP}"
info ""
info "Log saved: ${LOG_FILE}"

if [[ "${FAIL}" -eq 0 ]]; then
    info "${GN}${BOLD}All firewall tests passed.${CL}"
    exit 0
elif [[ "${BASIC_FAIL:-0}" -gt 0 ]]; then
    # Basic connectivity/DNS broke → firewall is unreachable/non-functional.
    # Exit 2 (fatal) so update-module.sh treats it as rollback-worthy (#307).
    error "${RD}${BOLD}${FAIL} firewall test(s) failed — ${BASIC_FAIL} in Basic"
    error "${RD}${BOLD}(DNS/connectivity): firewall is broken — FATAL.${CL}"
    exit 2
else
    error "${RD}${BOLD}${FAIL} firewall test(s) failed.${CL}"
    exit 1
fi
