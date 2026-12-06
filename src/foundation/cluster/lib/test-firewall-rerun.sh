#!/usr/bin/env bash
#
# test-firewall-rerun.sh — config-firewall.sh on a re-run of the install: a
# firewall it built is recognised whether its API is still on 443 or already on
# 8443 (the reverse proxy takes 443), and anything else is refused. The
# precondition block is lifted out with qm, curl and sleep stubbed.
#
# Usage: ./test-firewall-rerun.sh   (exit 0 = all passed)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${SCRIPT_DIR}/../../network/config-firewall.sh"

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

BLOCK="$(sed -n '/^if qm status "\$VMID"/,/^fi$/p' "${SRC}")"
[[ -n "${BLOCK}" ]] || { echo "FAIL: the re-run block was not found in ${SRC}"; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/fwrerun.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT INT TERM
printf 'key=k\nsecret=s\n' >"${TMP}/creds"

run() {   # run <vm exists: yes|no> <api port or none> <creds: yes|no> → prints rc
  (
    VMID=110 FW_IP=10.0.0.1 GN="" CL=""
    CREDS_FILE="${TMP}/creds"; [[ "$3" == yes ]] || CREDS_FILE="${TMP}/missing"
    eval "qm() { [[ '$1' == yes ]]; }"
    curl() { local u="${*: -1}"; [[ "$API" != none && "$u" == *":${API}/api/"* ]] && echo '{"product":{}}'; return 0; }
    sleep() { :; }
    info() { :; }
    die() { exit 7; }
    API="$2"
    eval "${BLOCK}"
    exit 3   # fell through: a fresh build would follow
  ) >/dev/null 2>&1
  echo $?
}

ck "no VM: build goes on" 3 "$(run no none yes)"
ck "built, API on 443: nothing to do" 0 "$(run yes 443 yes)"
ck "built, API on 8443 (proxy set up): nothing to do" 0 "$(run yes 8443 yes)"
ck "VM there, never answers: refused" 7 "$(run yes none yes)"
ck "VM there, no credentials: refused" 7 "$(run yes 8443 no)"

echo "firewall re-run: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
