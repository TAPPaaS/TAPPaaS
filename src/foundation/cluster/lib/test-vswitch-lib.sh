#!/usr/bin/env bash
# Unit tests for vswitch-lib.sh: rented servers joined by a vSwitch.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=vswitch-lib.sh
. "${HERE}/vswitch-lib.sh"
pass=0; fail=0
check() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); printf '  FAIL: %s\n--- got\n%s\n--- want\n%s\n' "$1" "$2" "$3"; fi; }
rc() { "$@" >/dev/null 2>&1; echo $?; }

check "parse a vSwitch spec"            "$(vs_parse 4000:172.31.1.11/24)" "4000 172.31.1.11/24"
check "VLAN below the provider's range" "$(rc vs_parse 100:172.31.1.11/24)" "1"
check "VLAN above it"                   "$(rc vs_parse 4092:172.31.1.11/24)" "1"
check "no prefix"                       "$(rc vs_parse 4000:172.31.1.11)" "1"
check "inside 10/8 is refused"          "$(rc vs_parse 4000:10.200.0.1/24)" "1"
check "a public range is refused"       "$(rc vs_parse 4000:88.99.192.1/24)" "1"
check "192.168 is private"              "$(vs_parse 4001:192.168.100.2/24)" "4001 192.168.100.2/24"
check "no colon"                        "$(rc vs_parse 172.31.1.11/24)" "1"

check "peers: comma list"   "$(vs_peers 172.31.1.12,172.31.1.13)" "172.31.1.12 172.31.1.13"
check "peers: twice"        "$(rc vs_peers 172.31.1.12,172.31.1.12)" "1"
check "peers: not an address" "$(rc vs_peers tappaas2)" "1"

check "underlay stanza" "$(vs_vlan_stanza enp0s31f6 4000 172.31.1.11/24)" "auto enp0s31f6.4000
iface enp0s31f6.4000 inet static
	address 172.31.1.11/24
	mtu 1400"
check "underlay stanza with the Cloud Network's route" "$(vs_vlan_stanza enp0s31f6 4000 172.31.1.11/24 172.31.0.0/16 172.31.1.1 | grep post-up)" \
      "	post-up ip route replace 172.31.0.0/16 via 172.31.1.1 dev enp0s31f6.4000 || true"
check "vxlan stanza" "$(vs_vxlan_stanza 172.31.1.11 '172.31.1.12 172.31.1.13')" "auto vxlan10
iface vxlan10 inet manual
	vxlan-id 10
	vxlan-local-tunnelip 172.31.1.11
	vxlan-remoteip 172.31.1.12
	vxlan-remoteip 172.31.1.13
	vxlan-port 4789
	mtu 1346"

check "lan ports: none → the vxlan port"      "$(vs_lan_ports none)" "vxlan10"
check "lan ports: a port keeps it"            "$(vs_lan_ports enp2s0)" "enp2s0 vxlan10"
check "lan ports: already there, once"        "$(vs_lan_ports 'enp2s0 vxlan10')" "enp2s0 vxlan10"
check "lan ports: taken out, none left"       "$(vs_lan_ports vxlan10 -)" "none"

# Server 1 as installed on 2026-12-06 (lan with no port).
IF1='auto lo
iface lo inet loopback

iface enp0s31f6 inet manual

auto wan
iface wan inet static
	address 88.99.192.112/26
	bridge-ports enp0s31f6
	post-up nft -f /etc/tappaas/hosted-wan-guard.nft || true
	bridge-stp off
	bridge-fd 0

auto lan
iface lan inet static
	address 10.0.0.10/24
	gateway 10.0.0.1
	bridge-ports none
	bridge-stp off
	bridge-fd 0
	bridge-vlan-aware yes
	bridge-vids 2-4094'
check "current lan ports" "$(vs_cur_lan_ports <<<"${IF1}")" "none"
ADDED="$(printf '%s\n\n%s' "$(vs_vlan_stanza enp0s31f6 4000 172.31.1.11/24)" "$(vs_vxlan_stanza 172.31.1.11 172.31.1.12)")"
NEW="$(printf '%s\n%s\n' "${IF1%%auto lan*}" "${ADDED}"; printf '\nauto lan%s\n' "${IF1#*auto lan}")"
check "strip takes out exactly what was added" "$(vs_strip 4000 <<<"${NEW}")" "$(printf '%s\n' "${IF1}" | cat -s)"
check "strip leaves another VLAN alone" "$(vs_strip 4001 <<<"${NEW}" | grep -c '^iface enp0s31f6.4000')" "1"

check "hosted table, no peers: as before" "$(hosted_nft 88.99.192.112 | grep -c 5405)" "0"
check "hosted table: corosync from a peer's own address only" "$(hosted_nft 88.99.192.112 1.2.3.4 | grep 5405)" \
      '		iifname "wan" ip daddr 88.99.192.112 ip saddr 1.2.3.4 udp dport 5405-5412 accept'
check "hosted table: the peer rule comes before the drop" "$(hosted_nft 88.99.192.112 1.2.3.4 | grep -n 'drop\|5405' | cut -d: -f1 | paste -sd' ' -)" "10 11"

CS='nodelist {
  node {
    name: tappaas1
    nodeid: 1
    quorum_votes: 1
    ring0_addr: 10.0.0.10
  }
}

quorum {
  provider: corosync_votequorum
}

totem {
  cluster_name: tappaas
  config_version: 1
  interface {
    linknumber: 0
  }
  ip_version: ipv4-6
  link_mode: passive
  secauth: on
  version: 2
}'
CS2="$(cs_set_links tappaas1 172.31.1.11 88.99.192.112 <<<"${CS}")"
check "corosync: link0 on the vSwitch" "$(grep ring0 <<<"${CS2}")" "    ring0_addr: 172.31.1.11"
check "corosync: link1 on the node's own address" "$(grep ring1 <<<"${CS2}")" "    ring1_addr: 88.99.192.112"
check "corosync: link1 inside the node block" "$(grep -A1 ring0 <<<"${CS2}" | tail -1)" "    ring1_addr: 88.99.192.112"
check "corosync: version up" "$(grep config_version <<<"${CS2}")" "  config_version: 2"
check "corosync: totem gets interface 1" "$(grep -c 'linknumber: 1' <<<"${CS2}")" "1"
CS3="$(cs_set_links tappaas1 172.31.1.11 88.99.192.112 <<<"${CS2}")"
check "corosync: a re-run changes only the version" "$(diff <(sed /config_version/d <<<"${CS2}") <(sed /config_version/d <<<"${CS3}") && echo same)" "same"
check "corosync: another node is not touched" "$(cs_set_links tappaas2 1.1.1.1 2.2.2.2 <<<"${CS}" | grep -c 'ring1\|1.1.1.1')" "0"
check "corosync: link0 only" "$(cs_set_links tappaas1 172.31.1.11 <<<"${CS2}" | grep -c ring1)" "0"

# What config-network.sh --set-vswitch writes: strip, then lan-bond-lib's lb_set_lan.
# shellcheck source=lan-bond-lib.sh
. "${HERE}/lan-bond-lib.sh"
vs_render() {  # <file> <peers>
    local st; st="$(vs_vlan_stanza enp0s31f6 4000 172.31.1.11/24)"
    if [[ -n "$2" ]]; then
        st+=$'\n\n'"$(vs_vxlan_stanza 172.31.1.11 "$2")"
        vs_strip 4000 <<<"$1" | lb_set_lan "$(vs_lan_ports "$(vs_cur_lan_ports <<<"$1")")" "${st}" "${VS_LAN_MTU}"
    else
        vs_strip 4000 <<<"$1" | lb_set_lan "$(vs_lan_ports "$(vs_cur_lan_ports <<<"$1")" -)" "${st}" ""
    fi
}
R1="$(vs_render "${IF1}" "")"
check "underlay only: lan keeps no port" "$(vs_cur_lan_ports <<<"${R1}")" "none"
check "underlay only: no vxlan port" "$(grep -c vxlan <<<"${R1}")" "0"
check "underlay only: the VLAN stanza sits before lan" "$(grep -n '^auto enp0s31f6.4000\|^auto lan' <<<"${R1}" | cut -d: -f2 | paste -sd, -)" "auto enp0s31f6.4000,auto lan"
R2="$(vs_render "${R1}" 172.31.1.12)"
check "with a peer: lan's port is the vxlan port" "$(vs_cur_lan_ports <<<"${R2}")" "vxlan10"
check "with a peer: lan at 1346" "$(awk '/^iface lan/{f=1} f&&$1=="mtu"{print $2}' <<<"${R2}")" "1346"
check "with a peer: one VLAN stanza, one vxlan stanza" "$(grep -c '^iface enp0s31f6.4000\|^iface vxlan10' <<<"${R2}")" "2"
check "with a peer: wan untouched" "$(diff <(awk '/^iface wan/,/^$/' <<<"${IF1}") <(awk '/^iface wan/,/^$/' <<<"${R2}") && echo same)" "same"
check "a re-run changes nothing" "$(vs_render "${R2}" 172.31.1.12)" "${R2}"
R3="$(vs_render "${R2}" '172.31.1.12 172.31.1.13')"
check "a third server: a second remote, still one vxlan stanza" "$(grep -c 'vxlan-remoteip\|^iface vxlan10' <<<"${R3}")" "3"

# A rented server's first build: lan at --mtu from the start, and the vSwitch
# later keeps one mtu line.
eval "$(sed -n '/^render_interfaces() {/,/^}$/p' "${HERE}/../config-network.sh")"
# shellcheck disable=SC2034  # read by render_interfaces
FB="$(PORTS=(enp0s31f6); ROLE=first; INSTALL_CIDR=88.99.192.112/26; INSTALL_GW=88.99.192.65; WAN_PORT=enp0s31f6; LAN_STANZA=""; LAN_MGMT_IP=10.0.0.10/24; LAN_BRIDGE_PORT=none; LAN_MTU=1346; render_interfaces)"
check "first build with --mtu: lan at 1346" "$(awk '/^iface lan/{f=1} /^$/{f=0} f&&$1=="mtu"{print $2}' <<<"${FB}")" "1346"
check "first build with --mtu: wan keeps 1500" "$(awk '/^iface wan/{f=1} /^$/{f=0} f&&$1=="mtu"' <<<"${FB}" | wc -l | tr -d ' ')" "0"
# shellcheck disable=SC2034  # read by render_interfaces
FB0="$(PORTS=(enp0s31f6); ROLE=first; INSTALL_CIDR=88.99.192.112/26; INSTALL_GW=88.99.192.65; WAN_PORT=enp0s31f6; LAN_STANZA=""; LAN_MGMT_IP=10.0.0.10/24; LAN_BRIDGE_PORT=none; LAN_MTU=""; render_interfaces)"
check "first build without --mtu: no mtu line" "$(grep -c mtu <<<"${FB0}")" "0"
check "the vSwitch on a 1346 lan: one mtu line" "$(vs_render "${FB}" 172.31.1.12 | awk '/^iface lan/{f=1} /^$/{f=0} f&&$1=="mtu"' | wc -l | tr -d ' ')" "1"

echo "Results: ${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
