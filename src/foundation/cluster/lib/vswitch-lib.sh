#!/usr/bin/env bash
# shellcheck shell=bash
#
# vswitch-lib.sh — rented servers joined by a provider's vSwitch (Hetzner). Pure
# text functions, shared by config-network.sh and its tests; nothing here touches
# a live interface.
#
# The vSwitch is one VLAN (4000-4091) on each server's NIC, MTU 1400, with an
# address from a private range outside 10.0.0.0/8 (the site's own networks):
#   <nic>.<vlan>   the underlay: corosync link0, migration, ZFS replication
#   vxlan10        a port of `lan`: the site's whole trunk (mgmt untagged, every
#                  zone a VLAN) inside VXLAN to the other servers' vSwitch addresses
# MTU: 1400 less 50 for VXLAN less 4 for the zone tag inside = 1346 on `lan`, the
# vxlan port and every guest.

VS_VXLAN_DEV="vxlan10"
VS_VNI=10
VS_MTU=1400
VS_LAN_MTU=1346

# "<vlan>:<address>/<prefix>" → "<vlan> <address>/<prefix>", or a reason on
# stderr with a non-zero return.
vs_parse() {
    local spec="$1" vlan cidr ip prefix a b
    [[ "${spec}" == *:* ]] || { echo "--set-vswitch takes <vlan>:<address>/<prefix>, e.g. 4000:172.31.1.11/24" >&2; return 1; }
    vlan="${spec%%:*}"; cidr="${spec#*:}"
    if ! [[ "${vlan}" =~ ^[0-9]+$ ]] || (( vlan < 4000 || vlan > 4091 )); then
        echo "vSwitch VLAN ${vlan}: the provider's range is 4000-4091" >&2; return 1
    fi
    [[ "${cidr}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.[0-9]{1,3}\.[0-9]{1,3}/([0-9]{1,2})$ ]] \
        || { echo "vSwitch address ${cidr}: an IPv4 address with its prefix, e.g. 172.31.1.11/24" >&2; return 1; }
    a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"; prefix="${BASH_REMATCH[3]}"; ip="${cidr%/*}"
    (( prefix >= 8 && prefix <= 30 )) || { echo "vSwitch prefix /${prefix}: between /8 and /30" >&2; return 1; }
    [[ "${a}" != 10 ]] || { echo "vSwitch address ${ip}: inside 10.0.0.0/8, the site's own networks — take another private range (172.31.1.0/24)" >&2; return 1; }
    if ! { [[ "${a}" == 172 ]] && (( b >= 16 && b <= 31 )); } && ! { [[ "${a}" == 192 && "${b}" == 168 ]]; }; then
        echo "vSwitch address ${ip}: not a private range (172.16.0.0/12 or 192.168.0.0/16)" >&2; return 1
    fi
    printf '%s %s' "${vlan}" "${cidr}"
}

# "a,b" or "a b" → "a b", each an IPv4 address, none twice. Prints the list.
vs_peers() {
    local raw="${1//,/ }" p seen=" " out=""
    for p in ${raw}; do
        [[ "${p}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "peer ${p}: an IPv4 address" >&2; return 1; }
        [[ "${seen}" == *" ${p} "* ]] && { echo "peer ${p} named twice" >&2; return 1; }
        seen+="${p} "; out+="${out:+ }${p}"
    done
    printf '%s' "${out}"
}

# The underlay stanza. Args: <nic> <vlan> <address/prefix> [<route-cidr> <via>]
# A route (a Cloud Network coupled to the vSwitch, where the QDevice lives) goes
# via the vSwitch subnet's gateway.
vs_vlan_stanza() {
    local nic="$1" vlan="$2" cidr="$3" route="${4:-}" via="${5:-}"
    printf 'auto %s.%s\niface %s.%s inet static\n' "${nic}" "${vlan}" "${nic}" "${vlan}"
    printf '\taddress %s\n\tmtu %s\n' "${cidr}" "${VS_MTU}"
    [[ -n "${route}" && -n "${via}" ]] && printf '\tpost-up ip route replace %s via %s dev %s.%s || true\n' "${route}" "${via}" "${nic}" "${vlan}"
    printf '\n'
}

# The vxlan port of `lan`. Args: <local address> <peers>
vs_vxlan_stanza() {
    local local_ip="$1" peers="$2" p
    printf 'auto %s\niface %s inet manual\n' "${VS_VXLAN_DEV}" "${VS_VXLAN_DEV}"
    printf '\tvxlan-id %s\n\tvxlan-local-tunnelip %s\n' "${VS_VNI}" "${local_ip}"
    for p in ${peers}; do printf '\tvxlan-remoteip %s\n' "${p}"; done
    printf '\tvxlan-port 4789\n\tmtu %s\n\n' "${VS_LAN_MTU}"
}

# Drop what an earlier run wrote (stdin → stdout): any <iface>.<vlan> stanza of
# the vSwitch VLAN and the vxlan port. Everything else is kept.
vs_strip() {
    local vlan="$1"
    awk -v vlan="${vlan}" -v vx="${VS_VXLAN_DEV}" '
        /^[^ \t]/ {
            skip = 0
            n = split($0, w, /[ \t]+/)
            if ((w[1] == "auto" || w[1] == "allow-hotplug" || w[1] == "iface") && n >= 2 \
                && (w[2] == vx || w[2] ~ ("\\." vlan "$"))) { skip = 1; drop_blank = 1; next }
        }
        skip { next }
        drop_blank && /^[ \t]*$/ { drop_blank = 0; next }
        /^[ \t]*$/ { if (lastblank) next; lastblank = 1; drop_blank = 0; print; next }
        { lastblank = 0; drop_blank = 0; print }
    '
}

# lan's bridge-ports with the vxlan port added (or taken out with "-"):
# "none" → "vxlan10". Args: <current bridge-ports> [-]
vs_lan_ports() {
    local cur="$1" drop="${2:-}" p out=""
    for p in ${cur}; do
        [[ "${p}" == none || "${p}" == "${VS_VXLAN_DEV}" ]] && continue
        out+="${out:+ }${p}"
    done
    [[ "${drop}" == "-" ]] || out+="${out:+ }${VS_VXLAN_DEV}"
    printf '%s' "${out:-none}"
}

# The current bridge-ports of `lan` in an interfaces file (stdin).
vs_cur_lan_ports() {
    awk '/^[^ \t]/ { inlan = ($0 ~ /^iface lan( |$)/) }
         inlan && $1 == "bridge-ports" { $1 = ""; sub(/^ /, ""); print; exit }'
}

# The nftables table that keeps a rented node's own address closed (stdin-free).
# Args: <node address> [<corosync peer address>...]
# ssh and ping reach it; corosync's second link (knet, UDP 5405-5412, encrypted)
# only from the other nodes' own addresses; nothing else.
hosted_nft() {
    local ip="$1" p; shift
    cat <<EOF
# TAPPaaS: this node's own address on a rented server takes ssh only (config-network.sh --hosted)
table inet tappaas_hosted
delete table inet tappaas_hosted
table inet tappaas_hosted {
	chain input {
		type filter hook input priority -5; policy accept;
		iifname "wan" ip daddr ${ip} ct state established,related accept
		iifname "wan" ip daddr ${ip} icmp type { echo-request, destination-unreachable, time-exceeded } accept
		iifname "wan" ip daddr ${ip} tcp dport 22 accept
EOF
    for p in "$@"; do
        printf '\t\tiifname "wan" ip daddr %s ip saddr %s udp dport 5405-5412 accept\n' "${ip}" "${p}"
    done
    cat <<EOF
		iifname "wan" ip daddr ${ip} drop
	}
}
EOF
}

# corosync.conf (stdin → stdout) with <node>'s links set: ring0_addr <link0> and,
# when given, ring1_addr <link1>; a totem interface for link 1 when any node has
# a ring1_addr; config_version up by one. Args: <node> <link0> [<link1>]
cs_set_links() {
    local node="$1" l0="$2" l1="${3:-}"
    awk -v node="${node}" -v l0="${l0}" -v l1="${l1}" '
        { lines[NR] = $0 }
        END {
            for (i = 1; i <= NR; i++) {
                $0 = lines[i]
                if ($0 ~ /^[ \t]*node[ \t]*\{/) { innode = 1; isme = 0; had1 = 0; buf_n = 0 }
                if (innode) {
                    buf[++buf_n] = $0
                    if ($0 ~ /^[ \t]*name:[ \t]*/) { v = $0; sub(/^[ \t]*name:[ \t]*/, "", v); if (v == node) isme = 1 }
                    if ($0 ~ /^[ \t]*\}/) {
                        for (j = 1; j <= buf_n; j++) {
                            s = buf[j]
                            if (isme && s ~ /^[ \t]*ring0_addr:/) { ind = s; sub(/ring0_addr:.*/, "", ind); s = ind "ring0_addr: " l0 }
                            if (isme && s ~ /^[ \t]*ring1_addr:/) { if (l1 != "") { t = s; sub(/ring1_addr:.*/, "", t); s = t "ring1_addr: " l1; had1 = 1 } else continue }
                            if (j == buf_n && isme && l1 != "" && !had1) print ind "ring1_addr: " l1
                            print s
                        }
                        innode = 0; isme = 0; had1 = 0
                    }
                    continue
                }
                if ($0 ~ /^[ \t]*config_version:/) { v = $0; sub(/.*config_version:[ \t]*/, "", v); p = $0; sub(/config_version:.*/, "", p); $0 = p "config_version: " (v + 1) }
                if ($0 ~ /^[ \t]*linknumber:[ \t]*1/) has_if1 = 1
                if ($0 ~ /^totem[ \t]*\{/) intotem = 1
                if (intotem && $0 ~ /^\}/) {
                    if (l1 != "" && !has_if1) { print "  interface {"; print "    linknumber: 1"; print "  }" }
                    intotem = 0
                }
                print
            }
        }
    '
}
