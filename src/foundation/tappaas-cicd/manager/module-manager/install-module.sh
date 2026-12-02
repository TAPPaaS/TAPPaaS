#!/usr/bin/env bash
#
# TAPPaaS Module Installer with Dependency Management
#
# Installs a TAPPaaS module by validating its JSON configuration,
# checking that all declared dependencies are satisfied, calling
# each dependency's install-service.sh script, and then running
# the module's own install.sh.
#
# Usage: install-module.sh <module-name> [--variant <name>] [--<field> <value>]...
#
# Arguments:
#   module-name   Name of the module to install (must have a
#                 <module-name>.json in the current directory)
#
# Options:
#   --variant <name>   Install a variant of the module (see copy-update-json.sh)
#   --instance <name>  Name the instance: config/<name>.json instead of the default
#                      <module>[-<environment>].json (ADR-026 D6.4)
#                      (there is no --force: an already-deployed module is
#                      updated with `module-manager module update`, or replaced
#                      with --reinstall — ADR-020 v0.10 D5, #453)
#   --reinstall        Delete the existing deployment first (delete-module.sh
#                      --force), then install fresh. Use when a previous install
#                      left a partial/broken deployment behind (issue #301).
#   --<field> <value>  Override a JSON field (passed to copy-update-json.sh)
#   -h, --help         Show this help message
#
# Examples:
#   install-module.sh vaultwarden
#   install-module.sh litellm --node tappaas2
#   install-module.sh openwebui --variant staging
#   install-module.sh openwebui --variant dev --zone0 srv-dev --vmid 315
#
# The script performs these steps:
#   1. Checks the module is not already installed (unless
#      --reinstall, which first deletes the existing deployment)
#   2. Copies and validates the module JSON config (variant-aware)
#   3. Checks that every dependsOn service is provided by an installed module
#   4. Validates that the module has service scripts for each service it provides
#   5. Iterates dependsOn and calls each provider's install-service.sh
#   6. Calls the module's own install.sh (if present in the module directory)
#

set -euo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_NAME
readonly CONFIG_DIR="/home/tappaas/config"

# shellcheck source=common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
# A module's own controllers and managers (ADR-035 D5): beside this script in
# the checkout, else linked into ~/bin (lib/*.sh are). Absent — a mothership not
# yet refreshed to it — a module that declares components cannot register them.
# Stack credentials (ADR-054 D5): a Stack manager's credentials from the
# modules it manages. Absent on a mothership not yet refreshed: nothing to hand.
_sc_lib="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../lib/stack-credentials.sh"
[[ -r "${_sc_lib}" ]] || _sc_lib="/home/tappaas/bin/stack-credentials.sh"
if [[ -r "${_sc_lib}" ]]; then
    # shellcheck source=../../lib/stack-credentials.sh
    . "${_sc_lib}"
else
    stack_credentials_after_install() { return 0; }
    stack_credentials_before_delete() { return 0; }
fi
_cpc_lib="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../lib/control-plane-components.sh"
[[ -r "${_cpc_lib}" ]] || _cpc_lib="/home/tappaas/bin/control-plane-components.sh"
if [[ -r "${_cpc_lib}" ]]; then
    # shellcheck source=../../lib/control-plane-components.sh
    . "${_cpc_lib}"
else
    cpc_register() { error "control plane: ${_cpc_lib} is missing — refresh the control plane first"; return 1; }
    cpc_unregister() { return 0; }
fi

# #533: managers run as the tappaas operator, never root — under sudo, SSH
# resolves identity from /root/.ssh and fails (ADR-018). Refuse root up front.
tappaas_require_operator

# ── Usage ────────────────────────────────────────────────────────────

usage() {
    cat << EOF
Usage: ${SCRIPT_NAME} <module-name> [--variant <name>] [--<field> <value>]...

Install a TAPPaaS module with dependency validation and service wiring.

Arguments:
    module-name              Name of the module (expects ./<module-name>.json)

Options:
    --environment <name>     Target environment. Drives the VM name
                             (<module> in the default env, else <module>-<env>)
                             and zone0 (the zone in zones.json naming that
                             environment). Site-scoped modules (the foundation
                             stack) may ONLY be installed into 'mgmt'.
    --variant <name>         DEPRECATED alias for --environment (compat period).
                             --environment wins if both are given.
    --allow-fork             Permit a site-scoped module from a non-official
                             source (scope/source lint override).
    --no-rollback            Keep a failed install in place for inspection
                             (default: remove what the run created)
    --reinstall              Delete the existing deployment first, then install
                             fresh (delete-module.sh --force, then install)
    --<field> <value>        Override a JSON field value
    -h, --help               Show this help message

Environment / zone resolution:
    * --environment given          → use it.
    * else scope:site (the foundation stack) → 'mgmt'.
    * else                         → the default environment (single non-mgmt
                                      env / site name); else today's behaviour.
    zone0: explicit .zone0 in the JSON wins; else the environment's own zone
    (the Service zone naming it in zones.json); else resolve_default_zone()
    (back-compat). An explicit zone0 may be a shared service zone that lists the
    environment (--zone0 srvWork); one that does not list it is refused.

Examples:
    ${SCRIPT_NAME} vaultwarden
    ${SCRIPT_NAME} litellm --node tappaas2
    ${SCRIPT_NAME} nextcloud --environment foo
    ${SCRIPT_NAME} openwebui --variant staging
    ${SCRIPT_NAME} identity --reinstall
    ${SCRIPT_NAME} homeassistant --reinstall
EOF
}

# ── Default-zone resolution (ADR-007 S6 N6) ───────────────────────────
#
# Resolve the zone for a module whose JSON declares no explicit zone0. The
# default zone is the TAPPaaS system's default-environment zone (= the system
# name <N>), NOT mgmt. Resolution order:
#
#   1. explicit .zone0 in the module JSON          (handled by the caller — wins)
#   2. site.json '.defaultEnvironment' (pre-#426: '.name')  (when site.json exists
#                                                    AND that zone exists in zones.json)
#   3. the single non-mgmt environment's zone (the zone naming it)
#                                                  (when exactly one such env exists)
#   4. fall back to "mgmt" (today's behaviour)     (pre-cutover: no site.json /
#                                                    environments yet) — with a warn
#
# Echoes the resolved zone name. Reads only ${CONFIG_DIR}; never mutates state.
resolve_default_zone() {
    local zones_file="${CONFIG_DIR}/zones.json"
    local site_file="${CONFIG_DIR}/site.json"
    local env_dir="${CONFIG_DIR}/environments"

    # (2) site.json .defaultEnvironment (pre-#426: .name), when it names a zone that exists in zones.json.
    if [[ -f "$site_file" ]]; then
        local site_name
        site_name="$(jq -r '.defaultEnvironment // .name // empty' "$site_file" 2>/dev/null)"
        if [[ -n "$site_name" && "$site_name" != "mgmt" ]]; then
            if [[ -f "$zones_file" ]] && \
               jq -e --arg z "$site_name" 'has($z)' "$zones_file" >/dev/null 2>&1; then
                printf '%s\n' "$site_name"
                return 0
            fi
        fi
    fi

    # (3) exactly one non-mgmt environment → its zone (the zone naming it, #865).
    if [[ -d "$env_dir" ]]; then
        local f base zone count=0 only_zone=""
        for f in "$env_dir"/*.json; do
            [[ -e "$f" ]] || continue
            base="$(basename "$f" .json)"
            [[ "$base" == "mgmt" ]] && continue
            zone="$(environment_zone "$base" "$zones_file")" || zone=""
            count=$((count + 1))
            only_zone="$zone"
        done
        if [[ "$count" -eq 1 && -n "$only_zone" ]]; then
            printf '%s\n' "$only_zone"
            return 0
        fi
    fi

    # (4) pre-cutover fallback — preserve today's behaviour.
    warn "  No default zone resolvable (no site.json/zones.json match and not exactly one non-mgmt environment) — falling back to 'mgmt'. Set an explicit zone0, or bootstrap site.json + environments to enable default-zone placement." >&2
    printf '%s\n' "mgmt"
    return 0
}

# ── Environment helpers (ADR-007 P5) ──────────────────────────────────
#
# The default environment is the single non-mgmt environment / site name <N>.
# These helpers REUSE the same sources resolve_default_zone() uses (site.json
# '.name' and the single non-mgmt environments/*.json), so default-env and
# default-zone resolution stay unified — environment selection and zone
# selection cannot disagree.

# Echo the name of the default (non-mgmt) environment, or empty if none is
# resolvable. Resolution order mirrors resolve_default_zone():
#   1. site.json '.defaultEnvironment' (pre-#426: '.name')  (when it names an
#                                          existing env file, or no environments dir yet)
#   2. the single non-mgmt environment   (when exactly one such env file exists)
# ── Per-Environment hosts (ADR-054 D3) ─────────────────────────────────
# The instance name a module has in an environment: <module>-<env>, except in
# the default environment and mgmt, where it is the module's own name.
instance_in_environment() {
    local mod="$1" env="$2" def="$3"
    if [[ -z "${env}" || "${env}" == "mgmt" || "${env}" == "${def}" ]]; then
        printf '%s\n' "${mod}"
    else
        printf '%s\n' "${mod}-${env}"
    fi
}

# True when the module's catalogue JSON is a foundation module declared per
# Environment. Arguments: <module>.
module_is_per_environment_foundation() {
    local rm="${TAPPAAS_RESOLVE_MODULE:-/home/tappaas/bin/resolve-module.sh}" j
    [[ -x "${rm}" ]] || rm="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/resolve-module.sh"
    j="$("${rm}" "$1" --config-dir "${CONFIG_DIR}" --field json 2>/dev/null)" || return 1
    [[ -f "${j}" ]] || return 1
    jq -e '(.stack // "") == "foundation" and (.scope // "") == "environment"' "${j}" >/dev/null 2>&1
}

# Install, in <env>, every per-Environment foundation module the deployed
# module depends on and that is not there yet, and point an application module
# hosted on one at its instance. Arguments: <effective-module> <env> <default-env>.
ensure_environment_hosts() {
    local mod="$1" env="$2" def="$3" cfg="${CONFIG_DIR}/$1.json" dep prov inst
    [[ -f "${cfg}" ]] || return 0
    # An application module on a per-Environment host: node/vmname name the
    # module (env-control); the instance in this environment is the host. First,
    # so the host's install already finds its dependent pointed at it.
    local kind node
    kind="$(jq -r '.kind // ""' "${cfg}")"
    node="$(jq -r '.node // ""' "${cfg}")"
    if [[ "${kind}" == "application" && -n "${node}" ]] && module_is_per_environment_foundation "${node}"; then
        inst="$(instance_in_environment "${node}" "${env}" "${def}")"
        if [[ "${node}" != "${inst}" || "$(jq -r '.vmname // ""' "${cfg}")" != "${inst}" ]]; then
            jq --arg h "${inst}" '.node = $h | .vmname = $h' "${cfg}" > "${cfg}.tmp" && mv "${cfg}.tmp" "${cfg}"
            info "  runs on ${BL}${inst}${CL} (the ${node} of '${env}')"
        fi
    fi
    for dep in $(jq -r '(.dependsOn // [])[]' "${cfg}" 2>/dev/null); do
        prov="${dep%%:*}"
        module_is_per_environment_foundation "${prov}" || continue
        inst="$(instance_in_environment "${prov}" "${env}" "${def}")"
        if [[ -f "${CONFIG_DIR}/${inst}.json" ]]; then
            debug "  ${dep}: ${inst} is installed in '${env}'"
        else
            info "  ${dep}: '${env}' has no ${prov} yet — installing ${BL}${inst}${CL} first"
            "${TAPPAAS_INSTALL_MODULE:-$(readlink -f "${BASH_SOURCE[0]}")}" "${prov}" --environment "${env}" \
                || { error "  installing ${inst} in '${env}' failed"; return 1; }
        fi
    done
    return 0
}

resolve_default_environment() {
    local site_file="${CONFIG_DIR}/site.json"
    local env_dir="${CONFIG_DIR}/environments"

    # (1) site.json .defaultEnvironment (the default-env name per S6/N6; pre-#426: .name).
    if [[ -f "$site_file" ]]; then
        local site_name
        site_name="$(jq -r '.defaultEnvironment // .name // empty' "$site_file" 2>/dev/null)"
        if [[ -n "$site_name" && "$site_name" != "mgmt" ]]; then
            printf '%s\n' "$site_name"
            return 0
        fi
    fi

    # (2) exactly one non-mgmt environment file → its name.
    if [[ -d "$env_dir" ]]; then
        local f base count=0 only=""
        for f in "$env_dir"/*.json; do
            [[ -e "$f" ]] || continue
            base="$(basename "$f" .json)"
            [[ "$base" == "mgmt" ]] && continue
            count=$((count + 1))
            only="$base"
        done
        if [[ "$count" -eq 1 ]]; then
            printf '%s\n' "$only"
            return 0
        fi
    fi

    # No default environment resolvable (pre-cutover / multi-env ambiguity).
    printf '%s\n' ""
    return 0
}

# Echo the zone for a given environment name: its own zone, the one in
# zones.json naming it as a string (environment_zone, #865) — never a shared
# service zone listing it (#876). Echoes empty if the environment file is absent
# or no single zone names it (caller falls back to resolve_default_zone).
resolve_zone_for_environment() {
    local env="$1"
    local env_file="${CONFIG_DIR}/environments/${env}.json"
    local zone=""
    # mgmt is the control plane: its zone is mgmt, file or not — the bootstrap
    # installs foundation modules before environment-manager has written it (#349).
    if [[ -f "$env_file" ]]; then
        zone="$(environment_zone "$env")" || zone=""
    fi
    [[ -z "$zone" && "${env}" == mgmt ]] && zone="mgmt"
    printf '%s\n' "$zone"
}

# True when the module (in the current directory) declares a `kind` that is NOT
# a guest — machine, application, device (ADR-022f). Such a module has no VM, so
# it must get no computed vmname: `module list` matches vmname against the
# cluster's VMs, and a machine carrying one would be shown as whatever VM happens
# to share its name (ADR-026 D6.3 — vmname names a VM, nothing else). Modules
# without a kind keep the old behaviour.
module_is_not_a_guest() {
    jq -e '(.kind // "") as $k | ($k == "machine" or $k == "application" or $k == "device")' \
        "./${module}.json" >/dev/null 2>&1
}

# True if a module config for <module> already exists in CONFIG_DIR (the
# installed marker). Used for the foundation single-instance guard — offline,
# config-only (never probes the cluster).
module_config_exists() {
    [[ -f "${CONFIG_DIR}/${1}.json" ]]
}

# ── Rollback of a failed install (#584) ──────────────────────────────
#
# An `add` that aborts after Step 2 used to leave the deployed config behind,
# and with it a half-installed module that `module update` would then try to
# converge. What this run created, this run removes: the whole deployment when
# the VM is ours too, otherwise the config we wrote. Anything that existed
# before is never touched, and --no-rollback keeps it all for inspection.
INSTALL_MODULE_NAME=""     # effective name, set once the config is written
INSTALL_CREATED_VM=false   # this run created the VM
INSTALL_VMID=""            # the module's VMID, recorded before Step 5 creates it
INSTALL_VM_BEFORE=true     # whether that VM already existed then (true = never ours)
INSTALL_NO_ROLLBACK=false

# The VMID a module config records: top-level, as every current module writes it,
# or inside .config on the older nested shape. `(.config // .).vmid` read the
# config BLOCK whenever one existed — nearly every module has one — so the VMID
# was always empty and a failed install could never tell it had created a VM.
module_config_vmid() {
    jq -r '.vmid // .config.vmid // empty' "$1" 2>/dev/null || true
}

# A module's JSON names its guest's VM id, so a second instance of it
# (vaultwarden-test beside vaultwarden) asked for an id already in use, and
# Create-TAPPaaS-VM refused it. The ids in use: every guest on the cluster and
# every deployed config but <this one>. One per line; rc 1 when the cluster
# cannot be read (the caller then keeps the module's own id).
cluster_vmids() {
    ssh -n -o ConnectTimeout=5 -o BatchMode=yes root@"$(get_node_fqdn 0)" \
        "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
        | jq -r '.[].vmid' 2>/dev/null | grep -E '^[0-9]+$'
}

used_vmids() {
    local this="$1" ids f
    ids="$(cluster_vmids)" || return 1
    {
        printf '%s\n' "${ids}"
        for f in "${CONFIG_DIR}"/*.json; do
            [[ -e "${f}" && "${f}" != "${this}" ]] || continue
            module_config_vmid "${f}"
        done
    } | grep -E '^[0-9]+$' | sort -un
}

# <base> when no guest or config uses it, else the next id up that is free.
# The ids in use come on stdin.
next_free_vmid() {
    local n="$1" used
    used="$(cat)"
    while grep -qx "${n}" <<<"${used}"; do n=$((n + 1)); done
    printf '%s\n' "${n}"
}

rollback_failed_install() {
    local rc=$?
    [[ "${rc}" -ne 0 ]] || return 0
    [[ -n "${INSTALL_MODULE_NAME}" ]] || return 0
    if [[ "${INSTALL_NO_ROLLBACK}" == true ]]; then
        warn "Install failed — leaving '${INSTALL_MODULE_NAME}' in place (--no-rollback)."
        warn "  Remove it with: module-manager module delete ${INSTALL_MODULE_NAME} --remove"
        return 0
    fi
    echo "" >&2
    warn "Install failed — removing what this run created."
    # Its controllers and managers (ADR-035 D5): an entry another instance
    # still uses keeps its links; one only this instance had goes with it.
    cpc_unregister "${INSTALL_MODULE_NAME}" >/dev/null 2>&1 || true
    # A failure INSIDE Step 5 — a service after cluster:vm, such as network:nat —
    # ends the run before INSTALL_CREATED_VM is set, so ask the cluster instead: a
    # VM that was not there before and is there now is this run's. Asking only the
    # flag left such a VM running while this said "nothing half-installed is left".
    if [[ "${INSTALL_CREATED_VM}" != true && "${INSTALL_VM_BEFORE:-true}" == false && -n "${INSTALL_VMID:-}" ]] \
       && vm_exists_on_cluster "${INSTALL_VMID}" "$(get_node_fqdn 0)" >/dev/null 2>&1; then
        INSTALL_CREATED_VM=true
    fi
    if [[ "${INSTALL_CREATED_VM}" == true ]]; then
        warn "  Deleting the VM and config of '${INSTALL_MODULE_NAME}'..."
        local _rb_out _rb_l
        if _rb_out="$(/home/tappaas/bin/delete-module.sh "${INSTALL_MODULE_NAME}" --force 2>&1)"; then
            info "  ${GN}✓${CL} '${INSTALL_MODULE_NAME}' removed — the site is as it was"
        else
            # Say what is left, not only that the removal complained: a delete
            # that took the VM and the config but stumbled on a later part (a
            # route, a DNS entry) read as "could not remove" with nothing to go on.
            if [[ ! -f "${CONFIG_DIR}/${INSTALL_MODULE_NAME}.json" ]] && { [[ -z "${INSTALL_VMID:-}" ]] \
                   || ! vm_exists_on_cluster "${INSTALL_VMID}" "$(get_node_fqdn 0)" >/dev/null 2>&1; }; then
                warn "  '${INSTALL_MODULE_NAME}': its VM and config are gone, but the removal reported a problem:"
            else
                error "  Could not remove '${INSTALL_MODULE_NAME}' — do it by hand: module-manager module delete ${INSTALL_MODULE_NAME} --remove. It said:"
            fi
            while IFS= read -r _rb_l; do warn "    ${_rb_l}"; done < <(sed 's/\x1b\[[0-9;]*m//g' <<<"${_rb_out}" | grep -v '^[[:space:]]*$' | tail -n 6)
        fi
    else
        rm -f "${CONFIG_DIR}/${INSTALL_MODULE_NAME}.json" "${CONFIG_DIR}/${INSTALL_MODULE_NAME}.json.orig" "${CONFIG_DIR}/${INSTALL_MODULE_NAME}.json.operator"
        info "  ${GN}✓${CL} Deployed config of '${INSTALL_MODULE_NAME}' removed — nothing half-installed is left"
    fi
    warn "  Fix the cause and run the install again."
}

# ── Main ─────────────────────────────────────────────────────────────


# The module's health rules (<module>-health.json beside its JSON): merged into
# what the site runs, keeping what the site edited; a changed set recalculates
# health at once. Never stops the caller.
health_rules_merge() {
    local mod="$1"
    command -v health-manager >/dev/null 2>&1 || return 0
    health-manager rules merge --origin "${mod}" --apply >/dev/null 2>&1 \
        || warn "  the health rules of ${mod} did not merge cleanly — health-manager rules merge --origin ${mod} shows why"
}

main() {
    # Handle help flag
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

    info "${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${BOLD}║  TAPPaaS Module Install: ${BL}${module}${CL}"
    info "${BOLD}╚══════════════════════════════════════════════╝${CL}"

    # Parse options: extract --reinstall (consumed here) and capture
    # --variant (needed for the early existence check). All other arguments are
    # passed through unchanged to copy-update-json.sh, which reads "$@" when
    # sourced.
    local reinstall=false
    local variant=""
    local environment=""
    local environment_explicit=false
    local env_user_specified=false   # user named an env via --environment or --variant
    local instance=""                # ADR-026 D6.4: an explicit instance name
    local allow_fork=false
    local -a passthru=()
    shift  # drop the module name; re-added below
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --force)
                die "install-module.sh has no --force. An already-deployed module takes the release forward with 'module-manager module update ${1:-<module>}' (local modifications survive), or is replaced with --reinstall."
                ;;
            --no-rollback)
                INSTALL_NO_ROLLBACK=true
                ;;
            --reinstall)
                reinstall=true
                ;;
            --allow-fork)
                allow_fork=true
                ;;
            --instance)
                instance="${2:-}"
                [[ -n "${instance}" ]] || die "--instance requires a name"
                instance_name_ok "${instance}" \
                    || die "--instance '${instance}': not a usable instance name (a DNS label — lowercase letters, digits, hyphens — and not a name config/ already uses)"
                if [[ $# -ge 2 ]]; then shift; fi
                ;;
            --environment)
                environment="${2:-}"
                environment_explicit=true
                env_user_specified=true
                if [[ $# -ge 2 ]]; then shift; fi
                ;;
            --variant)
                # Deprecated alias for --environment (compat). --environment
                # wins; only adopt the variant value if no --environment given.
                variant="${2:-}"
                env_user_specified=true
                if [[ $# -ge 2 ]]; then shift; fi
                ;;
            *)
                passthru+=("$1")
                ;;
        esac
        shift
    done

    # --environment wins over --variant. If only --variant was given, treat it
    # as the environment name (the deprecated alias) — but keep the old variant
    # registry path working by ALSO forwarding --variant when no --environment
    # was explicitly given (back-compat for registered variants).
    if [[ "${environment_explicit}" == false && -n "${variant}" ]]; then
        # Deprecated --variant alias → environment, registry-free P5 path.
        environment="${variant}"
        warn "  --variant is deprecated; treating '--variant ${variant}' as '--environment ${variant}'"
    fi
    # ${variant} is consumed above (deprecated alias → environment) and is dead
    # from here on: the P5 environment path is registry-free, and dependency
    # resolution takes ${environment} as resolved in Step 0.
    #
    # LOAD-BEARING (#438): this used to read `variant=""` and forward THAT to
    # resolve_provider_module in Steps 3 and 5, so every consumer resolved its
    # dependencies against the shared provider no matter which environment it
    # was being installed into — silently wrong where a shared provider also
    # existed, a hard "provider not installed" where only the environment's did.

    # ── Step 0: Classify scope/source and resolve the target environment ──
    info "${BOLD}Step 0: Classify (scope/source) and resolve environment${CL}"

    # Locate the module SOURCE. The current directory wins (back-compat: run from
    # the module dir), otherwise resolve it from the repository catalogs (ADR-004)
    # so `module-manager add <module>` works from ANY directory. resolve-module.sh
    # searches every site.json repository's module-catalog.json (by moduleName or
    # legacyName) and WARNS on a name clash across repos.
    if [[ ! -f "./${module}.json" ]]; then
        local _rm="/home/tappaas/bin/resolve-module.sh"
        [[ -x "${_rm}" ]] || _rm="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/resolve-module.sh"
        local _mdir
        _mdir="$("${_rm}" "${module}" --config-dir "${CONFIG_DIR}" --field dir)" \
            || die "Module '${module}' not found: no ./${module}.json in the current directory and not in any repository catalog (check 'site.json .repositories')."
        info "  Located '${module}' via repository catalog → ${BL}${_mdir}${CL}"
        cd "${_mdir}" || die "Cannot enter resolved module directory: ${_mdir}"
    fi

    # The authored module JSON in the module directory (cwd) is the source of
    # truth for stack, hence scope (and any pinned source). Read it before
    # copying anything.
    local source_json="./${module}.json"
    [[ -f "${source_json}" ]] || die "Source module config not found: ${source_json} (run install-module.sh from the module directory)"

    # Scope/source lint (ADR-007b, ADR-022e). Site-scoped modules MUST be
    # source:official unless --allow-fork; community modules warn (non-fatal). The
    # lint is the authority on the enum values, so install fails fast on a bad
    # classification.
    local lint_cmd="/home/tappaas/bin/validate-module-tier-source.sh"
    if [[ ! -x "${lint_cmd}" ]]; then
        # Fall back to the script alongside this one (e.g. when run from the repo
        # without the ~/bin symlinks installed).
        lint_cmd="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/validate-module-tier-source.sh"
    fi
    local -a lint_args=("${source_json}")
    [[ "${allow_fork}" == true ]] && lint_args+=("--allow-fork")
    if ! "${lint_cmd}" "${lint_args[@]}"; then
        die "scope/source lint failed for ${module} — fix the classification (or pass --allow-fork for a site-scoped fork)"
    fi

    # A paid module installs only with a licence that lists it.
    # The module is named by its directory: the licence lists modules, not instances.
    licence_gate "${source_json}" "$(basename "$(pwd)")" install "$(pwd)" \
        || die "${module} is not installed: no licence for it"

    # Scope is derived from the stack (ADR-022e v1.1, #676): the foundation stack
    # is site-scoped, everything else environment-scoped.
    local scope
    scope="$(module_scope_of "${source_json}")"
    info "  scope=${BL}${scope}${CL} (stack: $(jq -r '.stack // "-"' "${source_json}"))"

    # Environment resolution (ADR-007 P5):
    #   explicit --environment → use it; else scope:site → mgmt; else the
    #   default environment (single non-mgmt env / site name); else "" (back-compat,
    #   meaning "no environment selected" — behaves like a vanilla legacy install).
    local default_env
    default_env="$(resolve_default_environment)"
    if [[ -z "${environment}" ]]; then
        if [[ "${scope}" == "site" ]]; then
            environment="mgmt"
        elif [[ -n "${default_env}" ]]; then
            environment="${default_env}"
        else
            environment=""   # nothing resolvable → legacy/no-env path
        fi
    fi
    if [[ -n "${environment}" ]]; then
        info "  environment=${BL}${environment}${CL} (default environment: ${default_env:-<none>})"
    else
        info "  no environment selected — legacy/no-env install (back-compat)"
    fi

    # A site-scoped module installs in mgmt (ADR-022e D3). Checked before the
    # existence test below so it gets this specific error rather than a generic
    # not-registered. It is NOT single-instance (D4, #676): a site-scoped module
    # may have several named instances, as the satellite does. Installing the
    # same instance twice is refused for every module by Step 1.
    if [[ "${scope}" == "site" && -n "${environment}" && "${environment}" != "mgmt" ]]; then
        die "Site-scoped modules (the foundation stack) can only be installed in the 'mgmt' environment (got '${environment}')"
    fi
    # A foundation module declared per Environment (ADR-054 D3: env-control)
    # serves one Environment; mgmt has the mothership instead.
    if [[ "$(jq -r '.stack // ""' "${source_json}")" == "foundation" && "${scope}" == "environment" ]]; then
        [[ -n "${environment}" && "${environment}" != "mgmt" ]] \
            || die "'${module}' is installed once per Environment, and not in mgmt: name one with --environment"
    fi

    # Reject an explicitly-named environment that does not exist (fail fast, before
    # any resource is touched, so a typo cannot create a stray deployment). A
    # user-named environment (via --environment or the deprecated --variant alias)
    # must resolve to a real one: 'mgmt' or a config/environments/<env>.json file.
    # The auto-resolved default environment is exempt — only an explicit name is
    # validated here.
    if [[ "${env_user_specified}" == true && -n "${environment}" && "${environment}" != "mgmt" ]]; then
        if [[ ! -f "${CONFIG_DIR}/environments/${environment}.json" ]]; then
            die "Environment '${environment}' is not registered (no config/environments/${environment}.json). Create it with environment-manager."
        fi
    fi

    # Compute the effective module name and VM name from the environment.
    # No suffix when: no environment selected (legacy), the environment IS the
    # default environment, or it is 'mgmt' (foundation default). Otherwise the
    # name is <module>-<environment>.
    local effective_module="${module}"
    local computed_vmname="${module}"
    if [[ -n "${environment}" \
          && "${environment}" != "mgmt" \
          && ( -z "${default_env}" || "${environment}" != "${default_env}" ) ]]; then
        effective_module="${module}-${environment}"
        computed_vmname="${module}-${environment}"
    fi
    # ADR-026 D6.4: an explicit instance name replaces the default. The config is
    # config/<instance>.json; a VM is named after its instance, as a machine is
    # named for itself (ADR-022f D2). The module stays identified by .moduleSource.
    if [[ -n "${instance}" ]]; then
        effective_module="${instance}"
        computed_vmname="${instance}"
    fi
    if module_is_not_a_guest; then
        info "  effective module name = ${BL}${effective_module}${CL} (no VM: not a guest)"
    else
        info "  effective module name = ${BL}${effective_module}${CL}; vmname = ${BL}${computed_vmname}${CL}"
    fi

    # ── Step 1: Check module not already installed ───────────────────
    info "${BOLD}Step 1: Check module not already installed${CL}"

    # The installed-marker is the config JSON in CONFIG_DIR, which Step 2
    # overwrites — so check before copying. Environment builds use the suffixed
    # name (<module>-<environment>.json).
    local precheck_module="${effective_module}"

    if [[ "${reinstall}" == true ]]; then
        # --reinstall: tear down any existing deployment first, then install
        # fresh. Decide on config presence (not module_exists, which also probes
        # the cluster) so a partial install — config written but VM/services left
        # half-wired (issue #301) — is still fully cleaned up before re-install.
        if [[ -f "${CONFIG_DIR}/${precheck_module}.json" ]]; then
            warn "  '${precheck_module}' already deployed — deleting it first (--reinstall)"
            /home/tappaas/bin/delete-module.sh "${precheck_module}" --force \
                || die "Pre-reinstall delete of '${precheck_module}' failed — aborting before re-install"
            info "  ${GN}✓${CL} '${precheck_module}' deleted — proceeding with a fresh install"
        else
            info "  ${GN}✓${CL} '${precheck_module}' is not installed — --reinstall proceeds as a normal install"
        fi
    elif module_exists "${precheck_module}"; then
        # #453 / ADR-020 v0.10 D5: `add` installs, it never re-writes a deployed
        # config. --force used to skip this check and let Step 2 copy the
        # catalog template over the site's own config: a custom environment and
        # ip were lost and the version went backwards (2026-08-16).
        die "Module '${precheck_module}' is already installed. Take the release forward with 'module-manager module update ${precheck_module}' (local modifications survive), change a field with 'module-manager module modify ${precheck_module} --set field=value', or replace it with --reinstall."
    else
        info "  ${GN}✓${CL} '${precheck_module}' is not yet installed"
    fi

    # ── Step 2: Copy JSON config and validate ────────────────────────
    info "${BOLD}Step 2: Copy and validate module configuration${CL}"

    # Build the copy-update-json argument vector. When an environment is
    # selected we drive the effective name + vmname through --environment /
    # --default-environment / --vmname (ADR-007 P5 — registry-free, distinct
    # from the legacy --variant path). When no environment is selected we keep
    # the plain legacy behaviour (back-compat).
    local -a cuj_args=("${module}")
    if [[ -n "${instance}" ]]; then
        cuj_args+=("--instance" "${instance}")
        # A module that deploys a guest gets the instance as its vmname, unless
        # the operator named one; a machine or an application has no vmname.
        if [[ " ${passthru[*]-} " != *" --vmname "* ]] && ! module_is_not_a_guest; then
            cuj_args+=("--vmname" "${computed_vmname}")
        fi
    fi
    if [[ -n "${environment}" ]]; then
        cuj_args+=("--environment" "${environment}")
        [[ -n "${default_env}" ]] && cuj_args+=("--default-environment" "${default_env}")
        # Computed vmname only when the operator did not pass an explicit one,
        # --instance has not already set it above, and the module deploys a
        # guest at all — a machine, application or device has no VM to name.
        if [[ " ${passthru[*]-} ${cuj_args[*]} " != *" --vmname "* ]] && ! module_is_not_a_guest; then
            cuj_args+=("--vmname" "${computed_vmname}")
        fi
    fi
    cuj_args+=(${passthru[@]+"${passthru[@]}"})

    set -- "${cuj_args[@]}"
    . /home/tappaas/bin/copy-update-json.sh

    # Use effective module name reported by copy-update-json (authoritative).
    effective_module="${EFFECTIVE_MODULE:-${effective_module}}"
    if [[ "${effective_module}" != "${module}" ]]; then
        debug "Environment active: effective module name is ${BL}${effective_module}${CL}"
    fi

    check_json "${CONFIG_DIR}/${effective_module}.json" || die "JSON validation failed for ${effective_module}"

    # From here on this run owns the deployment: a failure removes what it made
    # (#584). Step 1 refused to touch an existing one, so nothing pre-existing
    # can be caught by this.
    INSTALL_MODULE_NAME="${effective_module}"
    trap rollback_failed_install EXIT

    # The module's health rules, when it ships them: refused here when they do
    # not hold (schema, names, anchoring at its own end, conflicts), rather than
    # at the merge after the install.
    if [[ -f "$(pwd)/${module}-health.json" ]] && command -v health-manager >/dev/null 2>&1; then
        health-manager rules check --file "$(pwd)/${module}-health.json" --origin "${module}" \
            || die "${module}-health.json does not hold — fix the health rules named above"
    fi

    # The module's alert rules (ADR-039), when it ships them: refused here, with
    # the finding, rather than at their first apply. Foundation fields (scope,
    # expr, query) only for a module from the TAPPaaS foundation tree.
    if [[ -f "$(pwd)/${module}-alerts.json" ]]; then
        local _ar _arf=()
        _ar="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../scripts/tappaas-alert-rules.py"
        [[ "$(readlink -f "$(pwd)")" == "$(readlink -f /home/tappaas/TAPPaaS/src/foundation)"/* ]] && _arf=(--foundation)
        if [[ -f "${_ar}" ]]; then
            python3 -I "${_ar}" validate "${_arf[@]}" "$(pwd)/${module}-alerts.json" \
                || die "${module}-alerts.json does not validate — fix the alert rules named above"
        fi
    fi

    local module_json="${CONFIG_DIR}/${effective_module}.json"

    # The guest's VM id: the module's own unless another guest or deployed
    # config has it (a second instance, or the first one installed after it),
    # then the next free one. An explicit --vmid is the operator's choice.
    if ! module_is_not_a_guest && [[ " ${passthru[*]-} " != *" --vmid "* ]]; then
        local _want _used _free _tmp
        _want="$(module_config_vmid "${module_json}")"
        if [[ "${_want}" =~ ^[0-9]+$ ]]; then
            if _used="$(used_vmids "${module_json}")"; then
                _free="$(next_free_vmid "${_want}" <<<"${_used}")"
                if [[ "${_free}" != "${_want}" ]]; then
                    _tmp="$(mktemp "${module_json}.XXXXXX")"
                    jq --argjson v "${_free}" '.vmid = $v | if (.config | type) == "object" and (.config | has("vmid")) then .config.vmid = $v else . end' \
                        "${module_json}" > "${_tmp}" && mv "${_tmp}" "${module_json}" \
                        || { rm -f "${_tmp}"; die "could not record VM id ${_free} in ${module_json}"; }
                    info "  VM id ${_want} (the module's own) is in use: '${effective_module}' gets ${BL}${_free}${CL} (choose one with --vmid)"
                fi
            else
                warn "  the cluster's VM ids could not be read: keeping ${_want} (choose one with --vmid)"
            fi
        fi
    fi

    # No object-type tag any more (#611). `kind` is the workload type the module
    # AUTHORS (ADR-022f: vm, lxc, machine, application, device) and arrives with
    # the copied source; module discovery recognises a module by its shape
    # (lib/ts/src/module-discovery.ts), which a fresh install always has.

    # Module pre-install hook: the deployed config exists, nothing has been
    # provisioned yet, and zone0 is still unresolved — so a module can decide
    # site-specific placement here (co-locating with a provider) and have the
    # resolution below honour it as an explicit .zone0. Must stay idempotent:
    # a re-install runs it again.
    if [[ -x "./pre-install.sh" ]]; then
        info "  Running ${module}/pre-install.sh..."
        ./pre-install.sh "${effective_module}" \
            || die "pre-install.sh failed for '${effective_module}' — nothing was provisioned"
    fi

    # zone0 resolution (ADR-007 P5, reconciled with S6 N6): precedence is
    #   1. explicit .zone0 in the module JSON / --zone0 override  (always wins)
    #   2. the target environment's zone (naming it in zones.json) (env file exists)
    #   3. resolve_default_zone()                                (back-compat)
    # The resolved value is written back into the module JSON so every downstream
    # consumer (the module's own install.sh, network provisioning) sees it.
    local zone0
    zone0=$(jq -r '.zone0 // empty' "${module_json}")
    # #419 back-compat: a module JSON (or a deployed config) written before this
    # installation's `srv -> <defaultEnvironment>` rename still names `srv`, which
    # resolves to nothing and used to fail the install outright. Map the one
    # documented rename forward and persist it, so the config converges instead of
    # needing a hand edit. A zone that already exists is never rewritten.
    if [[ -n "$zone0" ]]; then
        local _z0r
        _z0r="$(resolve_renamed_zone "$zone0")"
        if [[ "$_z0r" != "$zone0" ]]; then
            zone0="$_z0r"
            local _ztmp
            _ztmp="$(mktemp "${module_json}.XXXXXX")"
            jq --arg z "$zone0" '.zone0 = $z' "${module_json}" > "${_ztmp}" \
                && mv "${_ztmp}" "${module_json}" \
                || { rm -f "${_ztmp}"; die "Failed to write the renamed zone0 into ${module_json}"; }
        fi
    fi
    if [[ -z "$zone0" && -n "${environment}" ]]; then
        zone0="$(resolve_zone_for_environment "${environment}")"
        if [[ -n "$zone0" ]]; then
            debug "  zone0 not set — using environment '${environment}' zone ${BL}${zone0}${CL}"
            local _ztmp
            _ztmp="$(mktemp "${module_json}.XXXXXX")"
            jq --arg z "$zone0" '.zone0 = $z' "${module_json}" > "${_ztmp}" \
                && mv "${_ztmp}" "${module_json}" \
                || { rm -f "${_ztmp}"; die "Failed to write resolved zone0 into ${module_json}"; }
        fi
    fi
    if [[ -z "$zone0" ]]; then
        zone0="$(resolve_default_zone)"
        debug "  zone0 not set — defaulting to ${BL}${zone0}${CL}"
        local _ztmp
        _ztmp="$(mktemp "${module_json}.XXXXXX")"
        jq --arg z "$zone0" '.zone0 = $z' "${module_json}" > "${_ztmp}" \
            && mv "${_ztmp}" "${module_json}" \
            || { rm -f "${_ztmp}"; die "Failed to write resolved zone0 into ${module_json}"; }
    fi
    if [[ -n "$zone0" ]]; then
        validate_zone_active "$zone0" || die "Zone validation failed — install aborted before any resources were created"
        # A shared service zone is a place for the modules of the environments
        # it lists (#876), and only theirs.
        validate_zone_environment "$zone0" "${environment}" \
            || die "Zone validation failed — install aborted before any resources were created"
    fi
    # #419: zone0 is not the only zone reference a module makes. Validate
    # proxyAllowedZones and egress[].to here too — BEFORE any resource exists —
    # so a stale name fails fast instead of degrading the allow-list silently
    # (proxy) or producing no rule at all (egress).
    validate_module_zone_refs "${module_json}" "${effective_module}" \
        || die "Zone reference validation failed — install aborted before any resources were created"
    # The module's own word on its config: check-config.sh <config> refuses what
    # module-fields.json cannot express (the console: 'internet' in its zone
    # list). set-module-field.sh runs it before a `modify --set` writes.
    if [[ -x "./check-config.sh" ]]; then
        ./check-config.sh "${module_json}" \
            || die "${module}/check-config.sh refuses this config — install aborted before any resources were created"
    fi

    # Resolve + persist the effective backup policy (ADR-007 P9). The
    # Site -> Environment -> Module cascade is computed by the TS backup-manager
    # and the result is written back into the deployed module JSON's .backup, so
    # the module's backup state (enabled, retention, residency, exclude) is
    # explicit on disk. This is RECORD-ONLY: the dependsOn backup:vm wiring
    # (which adds the VM to the shared PBS job) is left untouched. Mirrors the
    # zone0 write-back pattern above. The TS bin is always installed by the
    # component install.sh (the legacy backup-manager.sh fallback was retired in
    # the ADR-007 post-implementation refactor, Phase 7.4) — a missing bin is a
    # hard error, not a silent skip.
    #
    # Only for a module that HAS a backup service: `backup` is usedBy=[backup:vm,
    # backup:filesystem], so on a module that wires neither — a machine, say —
    # the recorded policy backs nothing up, and the config merge warns
    # "usedBy=[…] but the module does not depend on any of them — kept at top
    # level" on every update (seen on tappaas1-3). The test is the converter's
    # own (convert-json-to-config.sh): dependsOn OR integratesWith carries one of
    # the coordinates, or the module PROVIDES the service (backup itself does).
    if ! jq -e '((.dependsOn // []) + (.integratesWith // [])) as $d
                | (.provides // []) as $p
                | ($d | index("backup:vm") or index("backup:filesystem"))
                  or ($p | index("vm") or index("filesystem"))' \
            "${module_json}" >/dev/null 2>&1; then
        debug "  no backup:vm / backup:filesystem dependency — no backup policy recorded"
    else
        command -v backup-manager >/dev/null 2>&1 \
            || die "backup-manager not found on PATH — run manager/backup-manager/install.sh (required to record the module's backup policy)"
        local _bpol _btmp
        if _bpol="$(backup-manager resolve "${effective_module}" --config-dir "${CONFIG_DIR}" 2>/dev/null)" \
            && [[ -n "${_bpol}" ]]; then
            # Persist only the module-relevant fields (enabled/retention/exclude);
            # target/offsite/residency stay derived (site/env own them).
            _btmp="$(mktemp "${module_json}.XXXXXX")"
            # The top level is the policy's one home: drop any copy a config
            # block carries (resolve has already merged it in), and the block
            # itself if that empties it.
            if jq --argjson p "${_bpol}" \
                  '.backup = {enabled: $p.enabled, retention: $p.retention, exclude: $p.exclude}
                   | if (.config | type) == "object" then
                       .config |= with_entries(
                           if (.value | type) == "object" and (.value | has("backup"))
                           then .value |= del(.backup) | select(.value != {})
                           else . end)
                       | if .config == {} then del(.config) else . end
                     else . end' \
                  "${module_json}" > "${_btmp}" 2>/dev/null; then
                mv "${_btmp}" "${module_json}"
                info "  backup policy resolved → retention=${BL}$(jq -r .retention <<<"${_bpol}")${CL} enabled=${BL}$(jq -r .enabled <<<"${_bpol}")${CL} residency=${BL}$(jq -r .residency <<<"${_bpol}")${CL}"
            else
                rm -f "${_btmp}"
                warn "  could not persist resolved backup policy onto ${effective_module}.json (continuing)"
            fi
        else
            warn "  backup-manager resolve failed for ${effective_module} (continuing without persisted backup policy)"
        fi
    fi

    # Announce the OPNsense firewall alias this vmname will get (#300, #316).
    # Long names are hashed to a safe 32-char alias rather than rejected, so this
    # only warns when hashing applies — it never blocks the install.
    local vmname_check
    vmname_check=$(jq -r '.vmname // empty' "${module_json}")
    [[ -n "${vmname_check}" ]] && validate_module_alias_name "${vmname_check}"

    # Capacity (#833): the new guest's memory lands on its node. An install that
    # would take the node to the sweep's threshold is refused before anything is
    # provisioned — no --force: move it (--node) or make room first. A cluster
    # that cannot be read does not block an install.
    if ! module_is_not_a_guest && command -v health-manager >/dev/null 2>&1; then
        local _cap
        if ! _cap="$(health-manager capacity --install "${effective_module}" \
                --memory-threshold "${INSTALL_CAPACITY_THRESHOLD:-95}" --config-dir "${CONFIG_DIR}" 2>&1)"; then
            printf '%s\n' "${_cap}" | sed 's/^/  /' >&2
            die "Not enough memory on the node for '${effective_module}' — install it on another node (--node <n>), lower its memory, or move a module off first"
        fi
        debug "$(printf '%s' "${_cap}" | tail -n 5)"
    fi

    # ── Step 2b: Per-Environment hosts (ADR-054 D3) ──────────────────
    # A dependency on a foundation module declared per Environment
    # (`scope: environment`, env-control) needs that module's instance in THIS
    # environment, never another's: install it first when it is missing. An
    # application module whose `node` names such a module runs on its instance
    # here, so node and vmname become that instance's name.
    if [[ -n "${environment}" && "${environment}" != "mgmt" ]]; then
        ensure_environment_hosts "${effective_module}" "${environment}" "${default_env}" \
            || die "A per-Environment host for ${effective_module} could not be installed in '${environment}'"
    fi

    # ── Step 3: Validate dependencies ────────────────────────────────
    info "${BOLD}Step 3: Validate dependencies${CL}"

    local depends_on
    depends_on=$(read_module_config "${effective_module}" | jq -r '.dependsOn // [] | .[]' 2>/dev/null)

    # A module is either VM-backed or container-backed, never both (issue #203).
    if read_module_config "${effective_module}" | jq -e '(.dependsOn // []) as $d
              | (($d | index("cluster:vm")) != null)
                and (($d | index("cluster:lxc")) != null)' >/dev/null 2>&1; then
        die "Module '${effective_module}' declares both cluster:vm and cluster:lxc in dependsOn — choose one (a guest is a VM or a container, not both)"
    fi

    local dep_errors=0
    if [[ -z "${depends_on}" ]]; then
        debug "  No dependencies declared"
    else
        for dep in ${depends_on}; do
            if check_service_available "${dep}" "install-service.sh" "${environment}"; then
                info "  ${GN}✓${CL} ${dep}"
            else
                dep_errors=$((dep_errors + 1))
            fi
        done
    fi

    if [[ "${dep_errors}" -gt 0 ]]; then
        die "${dep_errors} dependency check(s) failed — cannot install ${module}"
    fi

    # integratesWith (#501): OPTIONAL providers. A provider that is not installed
    # is silently skipped (never a dep_error); one that IS installed is validated
    # like a hard dep, but a problem there warns rather than blocks.
    local integrates_with
    integrates_with=$(read_module_config "${effective_module}" | jq -r '.integratesWith // [] | .[]' 2>/dev/null)
    if [[ -n "${integrates_with}" ]]; then
        info "  Optional integrations (integratesWith):"
        for dep in ${integrates_with}; do
            if ! provider_module_installed "${dep}" "${environment}"; then
                info "    ${dep}: provider not installed — skipping (optional)"
            elif check_service_available "${dep}" "install-service.sh" "${environment}"; then
                info "    ${GN}✓${CL} ${dep}"
            else
                warn "    ${dep}: provider installed but integration is not wireable — skipping"
            fi
        done
    fi

    # ── Step 4: Validate provided services ───────────────────────────
    info "${BOLD}Step 4: Validate service scripts${CL}"

    local module_dir
    module_dir="$(pwd)"
    ensure_scripts_executable "${module_dir}"

    if ! validate_provided_services "${module_dir}" "${module_json}"; then
        die "Module service validation failed"
    fi

    local provides
    provides=$(read_module_config "${effective_module}" | jq -r '.provides // [] | .[]' 2>/dev/null)
    if [[ -z "${provides}" ]]; then
        info "  Module does not provide any services"
    else
        for svc in ${provides}; do
            debug "  ${GN}✓${CL} provides: ${svc}"
        done
    fi

    # ── Step 5: Call dependency install-service.sh scripts ───────────
    # From here on the module's services and its own install.sh run for its
    # first install: what they say once (where it is, how to use it) is [Info]
    # now and [Debug] on every update after (install_note).
    export TAPPAAS_FIRST_INSTALL=1
    info "${BOLD}Step 5: Call dependency service installers${CL}"

    # cluster:vm creates the guest in this step. Remember whether it was there
    # first, so a rollback removes a VM this run created and leaves one it
    # merely found (#584).
    local _vm_before=false _vmid
    _vmid="$(module_config_vmid "${CONFIG_DIR}/${effective_module}.json")"
    if [[ -n "${_vmid}" ]] && vm_exists_on_cluster "${_vmid}" "$(get_node_fqdn 0)" >/dev/null 2>&1; then
        _vm_before=true
    fi
    INSTALL_VMID="${_vmid}"; INSTALL_VM_BEFORE="${_vm_before}"

    if [[ -z "${depends_on}" ]]; then
        debug "  No dependency services to call"
    else
        for dep in ${depends_on}; do
            # Resolve the provider honoring same-environment preference,
            # identically to the Step 3 availability check, so an environment
            # install calls that environment's provider install-service.sh
            # (#292, #438).
            local provider_module
            provider_module="$(resolve_provider_module "${dep%%:*}" "${environment}")"
            local service_name="${dep##*:}"
            local provider_dir _gmd_rc=0

            # get_module_dir exit: 1 = no .moduleSource recorded, 2 = recorded but
            # the directory is gone (#460). Both were a bare `set -e` abort with
            # no message before; name which one it is.
            provider_dir=$(get_module_dir "${provider_module}") || _gmd_rc=$?
            case "${_gmd_rc}" in
                1) die "Cannot locate provider '${provider_module}' for dependency '${dep}': no .moduleSource recorded in ${CONFIG_DIR}/${provider_module}.json" ;;
                2) die "Cannot locate provider '${provider_module}' for dependency '${dep}': recorded .moduleSource does not exist: ${provider_dir}" ;;
            esac
            ensure_scripts_executable "${provider_dir}"
            local svc_script="${provider_dir}/services/${service_name}/install-service.sh"

            info "  Calling ${BL}${dep}${CL} install-service.sh for module '${effective_module}'..."
            "${svc_script}" "${effective_module}" || die "Service installer failed: ${dep}"
            info "  ${GN}✓${CL} ${dep} install-service completed"
        done
    fi

    if [[ "${_vm_before}" == false && -n "${_vmid}" ]] \
       && vm_exists_on_cluster "${_vmid}" "$(get_node_fqdn 0)" >/dev/null 2>&1; then
        INSTALL_CREATED_VM=true
        debug "  VM ${_vmid} was created by this run — a rollback would remove it"
    fi

    # ── Step 5b: Wire this module's OPTIONAL integrations (#501) ──────
    # Same install-service.sh logic as dependsOn, but a missing provider is
    # skipped silently and a failure warns instead of aborting the install.
    if [[ -n "${integrates_with}" ]]; then
        info "${BOLD}Step 5b: Wire optional integrations${CL}"
        for dep in ${integrates_with}; do
            if ! provider_module_installed "${dep}" "${environment}"; then
                info "  ${dep}: provider not installed — skipping optional integration"
                continue
            fi
            local iprovider iservice iprovider_dir iscript
            iprovider="$(resolve_provider_module "${dep%%:*}" "${environment}")"
            iservice="${dep##*:}"
            if ! iprovider_dir=$(get_module_dir "${iprovider}" 2>/dev/null); then
                warn "  ${dep}: cannot locate provider '${iprovider}' — skipping"
                continue
            fi
            ensure_scripts_executable "${iprovider_dir}"
            iscript="${iprovider_dir}/services/${iservice}/install-service.sh"
            if [[ ! -x "${iscript}" ]]; then
                info "  ${dep}: provider ships no install-service.sh — skipping"
                continue
            fi
            info "  Wiring ${BL}${dep}${CL} install-service.sh for '${effective_module}'..."
            if "${iscript}" "${effective_module}"; then
                info "  ${GN}✓${CL} ${dep} integration wired"
            elif [[ "${dep}" == identity:* ]]; then
                # Identity is always installed: an app it cannot sign people in to is
                # not installed, whatever else worked (ADR-043 D8).
                die "Sign-in could not be wired: ${dep} install-service failed — see above"
            else
                warn "  ${dep} install-service returned non-zero — optional integration not wired (continuing)"
            fi
        done
    fi

    # ── Step 5c: The module's own controllers and managers (ADR-035 D5) ──
    # Before its install.sh, so that install can already use them (it registers
    # its instance with their manager, D6). Refused or failed: the install fails
    # and rolls back like any other step.
    if jq -e '(.controllers // []) + (.managers // []) | length > 0' "./${module}.json" >/dev/null 2>&1; then
        info "${BOLD}Step 5c: Register the module's controllers and managers${CL}"
        cpc_register "$(pwd -P)" "${module}" "${effective_module}" \
            || die "the controllers/managers of '${module}' could not be registered"
    fi

    # ── Step 6: Call the module's own install.sh ─────────────────────
    info "${BOLD}Step 6: Run module install.sh${CL}"

    if [[ -x "./install.sh" ]]; then
        debug "  Running ${module}/install.sh for '${effective_module}'..."
        # F4: tee the installer's combined output to a logfile while still
        # streaming it live, so a Step-6 failure is never silent. Some module
        # installers buffer or lose their output when they fail fast (this made
        # such failures undiagnosable inline — the operator had to re-run
        # update-module.sh to see the cause). On failure we point at the saved log
        # and replay its tail. pipefail (set at the top) makes the `if` observe
        # install.sh's exit status, not tee's.
        _inst_log="$(mktemp "/tmp/tappaas-install-${effective_module}.XXXXXX")"
        if ./install.sh "${effective_module}" 2>&1 | tee "${_inst_log}"; then
            rm -f "${_inst_log}"
            info "  ${GN}✓${CL} Module install.sh completed"
        else
            error "  Module install.sh FAILED for '${effective_module}'. Full output saved to ${_inst_log}"
            error "  ── last 20 lines ──"
            tail -n 20 "${_inst_log}" >&2 || true
            die "Module install.sh failed for '${effective_module}' (see ${_inst_log})"
        fi
    else
        info "  No install.sh found in module directory — skipping"
    fi

    # ── Step 7: Reverse auto-wire pre-existing optional integrators (#501) ─
    # This module may PROVIDE a service that already-installed modules declared
    # as integratesWith before we existed. Now that we are up, wire each of them
    # on their behalf by calling OUR install-service.sh with the consumer's name.
    # Runs AFTER Step 6 so the provider is fully installed before integrators bind.
    if [[ -n "${provides}" ]]; then
        info "${BOLD}Step 7: Wire pre-existing integrators and dependents${CL}"
        local wired_any=false
        for svc in ${provides}; do
            local rscript="${module_dir}/services/${svc}/install-service.sh"
            [[ -x "${rscript}" ]] || continue
            local consumer
            while IFS= read -r consumer; do
                [[ -n "${consumer}" ]] || continue
                wired_any=true
                info "  ${BL}${effective_module}:${svc}${CL} — wiring pre-existing integrator '${consumer}'..."
                if "${rscript}" "${consumer}"; then
                    info "  ${GN}✓${CL} integrated '${consumer}'"
                else
                    warn "  install-service.sh failed for integrator '${consumer}' (continuing)"
                fi
            done < <(find_integrateswith_consumers "${effective_module}" "${svc}")
        done
        [[ "${wired_any}" == "false" ]] && info "  No pre-existing integrators found"

        # Consumers that REQUIRE a service (dependsOn) can only pre-exist when this
        # provider is being replaced (--reinstall): they are still wired to the
        # instance that was deleted, and nothing re-wired them until each got an
        # update of its own (#739). Re-apply each one's wiring through this
        # provider's update-service.sh — what that consumer's own update would run.
        # That is an update of theirs, not a first install.
        unset TAPPAAS_FIRST_INSTALL
        local rewired_any=false
        for svc in ${provides}; do
            local uscript="${module_dir}/services/${svc}/update-service.sh"
            local consumer
            while IFS= read -r consumer; do
                [[ -n "${consumer}" ]] || continue
                rewired_any=true
                if [[ ! -x "${uscript}" ]]; then
                    warn "  '${consumer}' depends on ${effective_module}:${svc}, which has no update-service.sh — run: update-module.sh ${consumer}"
                    continue
                fi
                info "  ${BL}${effective_module}:${svc}${CL} — re-wiring dependent '${consumer}'..."
                if "${uscript}" "${consumer}"; then
                    info "  ${GN}✓${CL} re-wired '${consumer}'"
                else
                    warn "  update-service.sh failed for dependent '${consumer}' — run: update-module.sh ${consumer}"
                fi
            done < <(find_dependson_consumers "${effective_module}" "${svc}")
        done
        [[ "${rewired_any}" == "false" ]] && info "  No dependent modules to re-wire"
    fi

    # ── Step 8: Stack credentials (ADR-054 D5) ───────────────────────
    # A Stack manager is handed a credential from each module of its Stack it
    # manages; a module that offers one hands it to each manager already there.
    # After install.sh, so both ends are up.
    if jq -e '(.stackManager | type) == "object" or (.stackCredential | type) == "object"' \
            "${CONFIG_DIR}/${effective_module}.json" >/dev/null 2>&1; then
        info "${BOLD}Step 8: Stack credentials${CL}"
        stack_credentials_after_install "${effective_module}"
    fi

    # ── Done ─────────────────────────────────────────────────────────
    health_rules_merge "${module}"

    info "${GN}${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${GN}${BOLD}║  Module '${effective_module}' installed successfully     ${CL}"
    info "${GN}${BOLD}╚══════════════════════════════════════════════╝${CL}"
}

main "$@"
