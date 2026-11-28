#!/usr/bin/env bash
#
# apply-json-merge.sh — 3-way module-config reconciliation (#207).
#
# Background: when a module's release source JSON is updated upstream, we want
# to adopt those release changes for fields the operator hasn't touched, while
# preserving fields the operator has customized in the installed copy.
#
# The 3-way inputs:
#
#   current = ${CONFIG_DIR}/<eff>.json        (the live config; may have operator edits)
#   orig    = ${CONFIG_DIR}/<eff>.json.orig   (snapshot of the source at last install/upgrade)
#   source  = <module_dir>/<base>.json        (the new release source)
#
# Per-leaf rule:
#
#   1. If path[0] in AUTO_FIELDS (location, installTime, updateTime,
#      releaseDate, variant):                                keep current
#   1b. If path[0] in SITE_FIELDS (zone0) and present in current:
#                                                            keep current
#      The site's placement decision (#349): install resolves zone0 (the
#      module's own, else its environment's zone) and writes it here, and a
#      released module names it only when it must live in a particular kind of
#      zone. So a release that drops or changes zone0 never moves an install —
#      that is `module modify --set zone0=…`. Absent in current, the ordinary
#      rules apply (a release value is adopted).
#   2. Else if path absent in source, present in current:
#        2a. …and present in orig:                           DROP (#581)
#            The release once defined it and no longer does — the author
#            removed the field, so the deployed config must follow. Reported
#            with the discarded value.
#        2b. …and absent from orig:                          keep current
#            Never in the release, so it is operator-added (or an .orig that
#            predates the field) — the case this rule exists to protect.
#   3. Else if path absent in current:                       adopt source
#   4. Else if current == orig:                              adopt source
#   5. Else:                                                 keep current
#        5a. …and orig HAS the path:                          pinned
#            The operator demonstrably diverged from a release value.
#        5b. …and orig does NOT: the release did not define the path when
#            orig was taken, so current came from elsewhere.
#            5b-i.  The operator set it (`module modify --set`, recorded in
#                   <eff>.json.operator):                     pinned
#            5b-ii. Nothing records a choice:                 adopt source (#488)
#                   An operator cannot have chosen a value nobody recorded, and
#                   keeping it pinned a stale value for the life of the site (a
#                   release that narrowed a coturn relay range never reached the
#                   guest). Reported per field, with the value replaced and how
#                   to set it back. A value set by `--set` before the ledger
#                   existed has no record either, and is replaced the same way.
#
# Note on field MOVES: they are not a case here. All three sides are normalised
# to flat first, so a field moving between top-level and a `config` block is the
# same path to the merge — verified in both directions, adopted correctly when
# orig knows the field. A move that looks like 5b is really a field the release
# introduced that the deployed config already had from another source.
#
# TAPPAAS_MERGE_TRACE=1 prints, per field, the verdict and the three values it
# was reached from (current | orig | source). Counts alone cannot answer "why is
# this field not in the file?", which is the question #688 was opened on.
#
# Arrays are compared whole — if the operator touched the array at all, the
# whole array is pinned. (Documented limitation; revisit when a real module
# needs path-level array merge.)
#
# All three sides are NORMALIZED TO FLAT before comparing, so the merge is
# invariant under refactors that move fields between top-level and the Pattern
# A `config` block. The output is rendered in canonical Pattern A form via
# `regroup_to_pattern_a` (sourced from convert-json-to-config.sh).
#
# On first run after this script is deployed, ${CONFIG_DIR}/<eff>.json.orig
# may not exist. We backfill it as `cp source → orig`, so existing operator
# customizations remain pinned (current != orig wherever the operator diverged
# from release).
#
# Usage:
#   apply-json-merge.sh <effective-module>
#
# Sourceable:
#   . /home/tappaas/bin/apply-json-merge.sh
#   apply_three_way_merge <effective-module> <module-dir>
#
# Exit codes:
#   0  merge applied (or no-op)
#   1  bad inputs / IO failure
#   2  bad arguments
#

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    set -euo pipefail
fi

# Guard against double-sourcing: readonly fails the second time.
if [[ -z "${_MERGE_CONFIG_DIR:-}" ]]; then
    readonly _MERGE_CONFIG_DIR="${TAPPAAS_MERGE_CONFIG_DIR:-/home/tappaas/config}"
    # Composed view (#567): definitions live per-service now. This file may be
    # sourced WITHOUT common-install-routines, so fall back to the cache path
    # rather than assuming the resolver is defined — and never to the raw
    # schemas/module-fields.json, which since #567 holds only the generic 19.
    readonly _MERGE_SCHEMA_FILE="$(declare -F tappaas_schema_file >/dev/null 2>&1 && tappaas_schema_file || printf %s "${TAPPAAS_SCHEMA_FILE:-${CONFIG_DIR:-/home/tappaas/config}/module-fields.json}")"
    # Header fields never merged — always preserve the installed value.
    # Note: vmname/vmid/etc are NOT in this list — operator changes there ARE
    # meaningful and follow the standard pin-vs-adopt rule.
    readonly _MERGE_AUTO_FIELDS='["moduleSource","location","installTime","updateTime","releaseDate","variant","environment"]'
    # Site-owned once deployed (#349): kept when present, adopted when absent.
    readonly _MERGE_SITE_FIELDS='["zone0"]'
fi

# Load common log functions if not already provided.
if ! declare -F info >/dev/null 2>&1; then
    info()  { echo "[Info] $*"; }
    warn()  { echo "[Warning] $*" >&2; }
    error() { echo "[Error] $*" >&2; }
    debug() { [[ "${TAPPAAS_DEBUG:-0}" -eq 1 ]] && echo "[Debug] $*" >&2 || true; }
    die()   { error "$@"; exit 1; }
fi

# Locate convert-json-to-config.sh — prefer the live ~/bin symlink, fall back
# to the repo location (useful when this is invoked before pre-update.sh has
# refreshed the symlinks).
#
# That repo location moved in the c2480cc reorg and this list was not updated,
# so the fallback pointed at nothing: it worked only while the symlink existed,
# which is the one situation it is not needed for (#570).
_merge_locate_converter() {
    local candidates=(
        "/home/tappaas/bin/convert-json-to-config.sh"
        "$(dirname "${BASH_SOURCE[0]}")/convert-json-to-config.sh"
        "$(dirname "${BASH_SOURCE[0]}")/../manager/site-manager/convert-json-to-config.sh"
        "/home/tappaas/TAPPaaS/src/foundation/tappaas-cicd/manager/site-manager/convert-json-to-config.sh"
    )
    local p
    for p in "${candidates[@]}"; do
        if [[ -f "$p" ]]; then echo "$p"; return 0; fi
    done
    return 1
}

# Source the converter so `regroup_to_pattern_a` is available.
_merge_converter_path="$(_merge_locate_converter)" || {
    error "convert-json-to-config.sh not found — required for Pattern A rendering"
    exit 1
}
# shellcheck source=convert-json-to-config.sh disable=SC1090
. "${_merge_converter_path}"

# module_size_for / apply_module_size (ADR-044): the release is sized for the
# instance's site or environment before it is compared, so a sized value is a
# release value, not an operator edit. Missing library: the release as shipped.
if ! declare -F module_size_for >/dev/null 2>&1; then
    for _msl in /home/tappaas/bin/module-sizing.sh "$(dirname "${BASH_SOURCE[0]}")/module-sizing.sh"; do
        [[ -r "${_msl}" ]] || continue
        unset _MODULE_SIZING_LOADED
        # shellcheck source=/dev/null
        . "${_msl}"
        declare -F module_size_for >/dev/null 2>&1 && break
    done
    unset _msl
fi

# normalize_module_config may already be defined via common-install-routines;
# if not, define a local version (avoids hard dependency when called via cron).
if ! declare -F normalize_module_config >/dev/null 2>&1; then
    normalize_module_config() {
        jq '
            # backup: header wins key by key over a config-block copy (see
            # regroup_to_pattern_a) — the header is what backup-manager writes.
            if (.config | type) == "object"
            then (.backup) as $hb
                 | reduce (.config | to_entries[]) as $s (.; . * $s.value) | del(.config)
                 | if ($hb | type) == "object" then .backup = ((.backup // {}) * $hb) else . end
            else . end
        '
    }
fi

# A config file worth reading: not empty, and one JSON object. `jq empty`
# passes a 0-byte file, which is how a full disk turned configs into empty
# files that every later step read as "no fields, no dependencies".
_merge_json_ok() {
    [[ -s "$1" ]] && jq -e 'type == "object"' "$1" >/dev/null 2>&1
}

# Stage <content-file> as a temp file BESIDE <dest> and check the copy. The
# temp sits on the destination's filesystem, so a full disk fails here, while
# nothing has been replaced yet; the later mv is a rename that needs no space.
# Prints the temp path. Usage: _merge_stage <content-file> <dest>
_merge_stage() {
    local src="$1" dest="$2" t
    t="$(mktemp "${dest}.new.XXXXXX" 2>/dev/null)" || return 1
    [[ -e "${dest}" ]] && chmod --reference="${dest}" "${t}" 2>/dev/null
    if cp "${src}" "${t}" 2>/dev/null && cmp -s "${src}" "${t}" && _merge_json_ok "${t}"; then
        printf '%s\n' "${t}"
        return 0
    fi
    rm -f "${t}"
    return 1
}

# Public function: 3-way merge for a single module.
#   $1 = effective module name (e.g. "openwebui" or "openwebui-staging")
#   $2 = module source directory (where <base>.json lives)
#
# Returns 0 on success, non-zero on failure. Writes the merged config to
# ${CONFIG_DIR}/<eff>.json and advances ${CONFIG_DIR}/<eff>.json.orig.
apply_three_way_merge() {
    local eff="${1:-}"
    local module_dir="${2:-}"

    if [[ -z "${eff}" || -z "${module_dir}" ]]; then
        error "apply_three_way_merge: usage <effective-module> <module-dir>"
        return 2
    fi
    if [[ ! -d "${module_dir}" ]]; then
        error "apply_three_way_merge: module directory not found: ${module_dir}"
        return 1
    fi

    local current="${_MERGE_CONFIG_DIR}/${eff}.json"
    local orig="${_MERGE_CONFIG_DIR}/${eff}.json.orig"

    if [[ ! -f "${current}" ]]; then
        error "apply_three_way_merge: installed config not found: ${current}"
        return 1
    fi
    if ! _merge_json_ok "${current}"; then
        error "apply_three_way_merge: ${current} is empty or not a JSON object — refusing to merge into it"
        error "  Restore it from a backup, then run the update again."
        return 1
    fi

    # Determine the environment + base module name. .environment is the suffix
    # the effective name carries for a non-default environment (#438; was
    # .variant until the field was retired). Unsuffixed names — mgmt and the
    # default environment — strip to themselves, so this is a no-op there. The
    # filename heuristic below still covers installs that predate the field.
    local environment base
    environment="$(jq -r '.environment // ""' "${current}")"
    if [[ -n "${environment}" ]]; then
        base="${eff%-"${environment}"}"
    else
        base="${eff}"
    fi

    # The release source is the MODULE's JSON, named after its directory
    # (ADR-026 D6.3) — not after the instance being merged. config/tappaas2.json
    # is an instance of a module whose source is <dir>/<module>.json; deriving
    # the file from "tappaas2" would find nothing. The name-based search below
    # stays as a fallback for a layout that does not follow the convention.
    local source="${module_dir}/$(basename "${module_dir}").json"
    [[ -f "${source}" ]] && base="$(basename "${module_dir}")" || source="${module_dir}/${base}.json"
    if [[ ! -f "${source}" ]]; then
        # Fallback for variant naming: try stripping suffix until a source matches.
        local try="${eff}"
        while [[ "${try}" == *-* ]]; do
            try="${try%-*}"
            if [[ -f "${module_dir}/${try}.json" ]]; then
                source="${module_dir}/${try}.json"
                base="${try}"
                break
            fi
        done
    fi
    if [[ ! -f "${source}" ]]; then
        error "apply_three_way_merge: source not found in ${module_dir} (tried ${base}.json and parent variants)"
        return 1
    fi
    if ! jq empty "${source}" 2>/dev/null; then
        error "apply_three_way_merge: source is not valid JSON: ${source}"
        return 1
    fi

    # Size the release for this instance (ADR-044 D5). `source` from here on is
    # the sized copy: the compare, the backfill and the advanced .orig all see
    # what an install at this size would have written.
    local sized_source=""
    if declare -F module_size_for >/dev/null 2>&1; then
        local _size
        _size="$(module_size_for "${current}" "" "${_MERGE_CONFIG_DIR}")"
        if [[ "${_size}" != "medium" ]]; then
            sized_source="$(mktemp)"
            if apply_module_size "${_size}" < "${source}" > "${sized_source}" && jq empty "${sized_source}" 2>/dev/null; then
                debug "  ${eff}: release sized for ${_size}"
                source="${sized_source}"
            else
                warn "  ${eff}: could not size the release for ${_size}; merging it as shipped"
                rm -f "${sized_source}"; sized_source=""
            fi
        fi
    fi

    # Backfill missing .orig: use source as baseline so existing operator
    # customizations remain pinned (#207 decision: cp source → orig).
    local backfilled=0
    if [[ -f "${orig}" ]] && ! _merge_json_ok "${orig}"; then
        warn "  ${orig} is empty or not a JSON object — treating it as missing"
        rm -f "${orig}"
    fi
    if [[ ! -f "${orig}" ]]; then
        info "  No .orig present — backfilling from source (operator customizations preserved)"
        local _ot
        if ! _ot="$(_merge_stage "${source}" "${orig}")"; then
            error "  Could not write ${orig} (is the disk full?) — leaving ${current} unchanged"
            [[ -n "${sized_source}" ]] && rm -f "${sized_source}"
            return 1
        fi
        mv "${_ot}" "${orig}"
        backfilled=1
    fi

    # Normalize all three to flat for comparison.
    local c_n o_n s_n
    c_n="$(normalize_module_config < "${current}")"
    o_n="$(normalize_module_config < "${orig}")"
    s_n="$(normalize_module_config < "${source}")"
    # The fields the operator set with `module modify --set` (#488).
    local ledger="${current}.operator" set_fields='[]'
    [[ -s "${ledger}" ]] && set_fields="$(jq -c 'if type == "array" then map(strings) else [] end' "${ledger}" 2>/dev/null || echo '[]')"

    if [[ "${TAPPAAS_MERGE_TRACE:-0}" == "1" ]]; then
        printf '  trace INPUTS: source=%s\n' "${source}" >&2
        printf '  trace KEYS  : current=%s\n' "$(jq -c 'keys' <<<"${c_n}")" >&2
        printf '  trace KEYS  : orig   =%s\n' "$(jq -c 'keys' <<<"${o_n}")" >&2
        printf '  trace KEYS  : source =%s\n' "$(jq -c 'keys' <<<"${s_n}")" >&2
    fi

    # Run the 3-way merge in jq. Inputs are passed as --argjson so this is one
    # process. Output is the merged flat JSON + a summary object with
    # ".adopted" / ".pinned" / ".added" / ".removed" counts and field lists
    # for logging.
    local merged_with_report
    merged_with_report="$(jq -n \
        --argjson c "${c_n}" \
        --argjson o "${o_n}" \
        --argjson s "${s_n}" \
        --argjson set "${set_fields}" \
        --argjson auto "${_MERGE_AUTO_FIELDS}" \
        --argjson site "${_MERGE_SITE_FIELDS}" '
        # Collect every leaf path. "Leaf" = a path whose value is a scalar OR
        # an array. Objects are recursed into. Arrays are compared whole, so
        # paths inside arrays (containing a numeric segment) are excluded.
        def leaves:
            paths(type != "object")
            | select(all(.[]; type == "string"));

        # Union of leaf paths in c, o, s.
        ( ($c | [leaves]) + ($o | [leaves]) + ($s | [leaves]) | unique ) as $paths

        | reduce $paths[] as $p (
            { result: {}, adopted: [], pinned: [], replaced_unrecorded: [], added: [], kept: [], removed: [] };

            ($p[0]) as $top
            | (try ($c | getpath($p)) catch null) as $cv
            | ($c | getpath($p[0:1] | .) // null) as $_c_top   # detect presence
            | (try ($s | getpath($p)) catch null) as $sv
            | (try ($o | getpath($p)) catch null) as $ov

            | ($c | [paths] | map(. == $p) | any) as $in_c
            | ($s | [paths] | map(. == $p) | any) as $in_s
            | ($o | [paths] | map(. == $p) | any) as $in_o

            | if ($auto | index($top)) != null then
                # Rule 1: auto field — keep current value (if it exists).
                if $in_c then
                    .result = (.result | setpath($p; $cv))
                else . end
              elif ($site | index($top)) != null and $in_c then
                # Rule 1b: site-owned (#349) — the installed value stands,
                # whether the release dropped, kept or changed it.
                .result = (.result | setpath($p; $cv))
                | (if ($in_s | not) or $cv != $sv then .kept += [$p | join(".")] else . end)
              elif ($in_s | not) and $in_c then
                # Rule 2: the source does not define this path but the deployed
                # config has it. Which of the two reasons applies is decided by
                # ORIG, and only orig can decide it (#581):
                #
                #   in orig  → the release DID define it and now does not, i.e.
                #              the module author removed the field. Keeping it
                #              made the key unremovable: `modify` merged source
                #              over deployed forever, so a stale value outlived
                #              the field that gave it meaning, and reconcile
                #              could not see the difference. Drop it.
                #   not in orig → it was never in the release, so the operator
                #              added it by hand — the case this rule exists for.
                #              Keep, exactly as before.
                #
                # A missing .orig is backfilled from source upstream, so an
                # absent path there also means "no evidence the release ever had
                # it" and lands on the safe side: keep.
                if $in_o then
                    .removed += [{ field: ($p | join(".")),
                                   was: $cv,
                                   customized: ($cv != $ov) }]
                else
                    .result = (.result | setpath($p; $cv))
                    | .kept += [$p | join(".")]
                end
              elif ($in_c | not) and $in_s then
                # Rule 3: new release field → adopt
                .result = (.result | setpath($p; $sv))
                | .added += [$p | join(".")]
              elif $in_o and ($cv == $ov) then
                # Rule 4: operator untouched → follow release
                if $sv == $cv then
                    # No actual change — adopt silently.
                    .result = (.result | setpath($p; $sv))
                else
                    # #511: the module author changed a field the operator never
                    # touched — capture before/after so it is reported, not silent.
                    .result = (.result | setpath($p; $sv))
                    | .adopted += [{ field: ($p | join(".")), before: $cv, after: $sv }]
                end
              else
                # Rule 5: current differs from the release, and the operator
                # never left it at a release value. Two situations arrive here:
                #
                #   in orig, current != orig → the operator demonstrably diverged
                #       from a release value. Pinning is their decision, recorded.
                #   not in orig → the release did not define this path when orig
                #       was taken. Kept only if the operator set it (the ledger
                #       `module modify --set` keeps, #488); otherwise nothing
                #       explains the value and the release value is taken, reported
                #       with what it replaced.
                ($p | join(".")) as $f
                | ($set | any(. as $x | $f == $x or ($f | startswith($x + ".")))) as $chosen
                | if ($in_c | not) then .
                  elif ($in_s | not) or ($sv == $cv) then .result = (.result | setpath($p; $cv))
                  elif $in_o or $chosen then
                    .result = (.result | setpath($p; $cv)) | .pinned += [$f]
                  else
                    .result = (.result | setpath($p; $sv))
                    | .replaced_unrecorded += [{ field: $f, was: $cv, now: $sv }]
                  end
              end
        )
    ')"

    # Pull merged config + report fields.
    local merged_flat
    merged_flat="$(jq -c '.result' <<<"${merged_with_report}")"

    if ! jq empty <<<"${merged_flat}" 2>/dev/null; then
        error "  Merge produced invalid JSON — leaving ${current} unchanged"
        return 1
    fi

    # Log a summary of what changed.
    local n_adopted n_pinned n_unproven n_added n_kept n_removed
    n_adopted=$(jq '.adopted | length' <<<"${merged_with_report}")
    n_pinned=$(jq  '.pinned  | length' <<<"${merged_with_report}")
    n_unproven=$(jq '.replaced_unrecorded | length' <<<"${merged_with_report}")
    n_added=$(jq   '.added   | length' <<<"${merged_with_report}")
    n_kept=$(jq    '.kept    | length' <<<"${merged_with_report}")
    n_removed=$(jq '.removed | length' <<<"${merged_with_report}")

    debug "  Merge: ${n_adopted} adopted, ${n_pinned} pinned, ${n_unproven} replaced (unrecorded), ${n_added} added, ${n_kept} kept (orphan), ${n_removed} removed"

    # A value the release replaced although it differed (#488, rule 5b-ii): a
    # warning per field with the value that went, and the --set that brings it
    # back and records it as the operator's — never silent, as the coturn relay
    # range was for as long as the merge kept it at debug level (#736).
    if [[ "${n_unproven}" -gt 0 ]]; then
        local _up_line
        while IFS= read -r _up_line; do
            warn "  ${_up_line}"
        done < <(jq -r --arg m "${eff}" '
            .replaced_unrecorded[]
            | "Took the release value of \(.field): \(.was | tojson) -> \(.now | tojson) — nothing recorded \(.was | tojson) as your choice; to keep it: module-manager module modify \($m) --set \(.field + "=" + (.was | if type == "string" then . else tojson end) | @sh)"
        ' <<<"${merged_with_report}")
    fi

    # TAPPAAS_MERGE_TRACE=1 prints the engine's own verdict per field, and the
    # three values it judged. A merge that reports adopting a field the file
    # does not end up with (#688) cannot be diagnosed from counts alone.
    if [[ "${TAPPAAS_MERGE_TRACE:-0}" == "1" ]]; then
        jq -r --argjson c "${c_n}" --argjson o "${o_n}" --argjson s "${s_n}" '
            def show($p): [ ($c | getpath($p)), ($o | getpath($p)), ($s | getpath($p)) ]
                          | map(if . == null then "-" else tojson end) | join("  |  ");
            ( (.adopted // []) | map(if type == "object" then .field else . end) | map({v: "adopted", f: .}) )
            + ( (.pinned  // []) | map({v: "pinned",  f: .}) )
            + ( (.replaced_unrecorded // []) | map({v: "replaced", f: .field}) )
            + ( (.added   // []) | map({v: "added",   f: .}) )
            + ( (.kept    // []) | map({v: "kept",    f: .}) )
            + ( (.removed // []) | map({v: "removed", f: (if type == "object" then .field else . end)}) )
            | .[]
            | "  trace \(.v | ascii_upcase): \(.f)   [current | orig | source] = \(show(.f | split(".")))"
        ' <<<"${merged_with_report}" >&2 || true
    fi

    # #581: a field the release dropped is DELETED from the deployed config, so
    # say so with the value that went — never silently. A field the operator had
    # also customized is a warn, not an info: their edit is being discarded
    # because the field it applied to no longer exists, and `modify --set` is how
    # they get it back if the removal was not what they wanted.
    if [[ "${n_removed}" -gt 0 ]]; then
        local _removed_line
        while IFS= read -r _removed_line; do
            case "${_removed_line}" in
                CUSTOMIZED*) warn "  ${_removed_line#CUSTOMIZED }" ;;
                *)           info "    ${_removed_line}" ;;
            esac
        done < <(jq -r '
            .removed[]
            | if .customized
              then "CUSTOMIZED removed \(.field) (no longer in the release) — your customized value \(.was|tojson) was discarded"
              else "removed (no longer in the release): \(.field) = \(.was|tojson)"
              end
        ' <<<"${merged_with_report}")
    fi
    if [[ "${n_adopted}" -gt 0 ]]; then
        # #511: adopting a CHANGED released value is NOT silent — the module
        # author changed a field the operator never customized, and the operator
        # must see it with before/after. (Unchanged adoptions never reach
        # .adopted, so this only fires on real release-value changes.)
        local _adopted_line
        while IFS= read -r _adopted_line; do
            warn "  ${_adopted_line}"
        done < <(jq -r '
            .adopted[]
            | "Changed the released value of \(.field): \(.before|tojson) -> \(.after|tojson)"
        ' <<<"${merged_with_report}")
    fi
    if [[ "${n_pinned}" -gt 0 ]]; then
        local pinned_list
        pinned_list=$(jq -r '.pinned | join(", ")' <<<"${merged_with_report}")
        debug "    pinned (operator customizations preserved): ${pinned_list}"   # the same every run
    fi
    if [[ "${n_added}" -gt 0 ]]; then
        local added_list
        added_list=$(jq -r '.added | join(", ")' <<<"${merged_with_report}")
        info "    added (new in release): ${added_list}"
    fi

    # Render the canonical Pattern A form for on-disk storage.
    local merged_canonical
    merged_canonical="$(printf '%s\n' "${merged_flat}" | regroup_to_pattern_a)"

    if ! jq empty <<<"${merged_canonical}" 2>/dev/null; then
        error "  Canonical render produced invalid JSON — leaving ${current} unchanged"
        return 1
    fi

    # Replace the config and advance the baseline together. Both are written
    # and checked beside their targets first; only when both are good do the
    # two renames run. A failed write (a full disk) leaves both as they were.
    local tmp orig_tmp=""
    if ! tmp="$(mktemp "${current}.new.XXXXXX" 2>/dev/null)"; then
        error "  Could not create a temp file beside ${current} (is the disk full?) — leaving it unchanged"
        [[ -n "${sized_source}" ]] && rm -f "${sized_source}"
        return 1
    fi
    chmod --reference="${current}" "${tmp}" 2>/dev/null
    if ! printf '%s\n' "${merged_canonical}" > "${tmp}" 2>/dev/null || ! _merge_json_ok "${tmp}" \
       || ! orig_tmp="$(_merge_stage "${source}" "${orig}")"; then
        rm -f "${tmp}"
        error "  Could not write the merged config (is the disk full?) — leaving ${current} and its baseline unchanged"
        [[ -n "${sized_source}" ]] && rm -f "${sized_source}"
        return 1
    fi
    mv "${tmp}" "${current}"
    mv "${orig_tmp}" "${orig}"
    [[ -n "${sized_source}" ]] && rm -f "${sized_source}"

    if [[ "${backfilled}" -eq 1 ]]; then
        debug "  ${eff}: 3-way merge complete (backfilled .orig from source)"
    else
        debug "  ${eff}: 3-way merge complete"
    fi
    return 0
}

# CLI wrapper.
_merge_cli() {
    local SCRIPT_NAME
    SCRIPT_NAME="$(basename "${BASH_SOURCE[1]:-${BASH_SOURCE[0]}}")"

    local eff=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                cat <<EOF
Usage: ${SCRIPT_NAME} <effective-module>

Run a 3-way merge for the named installed module. Resolves the module's source
directory via its .moduleSource field, then reconciles against the new release.

The merge:
  - adopts release changes for fields the operator hasn't touched,
  - preserves operator customizations for fields where current != .orig,
  - writes the merged config in canonical Pattern A form,
  - advances .orig to match the new release.

If .orig does not exist (pre-#207 install), it is backfilled from the source
so existing customizations remain pinned.
EOF
                return 0
                ;;
            *)
                if [[ -z "${eff}" ]]; then eff="$1"
                else error "Unexpected argument: $1"; return 2; fi
                shift
                ;;
        esac
    done

    if [[ -z "${eff}" ]]; then
        error "An effective module name is required"
        return 2
    fi

    local current="${_MERGE_CONFIG_DIR}/${eff}.json"
    if [[ ! -f "${current}" ]]; then
        error "Module not installed: ${current}"
        return 1
    fi

    # Resolve module_dir from the installed .moduleSource field (.location before
    # 0006; a .location without a '/' is a machine's place, never a directory).
    local module_dir
    module_dir="$(jq -r '.moduleSource // (.location | select(type == "string" and contains("/"))) // ""' "${current}")"
    if [[ -z "${module_dir}" || ! -d "${module_dir}" ]]; then
        # Fall back to get_module_dir if common-install-routines is sourced.
        if declare -F get_module_dir >/dev/null 2>&1; then
            module_dir="$(get_module_dir "${eff}" 2>/dev/null)"
        fi
    fi
    if [[ -z "${module_dir}" || ! -d "${module_dir}" ]]; then
        error "Cannot resolve module directory for '${eff}' (no .moduleSource field)"
        return 1
    fi

    apply_three_way_merge "${eff}" "${module_dir}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    _merge_cli "$@"
fi
