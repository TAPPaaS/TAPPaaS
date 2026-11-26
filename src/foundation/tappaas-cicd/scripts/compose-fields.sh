#!/usr/bin/env bash
#
# compose-fields.sh — emit the merged module-field schema on stdout (#567).
#
# Field definitions now live with the service that owns them, in three tiers:
#
#   schemas/module-fields.json           fields no service owns (provenance,
#                                        lifecycle, wiring) — the generic ones
#   <module>/fields.json                 shared by that module's services
#   <module>/services/<svc>/fields.json  owned by exactly one service
#
# This composes them back into the single document readers expect, so the SOURCE
# of a definition moved without every consumer moving with it.
#
# In jq, not TypeScript, deliberately: bash and Python readers must not need
# node, and this also runs before any manager is built. lib/ts/src/compose-
# fields.ts is the in-process twin for TypeScript callers; a unit test asserts
# the two agree, because two implementations that disagree are worse than one.
#
# Usage: compose-fields.sh [<foundation-dir>] [--list-tiers|--list-sources]
#
# --list-tiers prints the discovered tier files, one absolute path per line,
# instead of the schema. Same discovery, same collision check: a consumer that
# must visit the manifests themselves (gen-service-fields-doc.py) asks for the
# list rather than re-deriving it, so there is one answer to "what is a manifest
# here" and not two that drift.
#
# --list-sources prints every file the schema is built from — the base, each
# repository's catalogue and every tier file — without composing anything. It
# is cheap, so the schema cache can ask it on every read whether any source is
# newer than the cache: an app module's own fields.json counts as much as a
# foundation one, and a newly catalogued module shows up through its catalogue.
#
# Note on WHERE this may run: nothing on a Proxmox node needs it. Node-side
# scripts (Create-TAPPaaS-VM.sh and friends, shipped to /root/tappaas/) are
# self-contained — they read the module JSON scp'd alongside them and carry
# their own defaults, and the node has neither the repo nor the shared libs.
# The schema is a mothership concern.
set -euo pipefail

LIST_TIERS=0 LIST_SOURCES=0
_args=()
for _a in "$@"; do
    case "${_a}" in
        --list-tiers) LIST_TIERS=1 ;;
        --list-sources) LIST_SOURCES=1 ;;
        *)            _args+=("${_a}") ;;
    esac
done

FOUNDATION="${_args[0]:-/home/tappaas/TAPPaaS/src/foundation}"
# Normalised: the same file reached by two different path spellings (a caller
# passing "<dir>/.." and the repo root from site.json) must dedup to ONE entry,
# or it is reported as a field defined in two tiers.
FOUNDATION="$(cd "${FOUNDATION}" 2>/dev/null && pwd -P || printf '%s' "${FOUNDATION}")"
BASE="${FOUNDATION}/schemas/module-fields.json"

[[ -f "${BASE}" ]] || { echo "compose-fields.sh: no ${BASE}" >&2; exit 1; }

# The keys that are CHANGE semantics, not part of a field's definition. An entry
# holding only these defines nothing — it is a manifest entry for a field
# defined in another tier, which is the pre-#567 shape and must not shadow it.
readonly CHANGE_KEYS='["class","apply","liveKey","setFlag","hook","composite","normalize","sideEffects","changeNote","inputs","adoptWhenAbsentFrom","applyOnlyDeclared"]'

# ── discovery ────────────────────────────────────────────────────────
#
# Walk the REGISTERED MODULES, not the filesystem. site.json .repositories is
# the canonical repo list (ADR-007), and each repo's module-catalog.json is the
# canonical list of what is a module in it. That is a stronger answer than
# scanning for directory shapes: a stray services/ directory in someone's repo
# is not a module, an unregistered checkout is not a source of fields, and
# neither can leak into the schema every reader trusts.
#
# It also removes the guesswork the filesystem walk needed — no prune list, no
# depth limit, no rule for telling a module directory from any other directory.
# Layout stops mattering: foundation modules sit at src/foundation/<module>/ and
# community ones at src/<author>/<group>/<module>/, and both are simply
# dirname(moduleJson).
#
# Per registered module, two tiers:
#   <module>/fields.json                shared by that module's own services
#   <module>/services/<svc>/fields.json owned by one service
_roots=()
_site="${CONFIG_DIR:-/home/tappaas/config}/site.json"

tier_files=()
catalogs=()
_seen=""
_add_tier() {
    local f="$1"
    [[ -f "${f}" ]] || return 0
    # --list-sources feeds a freshness check only (find -newer): a path spelled
    # twice costs nothing there, so it skips the per-file subshell that makes
    # the dedup exact — the check runs on every schema read and must stay cheap.
    if [[ "${LIST_SOURCES}" -eq 1 ]]; then tier_files+=("${f}"); return 0; fi
    f="$(cd "$(dirname "${f}")" && pwd -P)/$(basename "${f}")"
    case " ${_seen} " in *" ${f} "*) return 0 ;; esac
    _seen+=" ${f}"
    tier_files+=("${f}")
}

_scan_repo() { # _scan_repo <repo-root> <catalog-relative-path>
    local root="$1" cat_rel="${2:-src/module-catalog.json}"
    local cat="${root}/${cat_rel}"
    [[ -r "${cat}" ]] || return 0
    catalogs+=("${cat}")
    local mj dir
    while IFS= read -r mj; do
        [[ -n "${mj}" ]] || continue
        dir="${root}/$(dirname "${mj}")"
        [[ -d "${dir}" ]] || continue
        _add_tier "${dir}/fields.json"
        local sf
        for sf in "${dir}"/services/*/fields.json; do _add_tier "${sf}"; done
    done < <(jq -r '[.. | objects | select(has("moduleJson")) | .moduleJson] | .[]' "${cat}" 2>/dev/null || true)
}

if [[ -r "${_site}" ]] && command -v jq >/dev/null 2>&1; then
    while IFS=$'\t' read -r rpath rcat; do
        [[ -n "${rpath}" && -d "${rpath}" ]] || continue
        _scan_repo "$(cd "${rpath}" && pwd -P)" "${rcat}"
    done < <(jq -r '.repositories[]? | [(.path // empty), (.catalog // "src/module-catalog.json")] | @tsv' "${_site}" 2>/dev/null || true)
fi

# Bootstrap / bare checkout: no site.json yet, or it lists no usable repo. Fall
# back to the catalogue of the tree this composer ships in, so the generic
# fields still resolve and an install can proceed.
if [[ "${#tier_files[@]}" -eq 0 ]]; then
    _scan_repo "$(cd "${FOUNDATION}/../.." && pwd -P)" "src/module-catalog.json"
fi

if [[ "${LIST_SOURCES}" -eq 1 ]]; then
    printf '%s\n' "${BASE}"
    [[ "${#catalogs[@]}" -gt 0 ]] && printf '%s\n' "${catalogs[@]}"
    [[ "${#tier_files[@]}" -gt 0 ]] && printf '%s\n' "${tier_files[@]}"
    exit 0
fi

# Compose in the shell: start from the base document and fold each tier file
# into its .fields. A definition appearing twice is an ERROR — two files
# claiming one field is the ambiguity this change removes. One exception: two
# modules may declare the same field when the definitions agree on everything
# but example and description (two device fleets both listing `devices`). The
# first one read is kept. lib/ts/src/compose-fields.ts applies the same rule.
merged="$(cat "${BASE}")"
declare -A origin=()
while IFS= read -r k; do origin["${k}"]="schemas/module-fields.json"; done \
    < <(jq -r '.fields // {} | keys[]' <<< "${merged}")
dupes=""
for f in "${tier_files[@]}"; do
    [[ -f "$f" ]] || continue
    rel="${f#/home/tappaas/}"
    add="$(jq -c --argjson ck "${CHANGE_KEYS}" '
        (.fields // {})
        | with_entries(
            .value |= with_entries(select(.key as $k | $ck | index($k) | not))
          )
        | with_entries(select((.value | length) > 0))' "$f")"
    while IFS= read -r k; do
        [[ -n "${k}" ]] && dupes+=$'\n'"  ${k}: ${origin[${k}]} and ${rel}"
    done < <(jq -r -n --argjson m "${merged}" --argjson a "${add}" '
        def rule: del(.example, .description);
        $a | to_entries[] | .key as $k
        | select(($m.fields // {}) | has($k))
        | select(($m.fields[$k] | rule) != (.value | rule)) | $k')
    while IFS= read -r k; do
        [[ -n "${k}" && -z "${origin[${k}]:-}" ]] && origin["${k}"]="${rel}"
    done < <(jq -r 'keys[]' <<< "${add}")
    merged="$(jq -c --argjson a "${add}" '(.fields // {}) as $f
        | .fields = ($f + ($a | with_entries(select(.key as $k | $f | has($k) | not))))' <<< "${merged}")"
done

if [[ -n "${dupes}" ]]; then
    echo "compose-fields.sh: field(s) defined differently in two places —${dupes}" >&2
    echo "  One definition, one home: remove one, or make them agree (only example and description may differ)." >&2
    exit 1
fi

if [[ "${LIST_TIERS}" -eq 1 ]]; then
    # After the collision check, not before: a caller listing the manifests is
    # entitled to the same refusal as one composing them.
    [[ "${#tier_files[@]}" -gt 0 ]] && printf '%s\n' "${tier_files[@]}"
    exit 0
fi

jq . <<< "${merged}"
