#!/usr/bin/env bash
# test.sh — env-control: reachable, its directories there, and only its own
# Environment's Stack managers on it.
set -uo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-env-control}" 2>/dev/null || true

VMNAME="$(get_config_value 'vmname' 'env-control' 2>/dev/null || echo env-control)"
ZONE0NAME="$(get_config_value 'zone0' 'srv' 2>/dev/null || echo srv)"
ENVIRONMENT="$(get_config_value 'environment' '' 2>/dev/null || true)"
TARGET="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)
remote() { ssh "${SSH_OPTS[@]}" "tappaas@${TARGET}" "$@" 2>/dev/null; }

PASSED=0; FAILED=0
pass() { info "  ${GN}✓${CL} $1"; PASSED=$((PASSED + 1)); }
fail() { error "  ✗ $1"; FAILED=$((FAILED + 1)); }

info "${BOLD}env-control on ${TARGET}${CL}"
remote "exit 0" || { fail "cannot reach tappaas@${TARGET}"; echo "Results: ${PASSED} passed, ${FAILED} failed"; exit 1; }
[[ "$(remote "stat -c %U /var/lib/tappaas/stack")" == "tappaas" ]] \
    && pass "/var/lib/tappaas/stack belongs to tappaas" || fail "/var/lib/tappaas/stack is missing or not tappaas's"
[[ "$(remote "stat -c %a /home/tappaas/config")" == "711" ]] \
    && pass "~tappaas/config is there, mode 711 (passed through, not listed)" || fail "~tappaas/config is missing or not mode 711"
# No Stack manager runs as tappaas, which has sudo (ADR-054 D5).
_astappaas="$(remote "ps -o args= -u tappaas" | grep -F /var/lib/tappaas/stack/ || true)"
[[ -z "${_astappaas}" ]] && pass "no Stack manager runs as tappaas" || fail "a Stack manager runs as tappaas: ${_astappaas}"

# A paid Stack manager comes as a ready binary (ADR-054 D8): nix-ld's shim at
# the standard loader path lets it start; each one delivered so is the binary
# its descriptor names and answers as its own user.
[[ "$(remote "readlink -f /lib64/ld-linux-x86-64.so.2")" == */*-nix-ld-*/*/nix-ld ]] \
    && pass "env-control starts ready binaries (nix-ld)" || fail "env-control has no nix-ld: a ready binary does not start (env-control's update)"
for _d in $(remote "grep -l '\"delivery\":\"binary\"' /var/lib/tappaas/stack/*/descriptor.json"); do
    _c="$(remote "jq -r .component ${_d}")"; _s="$(remote "jq -r .sha256 ${_d}")"
    [[ "$(remote "sha256sum \"\$(readlink -f /var/lib/tappaas/stack/${_c}/bin/${_c})\" | cut -d' ' -f1")" == "${_s}" ]] \
        && pass "${_c} is the binary its descriptor names" || fail "${_c}'s binary does not match the SHA-256 in its descriptor"
    [[ "$(remote "sudo -n -u ${_c} -- /var/lib/tappaas/stack/${_c}/bin/${_c} --help --json | jq -r .manifest")" == "1" ]] \
        && pass "${_c} (a ready binary) answers --help --json as ${_c}" || fail "${_c} (a ready binary) does not start as ${_c}"
done

# Every Stack manager on it belongs to this Environment (ADR-054 D4).
_others=""
for f in "${CONFIG_DIR:-/home/tappaas/config}"/*.json; do
    [[ -f "${f}" ]] || continue
    [[ "$(jq -r '.kind // ""' "${f}" 2>/dev/null)" == "application" ]] || continue
    [[ "$(jq -r '.node // ""' "${f}" 2>/dev/null)" == "${VMNAME}" ]] || continue
    [[ "$(jq -r '.environment // ""' "${f}" 2>/dev/null)" == "${ENVIRONMENT}" ]] || _others+=" $(basename "${f}" .json)"
done
[[ -z "${_others}" ]] && pass "every Stack manager on ${VMNAME} belongs to ${ENVIRONMENT:-its environment}" \
    || fail "Stack managers of another environment are placed on ${VMNAME}:${_others}"

# The Environment Console (ADR-054 D7): running as env-console, when deployed.
# (the console's directory is env-console's, 0750: tappaas looks through sudo)
if [[ "$(remote "sudo test -e /var/lib/tappaas/env-console/current && echo yes")" == "yes" ]]; then
    [[ "$(remote "systemctl is-active tappaas-env-console")" == "active" ]] \
        && pass "the Environment Console runs" || fail "the Environment Console is not running (journalctl -u tappaas-env-console)"
    [[ "$(remote "systemctl show -p User --value tappaas-env-console")" == "env-console" ]] \
        && pass "the Environment Console runs as env-console" || fail "the Environment Console does not run as env-console"
fi

# The Environment CMDB (ADR-054 D13): running as env-cmdb, on loopback only,
# in its environment mode, with every Stack manager's model that fits.
if [[ "$(remote "test -e /var/lib/env-cmdb/current && echo yes")" == "yes" ]]; then
    [[ "$(remote "systemctl is-active env-cmdb") $(remote "systemctl show -p User --value env-cmdb")" == "active env-cmdb" ]] \
        && pass "the Environment CMDB runs, as env-cmdb" || fail "the Environment CMDB is not running as env-cmdb (journalctl -u env-cmdb)"
    _h="$(remote "printf 'Authorization: Bearer %s' \"\$(sudo cat /var/lib/env-cmdb/reader-token)\" | curl -s -m 5 -H @- http://127.0.0.1:9098/v1/health")"
    [[ "$(jq -r '.data.environment // false' <<<"${_h}" 2>/dev/null)" == "true" ]] \
        && pass "it answers on loopback as an Environment CMDB (models: $(jq -r '.data.models | join(", ")' <<<"${_h}"))" \
        || fail "the Environment CMDB does not answer on 127.0.0.1:9098 as one: ${_h:0:200}"
    _p="$(jq -r '[.data.modelProblems[]? | "\(.component): \(.error)"] | join("; ")' <<<"${_h}" 2>/dev/null)"
    [[ -z "${_p}" ]] && pass "every Stack manager's model fits" || fail "a model was left out: ${_p}"
    [[ -z "$(remote "ss -Hltn 'sport = :9098'" | grep -v '127.0.0.1:9098')" ]] \
        && pass "it listens on loopback only" || fail "port 9098 is open beyond loopback"
    # The Environment's sweep: each manager's report --discover and drift --json.
    [[ "$(remote "systemctl is-active env-stack-sweep.timer")" == "active" ]] \
        && pass "the Stack managers' sweep is on its timer" || fail "env-stack-sweep.timer is not active"
    _s="$(remote "sudo cat /var/lib/tappaas/env-console/sweep/sweep.json")"
    if [[ -n "${_s}" ]]; then
        [[ "$(jq -r '.failed | length' <<<"${_s}")" == "0" ]] \
            && pass "the last sweep ($(jq -r .ended <<<"${_s}")) reached every Stack manager" \
            || fail "the last sweep failed for: $(jq -r '.failed | join(", ")' <<<"${_s}") (/var/lib/tappaas/env-console/sweep/<component>.json)"
    fi
fi

echo "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
