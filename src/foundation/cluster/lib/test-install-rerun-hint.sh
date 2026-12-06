#!/usr/bin/env bash
#
# test-install-rerun-hint.sh — when install-platform.sh stops, install.sh's
# re-run line repeats the arguments it ran with (no placeholder domain, the size
# kept), and a rented server is sent back to bootstrap-tappaas.sh, which also
# enrols the operator's VPN key. The block is lifted out with the call stubbed.
#
# Usage: ./test-install-rerun-hint.sh   (exit 0 = all passed)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${SCRIPT_DIR}/../../install.sh"

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

BLOCK="$(sed -n '/^plat_args=(/,/fi; exit 1; }/p' "${SRC}" | sed 's#~/tappaas/install-platform.sh "\${plat_args\[@\]}"#false#')"
[[ -n "${BLOCK}" ]] || { echo "FAIL: the install-platform block was not found in ${SRC}"; exit 1; }

msg_error() { echo "$*"; }
run() { ( eval "${BLOCK}" ) 2>&1; }

REPO=https://example.org/raw/ BRANCH=main SITE_CODE=tappaas ORG=tappaas NONINT_ARG=--non-interactive
dom_arg=(); size_arg=(--size medium); HOSTED_ARG=""
out="$(run)"
ck "no placeholder domain" 0 "$(grep -c '<yourdomain>' <<<"$out")"
ck "size kept" 1 "$(grep -c -- '--size medium' <<<"$out")"
ck "repo kept" 1 "$(grep -c -- '--repo https://example.org/raw/' <<<"$out")"
dom_arg=(--domain example.org); out="$(run)"
ck "a real domain is repeated" 1 "$(grep -c -- '--domain example.org' <<<"$out")"
HOSTED_ARG=--hosted; out="$(run)"
ck "rented server: back to bootstrap" 1 "$(grep -c 'bootstrap-tappaas.sh again' <<<"$out")"

echo "install re-run hint: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
