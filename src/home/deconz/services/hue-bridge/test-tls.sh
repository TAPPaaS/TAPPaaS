#!/usr/bin/env bash
#
# deconz:hue-bridge HTTPS behaviour, as a Hue client (SysAP) sees it.
#
# Usage: test-tls.sh <https-base-url> <plain-http-base-url>
# Switches nothing. Exit 0 = all pass.

set -uo pipefail

https="${1:?https base url}"
plain="${2:?plain http base url}"
failures=0

check() { # <name> <command...>
    local name="$1"; shift
    if "$@"; then echo "  PASS ${name}"; else echo "  FAIL ${name}"; failures=$((failures + 1)); fi
}

# -k: the bridge certificate is self-signed.
req() { curl -sk -m 5 "$@"; }

# A client that offers x25519 gets one ServerHello. Two means a HelloRetryRequest.
one_handshake() {
    [[ "$(req -v -o /dev/null --curves X25519:P-256 "${https}/api/config" 2>&1 | grep -c 'Server hello')" == 1 ]]
}

connection_reused() {
    # New connections per request: 1 for the first, 0 for the second.
    [[ "$(req -w '%{num_connects}' -o /dev/null -o /dev/null "${https}/api/config" "${https}/api/config")" == 10 ]]
}

sysap_cipher() {
    req -f -o /dev/null --tlsv1.2 --tls-max 1.2 --ciphers ECDHE-ECDSA-AES128-GCM-SHA256 "${https}/api/config"
}

# An unknown API user must be refused, also through a local proxy.
unknown_user_refused() {
    req -X PUT -d '{}' "${https}/api/no-such-user/lights/1/state" | grep -q 'unauthorized user'
}

same_answer() {
    local a b
    a="$(req "${https}/api/config")"; b="$(req "${plain}/api/config")"
    [[ -n "${a}" && "${a}" == "${b}" ]]
}

# curl ends on the timeout; the first event must have arrived before that.
event_stream_unbuffered() {
    local first
    first="$(req -N -m 3 "${https}/eventstream/clip/v2")"
    [[ "${first}" == ": hi"* ]]
}

silent_client_does_not_block() {
    local hostport="${https#https://}" host port rc
    host="${hostport%%:*}"; port=443
    [[ "${hostport}" == *:* ]] && port="${hostport##*:}"
    exec 3<>"/dev/tcp/${host}/${port}" || return 1
    req -f -o /dev/null "${https}/api/config"; rc=$?
    exec 3>&-
    return "${rc}"
}

hue_certificate() {
    req -v -o /dev/null "${https}/api/config" 2>&1 | grep -q 'subject:.*O=Philips Hue'
}

check "one handshake for an x25519 client" one_handshake
check "connection is reused"               connection_reused
check "SysAP cipher accepted"              sysap_cipher
check "unknown API user refused"           unknown_user_refused
check "same answer as plain HTTP"          same_answer
check "event stream is not buffered"       event_stream_unbuffered
check "silent client does not block"       silent_client_does_not_block
check "bridge certificate unchanged"       hue_certificate

[[ "${failures}" -eq 0 ]]
