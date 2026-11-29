#!/usr/bin/env bash
#
# test-zone-name-validation.sh — schema regex enforces camelCase zone names (#278).
#
# Confirms the module-fields.json `format` pattern on zone0/zone1/trunks0/trunks1
# accepts camelCase and rejects hyphens and underscores. check_json returns
# non-zero on validation failure, so we capture stdout+stderr and grep the report.
#

set -uo pipefail
# A run leaves nothing in /tmp: the suite runs once more inside a TMPDIR of
# its own, which this outer run removes when it ends (whatever traps the
# inner run sets, and however it ends). The temp files its tests make go there.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-test-zone-name-validation.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi
# No `set -e`: check_json returns 1 when it finds errors (normal here).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FOUNDATION_DIR="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

# shellcheck disable=SC1091
. "${SCRIPT_DIR}/../../lib/common-install-routines.sh"

PASS=0
FAIL=0
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

pass() { echo "  ✓ $*"; PASS=$((PASS + 1)); }
fail() { echo "  ✗ $*"; FAIL=$((FAIL + 1)); }

mkmod() {
    local file="$1"
    cat > "$file" <<'JSON'
{
  "description": "test",
  "version": "0.1",
  "vmname": "test-mod",
  "vmid": 100,
  "node": "tappaas1",
  "cores": 1,
  "memory": "1024",
  "diskSize": "8G",
  "storage": "tanka1",
  "imageType": "clone",
  "image": "9000",
  "bridge0": "lan",
  "zone0": "srvHome",
  "trunks0": "NONE",
  "dependsOn": ["cluster:vm"],
  "provides": []
}
JSON
}

# Run check_json and return its combined output (errors expected).
cj() {
    check_json "$1" "$2" 2>&1
}

echo "── test-zone-name-validation.sh ──"

SCHEMA="$(mktemp)"
# Composed (#567): zone0/zone1 are declared by cluster now, not globally.
"${FOUNDATION_DIR}/tappaas-cicd/scripts/compose-fields.sh" "${FOUNDATION_DIR}" > "${SCHEMA}"
[[ -f "${SCHEMA}" ]] || { fail "module-fields.json not found at ${SCHEMA}"; exit 1; }

# Case 1: valid camelCase zone0 passes the format regex.
F1="${WORK}/case1.json"; mkmod "${F1}"
out=$(cj "${F1}" "${SCHEMA}" || true)
if echo "${out}" | grep -cE "zone0.*does not match format" >/dev/null; then
    fail "camelCase zone0 (srvHome) was flagged"
else
    pass "camelCase zone0 (srvHome) passes regex"
fi

# Case 2: hyphenated zone0 fails the regex.
F2="${WORK}/case2.json"; mkmod "${F2}"
jq '.zone0 = "srv-home"' "${F2}" > "${F2}.tmp" && mv "${F2}.tmp" "${F2}"
out=$(cj "${F2}" "${SCHEMA}" || true)
if echo "${out}" | grep -cE "zone0.*does not match format" >/dev/null; then
    pass "hyphenated zone0 (srv-home) rejected by regex"
else
    fail "hyphenated zone0 (srv-home) NOT rejected"
    echo "${out}" | head -5 | sed 's/^/    /'
fi

# Case 3: hyphenated zone1 fails the regex.
F3="${WORK}/case3.json"; mkmod "${F3}"
jq '.bridge1 = "lan" | .zone1 = "iot-local"' "${F3}" > "${F3}.tmp" && mv "${F3}.tmp" "${F3}"
out=$(cj "${F3}" "${SCHEMA}" || true)
if echo "${out}" | grep -cE "zone1.*does not match format" >/dev/null; then
    pass "hyphenated zone1 (iot-local) rejected by regex"
else
    fail "hyphenated zone1 (iot-local) NOT rejected"
fi

# Case 4: hyphenated trunks0 entry fails the regex.
F4="${WORK}/case4.json"; mkmod "${F4}"
jq '.trunks0 = "srvHome;iot-local;dmz"' "${F4}" > "${F4}.tmp" && mv "${F4}.tmp" "${F4}"
out=$(cj "${F4}" "${SCHEMA}" || true)
if echo "${out}" | grep -cE "trunks0.*does not match format" >/dev/null; then
    pass "trunks0 with hyphenated entry rejected"
else
    fail "trunks0 with hyphenated entry NOT rejected"
fi

# Case 5: ALL/NONE/* sentinels still pass for trunks0.
F5="${WORK}/case5.json"; mkmod "${F5}"
all_ok=1
for sentinel in "ALL" "NONE" "*"; do
    jq --arg s "${sentinel}" '.trunks0 = $s' "${F5}" > "${F5}.tmp" && mv "${F5}.tmp" "${F5}"
    out=$(cj "${F5}" "${SCHEMA}" || true)
    if echo "${out}" | grep -cE "trunks0.*does not match format" >/dev/null; then
        fail "trunks0 sentinel '${sentinel}' rejected"
        all_ok=0
    fi
done
[[ "${all_ok}" -eq 1 ]] && pass "trunks0 sentinels (ALL/NONE/*) all pass"

# Case 6: starts-uppercase zone0 fails (camelCase must start lowercase).
F6="${WORK}/case6.json"; mkmod "${F6}"
jq '.zone0 = "SrvHome"' "${F6}" > "${F6}.tmp" && mv "${F6}.tmp" "${F6}"
out=$(cj "${F6}" "${SCHEMA}" || true)
if echo "${out}" | grep -cE "zone0.*does not match format" >/dev/null; then
    pass "starts-uppercase zone0 (SrvHome) rejected by regex"
else
    fail "starts-uppercase zone0 (SrvHome) NOT rejected"
fi

# Case 7: underscore zone0 fails (#278 — camelCase only, no underscores).
F7="${WORK}/case7.json"; mkmod "${F7}"
jq '.zone0 = "srv_home"' "${F7}" > "${F7}.tmp" && mv "${F7}.tmp" "${F7}"
out=$(cj "${F7}" "${SCHEMA}" || true)
if echo "${out}" | grep -cE "zone0.*does not match format" >/dev/null; then
    pass "underscore zone0 (srv_home) rejected by regex"
else
    fail "underscore zone0 (srv_home) NOT rejected — format pattern may not enforce camelCase"
fi

# Case 8: a documentation key is documentation, not an unknown field (#248).
# `_README`/`_note`/`_comment` carry the why next to the what — module JSONs and
# every schema use them — and a schema that does not know them is not a finding.
F8="${WORK}/case8.json"; mkmod "${F8}"
jq '. + {"_README":"why this module is shaped this way","_note":"and this field"}' "${F8}" > "${F8}.tmp" && mv "${F8}.tmp" "${F8}"
out=$(cj "${F8}" "${SCHEMA}" || true)
if ! echo "${out}" | grep -c "Unknown field" >/dev/null; then
    pass "documentation keys (_README, _note) are not reported as unknown fields"
else
    fail "a documentation key was reported as an unknown field: $(echo "${out}" | grep 'Unknown field' | head -2 | tr '\n' ' ')"
fi
jq '. + {"realTypo":"x"}' "${F8}" > "${F8}.tmp" && mv "${F8}.tmp" "${F8}"
out=$(cj "${F8}" "${SCHEMA}" || true)
if echo "${out}" | grep -c "Unknown field.*realTypo" >/dev/null; then
    pass "…while a field that is not documentation still is"
else
    fail "an unknown field is no longer reported"
fi

echo
echo "── summary: ${PASS} pass, ${FAIL} fail ──"
exit "${FAIL}"
