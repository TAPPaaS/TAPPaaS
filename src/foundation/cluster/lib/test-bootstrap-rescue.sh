#!/usr/bin/env bash
#
# test-bootstrap-rescue.sh — unit test for bootstrap-tappaas.sh's rescue_wait.
#
# After a hardware reset the rescue system takes a minute or two to boot: the
# check waits for it instead of stopping, but a refused key is not waited for.
# The function is lifted out of the script with rescue_ssh and sleep stubbed.
#
# Usage: ./test-bootstrap-rescue.sh   (exit 0 = all passed)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${SCRIPT_DIR}/../bootstrap-tappaas.sh"

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

FN="$(sed -n '/^rescue_wait() {/,/^}/p' "${SRC}")"
[[ -n "${FN}" ]] || { echo "FAIL: rescue_wait not found in ${SRC}"; exit 1; }
eval "${FN}"

GN="" CL="" RESCUE_IP=192.0.2.1 RESCUE_STEP=10
CNT="$(mktemp "${TMPDIR:-/tmp}/rescuewait.XXXXXX")"
trap 'rm -f "${CNT}"' EXIT INT TERM
sleep() { :; }
calls() { wc -l <"${CNT}" | tr -d ' '; }
# MODE: up-after-N (answers on call N), denied, never
rescue_ssh() {
  echo x >>"${CNT}"; local CALLS; CALLS="$(calls)"
  case "$MODE" in
    up-after-*) if (( CALLS >= ${MODE#up-after-} )); then printf 'rescue\nrescue\n'; else echo "ssh: connect to host: Connection refused" >&2; return 255; fi ;;
    denied) echo "root@192.0.2.1: Permission denied (publickey)." >&2; return 255 ;;
    never) echo "ssh: connect to host: Operation timed out" >&2; return 255 ;;
  esac
}

MODE=up-after-1 ; : >"${CNT}"; out="$(rescue_wait 2>/dev/null)"; rc=$?
ck "up at once: answer" "rescue" "$(tail -1 <<<"$out")"; ck "up at once: ok" 0 "$rc"
MODE=up-after-4 ; : >"${CNT}"; rescue_wait >/dev/null 2>&1; rc=$?
ck "booting: waits and succeeds" 0 "$rc"; ck "booting: four tries" 4 "$(calls)"
MODE=denied ; : >"${CNT}"; rescue_wait >/dev/null 2>&1; rc=$?
ck "key refused: fails" 1 "$rc"; ck "key refused: not waited for" 1 "$(calls)"
MODE=never RESCUE_WAIT=60; : >"${CNT}"; rescue_wait >/dev/null 2>&1; rc=$?
ck "never up: fails" 1 "$rc"; ck "never up: gives up after the limit" 7 "$(calls)"

echo "rescue_wait: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
