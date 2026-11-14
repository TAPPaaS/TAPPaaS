#!/usr/bin/env bash
#
# wgvpn.test.sh — the admin VPN's client config (#856), offline.
#
# Sources wgvpn/wgvpn-lib.sh with the OPNsense API replaced by fixtures
# (test/fixtures/wgvpn/, captured from hrossen) and zones.json by the test
# fixture, and checks what `wgvpn config` and `wgvpn list` print: the site's
# DNS, mgmt, the DMZ gateway /32 and its IPv6 /128 — or a note when the site
# has no IPv6 — and which peers still hold a config from before #856; and that
# the port is the admin instance's own (hrossen's listens on 51820, not the
# 51821 a new instance gets): the WAN rule check, the Endpoint, the relink.
#
# Prints "Results: N passed, M failed"; exits 1 on any failure.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NM="$(cd "${HERE}/../.." && pwd)"
FX="${HERE}/../fixtures/wgvpn"
PASS=0
FAIL=0
ok()  { echo "  ok: $*";   PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $*"; FAIL=$((FAIL + 1)); }

TMP="$(mktemp -d)"
trap 'rm -rf -- "${TMP}"' EXIT

# shellcheck source=../../wgvpn/wgvpn-lib.sh
. "${NM}/wgvpn/wgvpn-lib.sh"

IFACES="${FX}/interfacesInfo.json"
SERVERS="${FX}/searchServer.json"
RULES="${FX}/searchRule.json"
_ow_api() {
    local path="${!#}"
    case "${path}" in
        */interfaces/overview/interfacesInfo) cat "${IFACES}" ;;
        */wireguard/server/searchServer)      cat "${SERVERS}" ;;
        */wireguard/server/getServer/*)       cat "${FX}/getServer.json" ;;
        */wireguard/server/setServer/*)       printf '%s\n' "$@" > "${TMP}/setServer.args"; echo '{"result":"saved"}' ;;
        */wireguard/client/searchClient)      cat "${FX}/searchClient.json" ;;
        */firewall/filter/searchRule)         cat "${RULES}" ;;
        *) echo '{}' ;;
    esac
}

export TAPPAAS_CONFIG_DIR="${TMP}/config"
# The mothership's own WAN address is an endpoint fallback: not this test's (hrossen, 2026-11-03).
export TAPPAAS_WAN_ADDRESS_FILE="${TMP}/no-wan-address.json"
mkdir -p "${TAPPAAS_CONFIG_DIR}"
ZONES="${TAPPAAS_CONFIG_DIR}/zones.json"
# The test fixture's dmz has no ipv6Subnet; hrossen's has 97.
jq '.dmz.ipv6Subnet = 97' "${HERE}/../fixtures/zones.json" > "${ZONES}"

line() { grep -E "^$1 *=" <<<"$2" | sed -E 's/^[^=]*= *//'; }

echo "== wgvpn: the client config (#856) =="

# ── gateway arithmetic ──
[[ "$(av_first_host 10.0.0.0/24)" == 10.0.0.1 ]] && ok "first host of 10.0.0.0/24 is 10.0.0.1" || bad "first host of 10.0.0.0/24"
[[ "$(av_first_host 10.6.0.17/24)" == 10.6.0.1 ]] && ok "first host of an unaligned 10.6.0.17/24 is 10.6.0.1" || bad "unaligned first host"
[[ "$(av_first_host 172.16.0.0/12)" == 172.16.0.1 ]] && ok "first host of 172.16.0.0/12 is 172.16.0.1" || bad "/12 first host"
av_first_host 10.6.0.0 >/dev/null 2>&1 && bad "a network without a prefix length was accepted" || ok "a network without a prefix length is refused"

# ── a site with IPv6 (hrossen) ──
cfg="$(av_client_config 10.255.1.2/32 203.0.113.190:51821 2>"${TMP}/err")"
[[ "$(line DNS "${cfg}")" == 10.0.0.1 ]] && ok "DNS = the mgmt gateway (10.0.0.1)" || bad "DNS line: '$(line DNS "${cfg}")'"
want="10.0.0.0/24, 10.6.0.1/32, 2001:db8:3:8261:98:34ff:fe69:901a/128"
[[ "$(line AllowedIPs "${cfg}")" == "${want}" ]] && ok "AllowedIPs = mgmt, the DMZ gateway /32 and its global IPv6 /128" \
    || bad "AllowedIPs: '$(line AllowedIPs "${cfg}")' (want '${want}')"
[[ "$(line Address "${cfg}")" == "10.255.1.2/32, fd00:255:1::2/128" && "$(line Endpoint "${cfg}")" == 203.0.113.190:51821 ]] \
    && ok "Address = the peer's own, plus a tunnel IPv6 address for the IPv6 route; Endpoint kept" || bad "Address/Endpoint: '$(line Address "${cfg}")'"
[[ "$(av_peer_v6 10.255.1.17/32)" == fd00:255:1::17/128 ]] && ok "the tunnel IPv6 address follows the peer's IPv4" || bad "av_peer_v6"
[[ "$(line PublicKey "${cfg}")" == "Ov1AdZIdxOnGZa3FyZ4HpUAqfb6lP+A1qBd2nzWcMQ0=" ]] && ok "PublicKey is the admin server's" || bad "PublicKey"
grep -q '^# tappaas-admin client config v3' <<<"${cfg}" && ok "the config says its version (v3)" || bad "no version line"
grep -q 'no IPv6 route' <<<"${cfg}" && bad "a note about IPv6 on a site that has it" || ok "no IPv6 note on a site with IPv6"
[[ ! -s "${TMP}/err" ]] && ok "nothing on stderr" || bad "stderr: $(cat "${TMP}/err")"

# ── the dmz zone has no ipv6Subnet ──
jq 'del(.dmz.ipv6Subnet)' "${HERE}/../fixtures/zones.json" > "${ZONES}"
cfg="$(av_client_config 10.255.1.2/32 x:51821 2>/dev/null)"
[[ "$(line AllowedIPs "${cfg}")" == "10.0.0.0/24, 10.6.0.1/32" ]] && ok "no ipv6Subnet: AllowedIPs = mgmt and the DMZ gateway /32" \
    || bad "no ipv6Subnet: AllowedIPs '$(line AllowedIPs "${cfg}")'"
grep -q '^# no IPv6 route: the dmz zone has no ipv6Subnet' <<<"${cfg}" && ok "…with a note saying why" || bad "no-ipv6Subnet note missing"
[[ "$(line Address "${cfg}")" == 10.255.1.2/32 ]] && ok "…and no tunnel IPv6 address without the IPv6 route" || bad "no ipv6Subnet: Address '$(line Address "${cfg}")'"

# ── ipv6Subnet set, but the firewall's dmz interface has no global IPv6 ──
jq '.dmz.ipv6Subnet = 97' "${HERE}/../fixtures/zones.json" > "${ZONES}"
IFACES="${TMP}/ifaces-v4.json"
jq '.rows |= map(.ipv6 |= map(select(.ipaddr | startswith("fe80"))))' "${FX}/interfacesInfo.json" > "${IFACES}"
cfg="$(av_client_config 10.255.1.2/32 x:51821 2>/dev/null)"
[[ "$(line AllowedIPs "${cfg}")" == "10.0.0.0/24, 10.6.0.1/32" ]] && ok "no global IPv6 on dmz: no /128 (link-local is not used)" \
    || bad "link-local-only: AllowedIPs '$(line AllowedIPs "${cfg}")'"
grep -q "^# no IPv6 route: the firewall's dmz interface (10.6.0.1) has no global IPv6 address" <<<"${cfg}" \
    && ok "…with a note saying why" || bad "no-global-v6 note missing"
IFACES="${FX}/interfacesInfo.json"

# ── no zones.json: mgmt as before, a warning, no DMZ route ──
rm -f "${ZONES}"
cfg="$(av_client_config 10.255.1.2/32 x:51821 2>"${TMP}/err")"
[[ "$(line AllowedIPs "${cfg}")" == "${AV_MGMT_SUBNET}" && "$(line DNS "${cfg}")" == 10.0.0.1 ]] \
    && ok "no zones.json: mgmt only, DNS from the mgmt default" || bad "no zones.json: '$(line AllowedIPs "${cfg}")'"
grep -q 'no dmz zone' "${TMP}/err" && ok "…and a warning that the published names have no route" || bad "no warning without zones.json"
jq '.dmz.ipv6Subnet = 97' "${HERE}/../fixtures/zones.json" > "${ZONES}"

# ── which peers hold a config from before #856 ──
out="$(av_list 2>/dev/null)"
grep -qE '^  - lars-mac  10\.255\.1\.2/32  config v1: no DNS, mgmt only — re-issue \(network-manager wgvpn config lars-mac\) and re-import$' <<<"${out}" \
    && ok "list: a peer with no record is v1, with the command that re-issues it" || bad "list (before): $(grep lars-mac <<<"${out}")"
grep -q satellite1 <<<"${out}" && bad "list shows a peer outside the admin overlay" || ok "list keeps to the admin overlay's peers"

cfg="$(av_config_cmd lars-mac "" "" 2>/dev/null)"
[[ "$(line Address "${cfg}")" == "10.255.1.2/32, fd00:255:1::2/128" ]] && ok "config <name>: the peer's address is looked up" || bad "config <name>: Address '$(line Address "${cfg}")'"
[[ "$(line Endpoint "${cfg}")" == "<satellite-or-cluster-public-ip>:51820" ]] && ok "config <name>: Endpoint found as add-peer finds it, on the instance's port" \
    || bad "config <name>: Endpoint '$(line Endpoint "${cfg}")'"
[[ "$(jq -r '."lars-mac".config' "$(av_issued_file)" 2>/dev/null)" == 3 ]] && ok "config <name> records v3 as issued to the peer" || bad "nothing recorded in $(av_issued_file)"
out="$(av_list 2>/dev/null)"
grep -qE "^  - lars-mac  10\.255\.1\.2/32  config v3 issued [0-9]{4}-[0-9]{2}-[0-9]{2}$" <<<"${out}" \
    && ok "list: the re-issued peer is v3" || bad "list (after): $(grep lars-mac <<<"${out}")"
grep -q 'lars-phone  10.255.1.3/32  config v1' <<<"${out}" && ok "list: the other peer is still v1" || bad "list: lars-phone"

jq '."lars-phone" = {ip: "10.255.1.3/32", config: 2, issued: "2026-10-18"}' "$(av_issued_file)" > "${TMP}/issued.json" && mv "${TMP}/issued.json" "$(av_issued_file)"
grep -qE '^  - lars-phone  10\.255\.1\.3/32  config v2: no IPv6 address, a Mac sends IPv6 for the published names outside the tunnel — re-issue \(network-manager wgvpn config lars-phone\) and re-import$' <<<"$(av_list 2>/dev/null)" \
    && ok "list: a v2 peer is told why to re-issue" || bad "list (v2): $(av_list 2>/dev/null | grep lars-phone)"
av_config_cmd 10.255.1.3/32 h:1 >/dev/null 2>&1
[[ "$(jq -r '."lars-phone".ip' "$(av_issued_file)")" == 10.255.1.3/32 ]] && ok "config <ip/32> records the peer that has the address" || bad "config <ip/32> not recorded"
av_config_cmd nosuch >/dev/null 2>&1 && bad "config of an unknown name succeeded" || ok "config of an unknown name is refused"
av_forget_issued lars-phone
[[ "$(jq -r 'has("lars-phone")' "$(av_issued_file)")" == false ]] && ok "remove-peer forgets the record" || bad "record kept after forget"

# The console's setup view reads the peer names off `list` (ui/src/setup.ts):
# the version after the address must not change what it reads.
[[ "$(sed -n 's/^  - \([^ ]*\) .*/\1/p' <<<"${out}" | tr '\n' ,)" == "lars-mac,lars-phone," ]] \
    && ok "list: the peer name is still the first word of its row" || bad "list row format"

# ── the instance's own port ──
[[ "$(av_server_port)" == 51820 ]] && ok "the admin instance's port is read from it (51820)" || bad "av_server_port: '$(av_server_port)'"
out="$(av_list 2>/dev/null)"
grep -qx 'server : tappaas-admin (uuid=52205096-3de4-4f54-bae8-a9bc74998380) port=51820' <<<"${out}" \
    && ok "list: the server line has the real port" || bad "list server line: $(grep '^server' <<<"${out}")"
grep -qx "wan    : present (UDP 51820 -> This Firewall, rule 'tappaas-admin WAN :51820')" <<<"${out}" \
    && ok "list: the WAN rule for that port is found, and named" || bad "list wan line: $(grep '^wan' <<<"${out}")"
# found by what it does: another description, the same rule
jq '.rows |= map(if .destination_port == "51820" then .description = "admin wg by hand" else . end)' "${FX}/searchRule.json" > "${TMP}/rules.json"
RULES="${TMP}/rules.json"
grep -qx "wan    : present (UDP 51820 -> This Firewall, rule 'admin wg by hand')" <<<"$(av_list 2>/dev/null)" \
    && ok "list: a WAN rule is recognised by port and protocol, whatever its description" || bad "rule by description only"
# a rule named for the port but passing another, or disabled, is not it
jq '.rows |= map(if .destination_port == "51820" then .destination_port = "51821" else . end)' "${FX}/searchRule.json" > "${TMP}/rules.json"
grep -qx 'wan    : MISSING (UDP 51820 -> This Firewall)' <<<"$(av_list 2>/dev/null)" \
    && ok "list: a WAN rule for another port leaves the instance's MISSING" || bad "another port taken: $(av_list 2>/dev/null | grep '^wan')"
jq '.rows |= map(if .destination_port == "51820" then .enabled = "0" else . end)' "${FX}/searchRule.json" > "${TMP}/rules.json"
[[ -z "$(av_wan_rule_uuid 51820)" ]] && ok "a disabled WAN rule does not count" || bad "a disabled rule counted"
RULES="${FX}/searchRule.json"
[[ "$(av_wan_rule_uuid 51830)" == e115626c-db86-46f4-bdab-3e6049f17774 && -z "$(av_wan_rule_uuid 51821)" ]] \
    && ok "av_wan_rule_uuid <port> finds the rule for exactly that port" || bad "av_wan_rule_uuid by port"
# no instance yet: the port a new one gets
echo '{"rows": []}' > "${TMP}/servers.json"; SERVERS="${TMP}/servers.json"
[[ "$(av_server_port)" == "${SAT_ADMIN_WGPORT}" ]] && ok "no instance: the port a new one gets (${SAT_ADMIN_WGPORT})" || bad "no instance: '$(av_server_port)'"
SERVERS="${FX}/searchServer.json"
# re-linking the peers keeps the instance's port
rm -f "${TMP}/setServer.args"
av_relink_peers 52205096-3de4-4f54-bae8-a9bc74998380 >/dev/null
[[ "$(grep -o '"port":"[0-9]*"' "${TMP}/setServer.args" 2>/dev/null)" == '"port":"51820"' ]] \
    && ok "relinking the peers keeps the instance's port" || bad "relink wrote: $(grep -o '"port":"[0-9]*"' "${TMP}/setServer.args" 2>/dev/null)"

# ── peers as JSON (network-manager report, ADR-040) ──
pj="$(av_peers_json 2>/dev/null)"
[[ "$(jq -r '.[0].name + " " + .[0].tunneladdress' <<<"${pj}")" == "lars-mac 10.255.1.2/32" ]] \
    && ok "peers: a JSON array of the admin peers, with their tunnel address" || bad "peers JSON: ${pj}"
[[ "$(jq -r '.[0] | has("publicKey") and has("endpoint")' <<<"${pj}")" == true ]] \
    && ok "peers: every peer carries publicKey and endpoint" || bad "peers JSON fields: ${pj}"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
