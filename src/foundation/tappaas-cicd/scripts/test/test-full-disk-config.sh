#!/usr/bin/env bash
#
# test-full-disk-config.sh — a write that fails (a full disk) never replaces a
# module config or its merge baseline, and an empty config is never read as
# "a config with no fields".
#
# The full disk is simulated two ways: a cp that leaves an empty file and
# fails, and (on Linux) the merge's temp file pointed at /dev/full, which
# answers every write with ENOSPC — the real error.
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FOUNDATION_DIR="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
LIB="${FOUNDATION_DIR}/tappaas-cicd/lib"

PASS=0; FAIL=0
ok()  { echo "  ✓ $*"; PASS=$((PASS + 1)); }
bad() { echo "  ✗ $*"; FAIL=$((FAIL + 1)); }

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

TAPPAAS_SCHEMA_FILE="${WORK}/fields.json"
"${FOUNDATION_DIR}/tappaas-cicd/scripts/compose-fields.sh" "${FOUNDATION_DIR}" > "${TAPPAAS_SCHEMA_FILE}"
export TAPPAAS_SCHEMA_FILE

CUR='{"location":"x","dependsOn":["cluster:vm","network:proxy"],"cores":2}'
ORIG='{"location":"x","dependsOn":["cluster:vm","network:proxy"],"cores":2}'
SRC='{"location":"x","dependsOn":["cluster:vm","network:proxy"],"cores":4}'

# setup <case> → a config dir and a module dir with current, orig and source.
setup() {
    local d="${WORK}/$1"
    mkdir -p "${d}/config" "${d}/mod"
    printf '%s\n' "${CUR}"  > "${d}/config/mod.json"
    printf '%s\n' "${ORIG}" > "${d}/config/mod.json.orig"
    printf '%s\n' "${SRC}"  > "${d}/mod/mod.json"
    printf '%s\n' "${d}"
}

# merge <case-dir> [preamble] → runs the real apply_three_way_merge; prints its
# output, returns its rc. The preamble runs after the libs load (overrides).
merge() {
    local d="$1" pre="${2:-:}"
    TAPPAAS_MERGE_CONFIG_DIR="${d}/config" bash -c '
        . "$1/common-install-routines.sh" >/dev/null 2>&1
        . "$1/apply-json-merge.sh"
        eval "$3"
        apply_three_way_merge mod "$2"
    ' _ "${LIB}" "${d}/mod" "${pre}" 2>&1
}

leftovers() { find "$1/config" -name '*.new.*' | wc -l | tr -d ' '; }

echo "── test-full-disk-config.sh ──"

# 1. Baseline: the merge works and adopts the release change.
d="$(setup ok)"
if out="$(merge "${d}")" && [[ "$(normalize_flat() { jq -r '[.. | .cores? // empty][0]' "$1"; }; normalize_flat "${d}/config/mod.json")" == 4 ]]; then
    ok "a normal merge adopts the release change"
else
    bad "a normal merge failed: ${out}"
fi

# 2. The baseline copy fails half-way: neither file is replaced.
d="$(setup cpfail)"
before_cur="$(cat "${d}/config/mod.json")"; before_orig="$(cat "${d}/config/mod.json.orig")"
pre='cp() { if [[ "${*: -1}" == *.json.orig.new.* ]]; then : > "${*: -1}"; return 1; fi; command cp "$@"; }'
if out="$(merge "${d}" "${pre}")"; then
    bad "a failed baseline write still reported success"
else
    ok "a failed baseline write fails the merge"
fi
[[ "$(cat "${d}/config/mod.json")" == "${before_cur}" ]] && ok "…the config is left as it was" || bad "…the config changed: $(cat "${d}/config/mod.json")"
[[ "$(cat "${d}/config/mod.json.orig")" == "${before_orig}" ]] && ok "…the baseline is left as it was" || bad "…the baseline changed"
[[ "${out}" == *"disk full"* ]] && ok "…and the error names the likely cause" || bad "…the error does not say why: ${out}"
[[ "$(leftovers "${d}")" == 0 ]] && ok "…no temp files are left beside the config" || bad "…temp files left: $(leftovers "${d}")"

# 3. The real ENOSPC: the merged config's temp file is /dev/full.
if [[ -c /dev/full ]]; then
    d="$(setup enospc)"
    before_cur="$(cat "${d}/config/mod.json")"
    pre='mktemp() { local t; t="$(command mktemp "$@")" || return 1; if [[ "$*" == *"/mod.json.new."* ]]; then rm -f "$t"; ln -s /dev/full "$t"; fi; printf "%s\n" "$t"; }'
    if out="$(merge "${d}" "${pre}")"; then
        bad "ENOSPC on the config write still reported success"
    elif [[ "$(cat "${d}/config/mod.json")" == "${before_cur}" ]]; then
        ok "ENOSPC on the config write leaves the config as it was"
    else
        bad "ENOSPC replaced the config with: '$(cat "${d}/config/mod.json")'"
    fi
else
    echo "  - no /dev/full here; the real-ENOSPC case runs on Linux"
fi

# 4. An empty config is refused, not merged into.
d="$(setup emptycur)"
: > "${d}/config/mod.json"
if out="$(merge "${d}")"; then
    bad "an empty config was merged into"
elif [[ ! -s "${d}/config/mod.json" && "${out}" == *"empty or not a JSON object"* ]]; then
    ok "an empty config is refused with a reason, and left for a restore"
else
    bad "unexpected outcome for an empty config: ${out}"
fi

# 5. An empty baseline is treated as missing: backfilled, then merged.
d="$(setup emptyorig)"
: > "${d}/config/mod.json.orig"
if out="$(merge "${d}")" && jq -e 'type == "object"' "${d}/config/mod.json.orig" >/dev/null 2>&1; then
    ok "an empty baseline is backfilled from the release, and the merge goes on"
else
    bad "an empty baseline broke the merge: ${out}"
fi

# 6. read_module_config and jq_module_write on an empty config.
d="$(setup readers)"
: > "${d}/config/mod.json"
rc_read="$(CONFIG_DIR="${d}/config" bash -c '. "$1/common-install-routines.sh" >/dev/null 2>&1; CONFIG_DIR="$2"; read_module_config mod >/dev/null 2>&1; echo $?' _ "${LIB}" "${d}/config")"
[[ "${rc_read}" != 0 ]] && ok "read_module_config fails on an empty config" || bad "read_module_config read an empty config as rc 0"

# 7. jq_module_write whose write fails leaves the config as it was.
d="$(setup writer)"
before_cur="$(cat "${d}/config/mod.json")"
CONFIG_DIR="${d}/config" bash -c '
    . "$1/common-install-routines.sh" >/dev/null 2>&1; CONFIG_DIR="$2"
    regroup_to_pattern_a() { cat >/dev/null; return 1; }
    jq_module_write mod ".cores = 9" >/dev/null 2>&1
' _ "${LIB}" "${d}/config"
if [[ "$(cat "${d}/config/mod.json")" == "${before_cur}" && "$(leftovers "${d}")" == 0 ]]; then
    ok "a failed jq_module_write leaves the config as it was, and no temp file"
else
    bad "a failed jq_module_write changed the config: '$(cat "${d}/config/mod.json")'"
fi
CONFIG_DIR="${d}/config" bash -c '
    . "$1/common-install-routines.sh" >/dev/null 2>&1; CONFIG_DIR="$2"
    regroup_to_pattern_a() { cat >/dev/null; return 0; }
    jq_module_write mod ".cores = 9" >/dev/null 2>&1
' _ "${LIB}" "${d}/config"
[[ "$(cat "${d}/config/mod.json")" == "${before_cur}" ]] && ok "…and so does one whose output is empty" || bad "an empty jq_module_write output replaced the config"

echo
echo "── summary: ${PASS} pass, ${FAIL} fail ──"
exit "${FAIL}"
