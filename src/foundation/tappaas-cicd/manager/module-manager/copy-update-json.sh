#!/usr/bin/env bash
#
# Copy a module JSON file to config directory and update fields.
#
# Usage: copy-update-json.sh <module-name> [--environment <name>] [--instance <name>] [--<field> <value>]...
#
# Example:
#   copy-update-json.sh identity --node "tappaas2" --cores 4
#   copy-update-json.sh openwebui --environment staging
#   copy-update-json.sh openwebui --environment dev --zone0 srv-dev --vmid 315
#
# This script:
#   1. Copies <module>.json from current directory to /home/tappaas/config/
#      (or <module>-<env>.json for a non-default --environment)
#   2. Automatically sets the 'moduleSource' field to the module directory
#   3. Validates field names against module-fields.json schema
#   4. Modifies the copied JSON based on --<field> <value> arguments
#   5. Creates a .orig backup if modifications are made
#   6. Validates the resulting JSON
#
# Environment mode (--environment <name>):
#   For a NON-default environment the output JSON is named <module>-<env>.json
#   and the .environment field is persisted on it. install-module.sh computes
#   vmname/zone0/proxyDomain from the environment file and passes them as explicit
#   --<field> overrides. --variant is a DEPRECATED alias for --environment (the
#   legacy ADR-005 variant registry is retired — ADR-007 Phase D).
#

set -euo pipefail

# Use conditional assignment so variables are safe both when run directly
# and when sourced by another script (e.g., install-module.sh).
: "${SCRIPT_NAME:=$(basename "${BASH_SOURCE[0]}")}"
: "${CONFIG_DIR:=/home/tappaas/config}"
: "${YW:=$'\033[33m'}"
: "${RD:=$'\033[01;31m'}"
: "${DGN:=$'\033[32m'}"
: "${CL:=$'\033[m'}"

# Source common-install-routines.sh if not already loaded (provides info, warn, error, die)
if ! declare -F info &>/dev/null; then
    if [[ -f "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" ]]; then
        # shellcheck source=/home/tappaas/bin/common-install-routines.sh
        . "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
    else
        # Minimal fallback for bootstrap before common-install-routines.sh exists
        info()  { echo -e "${DGN}[Info]${CL} $*"; }
        warn()  { echo -e "${YW}[Warning]${CL} $*"; }
        error() { echo -e "${RD}[Error]${CL} $*" >&2; }
        die()   { error "$@"; exit 1; }
        # Called below for every field it sets: without it a run before
        # common-install-routines.sh exists stopped at the first override.
        debug() { [[ "${TAPPAAS_DEBUG:-0}" == "1" ]] && echo -e "[Debug] $*" >&2; return 0; }
    fi
fi

# module_scope_of (ADR-022e) — needed below to place a site-scoped module in
# mgmt, and most of all at bootstrap, which writes network, tappaas-cicd and
# templates through this script before common-install-routines.sh exists. The
# catalog library is side-effect-free, so it is loaded on its own whenever the
# function is missing, whichever branch above ran.
if ! declare -F module_scope_of &>/dev/null; then
    for _mcl in /home/tappaas/bin/module-catalog-lib.sh \
                "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../lib/module-catalog-lib.sh"; do
        # An older copy (loaded already, or without the function) must not end
        # the search: clear its double-source guard and try the next one.
        [[ -r "${_mcl}" ]] || continue
        unset _MODULE_CATALOG_LIB_LOADED
        # shellcheck source=/dev/null
        . "${_mcl}"
        declare -F module_scope_of >/dev/null 2>&1 && break
    done
    unset _mcl
fi

# module_size_for / apply_module_size (ADR-044): the guest's cores, memory and
# disk follow the site's or environment's size. Side-effect-free, like the
# catalog library; without it every module installs at its medium values.
if ! declare -F module_size_for &>/dev/null; then
    for _msl in /home/tappaas/bin/module-sizing.sh \
                "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../lib/module-sizing.sh"; do
        [[ -r "${_msl}" ]] || continue
        unset _MODULE_SIZING_LOADED
        # shellcheck source=/dev/null
        . "${_msl}"
        declare -F module_size_for >/dev/null 2>&1 && break
    done
    unset _msl
fi

# Composed, not the raw schema: definitions live per-service since #567.
#
# Unconditional, and AFTER the block above. It used to sit inside that block's
# `then` arm, so a caller that had ALREADY loaded common-install-routines.sh
# never reached it — install-module.sh sources this file, so every install died
# on `SCHEMA_FILE: unbound variable` under `set -u`. The guard is on the
# FUNCTION, not on whether we did the sourcing: bootstrap may have neither.
if declare -F tappaas_schema_file &>/dev/null; then
    : "${SCHEMA_FILE:=$(tappaas_schema_file)}"
else
    : "${SCHEMA_FILE:=${CONFIG_DIR}/module-fields.json}"
fi

usage() {
    cat << EOF
Usage: ${SCRIPT_NAME} <module-name> [--environment <name>] [--<field> <value>]...

Copy a module JSON file to the config directory and optionally update fields.

Arguments:
    module-name         Name of the module (expects ./<module-name>.json to exist)

Options:
    --environment <n>   Target environment (output: <module>-<n>.json for a
                        non-default environment; persists .environment)
    --variant <name>    DEPRECATED alias for --environment (compat period)
    --<field> <value>   Set JSON field to value (can be repeated)
    -h, --help          Show this help message

Examples:
    ${SCRIPT_NAME} identity
    ${SCRIPT_NAME} identity --node "tappaas2" --cores 4
    ${SCRIPT_NAME} nextcloud --memory 4096 --zone0 "trusted"
    ${SCRIPT_NAME} openwebui --environment staging
    ${SCRIPT_NAME} openwebui --environment dev --zone0 srv-dev --vmid 315

Environment mode:
    For a NON-default --environment the output JSON is named <module>-<env>.json
    and .environment is persisted on it. install-module.sh computes
    vmname/zone0/proxyDomain from the environment file and passes them as
    explicit --<field> overrides. --variant is a deprecated alias.

Notes:
    - Source file must exist as ./<module-name>.json in current directory
    - The 'moduleSource' field is automatically set to the current directory
    - Field names are validated against module-fields.json schema
    - Fields can be added even if not present in source JSON
    - If fields are modified, a .orig backup is created
    - Integer fields (per schema) are stored as JSON numbers, boolean fields as JSON booleans
    - String fields are stored as JSON strings
EOF
}

# Check if jq is available
check_dependencies() {
    if ! command -v jq &> /dev/null; then
        die "Required command 'jq' not found. Please install it."
    fi
}

# Validate that a field name exists in the schema
# Returns: 0 if valid, 1 if invalid
validate_field_name() {
    local field="$1"

    if [[ ! -f "${SCHEMA_FILE}" ]]; then
        warn "Schema file not found: ${SCHEMA_FILE} - skipping field validation"
        return 0
    fi

    if jq -e --arg f "${field}" '.fields | has($f)' "${SCHEMA_FILE}" > /dev/null 2>&1; then
        return 0
    else
        return 1
    fi
}

# Get the expected type of a field from the schema
# Returns: "integer", "string", or empty if not found
get_field_type() {
    local field="$1"

    if [[ ! -f "${SCHEMA_FILE}" ]]; then
        echo ""
        return
    fi

    jq -r --arg f "${field}" '.fields[$f].type // empty' "${SCHEMA_FILE}" 2>/dev/null
}

# List all valid field names from the schema
list_valid_fields() {
    if [[ ! -f "${SCHEMA_FILE}" ]]; then
        return
    fi

    jq -r '.fields | keys[]' "${SCHEMA_FILE}" 2>/dev/null
}

# Compute the canonical Pattern A destination for a field — same rules used
# by regroup_to_pattern_a (#207). Returns a human-readable hint like:
#   top-level                          (header-pinned, general, or orphan)
#   config["cluster:vm"].cores         (usedBy ∩ dependsOn, first match wins)
#   top-level (orphan)                 (usedBy matches no declared dependency)
#   top-level (unknown)                (field not in schema)
field_destination() {
    local field="$1"
    local dest_json="$2"
    [[ -f "${SCHEMA_FILE}" ]] || { echo "top-level"; return; }
    jq -nr \
        --slurpfile schema "${SCHEMA_FILE}" \
        --slurpfile mod "${dest_json}" \
        --arg f "${field}" \
        --argjson pinned '["vmname","vmid","vmtag","node","zone0","zone1","mac0","mac1","dependsOn","provides","config","environment","backup"]' '
        ($schema[0].fields[$f]) as $fdef
        | (($mod[0].dependsOn // [])) as $deps
        | if $fdef == null then
            "top-level (unknown)"
          elif ($pinned | index($f)) != null then
            "top-level"
          elif (($fdef.usedBy // []) | index("general")) != null then
            "top-level"
          else
            [ $deps[] | select(. as $d | ($fdef.usedBy // []) | index($d)) ] as $m
            | if ($m | length) == 0 then
                "top-level (orphan)"
              else
                "config[\"" + $m[0] + "\"]." + $f
              end
          end
    '
}

# Determine if a value should be treated as a number based on schema type
should_be_number() {
    local field="$1"
    local value="$2"
    local field_type

    field_type=$(get_field_type "${field}")

    if [[ "${field_type}" == "integer" ]]; then
        return 0
    fi

    # Fallback: check if value looks like a number
    [[ "$value" =~ ^-?[0-9]+$ ]]
}

# Main function
main() {
    check_dependencies

    # Check for help flag first
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        usage
        exit 0
    fi

    # Validate module name argument
    if [[ -z "${1:-}" ]]; then
        error "Module name is required"
        usage
        exit 1
    fi

    local module="$1"
    shift

    # ── Pre-scan arguments for --variant/--environment and track overrides ──
    # --environment (ADR-007 P5) suffixes the effective module name with the
    # environment for non-default environments (so the installed config is
    # <module>-<env>.json with vmname <module>-<env>). install-module.sh computes
    # vmname/zone0 from the environment file and passes them as explicit
    # --vmname/--zone0 overrides. --variant is a deprecated alias for --environment.
    local variant=""
    local environment=""
    local default_env=""
    local instance=""
    local filtered_args=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --variant)
                # DEPRECATED alias for --environment (ADR-007 Phase D). The
                # legacy variant registry is retired — --variant now behaves
                # exactly like --environment. --environment wins if both given.
                [[ -z "${2:-}" ]] && die "Option --variant requires a value"
                variant="$2"
                shift 2
                ;;
            --environment)
                [[ -z "${2:-}" ]] && die "Option --environment requires a value"
                environment="$2"
                shift 2
                ;;
            --instance)
                # ADR-026 D6.4: name the instance explicitly. config/<name>.json
                # is written instead of the default <module>[-<environment>].json;
                # the module stays identified by .moduleSource. Parsed here, before the
                # generic --<field> branch, because `instance` is not a field.
                [[ -z "${2:-}" ]] && die "Option --instance requires a name"
                instance="$2"
                instance_name_ok "${instance}" \
                    || die "--instance '${instance}': not a usable instance name (a DNS label — lowercase letters, digits, hyphens — and not a name config/ already uses)"
                shift 2
                ;;
            --default-environment)
                # Name of the environment treated as "default" (effective module
                # name is NOT suffixed for it). Passed by install-module.sh.
                [[ -z "${2:-}" ]] && die "Option --default-environment requires a value"
                default_env="$2"
                shift 2
                ;;
            --*)
                [[ -z "${2:-}" ]] && die "Option $1 requires a value"
                filtered_args+=("$1" "$2")
                shift 2
                ;;
            *)
                die "Unknown argument: $1"
                ;;
        esac
    done

    # Restore filtered args (without --variant/--environment)
    set -- "${filtered_args[@]+${filtered_args[@]}}"

    # --variant is a deprecated alias for --environment (ADR-007 Phase D): the
    # legacy variant registry is retired, so a variant name is just an
    # environment name. --environment wins when both are given.
    if [[ -n "${variant}" ]]; then
        if [[ -z "${environment}" ]]; then
            environment="${variant}"
            warn "  --variant is deprecated; treating '--variant ${variant}' as '--environment ${variant}'"
        else
            warn "  --variant ignored: --environment '${environment}' takes precedence"
        fi
        variant=""
    fi

    # Determine effective module name
    local effective_module="${module}"
    if [[ -n "${environment}" ]]; then
        # ADR-007 P5: suffix only for a NON-default environment. 'mgmt' (the
        # foundation environment) and the default environment both install under
        # the BARE module name — matching install-module.sh's effective-name rule
        # (and line ~372 below), so foundation modules are backup.json/identity.json
        # (not backup-mgmt.json) and dependency resolution (which looks up the bare
        # provider name) finds them.
        if [[ "${environment}" == "mgmt" || ( -n "${default_env}" && "${environment}" == "${default_env}" ) ]]; then
            effective_module="${module}"
            debug "Environment mode: ${module} → ${effective_module} (no suffix; environment '${environment}')"
        else
            effective_module="${module}-${environment}"
            debug "Environment mode: ${module} → ${effective_module} (environment '${environment}')"
        fi
    fi

    # An explicit instance name wins over the environment rule (ADR-026 D6.4):
    # the default is the module name, suffixed for a non-default environment,
    # and an operator may name the instance anything valid instead.
    if [[ -n "${instance}" ]]; then
        effective_module="${instance}"
        debug "Instance mode: ${module} → ${effective_module}"
    fi

    # Export for callers that source this script (e.g., install-module.sh)
    EFFECTIVE_MODULE="${effective_module}"

    local source_json="./${module}.json"
    local dest_json="${CONFIG_DIR}/${effective_module}.json"
    local orig_json="${CONFIG_DIR}/${effective_module}.json.orig"

    # Validate source file exists
    if [[ ! -f "${source_json}" ]]; then
        die "Source file not found: ${source_json}"
    fi

    # Validate source JSON is valid
    if ! jq empty "${source_json}" 2>/dev/null; then
        die "Invalid JSON in source file: ${source_json}"
    fi

    # Ensure config directory exists
    mkdir -p "${CONFIG_DIR}"

    # Copy the file
    debug "Copying ${source_json} to ${dest_json}"
    cp "${source_json}" "${dest_json}"

    # Internal pipeline (#207): work on the flat representation throughout this
    # function so overrides land cleanly. The dest_json is re-rendered in the
    # canonical Pattern A shape as the very last step (see the regroup block
    # at the end of this function). If the source uses a Pattern-A config
    # block, flatten it up to top now.
    if declare -F normalize_module_config >/dev/null 2>&1 \
       && jq -e '(.config | type) == "object"' "${dest_json}" >/dev/null 2>&1; then
        debug "  Ungrouping the config{} blocks back to flat fields for processing (Pattern A)"
        local norm_tmp
        norm_tmp=$(mktemp)
        if normalize_module_config < "${dest_json}" > "${norm_tmp}" && jq empty "${norm_tmp}" 2>/dev/null; then
            mv "${norm_tmp}" "${dest_json}"
        else
            rm -f "${norm_tmp}"
            die "Failed to flatten Pattern-A config block in ${source_json}"
        fi
    fi

    # Copy the optional <module>.meta.json alongside it (cluster:lxc reads this
    # for GPU passthrough / bind-mounts; not schema-validated). Issue #203.
    local source_meta="./${module}.meta.json"
    if [[ -f "${source_meta}" ]]; then
        local dest_meta="${CONFIG_DIR}/${effective_module}.meta.json"
        debug "Copying ${source_meta} to ${dest_meta}"
        cp "${source_meta}" "${dest_meta}"
    fi

    # Get the absolute path of the module directory (where the source JSON resides)
    local module_dir
    module_dir="$(cd "$(dirname "${source_json}")" && pwd)"

    # Automatically set moduleSource, installTime, and releaseDate (if missing).
    # .location is its name before #609; a source JSON that still authors it
    # (or a re-install over an unmigrated config) must not leave both behind.
    # A .location without a '/' is where a machine is (a location name), kept.
    local tmp_file install_time release_date
    install_time=$(date +'%Y%m%d-%H:%M:%S')
    release_date=$(date +'%Y-%m-%d')
    tmp_file=$(mktemp)
    if ! jq --arg loc "${module_dir}" \
            --arg t "${install_time}" \
            --arg rd "${release_date}" \
            '.moduleSource = $loc | (if (.location | type == "string" and contains("/")) then del(.location) else . end) | .installTime = $t | if .releaseDate == null or .releaseDate == "" then .releaseDate = $rd else . end' \
            "${dest_json}" > "${tmp_file}"; then
        rm -f "${tmp_file}"
        die "Failed to set auto-populated fields"
    fi
    mv "${tmp_file}" "${dest_json}"
    debug "  Set moduleSource = ${module_dir}"
    debug "  Set installTime = ${install_time}"
    # Check if releaseDate was auto-populated
    if ! jq -e '.releaseDate' "${source_json}" >/dev/null 2>&1; then
        debug "  Set releaseDate = ${release_date} (auto-populated)"
    fi

    # Persist the environment on the installed config (ADR-007 P5) so
    # update-module.sh / delete-module.sh can resolve the source module file and
    # the target environment. Auto-managed by the 3-way merge — never adopted
    # from the release source.
    if [[ -n "${environment}" ]]; then
        tmp_file=$(mktemp)
        # .environment is the ONLY environment field written (#438). It used to be
        # mirrored into the legacy .variant for suffixed environments, because
        # update-os, the 3-way merge and several app service scripts still read
        # .variant — that mirror is what made the ADR-007 gate "no config carries
        # .variant" unachievable, and it masked the resolution bug in #438. Those
        # readers now take .environment; the mirror is gone.
        #
        # `del(.variant)` is deliberate, not defensive: a release source that
        # still carries the retired field must not reintroduce it on install.
        local _persist_expr='.environment = $e | del(.variant)'
        if jq --arg e "${environment}" "${_persist_expr}" "${dest_json}" > "${tmp_file}"; then
            mv "${tmp_file}" "${dest_json}"
            debug "  Persisted environment = ${environment}"
        else
            rm -f "${tmp_file}"
            warn "  Could not persist environment field"
        fi
    fi

    # A site-scoped module (the foundation stack) lives in mgmt (#349). Its
    # release names no zone0 — a released module names one only when it must
    # live in a particular kind of zone (the satellite's edge) — so record where
    # it goes here, the one path
    # every config is written through: the bootstrap writes network,
    # tappaas-cicd and templates with this script alone, before any environment
    # exists, and every reader of zone0 then finds it. An explicit --zone0 below
    # still overrides it; install-module.sh would resolve the same (a foundation
    # module installs into the mgmt environment, whose zone is mgmt).
    if [[ "$(module_scope_of "${dest_json}")" == "site" ]] && jq -e '(.zone0 // "") == ""' "${dest_json}" >/dev/null 2>&1; then
        tmp_file=$(mktemp)
        if jq '.zone0 = "mgmt"' "${dest_json}" > "${tmp_file}"; then
            mv "${tmp_file}" "${dest_json}"
            debug "  zone0 = mgmt (a site-scoped module, #349)"
        else
            rm -f "${tmp_file}"
            warn "  Could not record zone0 for a foundation module"
        fi
    fi

    # Size the guest for where it goes (ADR-044): small takes each
    # <field>SmallLarge's min, large its max, medium the plain value. Before the
    # explicit --<field> overrides below, so an operator's value wins.
    local module_size="medium"
    if declare -F module_size_for >/dev/null 2>&1; then
        module_size="$(module_size_for "${dest_json}" "${environment}" "${CONFIG_DIR}")"
        if [[ "${module_size}" != "medium" ]]; then
            if size_module_json_file "${dest_json}" "${module_size}"; then
                info "  Sized for a ${module_size} $( [[ "$(module_scope_of "${dest_json}")" == "site" ]] && echo site || echo environment ): cores $(jq -r '.cores // "default"' "${dest_json}"), memory $(jq -r '.memory // "default"' "${dest_json}") MiB, disk $(jq -r '.diskSize // "default"' "${dest_json}")"
            else
                warn "  Could not size ${effective_module} for ${module_size} — installing at its medium values"
                module_size="medium"
            fi
        fi
    fi

    # Parse and apply field modifications
    local has_modifications=true

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --*)
                local field="${1#--}"
                if [[ -z "${2:-}" ]]; then
                    die "Option --${field} requires a value"
                fi
                local value="$2"
                shift 2

                # Validate field name against schema
                if ! validate_field_name "${field}"; then
                    error "Unknown field '${field}' - not defined in module-fields.json"
                    info "Valid fields:"
                    list_valid_fields | sed 's/^/    /'
                    exit 1
                fi

                # Update the JSON field (add or modify)
                local tmp_file
                tmp_file=$(mktemp)

                local field_type
                field_type=$(get_field_type "${field}")

                if should_be_number "${field}" "${value}"; then
                    # Validate it's actually a valid integer
                    if ! [[ "${value}" =~ ^-?[0-9]+$ ]]; then
                        rm -f "${tmp_file}"
                        die "Field '${field}' expects an integer, got '${value}'"
                    fi
                    # Store as number
                    if ! jq --arg f "${field}" --argjson v "${value}" '.[$f] = $v' "${dest_json}" > "${tmp_file}"; then
                        rm -f "${tmp_file}"
                        die "Failed to update field '${field}' with value '${value}'"
                    fi
                elif [[ "${field_type}" == "boolean" ]]; then
                    # A boolean lands as a JSON boolean. Stored as the string
                    # "false" it read as set-and-not-false to every jq test that
                    # asks `.field == false`, and as a value to `// default` (#756).
                    case "${value}" in true|false) ;; *)
                        rm -f "${tmp_file}"
                        die "Field '${field}' is a boolean — true or false, not '${value}'" ;;
                    esac
                    if ! jq --arg f "${field}" --argjson v "${value}" '.[$f] = $v' "${dest_json}" > "${tmp_file}"; then
                        rm -f "${tmp_file}"
                        die "Failed to update field '${field}' with value '${value}'"
                    fi
                elif [[ "${field_type}" == "array" || "${field_type}" == "object" ]]; then
                    # Structured field (dependsOn, provides, config, ports, …): the
                    # value is a JSON literal applied verbatim via --argjson, so it
                    # lands as a real array/object — NOT the stringified scalar that
                    # --arg would produce (which silently corrupts the config and
                    # breaks every downstream `jq '.dependsOn[]'`). Validate it parses
                    # AND matches the declared type before writing.
                    if ! printf '%s' "${value}" | jq -e "type == \"${field_type}\"" >/dev/null 2>&1; then
                        rm -f "${tmp_file}"
                        die "Field '${field}' expects a JSON ${field_type}, got '${value}'"
                    fi
                    if ! jq --arg f "${field}" --argjson v "${value}" '.[$f] = $v' "${dest_json}" > "${tmp_file}"; then
                        rm -f "${tmp_file}"
                        die "Failed to update field '${field}' with value '${value}'"
                    fi
                else
                    # Store as string
                    if ! jq --arg f "${field}" --arg v "${value}" '.[$f] = $v' "${dest_json}" > "${tmp_file}"; then
                        rm -f "${tmp_file}"
                        die "Failed to update field '${field}' with value '${value}'"
                    fi
                fi

                mv "${tmp_file}" "${dest_json}"
                # Tell the operator where this field will land in the
                # canonical on-disk Pattern A shape (#264).
                local dest_hint
                dest_hint=$(field_destination "${field}" "${dest_json}")
                debug "  Set ${field} = ${value} → ${dest_hint}"
                has_modifications=true
                ;;
            *)
                die "Unknown argument: $1"
                ;;
        esac
    done

    # Create .orig backup if modifications were made
    if [[ "${has_modifications}" == "true" ]]; then
        if [[ ! -f "${orig_json}" ]]; then
            debug "Creating backup: ${orig_json}"
            # The baseline is the SIZED release (ADR-044 D4): against the raw
            # one every sized value would read as an operator edit and pin.
            if [[ "${module_size}" != "medium" ]] && declare -F apply_module_size >/dev/null 2>&1; then
                apply_module_size "${module_size}" < "${source_json}" > "${orig_json}" \
                    || cp "${source_json}" "${orig_json}"
            else
                cp "${source_json}" "${orig_json}"
            fi
        fi
    fi

    # Validate that the target node is reachable
    local node
    node=$(jq -r '.node // empty' "${dest_json}" 2>/dev/null)
    # An application module names its Host in node (ADR-022d), which may be a
    # module rather than a cluster node: a deployed one (tappaas-cicd), or a
    # foundation module installed per Environment (env-control, ADR-054 D3),
    # whose instance install-module.sh resolves next. Neither is reassigned.
    if [[ -n "${node}" && "$(jq -r '.kind // ""' "${dest_json}" 2>/dev/null)" == "application" ]]; then
        if [[ -f "${CONFIG_DIR}/${node}.json" ]] \
           || { declare -F module_is_per_environment_foundation >/dev/null 2>&1 \
                && module_is_per_environment_foundation "${node}"; }; then
            debug "  node '${node}' is the module this application runs on"
            node=""
        fi
    fi
    if [[ -n "${node}" ]]; then
        local default_node
        default_node="$(get_node_hostname 0)"
        local reassign="" members=""
        members="$(tappaas_cluster_nodes "${CONFIG_DIR}" 2>/dev/null)" || members=""
        if [[ -n "${members}" ]] && ! grep -qxF "${node}" <<<"${members}"; then
            # The release names a node this site does not have (a single node site).
            info "Placed on '${default_node}': this site has no node '${node}'"
            reassign=1
        elif ! ssh -o ConnectTimeout=5 -o BatchMode=yes "root@${node}.mgmt.internal" "true" >/dev/null 2>&1; then
            warn "Node '${node}' is not reachable - reassigning to '${default_node}'"
            reassign=1
        fi
        if [[ -n "${reassign}" ]]; then
            local tmp_file
            tmp_file=$(mktemp)
            if jq --arg n "${default_node}" '.node = $n' "${dest_json}" > "${tmp_file}"; then
                mv "${tmp_file}" "${dest_json}"
            else
                rm -f "${tmp_file}"
            fi
        fi
    fi

    # Render in canonical Pattern A on disk (#207). The converter also reorders
    # top-level keys per .fieldOrder and reorders config sub-blocks, so the
    # explicit reorder step that used to live here is no longer needed.
    local convert_cli=""
    # ~/bin (TAPPAAS_BIN off the mothership), then the converter's home in this
    # checkout (site-manager since the manager/controller reorg).
    for _cv in "${TAPPAAS_BIN:-/home/tappaas/bin}/convert-json-to-config.sh" \
               "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../site-manager/convert-json-to-config.sh"; do
        [[ -f "$_cv" ]] && { convert_cli="$_cv"; break; }
    done
    if [[ -n "${convert_cli}" ]]; then
        debug "  Grouping fields into per-service config{} blocks in canonical field order (Pattern A, #207)"
        local pa_tmp
        pa_tmp=$(mktemp)
        if "${convert_cli}" "${dest_json}" > "${pa_tmp}" 2>/dev/null && jq empty "${pa_tmp}" 2>/dev/null; then
            mv "${pa_tmp}" "${dest_json}"
        else
            rm -f "${pa_tmp}"
            die "Failed to render canonical Pattern A for ${source_json}"
        fi
    else
        warn "convert-json-to-config.sh not found — installed config will retain flat shape"
    fi

    # Final validation
    if ! jq empty "${dest_json}" 2>/dev/null; then
        die "Resulting JSON is invalid: ${dest_json}"
    fi

    debug "Successfully created ${dest_json}"
}

main "$@"
