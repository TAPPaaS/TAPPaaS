#!/usr/bin/env bash
# test.sh — the Stack manager is on env-control, answers --help --json, and runs
# as its own user.
set -uo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-foundation-manager}" 2>/dev/null || true
. "${TAPPAAS_BIN:-/home/tappaas/bin}/stack-deploy.sh"
INST="${1:-foundation-manager}"
COMP="$(jq -r '.stackManager.component' "${CONFIG_DIR:-/home/tappaas/config}/${INST}.json")"
HOST="$(stack_host_of "${INST}")"
PASSED=0; FAILED=0
pass() { info "  ${GN}✓${CL} $1"; PASSED=$((PASSED + 1)); }
fail() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }
remote() { ssh -o BatchMode=yes -o ConnectTimeout=10 "tappaas@${HOST}" "$@" 2>/dev/null; }
[[ "$(remote "jq -r .component /var/lib/tappaas/stack/${COMP}/descriptor.json")" == "${COMP}" ]] \
    && pass "${COMP}'s descriptor is on ${HOST%%.*}" || fail "${COMP} has no descriptor on ${HOST%%.*}"
[[ "$(remote "sudo -n -u ${COMP} /var/lib/tappaas/stack/${COMP}/bin/${COMP} --help --json | jq -r .manifest")" == "1" ]] \
    && pass "${COMP} answers --help --json as its own user" || fail "${COMP} does not answer --help --json as ${COMP}"
echo "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
