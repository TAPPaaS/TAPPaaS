#!/usr/bin/env bash
# shellcheck shell=bash
#
# qdevice-lib.sh — how the mothership reaches a QDevice's host. Pure functions,
# shared by qdevice.sh and its tests; nothing here touches a host.
#
# The host is reached directly, or through a node: a QDevice for rented servers
# sits on the provider's private network beside the vSwitch, which the nodes
# route to and the mothership (behind the firewall) does not. Through a node it
# is an ssh jump via that node's root login, which the mothership has anyway.

# The ssh options for a jump through <via> (empty: none).
# Args: <via node or ""> <mgmt vlan name>
qd_jump_opts() {
    local via="$1" mgmt="${2:-mgmt}"
    [[ -n "${via}" ]] || return 0
    printf -- '-o ProxyJump=root@%s.%s.internal' "${via}" "${mgmt}"
}

# Which node to go through. Args: <--via as given, or ""> <direct: 0|1>
# <first node reaches it: 0|1> <first node>. Prints the node (empty: direct);
# returns 1 when neither reaches the host.
qd_choose_via() {
    local given="$1" direct="$2" n1ok="$3" n1="$4"
    if [[ -n "${given}" ]]; then printf '%s' "${given}"; return 0; fi
    [[ "${direct}" == 1 ]] && return 0
    [[ "${n1ok}" == 1 ]] && { printf '%s' "${n1}"; return 0; }
    return 1
}

# What to tell the operator when the mothership cannot log in to the host.
# Args: <host> <user> <the mothership's public key>
qd_login_hint() {
    local host="$1" user="$2" key="$3"
    printf 'the mothership cannot log in to %s as %s. Put its key there for %s:\n' "${host}" "${user}" "${user}"
    printf '  %s\n' "${key:-<no key in ~/.ssh/*.pub on the mothership>}"
    printf 'A Hetzner cloud server: add this key under Security → SSH keys when you create it (it lands at root; then --user root).'
}
