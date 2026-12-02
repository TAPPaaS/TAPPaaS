# common-install-routines.sh — Shared library for TAPPaaS-CICD scripts.
#
# This file should be sourced (.) into other scripts.
#
# Provides: color definitions, logging functions (info, warn, error, die),
# helper functions (get_module_dir, ensure_scripts_executable,
# check_service_available, validate_provided_services), JSON config loading
# (get_config_value, check_json).
#
# JSON auto-loading: If $1 is set when this file is sourced, the module
# JSON config is loaded automatically (from CONFIG_DIR or cwd) into the
# $JSON variable for use with get_config_value.  If $1 is empty or the
# config file does not exist, loading is silently skipped.

# ── Color definitions (only set if not already defined) ──────────────

[[ -z "${YW:-}" ]]   && YW=$'\033[1;33m'      # Yellow
[[ -z "${BL:-}" ]]   && BL=$'\033[36m'      # Cyan
[[ -z "${RD:-}" ]]   && RD=$'\033[01;31m'   # Red
[[ -z "${BGN:-}" ]]  && BGN=$'\033[4;92m'   # Bright Green with underline
[[ -z "${GN:-}" ]]   && GN=$'\033[1;92m'    # Green with bold
[[ -z "${DGN:-}" ]]  && DGN=$'\033[1;92m'     # Green
[[ -z "${CL:-}" ]]   && CL=$'\033[m'        # Clear
[[ -z "${BOLD:-}" ]] && BOLD=$'\033[1m'     # Bold

# ── Standard config directory ────────────────────────────────────────

[[ -z "${CONFIG_DIR:-}" ]] && CONFIG_DIR="/home/tappaas/config"

# ── Output control (can be overridden by environment or callers) ────

[[ -z "${OPT_SILENT:-}" ]] && OPT_SILENT="${TAPPAAS_SILENT:-0}"
[[ -z "${OPT_DEBUG:-}"  ]] && OPT_DEBUG="${TAPPAAS_DEBUG:-0}"

# ── Logging functions ────────────────────────────────────────────────

info() {
    if [[ "${OPT_SILENT}" -eq 1 ]]; then return; fi
    echo -e "${DGN}[Info]${CL} $*";
}
debug() {
    if [[ "${OPT_DEBUG}" -ne 1 ]]; then return; fi
    echo -e "${BL}[Debug]${CL} $*";
}
warn()  { echo -e "${YW}[Warning]${CL} $*"; }
# What to print at which level: src/misc/00-Template/DEVELOP.md, "Output".
#
# first_install — true while module-manager installs a module for the first
# time: install-module.sh exports TAPPAAS_FIRST_INSTALL=1 for its services and
# its install.sh (which sources update.sh). An update or a reconcile runs the
# same scripts without it.
first_install() { [[ "${TAPPAAS_FIRST_INSTALL:-0}" == 1 ]]; }
# install_note <msg> — worth reading once: where the new module is, how to use
# it. [Info] on the first install, [Debug] on every run after.
install_note() { if first_install; then info "$@"; else debug "$@"; fi; }

# no_one_to_ask — true when nobody is there to answer a prompt:
# TAPPAAS_NONINTERACTIVE=1, which test-module.sh and site-manager test set. A
# terminal can be open (a boundary in tmux) while no one watches it; a prompt
# then behaves as with no terminal at all: it refuses, or asks for its flag.
no_one_to_ask() { [[ "${TAPPAAS_NONINTERACTIVE:-0}" == 1 ]]; }

# test_step <name> — a long module test says where it is, as part of
# module-manager's "Test Step 4: Run module test.sh": one line per step, with
# the time the step before it took. Set TEST_STEPS (how many) before the first;
# end with test_steps_done, which lists every step's time. With
# TAPPAAS_TEST_PROGRESS (site-manager test sets it to /dev/tty while the output
# goes to a log) the step is also written there, so a long run shows progress.
_ts_dur() { local s="$1"; if (( s >= 60 )); then printf '%dm%02ds' $((s / 60)) $((s % 60)); else printf '%ds' "${s}"; fi; }
test_step() {
    local now="${SECONDS}" prev=""
    [[ -v _TS_DONE ]] || _TS_DONE=()
    if [[ -n "${_TS_NAME:-}" ]]; then
        _TS_DONE+=("$(( now - _TS_T0 ))|${_TS_N}|${_TS_NAME}")
        prev=" — step ${_TS_N} took $(_ts_dur $(( now - _TS_T0 )))"
    fi
    _TS_N=$(( ${_TS_N:-0} + 1 )); _TS_NAME="$1"; _TS_T0="${now}"
    info "${BOLD}Test Step 4: Run module test.sh (step ${_TS_N}/${TEST_STEPS:-?}: $1)${CL}${prev}"
    if [[ -n "${TAPPAAS_TEST_PROGRESS:-}" ]]; then
        { printf '      %s step %s/%s: %s%s\n' "${TAPPAAS_TEST_MODULE:-}" "${_TS_N}" "${TEST_STEPS:-?}" "$1" "${prev}" \
            >> "${TAPPAAS_TEST_PROGRESS}"; } 2>/dev/null || true
    fi
}
test_steps_done() {
    [[ -n "${_TS_NAME:-}" ]] || return 0
    _TS_DONE+=("$(( SECONDS - _TS_T0 ))|${_TS_N}|${_TS_NAME}")
    _TS_NAME=""
    local e out="" total=0
    for e in "${_TS_DONE[@]}"; do
        local secs="${e%%|*}" rest="${e#*|}"
        total=$(( total + secs ))
        out+="${out:+ · }${rest%%|*} ${rest#*|} $(_ts_dur "${secs}")"
    done
    info "  step times: ${out} (total $(_ts_dur "${total}"))"
    if [[ -n "${TEST_STEPS:-}" && "${_TS_N}" != "${TEST_STEPS}" ]]; then
        warn "  this test ran ${_TS_N} step(s) but declares TEST_STEPS=${TEST_STEPS} — correct the count"
    fi
}
error() { echo -e "${RD}[Error]${CL} $*" >&2; }
fatal() { echo -e "${RD}${BOLD}[Fatal]${CL} $*" >&2; }
die()   { error "$@"; exit 1; }

# ── TAPPAAS_SIMULATE=1 (docs/plans/console-gui-pipeline.md §6 layer B) ──
# lib/simulate-gate.sh. No gate, nothing to trust: the script stops.
if [[ "${TAPPAAS_SIMULATE:-}" == "1" ]]; then
    for _sim_gate in "$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")")/simulate-gate.sh" \
        /home/tappaas/TAPPaaS/src/foundation/tappaas-cicd/lib/simulate-gate.sh ""; do
        [[ -r "${_sim_gate}" ]] && break
    done
    [[ -n "${_sim_gate}" ]] || { echo "[simulate] simulate-gate.sh not found: refusing to run" >&2; exit 1; }
    # shellcheck disable=SC1090
    . "${_sim_gate}"
    unset _sim_gate
fi

# tappaas_config_write <file> — stdin into a file under config/, atomically;
# tappaas_config_append <file> adds to it. A redirect is not gated, this is.
tappaas_config_write() {
    if [[ "${TAPPAAS_SIMULATE:-}" == "1" ]]; then
        echo "[simulate] write $1" >&2
        cat >/dev/null
        return 0
    fi
    local tmp="${1}.tmp.$$"
    cat > "${tmp}" && mv -f "${tmp}" "$1"
}
tappaas_config_append() {
    if [[ "${TAPPAAS_SIMULATE:-}" == "1" ]]; then
        echo "[simulate] write $1" >&2
        cat >/dev/null
        return 0
    fi
    cat >> "$1"
}

# ── Preflight guard (#533) ───────────────────────────────────────────
# TAPPaaS managers must run as the 'tappaas' operator, never root. Running a
# manager under sudo (EUID 0) is both unnecessary — once the config dir and git
# checkouts are tappaas-owned, tappaas can read them directly — and actively
# harmful: as root, OpenSSH resolves its identity from /root/.ssh via getpwuid()
# and never finds the operator's key (ADR-018), and any file the manager writes
# becomes root-owned, which is exactly what traps the next operator into sudo.
# Refuse root outright. The ownership drift itself is healed separately, by
# scripts/tappaas-repair-ownership.sh (run from update-tappaas ExecStartPre=+
# and, best-effort, by tappaas_preflight_guard below).

# tappaas_require_operator — abort if running as root; warn if not the operator.
tappaas_require_operator() {
    local want="${TAPPAAS_OPERATOR:-tappaas}"
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        fatal "TAPPaaS managers must run as the '${want}' operator, not root — do not use sudo."
        error "If a config or repo file is root-owned, repair it as ${want}:"
        error "  tappaas-repair-ownership.sh"
        exit 1
    fi
    local me; me="$(id -un)"
    if [[ "$me" != "$want" ]]; then
        warn "running as '${me}', but TAPPaaS expects '${want}'; ownership targets '${want}'."
    fi
}

# tappaas_preflight_guard — for top-level entrypoints: refuse root, then
# self-heal ownership drift best-effort (never blocks the actual command).
tappaas_preflight_guard() {
    tappaas_require_operator
    local repair="${TAPPAAS_BIN:-/home/tappaas/bin}/tappaas-repair-ownership.sh"
    [[ -x "$repair" ]] && "$repair" || true
}

# ── Shared helper functions ──────────────────────────────────────────

# ── site.json source-of-truth helpers (ADR-007 reader cutover) ───────
# The authoritative site config is `site.json`. The legacy `configuration.json`
# variant registry has been retired (ADR-007 Phase D); these helpers read their
# new source ONLY — there is no configuration.json fallback.

# Path to the live site.json (honours CONFIG_DIR override used in tests).
_site_json_path() { printf '%s\n' "${CONFIG_DIR}/site.json"; }

# Resolve the default environment name: the single non-mgmt environment, i.e.
# site.json .defaultEnvironment (#426 — decoupled from the site code .name; a
# pre-#426 site.json falls back to .name, which WAS the org/env name). Falls back
# to "default" when site.json is absent or unnamed.
default_environment_name() {
    local site name=""
    site="$(_site_json_path)"
    if [[ -f "$site" ]]; then
        name="$(jq -r '.defaultEnvironment // .name // empty' "$site" 2>/dev/null)" || name=""
    fi
    [[ -n "$name" ]] || name="default"
    printf '%s\n' "$name"
}

# Resolve the path to an environment config file by environment name.
# Echoes the path if the file exists; returns 1 otherwise.
#   environment_file <env-name>
environment_file() {
    local env="$1"
    local p="${CONFIG_DIR}/environments/${env}.json"
    [[ -f "$p" ]] && { printf '%s\n' "$p"; return 0; }
    return 1
}

# Resolve an environment's zone: the one Service (or, for mgmt, Management) zone
# in zones.json whose `environment` names it (#865 — the zone names the
# environment, nothing points the other way). Such a zone names its one
# environment as a string; a client or IoT zone may list several it serves, and
# never counts here. Echoes the zone; empty with return 1 when zones.json is
# absent or no single zone names it.
#   environment_zone <env-name> [zones_file]
environment_zone() {
    local env="$1"
    local zones="${2:-${CONFIG_DIR}/zones.json}"
    local found
    [[ -f "$zones" ]] || return 1
    found="$(jq -r --arg e "$env" '[to_entries[] | select((.key | startswith("_") | not)
              and (.value | type) == "object" and .value.environment == $e
              and ((.value.type // "") | IN("Service", "Management"))) | .key]
              | if length == 1 then .[0] else empty end' "$zones" 2>/dev/null)" || found=""
    [[ -n "$found" ]] || return 1
    printf '%s\n' "$found"
}

# The shared service zones serving an environment (#876): Service zones whose
# `environment` is a list naming it. Such a zone is a valid zone0 for a module
# of each environment it lists, and the own zone of none — environment_zone
# never returns it. Echoes one zone per line, sorted; nothing when there is none.
#   environment_shared_zones <env-name> [zones_file]
environment_shared_zones() {
    local env="$1"
    local zones="${2:-${CONFIG_DIR}/zones.json}"
    [[ -f "$zones" ]] || return 0
    jq -r --arg e "$env" '[to_entries[] | select((.key | startswith("_") | not)
              and (.value | type) == "object" and (.value.type // "") == "Service"
              and (.value.environment | type) == "array" and (.value.environment | index($e)) != null)
              | .key] | sort | .[]' "$zones" 2>/dev/null || true
}

# Refuse a zone0 that is a shared service zone not serving the module's
# environment (#876). The environment's own zone, a shared service zone that
# lists it, and every other zone pass here (validate_zone_active checks those).
#   validate_zone_environment <zone> <env-name> [zones_file]
validate_zone_environment() {
    local zone="$1" env="$2"
    local zones="${3:-${CONFIG_DIR}/zones.json}"
    [[ -n "$zone" && -n "$env" && -f "$zones" ]] || return 0
    local serves
    serves="$(jq -r --arg z "$zone" '.[$z] | select((.type // "") == "Service" and (.environment | type) == "array")
              | .environment | join(", ")' "$zones" 2>/dev/null)" || serves=""
    [[ -n "$serves" ]] || return 0
    if jq -e --arg z "$zone" --arg e "$env" '.[$z].environment | index($e) != null' "$zones" >/dev/null 2>&1; then
        return 0
    fi
    error "  zone '${zone}' is a shared service zone serving ${serves} — not environment '${env}'. Install into the environment's own zone, or add it: network-manager bind ${zone} --environment ${env} --add"
    return 1
}

# ── Node lookup helpers (the pvehost instances) ──────────────────────
# These functions resolve node hostnames. The nodes are their pvehost
# instances, listed by tappaas_cluster_nodes (cluster-nodes.sh, re-exported
# below) in node order; the FQDN is always <name>.mgmt.internal. Falls back to
# "tappaas1" when there are none yet (e.g. during initial bootstrap).

# The cluster's nodes (tappaas_cluster_nodes, tappaas_cluster_nodes_json) live
# in their own side-effect-free lib, so scripts that do not load these routines
# list them the same way. Re-exported here.
for _cnl in "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/cluster-nodes.sh" \
            "${TAPPAAS_BIN:-/home/tappaas/bin}/cluster-nodes.sh"; do
    [[ -r "${_cnl}" ]] || continue
    # shellcheck source=/dev/null
    . "${_cnl}"
    declare -F tappaas_cluster_nodes >/dev/null 2>&1 && break
done
unset _cnl

# Get the actual system hostname of the Nth node (0-indexed).
# Arguments: [index] (default: 0)
get_node_hostname() {
    local index="${1:-0}"
    local name=""
    [[ "$index" =~ ^[0-9]+$ ]] && name="$(tappaas_cluster_nodes "${CONFIG_DIR}" 2>/dev/null | sed -n "$((index + 1))p")"
    [[ -n "$name" ]] || name="tappaas1"
    printf '%s\n' "$name"
}

# Get the dns-hostname of the Nth node (0-indexed). dns-hostname no longer
# exists as a distinct field — it is the node name. Kept for caller
# compatibility; identical to get_node_hostname.
# Arguments: [index] (default: 0)
get_node_dns_hostname() {
    get_node_hostname "${1:-0}"
}

# Get the FQDN of the primary (first) Proxmox node.
# Returns: <name>.mgmt.internal (e.g., tappaas1.mgmt.internal)
get_primary_node_fqdn() {
    printf '%s.mgmt.internal\n' "$(get_node_hostname 0)"
}

# Get all node hostnames, one per line, in node order.
get_all_node_hostnames() {
    local out=""
    out="$(tappaas_cluster_nodes "${CONFIG_DIR}" 2>/dev/null)" || out=""
    [[ -n "$out" ]] || out="tappaas1"
    printf '%s\n' "$out"
}

# Get the FQDN of the Nth node (0-indexed).
# Arguments: [index] (default: 0)
get_node_fqdn() {
    local index="${1:-0}"
    printf '%s.mgmt.internal\n' "$(get_node_hostname "$index")"
}

# Read a site-wide scalar field from site.json. Echoes the raw value, or empty
# string when site.json is absent or lacks it. The second argument (legacy
# field name) is retained for call-site compatibility but is unused.
#   get_site_value <site-jq-path> [legacy-tappaas-field]
# Example: get_site_value '.version' 'version'
get_site_value() {
    local site_path="$1"
    local site val=""
    site="$(_site_json_path)"
    if [[ -f "$site" ]]; then
        val=$(jq -r "${site_path} // empty" "$site" 2>/dev/null) || val=""
    fi
    printf '%s' "$val"
}

# The installer/admin email (Let's Encrypt account, people bootstrap). Reads
# site.json .email.
installer_email() {
    get_site_value '.email'
}

# Echo the full repositories JSON array. Reads site.json .repositories if it is
# present and a non-empty array; otherwise echoes []. Reads only.
#   get_repositories
get_repositories() {
    local site arr=""
    site="$(_site_json_path)"
    if [[ -f "$site" ]]; then
        arr=$(jq -c '.repositories | select(type == "array" and length > 0)' "$site" 2>/dev/null) || arr=""
    fi
    [[ -n "$arr" ]] || arr="[]"
    printf '%s\n' "$arr"
}

# Echo the .path of a named repository. Reads site.json .repositories[].
# Empty if not found.
#   get_repo_path <repo-name>
get_repo_path() {
    local name="$1"
    local site val=""
    site="$(_site_json_path)"
    if [[ -f "$site" ]]; then
        val=$(jq -r --arg n "$name" '.repositories[]? | select(.name==$n) | .path' "$site" 2>/dev/null | head -1) || val=""
    fi
    printf '%s' "$val"
}

# Whether TAPPaaS may perform automated reboots (Proxmox node kernel reboots and
# the firewall/identity VM reboots). Reads site.json .automaticReboot. Defaults
# to true when unset or site.json is missing. Returns 0 (enabled) or 1
# (disabled). Shared gate for all reboot sites (#275).
automatic_reboot_enabled() {
    local site val=""
    site="$(_site_json_path)"
    # NB: do NOT use jq's `// true` here — `false // true` yields true.
    # Read the raw value; null/missing means "use the default (true)".
    if [[ -f "$site" ]]; then
        val=$(jq -r '.automaticReboot' "$site" 2>/dev/null) || val=""
    fi
    # Enabled unless explicitly set to false.
    [[ "$val" != "false" ]]
}

# How many pre-update VM snapshots update-module.sh keeps per module. Reads
# site.json .snapshotRetention. Defaults to 5 when unset, missing, or not a
# positive integer. Echoes the count. Paired with snapshot-vm.sh --cleanup to
# bound per-VM snapshot chains (#353).
snapshot_retention() {
    local site val=""
    site="$(_site_json_path)"
    if [[ -f "$site" ]]; then
        val=$(jq -r '.snapshotRetention // empty' "$site" 2>/dev/null) || val=""
    fi
    # Accept only a positive integer; otherwise fall back to the default.
    if [[ "$val" =~ ^[0-9]+$ ]] && [[ "$val" -ge 1 ]]; then
        echo "$val"
    else
        echo 5
    fi
}

# Get the first node whose hostname differs from the given primary node.
# Used to resolve a default HANode when none is explicitly set. Reads the
# cluster's nodes (tappaas_cluster_nodes).
# Arguments: [primary-node-hostname] (default: first node)
#
# On a SINGLE-NODE cluster there is no other node, so `grep -vx` matches nothing
# and exits 1; without the `|| true` that non-zero would propagate (pipefail) and
# abort any caller that does a bare `VAR="$(get_default_ha_node …)"` under set -e
# (e.g. logging/update.sh). "No failover node" is a valid result, not an error —
# return empty output with success.
get_default_ha_node() {
    local primary="${1:-$(get_node_hostname 0)}"
    get_all_node_hostnames | grep -vx "$primary" | head -1 || true
}

# ── Module helper functions ──────────────────────────────────────────

# Module-catalog location helpers (repo_catalog_file, repo_catalog_entry) live
# in their own side-effect-free lib so standalone scripts with their own
# logging can source them without inheriting ours (#459). Re-exported here so
# the ~160 scripts that already source this file keep getting them.
for _mcl in "${TAPPAAS_BIN:-/home/tappaas/bin}/module-catalog-lib.sh" \
            "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/module-catalog-lib.sh"; do
    # Stop at the first copy that provides module_scope_of (ADR-022e, #676): an
    # older copy — ~/bin while a test runs this tree — must not end the search,
    # and its double-source guard must not stop the next one loading.
    [[ -r "${_mcl}" ]] || continue
    unset _MODULE_CATALOG_LIB_LOADED
    # shellcheck source=/dev/null
    . "${_mcl}"
    declare -F module_scope_of >/dev/null 2>&1 && break
done
unset _mcl

# Get the module directory from the .moduleSource field in its deployed config JSON
# (#609: was .location, which is still read for a config migration 0006 has not
# reached yet).
# Arguments: <module-name>
# Outputs the absolute directory path on success.
#
# Exit codes (#460) — the three failures used to collapse into a single 1, so
# no caller could tell "this module has no directory" from "its directory is
# gone". 0 and 1 keep their historical meaning, so every existing
# `if ! dir=$(get_module_dir "$m")` behaves exactly as before:
#   0  found; directory path on stdout
#   1  not resolvable: no deployed config, or no .moduleSource recorded
#   2  .moduleSource IS recorded but that directory does not exist; the recorded
#      path is still echoed so the caller can name it in the error
get_module_dir() {
    local module="$1"
    local module_json="${CONFIG_DIR}/${module}.json"

    if [[ ! -f "${module_json}" ]]; then
        return 1
    fi

    local location
    location=$(jq -r '.moduleSource // (.location | select(type == "string" and contains("/"))) // empty' "${module_json}" 2>/dev/null)

    if [[ -z "${location}" ]]; then
        return 1
    fi

    # ADR-007 P8: a not-yet-migrated firewall.json still records
    # .location=.../firewall, but the source dir was renamed to .../network.
    # If the recorded dir is gone, follow the rename so service resolution
    # keeps working until the live config is migrated.
    if [[ ! -d "${location}" && "${location}" == */firewall ]]; then
        local renamed="${location%/firewall}/network"
        [[ -d "${renamed}" ]] && location="${renamed}"
    fi

    echo "${location}"
    [[ -d "${location}" ]] || return 2
    return 0
}

# ── Instance vs module (ADR-026 D6) ─────────────────────────────────
#
# config/<instance>.json names an INSTANCE. The module it is an instance of is
# named by its source directory — `.moduleSource`, or, for a config written before
# it existed, the catalogue — and the module's name is that directory's
# basename. Code that means "which module is this" asks module_of; it never
# parses the instance name, and never reads `vmname` (an instance name too).
# The instance name EQUALS the module name only by default (D6.4): three
# cluster nodes are three instances of one module.

# module_name_guess <instance> — a GUESS at the module behind an instance
# name: strip a declared environment suffix. It is right only while the name is
# the D6.4 default, <module> or <module>-<environment>; an instance named
# anything else (tappaas2) defeats it. So it is used for one thing only — the
# catalogue's key for a config that has no .moduleSource (module_source_dir).
#
# The DECLARED ENVIRONMENTS are what make this decidable: `podman-lab1` is
# `podman` in `lab1` because `lab1` is an environment, while `vllm-amd` stays
# whole because `amd` is not one. String surgery alone could not tell those
# apart — module names contain hyphens too (vllm-amd, euro-office, unifi-os).
# Longest match wins, so an estate declaring both `lab` and `lab1` resolves
# `podman-lab1` to `podman`, never to `podman-lab`.
module_name_guess() {
    local eff="$1" env best="" f
    local env_dir="${CONFIG_DIR}/environments"
    if [[ -d "${env_dir}" ]]; then
        for f in "${env_dir}"/*.json; do
            [[ -f "${f}" ]] || continue
            env="$(basename "${f}" .json)"
            [[ -n "${env}" && "${eff}" == *"-${env}" ]] || continue
            (( ${#env} > ${#best} )) && best="${env}"
        done
    fi
    [[ -n "${best}" ]] && printf '%s' "${eff%-${best}}" || printf '%s' "${eff}"
}

# module_source_dir <instance> — the source directory of the module an
# instance belongs to, or rc 1.
#
# TWO paths, because a module is located in more than one way (#460): the
# `.moduleSource` the installer recorded, and the module catalogs of the registered
# repositories. `get_module_dir` knows only the first and returns 1 when the
# field is empty — which used to mean the 3-way merge was skipped and the update
# reported success anyway, so a config written before `.moduleSource` existed
# silently never adopted ANY release change (#659). With no .moduleSource, the
# instance name is the only clue left — the module name by default (D6.4) — so
# the catalogue is asked for it, then for its guessed base.
module_source_dir() {
    local module="$1" dir="" rc=0
    dir="$(get_module_dir "${module}" 2>/dev/null)" || rc=$?
    if (( rc == 0 )) && [[ -n "${dir}" && -d "${dir}" ]]; then
        printf '%s' "${dir}"
        return 0
    fi
    local resolver="${TAPPAAS_RESOLVE_MODULE_BIN:-${TAPPAAS_BIN:-/home/tappaas/bin}/resolve-module.sh}"
    [[ -x "${resolver}" ]] || return 1
    # The deployed name first, then the base module behind it: the catalog is
    # keyed by the module's own name, so an install in a non-default environment
    # (`podman-lab1`) is only ever found under `podman`.
    local candidate
    for candidate in "${module}" "$(module_name_guess "${module}")"; do
        [[ -n "${candidate}" ]] || continue
        dir="$("${resolver}" "${candidate}" --field dir 2>/dev/null || true)"
        if [[ -n "${dir}" && -d "${dir}" ]]; then
            printf '%s' "${dir}"
            return 0
        fi
    done
    return 1
}

# module_of <instance> — the module a deployed instance belongs to (D6.3): the
# basename of its source directory, found by module_source_dir. rc 1 when
# nothing identifies it — a config whose module cannot be named is not
# updatable, and saying so beats guessing (#659).
module_of() {
    local dir
    dir="$(module_source_dir "$1")" || return 1
    [[ -n "${dir}" ]] || return 1
    basename "${dir}"
}

# A paid module (the licence manager decides whether it may install or update):
# its JSON says "licence": "tappaas", or it comes from a repository of paid
# modules — under TAPPaaSBiz/, other than the platform's own TAPPaaSBiz/TAPPaaS.
#   module_is_paid <module-json> [source-dir]
module_is_paid() {
    local json="$1" dir="${2:-}"
    [[ "$(jq -r '.licence // ""' "${json}" 2>/dev/null)" == "tappaas" ]] && return 0
    [[ -n "${dir}" ]] || return 1
    local real url path
    real="$(cd "${dir}" 2>/dev/null && pwd -P)" || return 1
    while IFS=$'\t' read -r url path; do
        [[ -n "${path}" ]] || continue
        path="$(cd "${path}" 2>/dev/null && pwd -P)" || continue
        [[ "${real}" == "${path}" || "${real}" == "${path}/"* ]] || continue
        url="${url%/}"; url="${url%.git}"
        [[ "${url}" =~ /TAPPaaSBiz/([^/]+)$ && "${BASH_REMATCH[1]}" != "TAPPaaS" ]] && return 0
    done < <(get_repositories | jq -r '.[] | [(.url // ""), (.path // "")] | @tsv' 2>/dev/null)
    return 1
}

# Ask the licence manager before a paid module installs or updates. rc 0: go on
# (not paid, or licensed); rc 1: refused, the reason said. An install with no
# licence manager is refused; an update without one goes on (nothing to ask).
#   licence_gate <module-json> <module> <install|update> [source-dir]
licence_gate() {
    local json="$1" module="$2" what="$3" dir="${4:-}"
    module_is_paid "${json}" "${dir}" || return 0
    local lm="${TAPPAAS_LICENCE_CMD:-$(command -v licence-manager 2>/dev/null || true)}"
    if [[ -z "${lm}" ]]; then
        [[ "${what}" == "update" ]] && return 0
        error "${module} is a paid module and this mothership has no licence manager: update TAPPaaS first"
        return 1
    fi
    local out rc=0
    out="$("${lm}" check "${module}" --for "${what}" 2>&1)" || rc=$?
    if (( rc == 0 )); then
        debug "  licence: ${out}"
        return 0
    fi
    error "${out#\[refused\] }"
    case "${module}" in
        env-control|foundation-manager) error "  Stack managers come with the platform subscription: see licence-manager show" ;;
        *) error "  See licence-manager show; a subscription is ordered from TAPPaaS" ;;
    esac
    return 1
}

# Where a module escrows the secrets it generates for an instance, on the
# mothership (#902): /home/tappaas/secrets/<module>/<instance>.env, and, for a
# secret that is not KEY=value (a token, a key), files in
# /home/tappaas/secrets/<module>/<instance>/. In the mothership's file backup;
# kept by `module delete --archive`, removed by `--remove`. Modules older than
# the rule keep their flat /home/tappaas/secrets/<name>.env.
MODULE_SECRETS_ROOT="${MODULE_SECRETS_ROOT:-/home/tappaas/secrets}"

# module_secrets_file <module> <instance> — print the instance's .env path,
# creating its directory (0700) and the file (0600) when absent.
module_secrets_file() {
    local module="$1" instance="$2" dir file
    instance_name_ok "${instance}" || { error "module_secrets_file: bad instance '${instance}'"; return 1; }
    [[ "${module}" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { error "module_secrets_file: bad module '${module}'"; return 1; }
    dir="${MODULE_SECRETS_ROOT}/${module}"
    file="${dir}/${instance}.env"
    install -d -m 0700 "${dir}" || return 1
    [[ -e "${file}" ]] || install -m 0600 /dev/null "${file}" || return 1
    printf '%s\n' "${file}"
}

# module_secrets_dir <module> <instance> — the same for secrets kept as files:
# print /home/tappaas/secrets/<module>/<instance>/, created 0700 when absent.
module_secrets_dir() {
    local module="$1" instance="$2" dir
    instance_name_ok "${instance}" || { error "module_secrets_dir: bad instance '${instance}'"; return 1; }
    [[ "${module}" =~ ^[a-z0-9][a-z0-9-]*$ ]] || { error "module_secrets_dir: bad module '${module}'"; return 1; }
    dir="${MODULE_SECRETS_ROOT}/${module}/${instance}"
    install -d -m 0700 "${MODULE_SECRETS_ROOT}/${module}" "${dir}" || return 1
    printf '%s\n' "${dir}"
}

# module_secrets_remove <module> <instance> — drop the instance's escrow
# (module delete --remove), and the module's directory once it is empty.
module_secrets_remove() {
    local module="$1" instance="$2" dir
    instance_name_ok "${instance}" || return 1
    [[ "${module}" =~ ^[a-z0-9][a-z0-9-]*$ ]] || return 1
    dir="${MODULE_SECRETS_ROOT}/${module}"
    [[ -d "${dir}" ]] || return 0
    rm -f "${dir}/${instance}.env"
    rm -rf "${dir:?}/${instance}"
    rmdir "${dir}" 2>/dev/null || true
}

# instance_name_ok <name> — may config/<name>.json hold a module instance (D6.4)?
# It must be a DNS label (the name ends up in a hostname), and not one of the
# names config/ already uses for things that are not instances — the same set
# module discovery excludes (lib/ts/src/module-discovery.ts).
instance_name_ok() {
    local n="$1"
    [[ "${n}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || return 1
    case "${n}" in
        site|zones|module-fields|cert-refids|last-update-result) return 1 ;;
        switch-configuration-actual|switch-configuration-desired) return 1 ;;
        pull-*|remote-*|receive-*) return 1 ;;
    esac
    return 0
}

# Make all .sh scripts in a module directory executable.
# Handles: root-level scripts (install.sh, update.sh, pre-update.sh, etc.)
# and service scripts (services/*/install-service.sh, update-service.sh, etc.).
# Is <file> meant to be executable? The tracked git mode is authoritative
# (#565): a file committed 100755 is executable; 100644 is a sourced library
# that must NOT be widened — widening it shows as spurious `git` mode drift on
# the control-plane checkout. Falls back to shebang-presence when the file is
# not under git (a module installed from a non-repo .moduleSource).
tappaas_should_be_executable() {
    local file="$1" mode
    # -C the file's dir + match its BASENAME, so both absolute and relative
    # <file> arguments resolve (a full path as a pathspec under -C would not).
    if mode="$(git -C "$(dirname "${file}")" ls-files -s --error-unmatch -- "$(basename "${file}")" 2>/dev/null)"; then
        [[ "${mode%% *}" == "100755" ]]
        return
    fi
    [[ "$(head -c2 "${file}" 2>/dev/null)" == "#!" ]]
}

ensure_scripts_executable() {
    local dir="$1"

    [[ -d "${dir}" ]] || return 0

    # chmod +x only when needed, and NEVER abort the caller (#524): a file that
    # already carries the executable bit is skipped (the common case — most .sh
    # arrive from git already 0755), and a chmod that genuinely cannot succeed
    # (e.g. a root-owned file left behind by an earlier sudo run) warns instead
    # of killing an unrelated lifecycle op under `set -euo pipefail`. The #533
    # guard + repair keep such root-owned files from arising in the first place;
    # this is the belt-and-suspenders so a stray one degrades to a warning.
    local script
    for script in "${dir}"/*.sh "${dir}"/services/*/*.sh; do
        [[ -f "${script}" ]] || continue          # unmatched glob or non-file
        [[ -x "${script}" ]] && continue          # already executable — nothing to do
        tappaas_should_be_executable "${script}" || continue  # #565: never widen a tracked-644 sourced lib
        chmod +x "${script}" 2>/dev/null \
            || warn "ensure_scripts_executable: cannot chmod +x '${script}' (not owner?) — skipping"
    done
}

# Check whether a dependency service is available from an installed provider.
# Validates: provider installed, service declared in provides, service directory
# exists, and the required script is present and executable.
#
# Arguments:
#   $1  Dependency reference in "module:service" format (e.g. "cluster:vm")
#   $2  (optional) Script name to check for (default: "install-service.sh")
#
# Returns 0 if the service is available, 1 otherwise.
# Path to the runtime cert-refid state file (ADR-007c). Maps environment-name ->
# OPNsense Trust refid for the env's wildcard cert. Reconciler/acme-setup writes
# it; readers consume it. NOT authored config.
cert_refids_path() { printf '%s\n' "${CONFIG_DIR}/cert-refids.json"; }

# Look up the TLS cert refid for an environment from the runtime
# cert-refids.json (keyed by env name). Echoes the refid or empty string.
#   cert_refid_for_env <env-name>
cert_refid_for_env() {
    local env="$1"
    local crf refid=""
    crf="$(cert_refids_path)"
    if [[ -f "$crf" ]]; then
        refid=$(jq -r --arg e "$env" '.[$e] // empty' "$crf" 2>/dev/null) || refid=""
    fi
    printf '%s' "$refid"
}

# Read an environment's configuration. The single argument is the environment
# name; "" means the default environment (the single non-mgmt environment =
# site.json .name). The "variant" naming is retained for call-site
# compatibility — it is just the environment name. Echoes a normalized JSON
# object with the SAME shape readers expect:
#   {domain, tlsCertRefid, dnsMode, zone, description}
# sourced from config/environments/<env>.json:
#   domain      <- .domains.primary
#   dnsMode     <- .domains.dnsMode (default "wildcard")
#   zone        <- the zone naming the environment (environment_zone)
#   description <- .displayName
#   tlsCertRefid<- runtime cert-refids.json (cert_refid_for_env)
# Returns 1 if the environment file does not exist.
#   get_variant_config <env-name>   (use "" for the default environment)
get_variant_config() {
    local variant="$1"
    local env env_file refid zone

    # Resolve the environment name: explicit name, else the default env.
    if [[ -n "$variant" ]]; then
        env="$variant"
    else
        env="$(default_environment_name)"
    fi

    # Source: environment file + runtime cert-refids.json.
    if env_file="$(environment_file "$env")"; then
        refid="$(cert_refid_for_env "$env")"
        zone="$(environment_zone "$env")" || zone=""
        # dnsMode defaults to per-service, matching environment-fields.json
        # ("default": "per-service"), environment-manager's config.ts and
        # INSTALL-ENVIRONMENT.md. The shell readers defaulted to "wildcard",
        # so an environment that simply omitted dnsMode — every one authored so
        # far — silently took the wildcard path: acme-setup wants a DNS-01
        # capable provider to issue *.<domain>, and where the registrar cannot
        # do that, no cert and no split-horizon DNS are ever registered. The
        # services then look configured while resolving nowhere.
        jq -c --arg refid "$refid" --arg zone "$zone" '
            { domain:       (.domains.primary // ""),
              tlsCertRefid: $refid,
              dnsMode:      (.domains.dnsMode // "per-service"),
              zone:         (if $zone == "" then null else $zone end),
              description:  (.displayName // "") }' "$env_file"
        return 0
    fi

    error "Environment '${env}' not found (no config/environments/${env}.json)"
    return 1
}

# module_public_domain <vmname> <environment> <module-json>
# The public name network:proxy publishes a module at — the ONE derivation of
# it (#715). There were six, and they disagreed:
#
#   network:proxy (the one that actually publishes) fell back to the retired
#     configuration.json when the environment had no domain; identity's
#     predicate did not, so on a site that still has one it called mgmt
#     modules unpublished while Caddy was serving them;
#   identity read only a top-level proxyDomain and missed the Pattern-A form,
#     deriving nextcloud.<domain> for a module published at cloud.<domain>;
#   the nix side saw only an explicit value, so a module published under its
#     derived name looked unpublished to its own configuration — an empty
#     trusted_domains (HTTP 400), and an SSO provider that never switched on.
#
# The rules are the proxy's, because the proxy's are what Caddy reflects
# (verified against both sites' Caddyfiles, 2026-09-23):
#   1. The base domain is the module's environment's domain — else, as a
#      legacy fallback, configuration.json's .tappaas.domain.
#   2. No base domain → nothing is published (the proxy skips such a module),
#      even if a proxyDomain is written down.
#   3. An explicit proxyDomain wins — nested under config."network:proxy" or at
#      the top level.
#   4. Otherwise <vmname>.<base domain>.
# Prints the domain, or nothing. Never fails: callers assign this in a command
# substitution under `set -e`.
module_public_domain() {
    local vmname="$1" environment="$2" json="${3:-}" base="" explicit="" legacy
    [[ -n "${json}" ]] || json='{}'
    legacy="${CONFIG_DIR:-/home/tappaas/config}/configuration.json"
    base="$(get_variant_config "${environment}" 2>/dev/null | jq -r '.domain // empty' 2>/dev/null)" || base=""
    if [[ -z "${base}" && -f "${legacy}" ]]; then
        base="$(jq -r '.tappaas.domain // empty' "${legacy}" 2>/dev/null)" || base=""
    fi
    if [[ -z "${base}" ]]; then
        return 0
    fi
    explicit="$(jq -r '.config["network:proxy"].proxyDomain // .proxyDomain // empty' <<<"${json}" 2>/dev/null)" || explicit=""
    local name=""
    name="$(jq -r '.config["network:proxy"].proxyName // .proxyName // empty' <<<"${json}" 2>/dev/null)" || name=""
    if [[ -n "${explicit}" ]]; then
        printf '%s' "${explicit}"
    elif [[ -n "${name}" ]]; then
        # proxyName: the route is <proxyName>.<environment domain>. A foundation
        # module installed per Environment (env-control's console, ADR-054 D7)
        # shares the site's domain in the default Environment, where the plain
        # name is the site's own route: there it is <proxyName>-<environment>.
        local def=""
        def="$(jq -r '.defaultEnvironment // .name // empty' "${CONFIG_DIR:-/home/tappaas/config}/site.json" 2>/dev/null)" || def=""
        if [[ -n "${def}" && "${environment}" == "${def}" ]] \
           && jq -e '(.stack // "") == "foundation" and (.scope // "") == "environment"' <<<"${json}" >/dev/null 2>&1; then
            name="${name}-${environment}"
        fi
        printf '%s' "${name}.${base}"
    elif [[ -n "${vmname}" ]]; then
        printf '%s' "${vmname}.${base}"
    fi
    return 0
}

# domain_is_public <fqdn> — true unless the name is in a private-use domain
# (home.arpa, internal, local, lan, test, localhost), which no public DNS serves:
# a site installed without a domain of its own has nothing to publish.
domain_is_public() {
    local d="${1,,}"
    d="${d%.}"
    [[ -n "${d}" ]] || return 1
    case "${d}" in
        *.home.arpa|home.arpa|*.internal|*.local|*.lan|*.test|*.localhost) return 1 ;;
    esac
    return 0
}

# with_public_domain <vmname> <flat-json-file>
# Writes the module's public name into its companion JSON as .proxyDomain, and
# whether it is actually served as .proxyPublished (#715). The nix side reads that file and nothing
# else, so before this a module published under its DERIVED name looked
# unpublished to its own configuration — nextcloud.nix built trusted_domains
# without it (HTTP 400 on the public route), logging.nix never switched its SSO
# provider on. Rewritten on every deploy and never stored in config/, so a site
# whose domain changes cannot be left holding the old name. Silent no-op for a
# module that does not depend on network:proxy, or that nothing publishes.
with_public_domain() {
    local vmname="$1" file="$2" env="" domain="" tmp=""
    [[ -f "${file}" ]] || return 0
    jq -e '((.dependsOn // []) | index("network:proxy")) != null' "${file}" >/dev/null 2>&1 || return 0
    env="$(jq -r '.environment // empty' "${file}" 2>/dev/null)" || env=""
    domain="$(module_public_domain "${vmname}" "${env}" "$(cat "${file}")")"
    [[ -n "${domain}" ]] || return 0
    # …and whether network:proxy actually SERVES it (ADR-021 R3): a name with
    # no public A record has no certificate and nothing behind it. The NAME is
    # right either way (Caddy even holds a route for it); what a guest may do
    # with it differs. Grafana built for a published name turns on SSO, a
    # secure cookie and an https root URL — for logging.hrossen.dk, which does
    # not resolve, that left no way to log in at all (#715, 2026-09-23). The
    # verdict is the resolver's, the one ADR-021 D5 allows:
    #   0 published · 1 resolves publicly, site has no dmz zone (still public)
    #   3 no public record → false · anything else (no resolver) → not written,
    #   and the guest keeps its pre-#715 reading: an explicit name is published.
    # A lookup that fails transiently reads as unpublished — the direction
    # ADR-021 calls safe; the next deploy corrects it.
    # No record yet is not always unpublished: templates:nixos builds the guest
    # BEFORE network:proxy writes the name's public record, so a renamed module
    # was built for its internal name and needed a second rebuild (hrossen,
    # 30 Nov 2026). A record network:proxy will write this run counts.
    local pub_rc=0 published=""
    if command -v network-manager >/dev/null 2>&1; then
        network-manager split-horizon-target "${domain}" >/dev/null 2>&1 || pub_rc=$?
        case "${pub_rc}" in
            0|1) published=true ;;
            3)   published=false
                 public_record_coming "${vmname}" "${domain}" "${env}" "${file}" && published=true ;;
        esac
    fi
    tmp="$(mktemp)" || return 0
    if jq --arg d "${domain}" --arg p "${published}" \
          '.proxyDomain = $d | if $p == "" then del(.proxyPublished) else .proxyPublished = ($p == "true") end' \
          "${file}" > "${tmp}" 2>/dev/null; then
        mv "${tmp}" "${file}"
    else
        rm -f "${tmp}"
    fi
    return 0
}

# public_record_coming <owner> <fqdn> <environment> <flat-json-file>
# True when network:proxy will write <fqdn>'s public A record in this run: the
# module's dnsMode is per-service (proxyTls may override it, as in the proxy's
# update-service.sh) and the DNS provider for the name has a record driver, so
# `ca-manager record converge` would create it (or holds it already). Read only
# (--check); false on any doubt, which is the unpublished reading.
public_record_coming() {
    local owner="$1" fqdn="${2,,}" env="$3" file="$4" mode out
    command -v ca-manager >/dev/null 2>&1 || return 1
    mode="$(get_variant_config "${env}" 2>/dev/null | jq -r '.dnsMode // "per-service"' 2>/dev/null)" || mode=""
    case "$(jq -r '.proxyTls // ""' "${file}" 2>/dev/null)" in
        dns01) mode="wildcard" ;; http01) mode="per-service" ;;
    esac
    [[ "${mode:-per-service}" == "per-service" ]] || return 1
    ca-manager record converge --help >/dev/null 2>&1 || return 1
    out="$(ca-manager record converge --check --owner "${owner}" "${fqdn}" 2>&1)" || return 1
    sed 's/\x1b\[[0-9;]*m//g' <<<"${out}" \
        | grep -qE "^[[:space:]]*would (create|update|ok) ${fqdn//./\\.} A "
}

# with_proxy_source_v6 <vmname> <file> — add `proxySourceV6` to a module's
# companion JSON: the firewall's IPv6 address in the module's zone, which is
# where Caddy's requests come from when it reaches the module over IPv6
# (ADR-030 D9). A module that trusts its reverse proxy by address (Nextcloud's
# trusted_proxies, Immich's IMMICH_TRUSTED_PROXIES) trusts this one beside the
# IPv4 rule. Read from the firewall at every deploy, so a changed prefix is
# picked up by the next update. Absent when the zone has no IPv6 (or the
# firewall cannot be asked): the module then trusts IPv4 only, as before.
with_proxy_source_v6() {
    local vmname="$1" file="$2" zone="" addr="" rc=0 tmp=""
    [[ -f "${file}" ]] || return 0
    jq -e '((.dependsOn // []) | index("network:proxy")) != null' "${file}" >/dev/null 2>&1 || return 0
    zone="$(jq -r '.zone0 // empty' "${file}" 2>/dev/null)" || zone=""
    [[ -n "${zone}" ]] && command -v ipv6-manager >/dev/null 2>&1 || return 0
    addr="$(ipv6-manager --no-ssl-verify gateway "${zone}" 2>/dev/null)" || rc=$?
    tmp="$(mktemp)" || return 0
    if [[ ${rc} -eq 0 && -n "${addr}" ]]; then
        jq --arg a "${addr}" '.proxySourceV6 = $a' "${file}" > "${tmp}" 2>/dev/null
    else
        [[ ${rc} -eq 3 ]] || debug "  proxySourceV6 for ${vmname}: the firewall gave no answer (rc ${rc})"
        jq 'del(.proxySourceV6)' "${file}" > "${tmp}" 2>/dev/null
    fi && mv "${tmp}" "${file}" || rm -f "${tmp}"
    return 0
}

# Resolve the PUBLIC A record for a name, deliberately bypassing the local
# resolver.
#
# ACME HTTP-01 validation is performed by the CA from the internet, so the
# record that decides whether a certificate can issue is the public one. A bare
# `dig` asks 10.0.0.1 (Unbound), which under dnsMode=per-service holds the
# split-horizon override that network:proxy registers for this very name
# earlier in the same run — so a local lookup answers with the record we just
# created ourselves and can never fail. That silently suppressed the "no A
# record" warning for every domain that has no public DNS at all.
#
# Ask the zone's authoritative nameservers first: no third-party dependency,
# and immune to the negative caching a public resolver applies after an
# NXDOMAIN — a record created minutes after an earlier lookup otherwise reads
# as absent for the zone's SOA minimum. The zone is found by walking up the
# name's labels to the first one with NS records (biz.tappaas.example.org asks
# tappaas.example.org, then example.org): the parent label is not a zone in
# general. When an authoritative server answers, its answer is the verdict.
# Public resolvers are asked only when no authoritative server could be
# reached, and an answer counts only with status NOERROR or NXDOMAIN — a
# SERVFAIL or REFUSED is "could not check", never "no record".
#
# Echoes the answer when found. Exit: 0 = resolved, 1 = definitively absent,
# 2 = could not check (no dig, or no resolver reachable) — callers must not
# report 2 as a missing record.
public_a_record() {
    local fqdn="${1%.}"
    local ns answer rc
    local -a auth=()

    command -v dig >/dev/null 2>&1 || return 2
    mapfile -t auth < <(_dns_auth_servers "${fqdn}")

    for ns in "${auth[@]}"; do
        rc=0; answer="$(_dns_a_answer "${fqdn}" "${ns}")" || rc=$?
        [[ ${rc} -eq 0 ]] || continue
        if [[ -n "${answer}" ]]; then printf '%s\n' "${answer}"; return 0; fi
        return 1
    done

    local reached=0
    for ns in 1.1.1.1 8.8.8.8; do
        rc=0; answer="$(_dns_a_answer "${fqdn}" "${ns}")" || rc=$?
        [[ ${rc} -eq 0 ]] || continue
        reached=1
        if [[ -n "${answer}" ]]; then printf '%s\n' "${answer}"; return 0; fi
    done
    [[ ${reached} -eq 1 ]] && return 1
    return 2
}

# public_a_record_everywhere <fqdn> — like public_a_record, but every
# authoritative server that answers must hold the record. A provider that
# publishes its zone to its servers one after another (Simply.com) has a new
# record on one server while another still answers NXDOMAIN, and the next
# reader may ask that one: wait with this, not with public_a_record, before
# anything else reads the new record. Servers that cannot be reached are left
# out; with none reachable it is public_a_record's verdict. Same exit codes.
public_a_record_everywhere() {
    local fqdn="${1%.}"
    local ns answer rc first="" reached=0
    local -a auth=()

    command -v dig >/dev/null 2>&1 || return 2
    mapfile -t auth < <(_dns_auth_servers "${fqdn}")
    for ns in "${auth[@]}"; do
        rc=0; answer="$(_dns_a_answer "${fqdn}" "${ns}")" || rc=$?
        [[ ${rc} -eq 0 ]] || continue
        reached=1
        [[ -n "${answer}" ]] || return 1
        [[ -n "${first}" ]] || first="${answer}"
    done
    [[ ${reached} -eq 1 ]] || { public_a_record "${fqdn}"; return; }
    printf '%s\n' "${first}"
}

# _dns_auth_servers <fqdn> — the authoritative nameservers of the name's zone,
# one per line: the first of its labels, walking up, that has NS records.
_dns_auth_servers() {
    local zone="${1%.}" ns found=0
    while [[ "${zone}" == *.* && ${found} -eq 0 ]]; do
        while read -r ns; do
            [[ -n "${ns}" ]] && { printf '%s\n' "${ns%.}"; found=1; }
        done < <(dig +time=3 +tries=1 +noall +answer NS "${zone}" 2>/dev/null \
                 | awk '$4 == "NS" { print $5 }')
        zone="${zone#*.}"
    done
}

# _dns_a_answer <fqdn> <server> — the A query's answer section (one value per
# line: addresses, or a CNAME target) when the server answered with NOERROR or
# NXDOMAIN; exit 2 when it could not be reached or answered with anything else.
_dns_a_answer() {
    local out status
    out="$(dig +time=3 +tries=1 +noall +comments +answer A "$1" "@$2" 2>/dev/null)" || return 2
    status="$(sed -n 's/.*status: \([A-Z]*\).*/\1/p' <<<"${out}" | head -n 1)"
    case "${status}" in NOERROR|NXDOMAIN) ;; *) return 2 ;; esac
    awk '$0 !~ /^;/ && NF >= 5 { print $5 }' <<<"${out}"
}

# Push the deployed zones.json to every Proxmox node's /root/tappaas/zones.json so
# node-side tooling (Create-TAPPaaS-VM.sh) can resolve a newly-added zone's VLAN
# tag. Without this, installing a module into a freshly-created zone fails with
# `get_vlan_value "<zone>"` on the node. Returns non-zero if nothing was pushed.
distribute_zones_to_nodes() {
    local zones="${CONFIG_DIR}/zones.json"
    [[ -f "${zones}" ]] || { warn "distribute_zones_to_nodes: missing zones.json"; return 1; }
    local node pushed=0
    while IFS= read -r node; do
        [[ -z "${node}" ]] && continue
        if scp -q -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 \
                "${zones}" "root@${node}.mgmt.internal:/root/tappaas/zones.json" >/dev/null 2>&1; then
            pushed=$((pushed + 1))
        fi
    done < <(get_all_node_hostnames 2>/dev/null)
    info "  Distributed zones.json to ${pushed} Proxmox node(s)"
    [[ "${pushed}" -gt 0 ]]
}

# Derive a zone's OPNsense gateway IP — the first host of its subnet, <net>.1 —
# from a zones file (e.g. "10.3.10.0/24" → "10.3.10.1"). This is the split-horizon
# DNS target for that zone's clients (ADR-005 §6, amended 2026-06-17): the firewall
# interface IP ON THE CLIENT'S OWN SUBNET is self-traffic and crosses no inter-zone
# rule, unlike the DMZ gateway which home/work cannot reach (#504).
#   zone_gateway_ip <zone> [zones_file]   (zones_file defaults to CONFIG_DIR/zones.json)
zone_gateway_ip() {
    local zone="$1"
    local zones="${2:-${CONFIG_DIR}/zones.json}"
    [[ -n "${zone}" ]] || { error "zone_gateway_ip: no zone given"; return 1; }
    [[ -f "${zones}" ]] || { error "zones file not found at ${zones}"; return 1; }
    local gw
    gw="$(jq -r --arg z "${zone}" '(.[$z].ip // "") | if . == "" then "" else (split("/")[0] | split(".") | .[0:3] | join(".") + ".1") end' "${zones}")"
    [[ -n "${gw}" ]] || { error "could not derive gateway IP for zone '${zone}' from ${zones}"; return 1; }
    printf '%s\n' "${gw}"
}

# The DMZ zone's gateway. Thin wrapper over zone_gateway_ip; never hardcode the IP.
dmz_gateway_ip() {
    zone_gateway_ip dmz
}

# Inside DNS is a plain list: each published name has its own Unbound host
# override, and every other name and record type is answered by public DNS.
# An override is bare local-data for its own name, so it hides nothing else.

# Remove a per-name Unbound host override, if there is one. Never a '*' row;
# a harmless no-op when the record is absent.
#   unbound_prune_host_override <host> <zone>
unbound_prune_host_override() {
    local host="$1" zone="$2"
    [[ -z "${host}" || "${host}" == "*" ]] && return 0
    if unbound-manager --no-ssl-verify list 2>/dev/null \
         | awk -v h="${host}" -v z="${zone}" '$1==h && $2==z {f=1} END{exit !f}'; then
        debug "  Removing Unbound override ${host}.${zone}..."
        unbound-manager --no-ssl-verify delete "${host}" "${zone}" >/dev/null 2>&1 \
            || warn "  Could not remove Unbound override ${host}.${zone} (may not exist)"
    fi
}

# Is <host>.<zone> below an existing '*' Unbound override (a site from before
# per-name DNS)? Checks every ancestor, not only <zone>. Prints the covering
# wildcard's domain (the deepest one) and returns 0 if so.
#   unbound_wildcard_covers <host> <zone>
unbound_wildcard_covers() {
    unbound-manager --no-ssl-verify list 2>/dev/null \
        | awk -v n="$1.$2" '
            BEGIN { n = tolower(n) }
            $1 == "*" {
                w = tolower($2)
                if (length(n) > length(w) + 1 && substr(n, length(n) - length(w)) == "." w \
                    && length(w) > length(best)) best = w
            }
            END { if (best == "") exit 1; print best }'
}

# Replace the '*' override of <domain> with one record per name the reverse
# proxy serves below it, plus the extra names given. One reload: the names never
# stop resolving. Idempotent: no '*' left is success.
#   unbound_retire_wildcard <domain> [<fqdn>...]
unbound_retire_wildcard() {
    local domain="$1" out rc=0 n
    shift
    local -a extra=()
    for n in "$@"; do extra+=(--name "${n}"); done
    out="$(unbound-manager --no-ssl-verify retire-wildcard "${domain}" --from-caddy \
        "${extra[@]+"${extra[@]}"}" 2>&1)" || rc=$?
    if [[ ${rc} -eq 0 ]]; then
        if grep -q '^Retired ' <<<"${out}"; then
            info "  inside DNS for ${domain}: the wildcard record became one record per published name"
            while IFS= read -r n; do debug "    ${n}"; done <<<"${out}"
        fi
        return 0
    fi
    printf '%s\n' "${out}" >&2
    warn "  Could not replace the wildcard record *.${domain} with per-name records:"
    warn "    unbound-manager --no-ssl-verify retire-wildcard '${domain}' --from-caddy"
    return 1
}

# Make room for <host>.<zone>'s own record: retire every '*' it lies below,
# deepest first, and <host>.<zone> with it. Returns 1 when one stays.
#   unbound_clear_wildcards <host> <zone>
unbound_clear_wildcards() {
    local wc _
    for _ in 1 2 3 4 5; do
        wc="$(unbound_wildcard_covers "$1" "$2")" || return 0
        unbound_retire_wildcard "${wc}" "$1.$2" || return 1
    done
    return 1
}

# Point <fqdn> at <ip> inside the site, as its own Unbound host override.
# unbound-manager's narration is detail on success; on failure it is printed.
#   unbound_set_inside_name <fqdn> <ip> <description>
unbound_set_inside_name() {
    local fqdn="$1" ip="$2" desc="$3" out rc=0
    unbound_clear_wildcards "${fqdn%%.*}" "${fqdn#*.}" || return 1
    out="$(unbound-manager --no-ssl-verify add "${fqdn%%.*}" "${fqdn#*.}" "${ip}" \
        --description "${desc}" 2>&1)" || rc=$?
    if [[ ${rc} -eq 0 ]]; then
        [[ -n "${out}" ]] && while IFS= read -r _l; do debug "    ${_l}"; done <<< "${out}"
    else
        printf '%s\n' "${out}" >&2
    fi
    return ${rc}
}

# Remove <host>.<zone>'s Unbound override if its description is <description>
# (or starts with it, when prefix=1): only the owner's record goes.
# `unbound-manager list` columns: HOST DOMAIN TYPE VALUE DESCRIPTION — the
# description may contain spaces.
#   unbound_prune_owned <host> <zone> <description> [prefix:0|1]
unbound_prune_owned() {
    local host="$1" zone="$2" desc="$3" prefix="${4:-0}"
    [[ -z "${host}" || "${host}" == "*" || -z "${desc}" ]] && return 0
    if unbound-manager --no-ssl-verify list 2>/dev/null | awk -v h="${host}" -v z="${zone}" \
        -v d="${desc}" -v p="${prefix}" '
            $1 == h && $2 == z {
                s = $0
                for (i = 0; i < 4; i++) sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+/, "", s)
                sub(/[[:space:]]+$/, "", s)
                if (s == d || (p == 1 && index(s, d) == 1)) f = 1
            }
            END { exit !f }'; then
        debug "  Removing Unbound override ${host}.${zone}..."
        unbound-manager --no-ssl-verify delete "${host}" "${zone}" >/dev/null 2>&1 \
            || warn "  Could not remove Unbound override ${host}.${zone}"
    fi
}

# Resolve a dependency's provider module name, honoring same-environment
# preference (#292, ADR-005 §4; environment-driven since #438). Given a bare
# provider name and the CONSUMING module's environment, prefer an installed
# same-environment provider `<provider>-<environment>.json` and otherwise fall
# back to the shared `<provider>.json`. Always echoes a name: the
# same-environment name when its config exists, else the base name (the caller
# validates that the resolved config actually exists).
#
# The fallback is load-bearing, not lenient: environment-agnostic foundation
# providers (cluster, network, identity, ...) are deployed once, unsuffixed, and
# every environment's consumers must reach that single instance. It is also what
# makes mgmt and the DEFAULT environment work — their configs are unsuffixed by
# design (see install-module.sh "effective module name"), so `<provider>-mgmt`
# never exists and resolution correctly lands on the base name.
#
# #438: callers MUST forward the consuming module's environment. Passing "" (as
# install-module.sh did until #438) silently resolves every consumer to the
# shared provider, and hard-fails where only an environment-specific provider is
# deployed.
#   resolve_provider_module <provider> [environment]
# ADR-007 P8: the "firewall" module was renamed to "network". A dependency may
# name either prefix, and a system may be deployed under either config name
# (network.json on a fresh/migrated system; firewall.json on a not-yet-migrated
# one). Echo the legacy<->new counterpart for a provider, or empty.
_legacy_module_alias() {
    case "$1" in
        network)  echo "firewall" ;;
        firewall) echo "network" ;;
        *)        echo "" ;;
    esac
}

resolve_provider_module() {
    local provider="$1" environment="${2:-}"
    if [[ -n "${environment}" && -f "${CONFIG_DIR}/${provider}-${environment}.json" ]]; then
        echo "${provider}-${environment}"
        return
    fi
    # Prefer the named provider's own config; else fall back to its firewall<->
    # network legacy counterpart if THAT is the one actually deployed.
    if [[ -f "${CONFIG_DIR}/${provider}.json" ]]; then
        echo "${provider}"
        return
    fi
    local alias
    alias="$(_legacy_module_alias "${provider}")"
    if [[ -n "${alias}" && -f "${CONFIG_DIR}/${alias}.json" ]]; then
        echo "${alias}"
        return
    fi
    # A module whose instances are named after something else (pvehost:
    # tappaas1..3, ADR-026 D6) has no config of its own name. Its services are
    # the module's, not an instance's, so any instance reaches them; which node a
    # consumer means is in the consumer's own config (ADR-029 D2), never in the
    # coordinate.
    local instance
    instance="$(_provider_instance_of "${provider}")"
    if [[ -n "${instance}" ]]; then
        echo "${instance}"
        return
    fi
    echo "${provider}"
}

# _provider_instance_of <module> — the first deployed instance (by name) whose
# .moduleSource (or legacy .location) is the module's directory and whose name is
# NOT <module>-<something>; empty if none. That exclusion keeps an environment's
# own copy (coturn-demo) from answering for the shared name — the silent
# cross-environment resolution #438 removed. A grep, not a jq over config/: one
# half-written file must not hide the rest. Only reached when no config carries
# the module's own name.
_provider_instance_of() {
    local f
    f="$(grep -lE "\"(moduleSource|location)\"[[:space:]]*:[[:space:]]*\"[^\"]*/$1/?\"" \
        "${CONFIG_DIR}"/*.json 2>/dev/null | grep -v "/$1-[^/]*\.json\$" | LC_ALL=C sort | head -1)"
    [[ -z "${f}" ]] || basename "${f}" .json
}

check_service_available() {
    local dep="$1"
    local required_script="${2:-install-service.sh}"
    # The CONSUMING module's environment: a same-environment provider config is
    # preferred over the shared one (#292). Empty → base only.
    local environment="${3:-}"
    local service_name="${dep##*:}"
    local provider_module
    provider_module="$(resolve_provider_module "${dep%%:*}" "${environment}")"
    local provider_json="${CONFIG_DIR}/${provider_module}.json"

    # Check the provider module is installed (JSON in config dir)
    if [[ ! -f "${provider_json}" ]]; then
        error "Dependency '${dep}': provider module '${provider_module}' is not installed"
        error "  Expected config: ${provider_json}"
        # #438: name BOTH candidates so the operator can tell "nothing is
        # deployed" apart from "the environment was not forwarded" — the latter
        # used to surface as this same message pointing at the shared name.
        if [[ -n "${environment}" ]]; then
            error "  Looked for (environment '${environment}'): ${CONFIG_DIR}/${dep%%:*}-${environment}.json, then ${CONFIG_DIR}/${dep%%:*}.json"
        fi
        return 1
    fi

    # Check the provider declares this service in its provides array
    if ! jq -e --arg svc "${service_name}" '.provides // [] | index($svc) != null' "${provider_json}" >/dev/null 2>&1; then
        error "Dependency '${dep}': module '${provider_module}' does not provide service '${service_name}'"
        return 1
    fi

    # Check the provider has the service directory and scripts
    local provider_dir
    if ! provider_dir=$(get_module_dir "${provider_module}"); then
        error "Dependency '${dep}': cannot find location for '${provider_module}' (missing .moduleSource in config)"
        return 1
    fi

    local svc_dir="${provider_dir}/services/${service_name}"
    if [[ ! -d "${svc_dir}" ]]; then
        error "Dependency '${dep}': service directory not found: ${svc_dir}"
        return 1
    fi

    if [[ ! -x "${svc_dir}/${required_script}" ]]; then
        error "Dependency '${dep}': missing or non-executable ${required_script} in ${svc_dir}"
        return 1
    fi

    return 0
}

# provider_module_installed — is the (environment-resolved) provider of a
# coordinate actually deployed? The soft guard for integratesWith (#501): a
# missing provider is not an error, just "nothing to wire yet".
# Arguments: <provider:service coordinate> [environment]  → 0 if installed.
provider_module_installed() {
    local dep="$1" environment="${2:-}"
    local provider_module
    provider_module="$(resolve_provider_module "${dep%%:*}" "${environment}")"
    [[ -f "${CONFIG_DIR}/${provider_module}.json" ]]
}

# ── Auto-pinhole expectations (#689) ─────────────────────────────────
#
# A provider's test-service.sh must not assert that a pinhole exists. Whether
# one is DUE depends on the consumer's zone, the provider zone's `access-to` and
# `pinhole-allowed-from`, and the service's own pinhole.json — and when a
# legitimate combination means no rule, a test that asserts one fails a consumer
# that is perfectly wired. Observed 2026-09-21: two consumers failed on rules
# absent by design.
#
# These ask rules-manager, which owns the predicate in _auto_pinhole_candidates,
# instead of restating it here. A second copy would not stay in step: #632 was a
# three-line bug in one place and a three-place bug in practice, for exactly
# that reason.

# pinhole_expectation — what the compiler would write for one consumer/service.
# Prints one line per outcome:
#   rule <canonical rule description>   a pinhole IS due; assert this exact rule
#   skip <reason>                       none is due, and why
# Arguments: <consumer-module> <provider:service>
pinhole_expectation() {
    local consumer="$1" coordinate="$2" json
    [[ -n "${consumer}" && -n "${coordinate}" ]] || {
        error "pinhole_expectation: usage: <consumer-module> <provider:service>"
        return 2
    }
    json="$(rules-manager --no-ssl-verify --output json expected-pinholes \
                "${consumer}" --for "${coordinate}" 2>/dev/null)" || {
        error "pinhole_expectation: rules-manager could not answer for '${consumer}' ${coordinate}"
        return 2
    }
    jq -r '(.rules[]? | "rule \(.)"), (.skipped[]? | "skip \(.reason)")' <<<"${json}" 2>/dev/null
}

# check_service_pinholes — assert every pinhole due for one consumer/service,
# and pass, with the reason, when none is. This is the whole of what a
# test-service.sh needs to do about firewall rules; it exists once so the next
# provider does not inherit the previous one's assumption.
#
# The rule strings come from the compiler, so a caller never rebuilds one — and
# never grep -F's a bare port either: ':80' is a prefix of ':8080', which passed
# a test for a rule that did not exist.
#
# Arguments: <consumer-module> <provider:service>
# Returns: 0 all present (or none due), 1 one or more missing, 2 could not ask.
check_service_pinholes() {
    local consumer="$1" coordinate="$2"
    local expectation live kind value missing=0 errf why

    expectation="$(pinhole_expectation "${consumer}" "${coordinate}")" || return 2

    # One firewall round-trip for every port of this service, not one per port.
    # A read that fails is reported as one, with its cause: comparing against an
    # empty answer would call every due pinhole MISSING and blame the rules.
    errf="$(mktemp "${TMPDIR:-/tmp}/pinholes.XXXXXX")"
    if ! live="$(rules-manager list-rules --no-ssl-verify 2>"${errf}")"; then
        why="$(grep -v '^[[:space:]]*$' "${errf}" | tail -3)"
        rm -f "${errf}"
        error "  Pinholes (${consumer} → ${coordinate}): could not read the firewall rules${why:+ — ${why//$'\n'/; }}"
        return 2
    fi
    rm -f "${errf}"

    while read -r kind value; do
        [[ -n "${kind}" ]] || continue
        case "${kind}" in
            rule)
                # list-rules prints "<description> | <freetext>"; anchoring on
                # the trailing separator makes this an exact-field match.
                if grep -qF -- "${value} |" <<<"${live}"; then
                    info "  Pinhole ${value}: ${GN}present${CL}"
                else
                    error "  Pinhole ${value}: ${RD}MISSING${CL}"
                    missing=$((missing + 1))
                fi
                ;;
            skip)
                info "  Pinhole (${consumer} → ${coordinate}): ${GN}not required${CL} — ${value}"
                ;;
        esac
    done <<<"${expectation}"

    [[ "${missing}" -eq 0 ]]
}

# find_service_consumers <field> <provider_module> <service> — print the installed
# modules whose <field> (integratesWith or dependsOn) names <provider_module>:<service>.
# Environment-aware: each consumer's own .environment resolves its provider name,
# so a base coordinate like "vllm-amd:inference" matches whichever env-specific
# provider is deployed. One consumer name per line.
find_service_consumers() {
    local field="$1" provider_module="$2" service="$3"
    local config_file consumer c_env entry esvc eprov rprov
    for config_file in "${CONFIG_DIR}"/*.json; do
        [[ -f "${config_file}" ]] || continue
        [[ "${config_file}" == *.orig ]] && continue
        consumer="$(basename "${config_file}" .json)"
        [[ "${consumer}" == "${provider_module}" ]] && continue
        jq -e --arg f "${field}" '.[$f]' "${config_file}" >/dev/null 2>&1 || continue
        c_env="$(jq -r '.environment // ""' "${config_file}" 2>/dev/null)"
        while IFS= read -r entry; do
            [[ -n "${entry}" ]] || continue
            esvc="${entry##*:}"
            [[ "${esvc}" == "${service}" ]] || continue
            eprov="${entry%%:*}"
            rprov="$(resolve_provider_module "${eprov}" "${c_env}")"
            if [[ "${rprov}" == "${provider_module}" ]]; then
                echo "${consumer}"
                break
            fi
        done < <(jq -r --arg f "${field}" '.[$f] // [] | .[]' "${config_file}" 2>/dev/null)
    done
}

# find_integrateswith_consumers — the installed modules that OPTIONALLY integrate
# with <provider_module>:<service> (#501). Used to auto-wire pre-existing
# integrators when their provider is installed, and to un-wire them before the
# provider is deleted.
# Arguments: <provider_module> <service>   (one consumer name per line)
find_integrateswith_consumers() {
    find_service_consumers integratesWith "$@"
}

# find_dependson_consumers — the installed modules that REQUIRE
# <provider_module>:<service>. Used to re-wire them after the provider is
# (re)installed (#739): a reinstall leaves them pointing at the old instance.
# Arguments: <provider_module> <service>   (one consumer name per line)
find_dependson_consumers() {
    find_service_consumers dependsOn "$@"
}

# Check whether a VM with the given VMID exists anywhere in the Proxmox cluster.
# VMIDs are cluster-wide, so a VM created on any node makes the ID unavailable —
# this queries /cluster/resources rather than a single node's `qm status`.
#
# Arguments:
#   $1  VMID to look for
#   $2  FQDN of any reachable cluster node (used only to enter the cluster)
#
# On success (VM found) echoes the node the VM lives on and returns 0.
# Returns 1 if no such VMID is found in the cluster.
vm_exists_on_cluster() {
    local vmid="$1"
    local node_fqdn="$2"
    local found_node

    found_node=$(ssh -o ConnectTimeout=5 root@"${node_fqdn}" \
        "pvesh get /cluster/resources --type vm --output-format json 2>/dev/null" \
        | jq -r --argjson id "${vmid}" '.[] | select(.vmid == $id) | .node // empty' 2>/dev/null) \
        || found_node=""

    if [[ -n "${found_node}" ]]; then
        echo "${found_node}"
        return 0
    fi
    return 1
}

# Determine whether a module already appears to be installed on the cluster.
#
# A module is considered installed when its config JSON is present in CONFIG_DIR
# (this is the marker dropped by Step 1 of a previous install). For VM-backed
# modules (those declaring a "cluster:vm" dependency) the config alone is not
# trusted: the VM is probed cluster-wide, so a leftover config whose VM is gone
# is treated as NOT installed (stale), allowing a clean re-install.
#
# Arguments:
#   $1  Effective module name (e.g. "identity" or "openwebui-dev")
#
# Returns 0 if the module appears installed, 1 otherwise.
module_exists() {
    local module="$1"
    local cfg="${CONFIG_DIR}/${module}.json"

    # No config in CONFIG_DIR => never installed.
    [[ -f "${cfg}" ]] || return 1

    # Guest-backed module (cluster:vm or cluster:lxc): verify the guest below.
    # Any other module (service-only): config presence is the only signal we
    # have, so treat it as installed. (Note: install-module sources this file
    # from the module dir, which auto-copies <module>.json into CONFIG_DIR — so
    # config presence alone cannot distinguish "installed" from "about to
    # install" for guest-backed modules; we must probe the cluster. Issue #203.)
    if ! jq -e '(.dependsOn // []) | (index("cluster:vm") != null) or (index("cluster:lxc") != null)' "${cfg}" >/dev/null 2>&1; then
        return 0
    fi

    # Guest-backed module: confirm the VM/container is actually on the cluster
    # (pvesh --type vm returns both qemu and lxc guests).
    local vmid node node_fqdn found_node
    vmid=$(jq -r '.vmid // empty' "${cfg}" 2>/dev/null)
    node=$(jq -r '.node // empty' "${cfg}" 2>/dev/null)
    [[ -z "${node}" ]] && node="$(get_node_hostname 0)"
    node_fqdn="${node}.mgmt.internal"

    # Config declares cluster:vm but has no vmid — can't probe; trust the config.
    if [[ -z "${vmid}" ]]; then
        return 0
    fi

    if found_node=$(vm_exists_on_cluster "${vmid}" "${node_fqdn}"); then
        info "  Found VM ${BL}${vmid}${CL} (${module}) on node ${BL}${found_node}${CL}"
        return 0
    fi

    warn "  Config ${cfg} exists but VM ${vmid} not found on the cluster — treating '${module}' as not installed (stale config)"
    return 1
}

# Validate that the module has service scripts for every service it provides.
# Arguments:
#   $1  Module directory (absolute path)
#   $2  Module JSON config file path
# Returns the number of errors found (0 = valid).
validate_provided_services() {
    local module_dir="$1"
    local module_json="$2"
    local errors=0

    local provides
    provides=$(jq -r '.provides // [] | .[]' "${module_json}" 2>/dev/null)

    for service in ${provides}; do
        local svc_dir="${module_dir}/services/${service}"

        if [[ ! -d "${svc_dir}" ]]; then
            error "Module provides '${service}' but directory not found: ${svc_dir}"
            errors=$((errors + 1))
            continue
        fi

        if [[ ! -x "${svc_dir}/install-service.sh" ]]; then
            error "Module provides '${service}' but missing install-service.sh in ${svc_dir}"
            errors=$((errors + 1))
        fi

        if [[ ! -x "${svc_dir}/update-service.sh" ]]; then
            error "Module provides '${service}' but missing update-service.sh in ${svc_dir}"
            errors=$((errors + 1))
        fi
    done

    return "${errors}"
}

# Validate that the module's zone0 is Active in zones.json.
# Early-exit guard: called before any provisioning action in install-module.sh.
# Arguments:
#   $1  zone name (e.g. srvWork)
# Returns 1 if zone is missing or not Active; 0 if Active or zones.json absent.
validate_zone_active() {
    local zone="$1"
    local zones_file="${CONFIG_DIR}/zones.json"
    local state

    if [[ ! -f "$zones_file" ]]; then
        warn "zones.json not found at $zones_file — skipping zone state check"
        return 0
    fi

    if ! jq -e --arg z "$zone" 'has($z)' "$zones_file" > /dev/null 2>&1; then
        error "Zone '${YW}${zone}${CL}' not found in zones.json"
        return 1
    fi

    state=$(jq -r --arg z "$zone" '.[$z].state // "unknown"' "$zones_file")

    # Deployable states — the zone's network actually exists, so a module placed
    # in it will have connectivity:
    #   Active     zone-manager-managed (VLAN + DHCP + rules created in OPNsense)
    #   Manual     operator-managed; zone-manager leaves it alone. The mgmt
    #              control plane (VLAN 0) is Manual by design and hosts the
    #              foundation modules (firewall, cicd, backup, identity, logging).
    #   Mandatory  always-on, cannot be disabled (e.g. dmz)
    # Non-deployable: Inactive (defined but not yet created) and Disabled (being
    # torn down) — provisioning there would leave the module without a network.
    case "$state" in
        Active|Manual|Mandatory)
            debug "  ${GN}✓${CL} Zone '${zone}' is ${state} (deployable)"
            return 0
            ;;
    esac

    error "Zone '${YW}${zone}${CL}' is ${YW}${state}${CL} — cannot deploy module before zone is activated"
    error ""
    error "  Options:"
    error "    1. Activate the zone (upstream PR + Lars review required):"
    error "         network-manager enable ${zone}"
    error "         network-manager reconcile --apply"
    error "    2. Redeploy to an already-active zone:"
    error "         install-module.sh <module> --zone0 <active-zone>"
    return 1
}
# Rewrite a zone reference that a per-installation RENAME has stranded (#419).
# `network-manager init` renames the distributed `srv` zone to the site's
# defaultEnvironment, so a module JSON (or a deployed config) written before the
# rename still names `srv` and resolves to nothing. This maps the one documented
# rename forward. Echoes the (possibly rewritten) zone name; never fails.
# Arguments:
#   $1  zone name as written in the module config
resolve_renamed_zone() {
    local zone="$1"
    local zones_file="${CONFIG_DIR}/zones.json"
    local site_file="${CONFIG_DIR}/site.json"

    # Only act when the name does NOT resolve — an existing zone is never rewritten.
    [[ -f "$zones_file" ]] || { printf '%s\n' "$zone"; return 0; }
    if jq -e --arg z "$zone" 'has($z)' "$zones_file" >/dev/null 2>&1; then
        printf '%s\n' "$zone"; return 0
    fi
    [[ "$zone" == "srv" ]] || { printf '%s\n' "$zone"; return 0; }

    local target=""
    [[ -f "$site_file" ]] && target="$(jq -r '.defaultEnvironment // .name // empty' "$site_file" 2>/dev/null)"
    if [[ -n "$target" ]] && jq -e --arg z "$target" 'has($z)' "$zones_file" >/dev/null 2>&1; then
        warn "  zone '${zone}' was renamed to '${target}' at install time — using '${target}'" >&2
        printf '%s\n' "$target"; return 0
    fi
    printf '%s\n' "$zone"
}

# Pre-flight: validate EVERY zone reference a module declares, before any
# resource is created (#419). zone0 has its own deployability check
# (validate_zone_active); this covers the two reference lists that used to fail
# late or degrade silently:
#   - proxyAllowedZones : an unresolvable entry used to be dropped with a
#                         warning, so the module deployed with a REDUCED
#                         allow-list (see network/services/proxy/access-list.sh)
#   - egress[].to       : a zone name that resolves to nothing produced no rule
# A reference may also be the literal "internet"/"all", another MODULE's name
# (resolved to a host alias at rule-compile time), or "alias:<name>" — none of
# which are zone names, so they are skipped here.
# Arguments:
#   $1  path to the module JSON (flat/normalized)
#   $2  module name (for messages)
# Returns 1 if any zone reference does not resolve.
validate_module_zone_refs() {
    local module_json="$1" module="$2"
    local zones_file="${CONFIG_DIR}/zones.json"
    local -a bad=()
    local ref

    [[ -f "$zones_file" && -f "$module_json" ]] || return 0

    _zref_known() {
        local r="$1"
        [[ "$r" == "internet" || "$r" == "all" || "$r" == "none" ]] && return 0
        [[ "$r" == alias:* ]] && return 0
        # another module deployed on this system → resolved to a host alias later
        [[ -f "${CONFIG_DIR}/${r}.json" ]] && return 0
        jq -e --arg z "$r" 'has($z)' "$zones_file" >/dev/null 2>&1
    }

    # proxyAllowedZones may also name a network (#656): a well-formed CIDR is
    # taken as written, a malformed one is refused here, before anything exists.
    _zref_cidr() {
        local e="$1"
        [[ "$e" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$ ]] \
            && (( 10#${BASH_REMATCH[1]} <= 255 && 10#${BASH_REMATCH[2]} <= 255 && 10#${BASH_REMATCH[3]} <= 255 \
                  && 10#${BASH_REMATCH[4]} <= 255 && 10#${BASH_REMATCH[5]} <= 32 )) && return 0
        [[ "$e" == *:* && "$e" =~ ^[0-9a-fA-F:]+/([0-9]{1,3})$ ]] && (( 10#${BASH_REMATCH[1]} <= 128 )) && return 0
        return 1
    }
    while IFS= read -r ref; do
        [[ -n "$ref" ]] || continue
        if [[ "$ref" == */* || "$ref" == *:* ]]; then
            _zref_cidr "$ref" || bad+=("proxyAllowedZones:${ref} (malformed network)")
            continue
        fi
        _zref_known "$ref" || bad+=("proxyAllowedZones:${ref}")
    done < <(jq -r '(.proxyAllowedZones // [])[], ((.proxyRoutes // [])[] | (.proxyAllowedZones // [])[]),
                    ((.proxyAccess // [])[] | (.zones // [])[]), ((.proxyRoutes // [])[] | (.proxyAccess // [])[] | (.zones // [])[])' "$module_json" 2>/dev/null)

    while IFS= read -r ref; do
        [[ -n "$ref" ]] || continue
        _zref_known "$ref" || bad+=("egress.to:${ref}")
    done < <(jq -r '(.egress // []) | .[].to // empty' "$module_json" 2>/dev/null)

    unset -f _zref_known _zref_cidr

    if [[ ${#bad[@]} -gt 0 ]]; then
        error "Module '${YW}${module}${CL}' references ${#bad[@]} zone(s) that do not exist in zones.json:"
        for ref in "${bad[@]}"; do error "    ${ref}"; done
        error ""
        error "  These are checked BEFORE any resource is created, so nothing has been provisioned."
        error "  A stale name usually means the zone was renamed or retired. Check:"
        error "    network-manager list"
        return 1
    fi
    debug "  ${GN}✓${CL} all zone references in '${module}' resolve"
    return 0
}


# ── OPNsense module alias naming (#300, ADR-005 #316) ────────────────
# network:rules provisions an OPNsense alias `tm_<vmname>` for a module. OPNsense
# alias names must match ^[a-zA-Z_][a-zA-Z0-9_]{0,31}$ — at most 32 chars. This
# MUST stay byte-identical to rules_manager._module_alias_name (Python), the
# authority that actually creates the alias.
#
# Scheme: short `tm_` prefix + sanitise (non-alphanumeric -> underscore). A vmname
# (incl. variant suffix) under MODULE_ALIAS_HASH_THRESHOLD chars gets the plain
# `tm_<sanitised>` alias; at/above it the alias is a readable prefix + 6-hex sha1
# of the FULL vmname (deterministic, collision-free) so long names still fit 32.
MODULE_ALIAS_PREFIX="tm_"
MODULE_ALIAS_HASH_THRESHOLD=28
module_alias_name() {
    local vmname="$1"
    local sanitised digest keep
    sanitised="${vmname//[^a-zA-Z0-9]/_}"
    if [[ "${#vmname}" -lt "${MODULE_ALIAS_HASH_THRESHOLD}" ]]; then
        printf '%s\n' "${MODULE_ALIAS_PREFIX}${sanitised}"
        return 0
    fi
    digest="$(printf '%s' "${vmname}" | sha1sum | cut -c1-6)"
    keep=$(( 32 - ${#MODULE_ALIAS_PREFIX} - 1 - ${#digest} ))
    printf '%s_%s\n' "${MODULE_ALIAS_PREFIX}${sanitised:0:keep}" "${digest}"
}

# Announce the alias a vmname will get. A vmname at/above the hash threshold gets a
# hashed alias rather than being rejected (superseding #300's fail-fast); this
# never blocks — it only warns so the operator knows the firewall alias won't be
# the literal vmname.
validate_module_alias_name() {
    local vmname="$1" alias_name
    alias_name="$(module_alias_name "${vmname}")"
    if [[ "${#vmname}" -ge "${MODULE_ALIAS_HASH_THRESHOLD}" ]]; then
        warn "vmname '${vmname}' is ${#vmname} chars (>= ${MODULE_ALIAS_HASH_THRESHOLD}); its OPNsense alias is hashed to '${alias_name}'"
    fi
    return 0
}

# ── ACME DNS provider → os-acme-client key resolution (#327) ─────────────
# acme-setup.sh accepts a friendly --provider name (cloudflare, route53, ...) and
# passes it to acme-manager, which translates it to the os-acme-client `dns_service`
# key. acme.sh's dnsapi hook file is named after that RESOLVED key, not the friendly
# name (cloudflare→dns_cf.sh, route53→dns_aws.sh, powerdns→dns_pdns.sh), so the
# preflight hook check must resolve first or it false-negatives the default provider.
# This MUST stay in sync with PROVIDER_ALIASES in opnsense-controller's acme_cli.py,
# the authority that actually drives os-acme-client.
resolve_dns_service() {
    local provider="$1"
    case "$provider" in
        dns_*)       printf '%s\n' "$provider" ;;
        cloudflare)  printf 'dns_cf\n' ;;
        desec)       printf 'dns_desec\n' ;;
        hetzner)     printf 'dns_hetzner\n' ;;
        ovh)         printf 'dns_ovh\n' ;;
        route53|aws) printf 'dns_aws\n' ;;
        namecheap)   printf 'dns_namecheap\n' ;;
        namecom)     printf 'dns_namecom\n' ;;
        godaddy)     printf 'dns_godaddy\n' ;;
        powerdns)    printf 'dns_pdns\n' ;;
        njalla)      printf 'dns_njalla\n' ;;
        inwx)        printf 'dns_inwx\n' ;;
        gandi)       printf 'dns_gandi_livedns\n' ;;
        he)          printf 'dns_he\n' ;;
        *)           printf 'dns_%s\n' "$provider" ;;
    esac
}

# ── Module-config normalization (#161 / #207) ────────────────────────
# Defined here (before auto-load) so the auto-load block below can call it.
# A module JSON may group per-service configuration under a Pattern-A `config`
# block keyed by the "<module>:<service>" dependency coordinate. Normalize
# flattens every config block up to the top level so all downstream tooling
# reads flat top-level fields. Pattern-C (already-flat) modules pass through
# unchanged. Reads JSON on stdin, emits normalized JSON on stdout.
function normalize_module_config() {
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

# ── Auto-load JSON configuration ─────────────────────────────────────
# If $1 (module/vm name) is provided, attempt to load its JSON config
# into the $JSON variable.  Silently skipped when $1 is empty or the
# config file does not exist (callers that need get_config_value but
# don't pass a module name via $1 can load JSON themselves after sourcing).
#
# IMPORTANT: this only *reads* JSON into $JSON; it must never copy the file
# into CONFIG_DIR. A sourced script inherits the caller's positional args, so
# `install-module.sh <mod>` sourcing this file would otherwise plant
# CONFIG_DIR/<mod>.json before Step 1's "already installed?" check runs —
# producing a spurious "stale config" warning and bypassing the validated copy
# that copy-update-json.sh performs in Step 2. The CONFIG_DIR copy is the sole
# responsibility of copy-update-json.sh.

if [[ -n "${1:-}" ]]; then
    JSON_CONFIG="${CONFIG_DIR}/${1}.json"
    if [[ -f "${JSON_CONFIG}" ]]; then
        # Always present $JSON in flat (normalized) form so get_config_value
        # works regardless of whether the on-disk shape is flat or Pattern A (#207).
        JSON=$(normalize_module_config < "${JSON_CONFIG}")
    elif [[ -f "${1}.json" ]]; then
        JSON=$(normalize_module_config < "${1}.json")
    fi
fi

# ── Config access ────────────────────────────────────────────────────

# Read a value from the loaded JSON config (requires $JSON to be set).
# Arguments: <key> [default-value]
#
# A default is considered "provided" when a second argument is passed at all —
# even an empty string. This lets callers mark a key as optional-with-empty
# default, e.g. get_config_value 'HANode' "$(get_default_ha_node "$NODE")",
# which yields "" on a single-node cluster instead of aborting (issues #1/#5
# of #166). Omitting the second argument entirely still means "required".
function get_config_value() {
  local key="$1"
  local has_default=0
  local default=""
  if [[ $# -ge 2 ]]; then has_default=1; default="$2"; fi
  # test-module.sh --zone0 (and an update's pre-update gate, which tests a
  # moving guest where it still is) exports TAPPAAS_ZONE0_OVERRIDE; only the
  # test run sees it. Honoured here, every test.sh that reads zone0 follows it.
  if [[ "$key" == "zone0" && -n "${TAPPAAS_ZONE0_OVERRIDE:-}" ]]; then
    echo -n "${TAPPAAS_ZONE0_OVERRIDE}"
    return 0
  fi
  if ! echo "$JSON" | jq -e --arg K "$key" 'has($K)' >/dev/null ; then
    # JSON lacks the key
    if [[ "${has_default}" -eq 0 ]]; then
      error "Missing required key '${YW}$key${CL}' in JSON configuration."
      exit 1
    else
      value="$default"
    fi
  else
    value=$(echo "$JSON" | jq -r --arg KEY "$key" '.[$KEY]')
  fi
  debug "     - $key has value: ${BGN}${value}${CL}" >&2
  echo -n "${value}"
  return 0
}

# Read a module's installed config in normalized flat form (#207).
# Usage: read_module_config <module-name>
# Output: flat JSON on stdout. Accepts either Pattern A or flat on disk; output is always flat.
# All consumers should use this helper instead of `jq … "${CONFIG_DIR}/<m>.json"` so the
# on-disk format can evolve without breaking readers.
function read_module_config() {
  local m="$1"
  local p="${CONFIG_DIR}/${m}.json"
  if [[ ! -f "$p" ]]; then
    error "Module config not found: $p" >&2
    return 1
  fi
  # An empty file is not "a config with no fields": jq reads it as no input,
  # prints nothing and succeeds, and every caller then saw no dependencies.
  if [[ ! -s "$p" ]]; then
    error "Module config is empty: $p — restore it from a backup" >&2
    return 1
  fi
  normalize_module_config < "$p"
}

# The ports that must accept a connection before a module counts as ready
# (#468). Port 22 is ALWAYS first: it reproduces today's sshd-only gate, so a
# module that declares nothing degrades to exactly the previous behaviour and
# this can never be a regression. After it come the module's own declarations —
# .proxyPort, then .ports[].port — deduped, order preserved.
#
# Port RANGES ("8000:8010") are skipped: there is no single port to connect to,
# and probing a whole range would be slow and meaningless as a readiness signal.
#
# UDP and ICMP ports are skipped too (#826): the probe is a TCP connect, which
# such a port can never accept, so declaring one cost the full timeout on every
# update. Only TCP, TCP/UDP and an unset protocol (TCP is the default) count.
#
# Usage: module_ready_ports <module>
# Output: one port per line.
function module_ready_ports() {
  local m="$1"
  local cfg
  cfg="$(read_module_config "$m" 2>/dev/null)" || cfg='{}'
  # `22` is prepended here, not in the caller, so every consumer of this list
  # inherits the sshd floor.
  printf '22\n'
  # NB: dedupe via reduce, NOT unique_by — unique_by also SORTS, which would
  # throw away the declaration order and probe an arbitrary port first.
  # (`index` returning 0 is truthy in jq, so the first element dedupes fine.)
  jq -r '
      [ (.proxyPort? // empty) ]
      + [ (.ports? // []) | .[]?
          | select(((.protocol? // "TCP") | ascii_upcase) as $pr
                   | $pr == "TCP" or $pr == "TCP/UDP")
          | .port? // empty ]
      | map(select(type == "number" or (type == "string" and test("^[0-9]+$"))))
      | map(tostring)
      | reduce .[] as $p ([]; if index($p) then . else . + [$p] end)
      | .[]
  ' <<<"$cfg" 2>/dev/null | grep -vx '22' || true
}

# Wait until a module is actually able to serve (#468).
#
# The problem this solves: after a reboot the orchestrator used to continue as
# soon as sshd answered, which is seconds after boot — but the module's own
# service can need far longer (litellm's uvicorn needed 24 s after its container
# started). Post-update tests then ran against an app that was still booting and
# failed on a perfectly healthy module.
#
# Two strategies, in order:
#   1. <module_dir>/ready.sh — polled until it exits 0. The module owns the
#      definition of "ready", so it can assert real service health (an HTTP
#      endpoint answering) rather than a socket merely being open.
#   2. otherwise the declared ports from module_ready_ports() — ALL of them must
#      accept a connection. Port 22 is probed from here; the rest are probed on
#      the VM against localhost, so the result does not depend on inter-zone
#      firewall rules.
#
# Returns 0 when ready, 1 on timeout. Callers WARN rather than die: a readiness
# timeout means "tests may be flaky", not "the update failed".
#
# <mode> selects which strategies are eligible:
#   any       (default) ready.sh if present, else the declared ports.
#   hook-only ready.sh if present, otherwise report ready immediately.
#
# hook-only exists because the port fallback is not a "can this module serve"
# test at the granularity some callers need. `ports` is the module's DECLARED
# surface, not its readiness contract: network's 80/443 are Caddy on the
# firewall rather than sockets the VM holds. (Declared UDP ports, the other
# case #509 met, are no longer probed at all — #826.) On the reboot paths that rarely bites because everything has settled by
# then, but a caller that runs after EVERY apply pays the full timeout for a
# check that was never going to succeed (#509: two modules burned 180s each and
# then passed their own tests). Modules that need the guarantee ship a ready.sh;
# hook-only callers should not block on the rest.
#
# Usage: wait_for_module_ready <module> <vm_ip> [timeout_seconds] [mode]
function wait_for_module_ready() {
  local module="$1"
  local vm_ip="$2"
  local max_wait="${3:-180}"
  local mode="${4:-any}"
  local waited=0 interval=5

  local module_dir="" ready_hook=""
  module_dir="$(get_module_dir "${module}" 2>/dev/null)" || module_dir=""
  [[ -n "${module_dir}" && -f "${module_dir}/ready.sh" ]] && ready_hook="${module_dir}/ready.sh"

  if [[ -z "${ready_hook}" && "${mode}" == "hook-only" ]]; then
    debug "  '${module}' declares no ready.sh — nothing to assert (hook-only)"
    return 0
  fi

  if [[ -n "${ready_hook}" ]]; then
    debug "Waiting for '${module}' to report ready (${ready_hook})..."
    while ! bash "${ready_hook}" "${module}" "${vm_ip}" >/dev/null 2>&1; do
      sleep "${interval}"
      waited=$((waited + interval))
      if [[ ${waited} -ge ${max_wait} ]]; then
        warn "  '${module}' not ready after ${max_wait}s (${ready_hook} never exited 0)"
        return 1
      fi
    done
    debug "  ${module} is ready (${waited}s)"
    return 0
  fi

  local ports
  ports="$(module_ready_ports "${module}" | tr '\n' ' ')"
  ports="${ports% }"
  debug "Waiting for '${module}' ports to accept: ${ports}"

  while ! _module_ports_open "${vm_ip}" "${ports}"; do
    sleep "${interval}"
    waited=$((waited + interval))
    if [[ ${waited} -ge ${max_wait} ]]; then
      warn "  '${module}' ports [${ports}] not all accepting after ${max_wait}s"
      return 1
    fi
  done
  debug "  ${module} is ready (${waited}s)"
  return 0
}

# Wait until a module's guest has finished BOOTING (#700).
#
# The sweep's own node reboots and OS updates leave guests mid-boot, and a gate
# that asks a booting guest gets "not healthy" for what is "not healthy YET":
# on 2026-09-21 logging's pre-update test failed, its update was skipped for the
# night, and the same tests passed forty minutes later. systemd says when boot
# is over: `systemctl is-system-running` reports initializing/starting until
# then, and running or degraded after — a settled guest answers at once, so
# this costs one ssh round-trip on every module that is not booting.
#
# Waits while the guest does not answer ssh or reports a boot state. Returns 0
# as soon as it has settled — or when it cannot be ASKED: a guest that refuses
# the tappaas key (OPNsense, a container reached through its node), changed its
# host key, or runs no systemd. Waiting on those would cost the full timeout
# every night and prove nothing; their own tests say what is wrong.
# Returns 1 on timeout.
#
# Once booted, the CLOCK too (#716): time-sensitive work after a reboot — OIDC
# tokens (iat/exp), signed downloads, TOTP — fails in ways that point anywhere
# but the clock (#714: every signed download refused for 17 min). So a booted
# guest whose clock is not yet synchronised is waited on as well, for at most
# TAPPAAS_NTP_WAIT seconds (default 120): then a WARNING, never a failure — an
# unsynchronised clock is worth seeing in the log, not worth refusing an update.
#
# Usage: wait_for_guest_settled <host> [timeout_seconds]
function wait_for_guest_settled() {
  local host="$1" max_wait="${2:-300}" waited=0 interval=5 out ntp_waited=0
  local ntp_wait="${TAPPAAS_NTP_WAIT:-120}"
  while :; do
    out="$(ssh -n -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
             -o LogLevel=ERROR "tappaas@${host}" \
             'command -v systemctl >/dev/null || { echo "STATE none"; exit 0; }; echo "STATE $(systemctl is-system-running 2>/dev/null) NTP $(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)"' 2>&1)" || true
    case "${out}" in
      *"STATE initializing"*|*"STATE starting"*) ;;
      *"NTP no"*)
        # Booted, clock not yet synchronised.
        if [[ ${ntp_waited} -ge ${ntp_wait} || ${waited} -ge ${max_wait} ]]; then
          warn "  ${host}: booted, but its clock is NOT synchronised after ${ntp_wait}s — time-sensitive checks (TLS, sign-in) may fail until it is"
          return 0
        fi
        ntp_waited=$((ntp_waited + interval)) ;;
      *STATE*)
        [[ ${waited} -gt 0 ]] && debug "  ${host} finished booting and its clock is synchronised (${waited}s)"
        return 0 ;;
      *"Permission denied"*|*"Host key verification failed"*|*"REMOTE HOST IDENTIFICATION"*)
        debug "  ${host} cannot be asked whether it has booted — not waiting"
        return 0 ;;
    esac
    if [[ ${waited} -ge ${max_wait} ]]; then
      warn "  ${host} had not finished booting after ${max_wait}s (${out##*$'\n'})"
      return 1
    fi
    sleep "${interval}"
    waited=$((waited + interval))
  done
}

# The node a container runs on, empty when no node answers.
function lxc_node_of() {
  local vmid="$1" n node
  for n in $(get_all_node_hostnames 2>/dev/null); do
    node="$(ssh -n -o BatchMode=yes -o ConnectTimeout=8 "root@${n}.mgmt.internal" \
              "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
            | jq -r --argjson id "${vmid}" '.[] | select(.vmid == $id and .type == "lxc") | .node' 2>/dev/null)" || node=""
    [[ -n "${node}" ]] && { printf '%s\n' "${node}"; return 0; }
  done
  return 0
}

# Block until a container has finished booting, asked through its node (#910): a
# container need not run sshd, and "Connection refused" says nothing about its
# boot. Its clock is its node's, so there is no clock to wait for. Returns at once
# when it cannot be asked (no node knows it, no systemd in it), 1 on timeout.
#
# Usage: wait_for_container_settled <vmid> [timeout_seconds]
function wait_for_container_settled() {
  local vmid="$1" max_wait="${2:-300}" waited=0 interval=5 node out
  node="$(lxc_node_of "${vmid}")"
  if [[ -z "${node}" ]]; then
    debug "  no node reports container ${vmid} — not waiting"
    return 0
  fi
  while :; do
    out="$(ssh -n -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
             -o LogLevel=ERROR "root@${node}.mgmt.internal" \
             "pct exec ${vmid} -- systemctl is-system-running" 2>&1)" || true
    case "${out}" in
      *initializing*|*starting*|*"not running"*) ;;
      *running*|*degraded*|*maintenance*|*stopping*)
        [[ ${waited} -gt 0 ]] && debug "  container ${vmid} finished booting (${waited}s)"
        return 0 ;;
      *"not found"*|*"Permission denied"*|*"Host key verification failed"*)
        debug "  container ${vmid} cannot be asked whether it has booted — not waiting"
        return 0 ;;
    esac
    if [[ ${waited} -ge ${max_wait} ]]; then
      warn "  container ${vmid} had not finished booting after ${max_wait}s (${out##*$'\n'})"
      return 1
    fi
    sleep "${interval}"
    waited=$((waited + interval))
  done
}

# True when EVERY port in the space-separated list accepts a connection.
# Port 22 is probed from here (it is the gate that lets us probe the rest);
# every other port is probed on the VM itself against 127.0.0.1 in ONE ssh
# round-trip, so a slow module costs one connection per poll, not one per port.
function _module_ports_open() {
  local vm_ip="$1"
  local ports="$2"
  local p remote=""

  for p in ${ports}; do
    if [[ "$p" == "22" ]]; then
      timeout 3 bash -c "exec 3<>/dev/tcp/${vm_ip}/22" 2>/dev/null || return 1
    else
      remote+="${p} "
    fi
  done
  [[ -z "${remote}" ]] && return 0

  # ${remote} is expanded HERE (it is our own digit-validated list); \$p is
  # escaped so it expands on the VM instead.
  ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o BatchMode=yes \
      "tappaas@${vm_ip}" \
      "for p in ${remote}; do (exec 3<>/dev/tcp/127.0.0.1/\$p) 2>/dev/null || exit 1; done; exit 0" \
      >/dev/null 2>&1
}


# ── Guest SSH with self-healing host keys ────────────────────────────
# A TAPPaaS guest legitimately changes its SSH host key when it is recreated,
# reinstalled, or (on cloud-init images) re-instantiated. Every caller that
# ssh'd to a guest then failed with "Host key verification failed", because
# StrictHostKeyChecking=accept-new pins the first key but REFUSES a changed
# one. That was fixed four separate times at four call sites — cicd install,
# identity, uninstall, update_nixos — and broke a fifth time on a Debian guest,
# because the scrub was invoked at call sites instead of being a property of
# how TAPPaaS opens a connection. These three helpers are that property.
#
# Trust model: this re-pins WITHOUT out-of-band verification, exactly as the
# install paths' accept-new and update-os.sh's update_ssh_known_hosts already
# do, and is bounded to the trusted mgmt/lan VLANs. It is deliberately LOUD —
# both fingerprints are printed so a key change is auditable after the fact
# rather than silent. Set TAPPAAS_SSH_NO_REPIN=1 to refuse instead of re-pin.

# The key types a server presents. ssh-keyscan's default also asks for the
# security-key and post-quantum types, one connection each, which no sshd here
# offers — every one closes before authenticating, and OpenSSH 10's
# PerSourcePenalties counts those against the mothership (#729 §3).
TAPPAAS_KEYSCAN_TYPES="${TAPPAAS_KEYSCAN_TYPES:-ed25519,ecdsa,rsa}"

# tappaas_ssh_target_host <ssh-argv...> — the destination host in an ssh argv,
# skipping options and their values, with any user@ and :port stripped.
tappaas_ssh_target_host() {
    local a
    while (( $# )); do
        a="$1"
        case "$a" in
            --) shift; break ;;
            # Options that consume a separate value; the attached forms
            # (-oFoo=bar, -i/path) fall through to the single-shift case below.
            -[bcDEeFIiJLlmOopQRSWw]) shift 2 || return 1; continue ;;
            -*) shift; continue ;;
            *) break ;;
        esac
    done
    (( $# )) || return 1
    a="${1#*@}"      # strip user@
    printf '%s\n' "${a%%:*}"
}

# tappaas_known_hosts_locked <cmd...> — run <cmd> holding ~/.ssh/known_hosts.lock.
# Modules update in parallel, and ssh-keygen -R rewrites the whole file through
# a temp file and a rename: two unserialised rewrites, or an append landing
# during one, lose a host's pin, and the next ssh to it fails "Host key
# verification failed". Every TAPPaaS writer of known_hosts goes through here.
# Without flock, or where the lock cannot be opened (a sandbox that can write
# only known_hosts itself), <cmd> runs unlocked; a holder stuck past 30 s is
# not waited for.
tappaas_known_hosts_locked() {
    local lock="${HOME}/.ssh/known_hosts.lock" fd rc=0
    if ! command -v flock >/dev/null 2>&1 || ! { exec {fd}>>"${lock}"; } 2>/dev/null; then
        "$@"
        return $?
    fi
    flock -w 30 "${fd}" 2>/dev/null || true
    "$@" || rc=$?
    exec {fd}>&-
    return "${rc}"
}

# tappaas_known_hosts_prune <file> — drop the "# <host>:22 SSH-2.0-…" banner
# lines older ssh-keyscan appends left behind. Never read back, they had grown a
# site's known_hosts to half comments. Atomic: a temp file renamed over it.
# Call it holding the lock.
tappaas_known_hosts_prune() {
    local kh="$1" tmp
    [[ -f "${kh}" ]] && grep -q '^#' "${kh}" 2>/dev/null || return 0
    tmp="$(mktemp "${kh}.XXXXXX" 2>/dev/null)" || return 0
    if grep -v '^#' "${kh}" > "${tmp}"; then
        chmod 600 "${tmp}" && mv -f "${tmp}" "${kh}" && return 0
    fi
    rm -f "${tmp}"
    return 0
}

_tappaas_repin_locked() {
    local host="$1" kh="$2"
    ssh-keygen -R "${host}" -f "${kh}" >/dev/null 2>&1 || true
    ssh-keyscan -H -T 10 -t "${TAPPAAS_KEYSCAN_TYPES}" "${host}" 2>/dev/null | grep -v '^#' >> "${kh}" || true
    tappaas_known_hosts_prune "${kh}"
}

_tappaas_forget_locked() {
    local kh="$1" h
    shift
    for h in "$@"; do
        [[ -n "${h}" ]] || continue
        ssh-keygen -F "${h}" -f "${kh}" >/dev/null 2>&1 || continue
        ssh-keygen -R "${h}" -f "${kh}" >/dev/null 2>&1 || true
        debug "  dropped the known_hosts entry for ${h}" >&2
    done
    tappaas_known_hosts_prune "${kh}"
}

# tappaas_ssh_repin_host <host-or-ip> — drop every known_hosts entry for a host
# and pin what it presents now. The ssh-keyscan banner comments are stripped:
# they are pure noise and had grown one operator's known_hosts to 90% comments.
tappaas_ssh_repin_host() {
    local host="${1:-}" kh="${HOME}/.ssh/known_hosts" old new
    [[ -n "${host}" ]] || return 1
    old="$(ssh-keygen -F "${host}" -f "${kh}" 2>/dev/null | grep -v '^#' \
           | ssh-keygen -lf - 2>/dev/null | awk '{print $2}' | head -1)" || true
    tappaas_known_hosts_locked _tappaas_repin_locked "${host}" "${kh}"
    new="$(ssh-keygen -F "${host}" -f "${kh}" 2>/dev/null | grep -v '^#' \
           | ssh-keygen -lf - 2>/dev/null | awk '{print $2}' | head -1)" || true
    # Narration goes to STDERR: these helpers are called inside command
    # substitutions, and a [Warning] line on stdout would be captured as data.
    [[ -n "${new}" ]] || { warn "  could not pin a host key for ${host}" >&2; return 1; }
    info "  re-pinned ${BL}${host}${CL}: ${old:-<none>} -> ${new}" >&2
    return 0
}

# tappaas_forget_guest_host_keys <name-or-ip>... — drop the known_hosts entries
# for an address TAPPaaS has just given a guest (IPv4 and IPv6) and for its new
# name, so the first connection re-learns the key with accept-new. Clearing the
# name alone is not enough: OpenSSH's CheckHostIP also compares the IP, and an
# entry left by an earlier guest that had the address fails the connection with
# "Host key verification failed" (nomad's move to dmz, 2026-10-17). Nothing is
# scanned — the guest may still be booting. Always returns 0.
tappaas_forget_guest_host_keys() {
    local kh="${HOME}/.ssh/known_hosts"
    [[ -f "${kh}" ]] || return 0
    tappaas_known_hosts_locked _tappaas_forget_locked "${kh}" "$@"
    return 0
}

# tappaas_ssh_host_key_changed <host> — 0 when the host is pinned in
# known_hosts and NONE of the keys it offers NOW matches that pin.
#
# The self-heal used to be decided by grepping ssh's stderr, which a caller's
# -q silently emptied — so the heal never fired for the two -q call sites and
# the failure surfaced as a bare "Connection closed" (#630). A quiet flag, a
# locale, or an OpenSSH rewording each break a string match; a fingerprint
# comparison breaks on none of them.
#
# Deliberately conservative — every "I cannot tell" answer is NOT-changed, so
# this only ever ADDS a heal that the stderr match would have missed:
#   nothing pinned      → accept-new territory, not a change
#   host unreachable    → the connection failed for another reason entirely
# Like tappaas_ssh_repin_host, it scans the default port.
tappaas_ssh_host_key_changed() {
    local host="${1:-}" kh="${HOME}/.ssh/known_hosts" pinned offered
    [[ -n "${host}" && -r "${kh}" ]] || return 1
    pinned="$(ssh-keygen -F "${host}" -f "${kh}" 2>/dev/null | grep -v '^#' \
              | ssh-keygen -lf - 2>/dev/null | awk '{print $2}' | sort -u)" || true
    [[ -n "${pinned}" ]] || return 1
    offered="$(ssh-keyscan -T 10 -t "${TAPPAAS_KEYSCAN_TYPES}" "${host}" 2>/dev/null | grep -v '^#' \
               | ssh-keygen -lf - 2>/dev/null | awk '{print $2}' | sort -u)" || true
    [[ -n "${offered}" ]] || return 1
    # Any overlap means the pin still matches something on offer (a host may
    # present ed25519 + rsa while only one of them is pinned).
    grep -qxF -f <(printf '%s\n' "${pinned}") <(printf '%s\n' "${offered}") && return 1
    return 0
}

# tappaas_forget_changed_host_key <host>... — drop a host's known_hosts entry
# only when the host now presents a different key (a recreated or rebuilt
# guest), so the next accept-new learns the new one. A valid pin stays:
# dropping it unconditionally, as service scripts did before each ssh, failed
# every ssh a parallel check made to that host in the gap (BatchMode does not
# accept a new key). The probe is one ordinary login as tappaas, not a keyscan:
# keyscan connections never authenticate and count against the guest's
# per-source penalties. Always returns 0.
tappaas_forget_changed_host_key() {
    local h err
    for h in "$@"; do
        [[ -n "${h}" ]] || continue
        err="$(ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
               -o LogLevel=ERROR "tappaas@${h}" true 2>&1 >/dev/null)" && continue
        grep -q 'REMOTE HOST IDENTIFICATION HAS CHANGED' <<<"${err}" || continue
        tappaas_forget_guest_host_keys "${h}"
        info "  ${h} presents a new host key: its old pin is dropped" >&2
    done
    return 0
}

# _tappaas_is_hostkey_failure <stderr-file> <host> — did this failure come from
# a changed host key? The stderr match is the cheap path (no network); the
# fingerprint check is the one that still works when the caller passed -q.
_tappaas_is_hostkey_failure() {
    grep -qE 'Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED' "$1" && return 0
    tappaas_ssh_host_key_changed "${2:-}"
}

# tappaas_ssh_guest <ssh-argv...> — ssh, but a CHANGED host key is healed and
# the command retried once instead of failing the caller. Options are passed
# through untouched (ssh takes the first value for an option, so injecting our
# own defaults would silently override the caller's). stdout is passed straight
# through so callers may capture it; stderr is buffered only long enough to
# recognise the host-key failure, then emitted.
tappaas_ssh_guest() {
    local err rc=0 host=""
    err="$(mktemp)" || { ssh "$@"; return $?; }
    ssh "$@" 2>"${err}" || rc=$?
    # The destination is parsed before the verdict now, because the verdict may
    # need it: with the caller's stderr silenced, the host itself is the only
    # remaining evidence of what went wrong (#630).
    #
    # Only ssh's OWN failure (255) can be a host key. A remote command that
    # exited non-zero — `test -f` on a missing file — is an answer, and
    # keyscanning on it opened connections that never authenticate: under
    # OpenSSH 10's PerSourcePenalties a few failing checks got the mothership
    # dropped by the node, every later ssh failed, and each failure scanned
    # again (#729 §3: a reinstalled tappaas2, refused for the whole sweep).
    (( rc != 255 )) || host="$(tappaas_ssh_target_host "$@" 2>/dev/null || true)"
    if (( rc == 255 )) && _tappaas_is_hostkey_failure "${err}" "${host}"; then
        if [[ -z "${host}" ]]; then
            warn "SSH host key rejected but no destination could be parsed — not re-pinning" >&2
        elif [[ "${TAPPAAS_SSH_NO_REPIN:-0}" == "1" ]]; then
            warn "SSH host key for ${host} changed; TAPPAAS_SSH_NO_REPIN=1 — refusing to re-pin" >&2
        else
            warn "SSH host key for ${BL}${host}${CL} changed (guest recreated or re-instantiated)" >&2
            if tappaas_ssh_repin_host "${host}"; then
                rc=0
                : >"${err}"
                ssh "$@" 2>"${err}" || rc=$?
            fi
        fi
    fi
    cat "${err}" >&2
    rm -f "${err}"
    return "${rc}"
}

# tappaas_scp_target_host <scp-argv...> — the REMOTE host in an scp argv. Unlike
# ssh, the destination is not simply "the first non-option": scp takes operands
# in either direction, so the remote one is the first operand of the form
# [user@]host:path. A bare Windows-style or relative path never matches, because
# a leading '/' or './' rules the colon out.
tappaas_scp_target_host() {
    local a operands_only=0
    while (( $# )); do
        a="$1"
        if (( ! operands_only )); then
            case "$a" in
                --) operands_only=1; shift; continue ;;
                # Same value-consuming options as ssh, plus scp's -S. The
                # attached forms (-oFoo=bar, -i/path) fall through to -*.
                -[cFiJloPS]) shift 2 || return 1; continue ;;
                -*) shift; continue ;;
            esac
        fi
        case "$a" in
            /*|./*|../*) ;;                          # definitely a local path
            *:*) a="${a#*@}"; printf '%s\n' "${a%%:*}"; return 0 ;;
        esac
        shift
    done
    return 1
}

# tappaas_scp_guest <scp-argv...> — scp, with the same self-healing host key as
# tappaas_ssh_guest. Split out rather than folded in because the two differ only
# in the binary and in how the destination is parsed, and because scp is the
# call that actually DELIVERS things: a transfer that fails on a re-instantiated
# guest's changed key leaves the caller believing a file was placed (#626).
tappaas_scp_guest() {
    local err rc=0 host=""
    err="$(mktemp)" || { scp "$@"; return $?; }
    scp "$@" 2>"${err}" || rc=$?
    # The destination is parsed before the verdict now, because the verdict may
    # need it: with the caller's stderr silenced, the host itself is the only
    # remaining evidence of what went wrong (#630).
    (( rc == 0 )) || host="$(tappaas_scp_target_host "$@" 2>/dev/null || true)"
    if (( rc != 0 )) && _tappaas_is_hostkey_failure "${err}" "${host}"; then
        if [[ -z "${host}" ]]; then
            warn "SCP host key rejected but no destination could be parsed — not re-pinning" >&2
        elif [[ "${TAPPAAS_SSH_NO_REPIN:-0}" == "1" ]]; then
            warn "SSH host key for ${host} changed; TAPPAAS_SSH_NO_REPIN=1 — refusing to re-pin" >&2
        else
            warn "SSH host key for ${BL}${host}${CL} changed (guest recreated or re-instantiated)" >&2
            if tappaas_ssh_repin_host "${host}"; then
                rc=0
                : >"${err}"
                scp "$@" 2>"${err}" || rc=$?
            fi
        fi
    fi
    cat "${err}" >&2
    rm -f "${err}"
    return "${rc}"
}
# Apply a jq filter against a module's installed config and write the result
# back atomically (#207). Always reads in Pattern A or flat, writes in the
# canonical Pattern A form via convert-json-to-config.sh (sourced on demand).
# Usage: jq_module_write <module> <jq-filter> [jq-args...]
# run_with_dots <logfile> <command...> — run a command, print one '.' per line
# of its output, and keep the whole of it in <logfile>.
#
# For sub-command chatter an operator does not read: an image pull, a package
# fetch, a build. The dots say "still working" without the log carrying 150
# lines of blob hashes.
#
# A dot NEVER swallows an error: on a non-zero exit the tail of the log is
# printed, and the command's own status is returned (not tee's). That is the
# property the nix-build version of this pattern already has in
# component-install-lib.sh; this is the same contract, shared.
run_with_dots() {
    local _rwd_log="$1"; shift
    local _rwd_rc=0
    "$@" 2>&1 | tee "${_rwd_log}" | {
        _rwd_dots=0
        # dots only for someone at a terminal; a journal gets nothing
        while IFS= read -r _; do [ -t 1 ] && printf '.' && _rwd_dots=1; done
        [ "${_rwd_dots}" -eq 1 ] && printf '\n'
        true
    }
    _rwd_rc="${PIPESTATUS[0]}"
    if [ "${_rwd_rc}" -ne 0 ]; then
        error "  command failed (rc ${_rwd_rc}) — last lines of ${_rwd_log}:"
        tail -8 "${_rwd_log}" >&2 2>/dev/null || true
    fi
    return "${_rwd_rc}"
}

function jq_module_write() {
  local m="$1"; shift
  local filter="$1"; shift
  local p="${CONFIG_DIR}/${m}.json"
  if [[ "${TAPPAAS_SIMULATE:-}" == "1" ]]; then
    echo "[simulate] write ${p}" >&2
    return 0
  fi
  if [[ ! -f "$p" ]]; then
    error "Module config not found: $p" >&2
    return 1
  fi
  # Source the converter the first time we need it. Prefer the live ~/bin
  # symlink (refreshed by pre-update.sh) and fall back to the repo path.
  # The repo path moved in the c2480cc reorg; this fallback still named the
  # old one, so it only ever worked because the symlink was there — i.e. it
  # was broken precisely in the case it exists for (#570).
  if ! declare -F regroup_to_pattern_a >/dev/null 2>&1; then
    local _cv
    for _cv in "${TAPPAAS_BIN:-/home/tappaas/bin}/convert-json-to-config.sh" \
               "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../manager/site-manager/convert-json-to-config.sh" \
               /home/tappaas/TAPPaaS/src/foundation/tappaas-cicd/manager/site-manager/convert-json-to-config.sh; do
      if [[ -f "$_cv" ]]; then
        # shellcheck disable=SC1090
        . "$_cv" && break
      fi
    done
    declare -F regroup_to_pattern_a >/dev/null 2>&1 \
      || { error "convert-json-to-config.sh not found — required for Pattern A writes" >&2; return 1; }
  fi
  # The temp file sits beside the config, so a full disk fails the write here,
  # and only a non-empty JSON object replaces it (`jq empty` passes a 0-byte
  # file).
  [[ -s "$p" ]] || { error "Module config is empty: $p — restore it from a backup" >&2; return 1; }
  local tmp; tmp="$(mktemp "${p}.new.XXXXXX")" || { error "jq_module_write: cannot create a temp file beside $p" >&2; return 1; }
  chmod --reference="$p" "$tmp" 2>/dev/null
  if normalize_module_config < "$p" \
     | jq "$@" "$filter" \
     | regroup_to_pattern_a > "$tmp" 2>/dev/null \
     && [[ -s "$tmp" ]] && jq -e 'type == "object"' "$tmp" >/dev/null 2>&1; then
    mv "$tmp" "$p"
  else
    rm -f "$tmp"
    error "jq_module_write failed for $m with filter: $filter" >&2
    return 1
  fi
}

# ── the composed field schema (#567) ─────────────────────────────────
#
# Field definitions live with the service that owns them now, across three
# tiers. This returns the path to the COMPOSED view — the single document every
# reader still expects — regenerating it when a tier file is newer.
#
#   TAPPAAS_SCHEMA_FILE   honoured first, so a test can point at a fixture
#   $CONFIG_DIR/module-fields.json   the cache, rebuilt on demand
#
# The cache is a CACHE, not a source: it is derived from the tiers and safe to
# delete. pre-update.sh refreshes it on every update; this function covers the
# window before that has run, and any caller working from a bare checkout.
#
# Nothing on a Proxmox node calls this. Node-side scripts are self-contained —
# they read the module JSON scp'd next to them and carry their own defaults —
# so a node needs neither the repo nor this cache, including during bootstrap.
tappaas_schema_file() {
  if [[ -n "${TAPPAAS_SCHEMA_FILE:-}" ]]; then
    printf '%s' "${TAPPAAS_SCHEMA_FILE}"
    return 0
  fi
  local foundation="${TAPPAAS_FOUNDATION:-/home/tappaas/TAPPaaS/src/foundation}"
  # Off the mothership (a laptop, a CI container) there is no ~tappaas checkout:
  # the tree this library lives in is the one to compose from. On a mothership
  # ~/bin links into that same checkout, so both answers agree.
  if [[ -z "${TAPPAAS_FOUNDATION:-}" && ! -d "${foundation}" ]]; then
    foundation="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." 2>/dev/null && pwd)" || true
  fi
  local composer="${foundation}/tappaas-cicd/scripts/compose-fields.sh"
  local cache="${CONFIG_DIR:-/home/tappaas/config}/module-fields.json"

  # No composer (bare node, or a checkout without tappaas-cicd) — fall back to
  # whatever is already there rather than failing: a stale cache beats none.
  #
  # -f, not -x, and invoked through `bash` below: gating the composer on its
  # executable bit made a tracked-mode slip indistinguishable from "no composer
  # here", so a truncated schema was served silently (#579).
  if [[ ! -f "${composer}" ]]; then
    printf '%s' "${cache}"
    return 0
  fi

  # Every source the composer reads — the catalogues and the tier files of every
  # registered repository, not only foundation's — and site.json, which says
  # which repositories those are. An app module's new fields.json must reach
  # the schema before the next update, or `module add --<field>` refuses it.
  local newest sources=()
  mapfile -t sources < <(bash "${composer}" "${foundation}" --list-sources 2>/dev/null || true)
  [[ ${#sources[@]} -gt 0 ]] || sources=("${foundation}/schemas/module-fields.json" \
      "${foundation}"/*/fields.json "${foundation}"/*/services/*/fields.json)
  sources+=("${CONFIG_DIR:-/home/tappaas/config}/site.json")
  newest="$(find "${sources[@]}" -maxdepth 0 -newer "${cache}" -print -quit 2>/dev/null || true)"
  if [[ ! -s "${cache}" || -n "${newest}" ]]; then
    local tmp why; tmp="$(mktemp "${TMPDIR:-/tmp}/module-fields.XXXXXX.json")"
    if why="$(bash "${composer}" "${foundation}" 2>&1 > "${tmp}")" && [[ -s "${tmp}" ]]; then
      # No rm before the mv. This used to be a symlink and the rm was there
      # to clear it, but mv replaces a symlink just as happily as a file — all
      # the rm added was a window in which the cache did not exist, and five
      # bash readers now resolve through here. mktemp makes the file 0600; the
      # cache is installed config every reader must be able to read.
      chmod 644 "${tmp}" 2>/dev/null || true
      mv "${tmp}" "${cache}" 2>/dev/null || { printf '%s' "${tmp}"; return 0; }
    else
      # >&2 is load-bearing: this function's stdout IS the returned path, and
      # warn() prints to stdout. A composition that fails here leaves readers on
      # a stale or truncated cache, so it must say so somewhere (#579).
      warn "could not compose the module field schema — using ${cache} as-is" >&2
      # The composer's own words: which field, and which two files.
      [[ -n "${why}" ]] && printf '%s\n' "${why}" | sed 's/^/    /' >&2
      rm -f "${tmp}" 2>/dev/null || true
    fi
  fi
  printf '%s' "${cache}"
}

# ── locating a python that can actually validate ──────────────────────
#
# `python3` off PATH is NOT a safe way to find an interpreter with a library.
# update-tappaas is a nix-packaged Python app whose console-script wrapper
# PREPENDS its own bare interpreter's bin to PATH, so every child it spawns —
# validate-site.sh, identity-manager validate.sh, test-fields-schema.sh — resolved
# `python3` to an interpreter with no site-packages and concluded that jsonschema
# was missing. It is not: /run/current-system/sw/bin/python3 has it. That is why
# the probe fired on every update-tappaas run and passed on every hand-run, and
# why it aborted the whole update at tappaas-cicd's pre-update gate.
#
# So resolve an interpreter by CAPABILITY rather than by PATH position: ask each
# candidate whether it can import the module, and take the first that says yes.
# PATH still goes first — a deliberately-chosen python must keep winning.
#
# tappaas_python_with <module>  → echoes an interpreter path, rc 0
#                                 echoes nothing, rc 1 when none can import it
# Diagnostics for the failing case go to TAPPAAS_PYTHON_WHY (never to stdout —
# callers command-substitute this).
# shellcheck disable=SC2034  # read by callers (validate-site.sh, test-fields-schema.sh)
TAPPAAS_PYTHON_WHY=""
tappaas_python_with() {
  local module="${1:?tappaas_python_with <module>}"
  local cand out rc first_rc="" first_out="" first_py=""
  TAPPAAS_PYTHON_WHY=""
  for cand in \
      "$(command -v python3 2>/dev/null || true)" \
      /run/current-system/sw/bin/python3 \
      "${HOME:-/home/tappaas}/.nix-profile/bin/python3" \
      "/etc/profiles/per-user/${USER:-tappaas}/bin/python3" \
      /nix/var/nix/profiles/default/bin/python3 \
      /usr/bin/python3
  do
    [[ -n "${cand}" && -x "${cand}" ]] || continue
    out="$("${cand}" -c "import ${module}" 2>&1)"; rc=$?
    if [[ "${rc}" -eq 0 ]]; then
      printf '%s' "${cand}"
      return 0
    fi
    # Keep the FIRST failure — that is the one the caller would have hit
    # unaided, so it is the one worth reporting.
    if [[ -z "${first_py}" ]]; then
      first_py="${cand}"; first_rc="${rc}"; first_out="${out}"
    fi
  done
  # shellcheck disable=SC2034  # read by callers (validate-site.sh, test-fields-schema.sh)
  if [[ -z "${first_py}" ]]; then
    TAPPAAS_PYTHON_WHY="no python3 found (PATH=${PATH})"
  else
    TAPPAAS_PYTHON_WHY="no python3 can 'import ${module}'; first tried ${first_py} -> exit ${first_rc}: ${first_out:-(no output)} [candidates checked: PATH, /run/current-system/sw/bin, ~/.nix-profile/bin, /etc/profiles/per-user, /nix/var/nix/profiles/default, /usr/bin]"
  fi
  return 1
}

# Validate a module JSON file against module-fields.json schema
# Usage: check_json <json_file> [schema_file]
# Returns: 0 if valid, 1 if errors found
# Outputs: Validation messages to stderr
function check_json() {
  local json_file="$1"
  local schema_file="${2:-$(tappaas_schema_file)}"
  local errors=0
  local warnings=0

  # Check if files exist
  if [ ! -f "$json_file" ]; then
    error "JSON file not found: ${YW}$json_file${CL}"
    return 1
  fi

  if [ ! -f "$schema_file" ]; then
    error "Schema file not found: ${YW}$schema_file${CL}"
    return 1
  fi

  # Parse the JSON file
  local json_content
  if ! json_content=$(jq '.' "$json_file" 2>&1); then
    error "Invalid JSON syntax in ${YW}$json_file${CL}"
    error "       ${json_content}"
    return 1
  fi

  # Pattern C (#161): accept a Pattern-A `config` block (per-service config
  # keyed by the "<module>:<service>" dependency coordinate). Validate its
  # structure, then flatten to the flat internal representation so the rest of
  # validation (field names/types/requiredBy) runs unchanged.
  if echo "$json_content" | jq -e '(.config | type) == "object"' >/dev/null 2>&1; then
    # 1. Every config key must be a declared dependency.
    local undeclared
    undeclared=$(echo "$json_content" | jq -r '
      (.dependsOn // []) as $d | .config | keys[] | select(. as $k | ($d | index($k)) | not)')
    if [[ -n "$undeclared" ]]; then
      while IFS= read -r k; do
        [[ -z "$k" ]] && continue
        error "  config block '${YW}${k}${CL}' is not a declared dependency — add it to dependsOn"
        errors=$((errors + 1))
      done <<< "$undeclared"
    fi
    # 2. No field may appear in both the header and a config block, or in two
    #    config blocks (ambiguous after flattening — the drift #161 prevents).
    local collisions
    #    Except `backup`: it belongs at the top level, a copy an older release
    #    left in a block merges under it on flatten (top level wins), and the
    #    next update moves it — not ambiguous, so not a reason to refuse.
    collisions=$(echo "$json_content" | jq -r '
      [ (del(.config) | keys[]), ((.config // {}) | .[] | keys[]) ]
      | group_by(.) | map(select(length > 1) | .[0]) | .[] | select(. != "backup")' 2>/dev/null)
    if [[ -n "$collisions" ]]; then
      while IFS= read -r f; do
        [[ -z "$f" ]] && continue
        error "  field '${YW}${f}${CL}' is set in both the header and a config block (or in two config blocks) — ambiguous"
        errors=$((errors + 1))
      done <<< "$collisions"
    fi
    # 3. Flatten for the remaining validation.
    json_content=$(echo "$json_content" | normalize_module_config)
  fi

  # Load schema fields
  local schema_fields
  schema_fields=$(jq '.fields' "$schema_file")

  debug "Validating: $json_file"

  # Check fields required by dependencies (requiredBy vs dependsOn)
  local depends_on_json
  depends_on_json=$(echo "$json_content" | jq -c '.dependsOn // []')

  # A module is either VM-backed or container-backed, never both (issue #203).
  if echo "$depends_on_json" | jq -e 'index("cluster:vm") != null and index("cluster:lxc") != null' >/dev/null 2>&1; then
    error "  dependsOn declares both ${YW}cluster:vm${CL} and ${YW}cluster:lxc${CL} — a guest is a VM or a container, not both"
    errors=$((errors + 1))
  fi

  # Fields with a "default" in the schema are never strictly required — the
  # installer can fall back to the default, so only flag fields that have
  # requiredBy but NO default.
  local required_fields
  required_fields=$(echo "$schema_fields" | jq -r --argjson deps "$depends_on_json" '
    to_entries[] |
    select(
      (.value.requiredBy // []) as $rb |
      ($rb | length > 0) and
      ([$rb[] as $r | $deps[] | select(. == $r)] | length > 0) and
      (.value | has("default") | not)
    ) |
    .key')

  for field in $required_fields; do
    if ! echo "$json_content" | jq -e --arg F "$field" 'has($F)' >/dev/null 2>&1; then
      local req_by
      req_by=$(echo "$schema_fields" | jq -r --arg F "$field" --argjson deps "$depends_on_json" '
        .[$F].requiredBy as $rb | [$rb[] as $r | $deps[] | select(. == $r)] | join(", ")')
      error "  Missing field: ${YW}$field${CL} (required by ${req_by})"
      errors=$((errors + 1))
    fi
  done

  # Validate each field present in the JSON
  local json_keys
  json_keys=$(echo "$json_content" | jq -r 'keys[]')

  for key in $json_keys; do
    # Skip documentation fields: `_name` (the convention across TAPPaaS JSON —
    # _README, _note, _comment) and the older `-name`. They are read by people,
    # not by tooling, and a schema that does not know them is not a finding.
    if [[ "$key" == -* || "$key" == _* ]]; then
      continue
    fi

    # Check if field is defined in schema
    if ! echo "$schema_fields" | jq -e --arg K "$key" 'has($K)' >/dev/null 2>&1; then
      warn "  Unknown field: ${YW}$key${CL} (not in schema)"
      warnings=$((warnings + 1))
      continue
    fi

    # Get field value and schema definition
    local value
    value=$(echo "$json_content" | jq -r --arg K "$key" '.[$K]')
    local field_schema
    field_schema=$(echo "$schema_fields" | jq --arg K "$key" '.[$K]')
    local field_type
    field_type=$(echo "$field_schema" | jq -r '.type')

    # Type validation
    case "$field_type" in
      "integer")
        if ! [[ "$value" =~ ^-?[0-9]+$ ]]; then
          error "  Field ${YW}$key${CL}: expected integer, got '${value}'"
          errors=$((errors + 1))
        else
          # Check minimum
          local min
          min=$(echo "$field_schema" | jq -r '.minimum // empty')
          if [ -n "$min" ] && [ "$value" -lt "$min" ]; then
            error "  Field ${YW}$key${CL}: value $value is below minimum $min"
            errors=$((errors + 1))
          fi
          # Check maximum
          local max
          max=$(echo "$field_schema" | jq -r '.maximum // empty')
          if [ -n "$max" ] && [ "$value" -gt "$max" ]; then
            error "  Field ${YW}$key${CL}: value $value exceeds maximum $max"
            errors=$((errors + 1))
          fi
        fi
        ;;

      "string")
        # Check pattern if defined
        local pattern
        pattern=$(echo "$field_schema" | jq -r '.pattern // empty')
        if [ -n "$pattern" ]; then
          if ! [[ "$value" =~ $pattern ]]; then
            error "  Field ${YW}$key${CL}: value '${value}' does not match pattern '${pattern}'"
            errors=$((errors + 1))
          fi
        fi

        # Check format if defined (regexp-based format validation)
        local format
        format=$(echo "$field_schema" | jq -r '.format // empty')
        if [ -n "$format" ]; then
          if ! [[ "$value" =~ $format ]]; then
            error "  Field ${YW}$key${CL}: value '${value}' does not match format '${format}'"
            errors=$((errors + 1))
          fi
        fi

        # Check allowed values if defined
        local allowed_values
        allowed_values=$(echo "$field_schema" | jq -r '.values // empty')
        if [ -n "$allowed_values" ] && [ "$allowed_values" != "null" ]; then
          local valid_values
          valid_values=$(echo "$allowed_values" | jq -r 'keys[]' 2>/dev/null || echo "$allowed_values" | jq -r '.[]' 2>/dev/null)
          local is_valid=0
          for valid in $valid_values; do
            if [ "$value" == "$valid" ]; then
              is_valid=1
              break
            fi
          done
          if [ $is_valid -eq 0 ]; then
            error "  Field ${YW}$key${CL}: invalid value '${value}'"
            error "           Allowed values: ${valid_values//$'\n'/, }"
            errors=$((errors + 1))
          fi
        fi
        ;;
    esac
  done

  # Cross-field validations
  local image_type
  image_type=$(echo "$json_content" | jq -r '.imageType // "clone"')

  # Check imageLocation is present for iso/img types
  if [[ "$image_type" == "iso" || "$image_type" == "img" ]]; then
    if ! echo "$json_content" | jq -e 'has("imageLocation")' >/dev/null 2>&1; then
      error "  Field ${YW}imageLocation${CL} is required when imageType is '${image_type}'"
      errors=$((errors + 1))
    fi
  fi

  # Check HANode is different from node if specified
  local ha_node
  ha_node=$(echo "$json_content" | jq -r '.HANode // empty')
  local node
  node=$(echo "$json_content" | jq -r '.node // empty')
  [[ -z "$node" ]] && node="$(get_node_hostname 0)"
  if [[ -n "$ha_node" ]] && [[ "$ha_node" == "$node" ]]; then
    error "  HANode (${ha_node}) must be different from node (${node})"
    errors=$((errors + 1))
  fi
  # Validate HANode exists among the configured nodes if set (site.json,
  # via get_all_node_hostnames).
  if [[ -n "$ha_node" ]]; then
    local known_nodes
    known_nodes=$(get_all_node_hostnames 2>/dev/null)
    if ! echo "$known_nodes" | grep -qx "$ha_node"; then
      warn "  HANode '${ha_node}' not found among configured nodes (site.json)"
      warnings=$((warnings + 1))
    fi
  fi

  # Check zone references exist in zones.json
  local zones_file="/home/tappaas/config/zones.json"
  if [ -f "$zones_file" ]; then
    for zone_field in zone0 zone1; do
      local zone_value
      zone_value=$(echo "$json_content" | jq -r --arg Z "$zone_field" '.[$Z] // empty')
      if [ -n "$zone_value" ]; then
        if ! jq -e --arg Z "$zone_value" 'has($Z)' "$zones_file" >/dev/null 2>&1; then
          error "  Field ${YW}$zone_field${CL}: zone '${zone_value}' not found in zones.json"
          errors=$((errors + 1))
        fi
      fi
    done
  fi

  # Summary
  if [ $errors -gt 0 ]; then
    error "Validation failed: $errors error(s), $warnings warning(s)"
    return 1
  elif [ $warnings -gt 0 ]; then
    warn "Validation passed with warnings: $warnings warning(s)"
    return 0
  else
    debug "Validation passed: No errors or warnings"
    return 0
  fi
}

# ── a guest that Proxmox has locked (#686) ───────────────────────────
#
# A backup holds a `lock: backup` on the guest for as long as it runs, and
# every qm write — snapshot, reboot, set — is refused while it is there. That
# is not a fault: it is two schedules meeting. Treating it as one cost two
# modules a night's update, reported as FAILED although both had updated
# correctly, with "manual intervention required" for nothing.
#
# `qm unlock` is NOT the answer for a live backup: it would clear a lock the
# backup still needs. The answer is to wait, and then to defer.

# The lock a guest currently holds (backup, snapshot, migrate, …), or empty.
vm_lock_holder() {
    local vmid="$1" node="$2"
    [[ -n "${vmid}" && -n "${node}" ]] || return 0
    ssh -o BatchMode=yes -o ConnectTimeout=10 "root@${node}.${MGMT:-mgmt}.internal" \
        "qm config ${vmid} 2>/dev/null | sed -n 's/^lock: //p'" 2>/dev/null | head -1 | tr -d '[:space:]'
}

# Wait for <vmid> on <node> to become unlocked, up to <timeout> seconds
# (default 600). rc 0 = free, rc 1 = still locked, and the holder is named.
wait_for_vm_unlock() {
    local vmid="$1" node="$2" timeout="${3:-600}" waited=0 holder
    holder="$(vm_lock_holder "${vmid}" "${node}")"
    [[ -n "${holder}" ]] || return 0
    info "  VM ${vmid} is locked (${holder}) — waiting up to $((timeout / 60))m for it to finish"
    while [[ -n "${holder}" && "${waited}" -lt "${timeout}" ]]; do
        sleep 15; waited=$((waited + 15))
        holder="$(vm_lock_holder "${vmid}" "${node}")"
    done
    if [[ -z "${holder}" ]]; then
        info "  ${GN:-}✓${CL:-} VM ${vmid} is free again (waited ${waited}s)"
        return 0
    fi
    warn "  VM ${vmid} is still locked (${holder}) after ${waited}s"
    return 1
}

# The cluster node currently holding <vmid>, or empty (#695).
#
# A test fixture whose config is gone but whose guest survived is invisible to
# anything that looks up modules by config — and that is exactly how an orphan
# outlives run after run until the next one fails on "VMID already exists".
# Finding it needs the cluster, not config/.
vm_node_holding() {
    local vmid="$1" n
    [[ -n "${vmid}" ]] || return 0
    for n in $(tappaas_cluster_nodes "${CONFIG_DIR}" 2>/dev/null); do
        if ssh -o BatchMode=yes -o ConnectTimeout=8 "root@${n}.${MGMT:-mgmt}.internal" \
                "qm config ${vmid} >/dev/null 2>&1"; then
            printf '%s' "${n}"; return 0
        fi
    done
    return 0
}

# ── Re-run a guest's one-shot units only when their inputs changed ──────────
# A module's update.sh re-runs one-shot units on its guest (seeding, service
# registration, credential wiring) so that a changed owner, endpoint or secret
# is applied. Restarting them on every update cost a sweep its waits on nights
# when nothing changed. What such a unit reads is its own definition, the
# guest's /etc/secrets and the rendered module config beside its .nix, so they
# are hashed after each run. The next update restarts the unit only when that
# hash differs, when the unit is not active and successful, or when its last run
# is a week old (anything the hash cannot see, such as an application's own
# database, is put right at least that often).
#
# The guest side, run as root with the unit names as arguments. Prints one
# "RAN <unit>" / "SKIP <unit>" line per unit, or "FAIL <unit>" and exits 1.
# UNIT_INPUTS_DIR and UNIT_INPUT_PATHS exist for the tests.
_UNITS_ON_CHANGE_SH='
d="${UNIT_INPUTS_DIR:-/var/lib/tappaas/unit-inputs}"
paths="${UNIT_INPUT_PATHS:-/etc/secrets /etc/nixos}"
mkdir -p "$d" && chmod 0700 "$d" || exit 1
inputs() {
    { systemctl cat "$1" 2>/dev/null
      for p in $paths; do
          [ -d "$p" ] && find "$p" -maxdepth 1 -type f ! -name "*.nix" -print 2>/dev/null
      done | LC_ALL=C sort | while IFS= read -r f; do sha256sum "$f"; done
    } | sha256sum | cut -d" " -f1
}
ran=""
for u in "$@"; do
    if [ "$(systemctl show -p ActiveState --value "$u" 2>/dev/null)" = active ] \
        && [ "$(systemctl show -p Result --value "$u" 2>/dev/null)" = success ] \
        && [ -f "$d/$u" ] && [ -n "$(find "$d/$u" -mtime -7 2>/dev/null)" ] \
        && [ "$(cat "$d/$u")" = "$(inputs "$u")" ]; then
        echo "SKIP $u"; continue
    fi
    if ! systemctl restart "$u"; then rm -f "$d/$u"; echo "FAIL $u"; exit 1; fi
    ran="$ran $u"; echo "RAN $u"
done
# Stamped once all have run: a later unit may write a file an earlier one hashes.
for u in $ran; do inputs "$u" > "$d/$u"; done
'

# restart_units_on_change <host> <unit>... — on tappaas@<host>, restart each unit
# in order unless its inputs are unchanged (see above). Prints the guest's
# RAN/SKIP/FAIL lines; fails when a restart failed or the guest was unreachable.
restart_units_on_change() {
    local host="$1"; shift
    [[ $# -gt 0 ]] || return 0
    local u
    for u in "$@"; do
        [[ "${u}" =~ ^[A-Za-z0-9@_.:-]+$ ]] || { warn "restart_units_on_change: not a unit name: ${u}"; return 1; }
    done
    printf '%s' "${_UNITS_ON_CHANGE_SH}" | ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
        -o LogLevel=ERROR -o BatchMode=yes "tappaas@${host}" "sudo -n sh -s -- $*"
}
