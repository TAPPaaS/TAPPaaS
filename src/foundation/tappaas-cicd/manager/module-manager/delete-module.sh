#!/usr/bin/env bash
#
# TAPPaaS Module Deleter with Dependency Management
#
# Deletes a TAPPaaS module by running the module's own delete.sh,
# calling each dependency's delete-service.sh script in reverse order,
# and then removing the module's configuration files.
#
# Usage: delete-module.sh <module-name> [--archive|--remove] [--vmid <id>] [--decommission] [--yes] [--force]
#
# Arguments:
#   module-name   Name of the module to delete (must have a
#                 <module-name>.json in /home/tappaas/config/)
#
# Lifecycle mode (issue #215):
#   --archive      (DEFAULT, safe) Remove the VM from the cluster but KEEP the
#                  module config (marked "status": "archived") and KEEP its PBS
#                  backup entry — the module is restorable and its config keeps
#                  "status": "archived" rather than reading as NOT RUNNING.
#   --remove       (destructive) Remove the VM, remove its VMID from the PBS
#                  backup job, AND delete the module config and its escrowed
#                  secrets (/home/tappaas/secrets/<module>/<instance>). Requires
#                  confirmation (unless --yes/--force). Intended for test VMs and
#                  decommissioned modules. NOTE: --force implies --remove.
#
# Options:
#   --vmid <id>    Target a specific VM instance by VMID (required when more
#                  than one VM in the cluster shares the module's name). When
#                  the VMID differs from the module config, ONLY that VM is
#                  destroyed and the module config is left intact.
#   --yes, -y      Skip the destroy confirmation prompt (for automation)
#   --force        Delete even if other modules depend on this module's
#                  services; also implies --yes AND --remove
#   --decommission A machine only (ADR-010 §8.4.5): also run the module's own
#                  delete.sh, which takes the Site's side of it down (for a
#                  satellite: the OPNsense peer, tunnel and edge rules). Without
#                  it a machine is only unregistered. The machine itself is never
#                  touched either way. Implies --remove unless --archive is
#                  given: the instance's name is free for the next `module add`.
#                  Works when the config is gone (a failed install): the module
#                  is the one the instance is named after, and its delete.sh
#                  takes down what the Site has under that name.
#   -h, --help     Show this help message
#
# Examples:
#   delete-module.sh vaultwarden                 # archive (VM gone, config kept)
#   delete-module.sh litellm --remove            # full removal (prompts)
#   delete-module.sh test-vmdrift --force        # full removal, no prompt
#   delete-module.sh openwebui --vmid 313        # destroy the stray instance only
#
# The script performs these steps:
#   1. Validates the module JSON config exists
#   2. Resolves and CONFIRMS the target VM (detects duplicate names, requires
#      --vmid to disambiguate; prompts before destroying — issue #195)
#   3. Checks that no other modules depend on this module's services
#   4. Calls the module's own delete.sh (if present)
#   5. Iterates dependsOn in reverse and calls each provider's delete-service.sh
#      (--archive keeps the backup:vm registration; --remove drops it)
#   6. Archive: marks config "status":"archived". Remove: deletes the config.
#

set -euo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_NAME
readonly CONFIG_DIR="/home/tappaas/config"

# Options (set by main; globals so helper functions can read them)
OPT_FORCE=false
OPT_YES=false
OPT_VMID=""
OPT_MODE="archive"        # archive (default, safe) | remove (destructive)
OPT_MODE_EXPLICIT=false   # true once --archive/--remove is seen
OPT_ENVIRONMENT=""        # ADR-007 P5: target environment
OPT_DECOMMISSION=false    # ADR-010 §8.4.5: a machine's delete.sh runs only when asked

# shellcheck source=common-install-routines.sh disable=SC1091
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
Usage: ${SCRIPT_NAME} <module-name> [--archive|--remove] [--vmid <id>] [--decommission] [--yes] [--force]

Delete a TAPPaaS module with dependency-aware service teardown.

Arguments:
    module-name    Name of the module (must have config in ${CONFIG_DIR}/)

Lifecycle mode (default: --archive):
    --archive      Remove the VM but KEEP the config (status=archived) and its
                   PBS backup entry — restorable; the config keeps
                   status=archived.
    --remove       Remove the VM, drop its PBS backup entry, and DELETE the
                   config and its escrowed secrets. Requires confirmation (unless --yes/--force).

Options:
    --vmid <id>    Target a specific VM instance by VMID (required when several
                   VMs share the module name). If it differs from the config
                   VMID, only that VM is destroyed and the config is kept.
    --environment <name>  Target environment. Resolves the installed
                   config name (<module>-<env> for a non-default/non-mgmt env).
    --variant <name>      DEPRECATED alias for --environment.
    --yes, -y      Skip the destroy confirmation prompt (for automation)
    --force        Delete despite dependent modules; REQUIRED for site-scoped
                   modules (the foundation stack); also implies --yes AND --remove
    --decommission A machine only: also run its module's delete.sh, which takes the
                   Site's side of it down (a satellite: OPNsense peer, tunnel, edge
                   rules). Without it a machine is only unregistered; the machine
                   itself is never touched. Implies --remove unless --archive is
                   given. Works with the config gone, for an instance named after
                   its module (otherwise: <module-dir>/delete.sh <instance>).
    -h, --help     Show this help message

Examples:
    ${SCRIPT_NAME} vaultwarden               # archive (default)
    ${SCRIPT_NAME} litellm --remove          # full removal (prompts)
    ${SCRIPT_NAME} test-vmdrift --force      # full removal, no prompt
    ${SCRIPT_NAME} openwebui --vmid 313
EOF
}

# ── Helpers (delete-specific) ────────────────────────────────────────

# Check if any installed module depends on a service provided by this module.
# Arguments: <module-name>
# Returns the count of dependent modules found (0 = no dependents).
# Outputs dependent module names via error().
check_reverse_dependencies() {
    local module="$1"
    local module_json="${CONFIG_DIR}/${module}.json"
    local dependents_found=0

    # Get the services this module provides
    local provides
    provides=$(read_module_config "${module}" 2>/dev/null | jq -r '.provides // [] | .[]' 2>/dev/null)

    if [[ -z "${provides}" ]]; then
        return 0
    fi

    # Scan all installed module configs for dependsOn references
    for config_file in "${CONFIG_DIR}"/*.json; do
        [[ -f "${config_file}" ]] || continue

        local other_module
        other_module=$(basename "${config_file}" .json)

        # Skip self and .orig backup files
        [[ "${other_module}" == "${module}" ]] && continue
        [[ "${config_file}" == *.orig ]] && continue
        # An archived module has no guest and consumes nothing: it is not a
        # dependent, as for a machine's guests below. Counting it made the
        # natural order — consumer first, then its provider — need --force.
        [[ "$(jq -r '(.status // "") | ascii_downcase' "${config_file}" 2>/dev/null)" == "archived" ]] && continue

        # Skip files that don't have a dependsOn array (not module configs)
        if ! jq -e '.dependsOn' "${config_file}" >/dev/null 2>&1; then
            continue
        fi

        # A dependent is a module whose dependsOn RESOLVES to this one, through
        # its own environment (#718) — not one whose coordinate spells this
        # module's config name. Consumers write the base name
        # (nextcloud:fileservice); an environment's provider is nextcloud-test.
        # Matching the literal "<module>:<service>" missed every consumer of an
        # environment's provider, so deleting it was never blocked, and blamed
        # the base provider for consumers that use the environment's.
        local other_env entry
        other_env="$(jq -r '.environment // ""' "${config_file}" 2>/dev/null)"
        while IFS= read -r entry; do
            [[ -n "${entry}" ]] || continue
            grep -qxF "${entry##*:}" <<< "${provides}" || continue
            if [[ "$(resolve_provider_module "${entry%%:*}" "${other_env}")" == "${module}" ]]; then
                error "Module '${other_module}' depends on '${entry}' (provided by '${module}')"
                ((dependents_found++))
            fi
        done < <(jq -r '.dependsOn // [] | .[]' "${config_file}" 2>/dev/null)
    done

    return "${dependents_found}"
}

readonly SSH_OPTS_DM="-o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes"

# List every qemu VM in the cluster whose name matches $1.
# Emits one line per match: "<vmid> <node> <status>". Empty if none/unreachable.
find_vms_by_name() {
    local name="$1" node row
    # shellcheck disable=SC2086  # word-splitting of hostnames is intended
    for node in $(get_all_node_hostnames); do
        row=$(ssh ${SSH_OPTS_DM} "root@${node}.mgmt.internal" \
            "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
            | jq -r --arg n "${name}" \
                '.[] | select(.type=="qemu" and .name==$n) | "\(.vmid) \(.node) \(.status)"' 2>/dev/null) || true
        if [[ -n "${row}" ]]; then echo "${row}"; return 0; fi
    done
    return 0
}

# Prompt the operator before an irreversible VM destroy (skipped by --yes/--force).
# Refuses to proceed in a non-interactive shell unless --yes/--force is given.
confirm_destroy() {
    local name="$1" vmid="$2" node="$3"
    if [[ "${OPT_YES}" == true || "${OPT_FORCE}" == true ]]; then
        return 0
    fi
    if [[ ! -t 0 ]]; then
        die "Refusing to destroy VM ${vmid} (${name}) without confirmation in a non-interactive shell. Pass --yes (or --force)."
    fi
    warn "About to PERMANENTLY destroy VM ${BL}${name}${CL} (VMID: ${RD}${vmid}${CL}) on node ${BL}${node}${CL}."
    if [[ "${OPT_MODE}" == "remove" ]]; then
        warn "  Mode ${RD}--remove${CL}: the module config AND its PBS backup entry will ALSO be deleted (irreversible)."
    else
        warn "  Mode ${GN}--archive${CL}: config and PBS backups are kept — the module stays restorable."
    fi
    local reply
    read -r -p "  Confirm destroy of VM ${vmid}? [y/N] " reply
    case "${reply}" in
        y|Y|yes|Yes|YES) return 0 ;;
        *) die "Aborted by operator (no destroy performed)" ;;
    esac
}

# ── Main ─────────────────────────────────────────────────────────────

# machine_hosted_modules <machine> — the modules whose `node` names <machine>,
# comma-separated; "" when none. Archived modules and the machine's own config
# do not count.
machine_hosted_modules() {
    local machine="$1" f name out=()
    for f in "${CONFIG_DIR}"/*.json; do
        [[ -f "${f}" ]] || continue
        name="$(basename "${f}" .json)"
        [[ "${name}" == "${machine}" ]] && continue
        jq -e --arg m "${machine}" \
            'type == "object" and .node == $m and ((.status // "") | ascii_downcase) != "archived"' \
            "${f}" >/dev/null 2>&1 && out+=("${name}")
    done
    local IFS=,
    printf '%s' "${out[*]:-}"
}

# vmname_shared_by <vmname> <module> — the other live modules whose VM is
# <vmname> (their `vmname`, else their name), comma-separated; "" when none. An
# application placed on a host module carries the host's vmname: the build
# under that name is the host's, not the application's.
vmname_shared_by() {
    local vmname="$1" module="$2" f name out=()
    for f in "${CONFIG_DIR}"/*.json; do
        [[ -f "${f}" ]] || continue
        name="$(basename "${f}" .json)"
        [[ "${name}" == "${module}" ]] && continue
        jq -e --arg v "${vmname}" --arg n "${name}" \
            'type == "object" and (.vmname // $n) == $v and ((.status // "") | ascii_downcase) != "archived"' \
            "${f}" >/dev/null 2>&1 && out+=("${name}")
    done
    local IFS=,
    printf '%s' "${out[*]:-}"
}

# drop_guest_build <vmname> — the GC roots and staged /etc/nixos that
# update-os.sh keeps for a guest it builds on the mothership (#774). Best
# effort: a leftover root only delays the mothership's GC.
drop_guest_build() {
    local vmname="$1"
    local roots="${GUEST_BUILD_GCROOTS:-/nix/var/nix/gcroots/tappaas-guests}"
    local stage="${GUEST_BUILD_STAGE:-/var/lib/tappaas-guest-build}"
    # The record of the inputs it was built from sits in a root-only directory.
    local inputs="${stage}/.inputs/${vmname}"
    compgen -G "${roots}/${vmname}.*" >/dev/null || [[ -d "${stage}/${vmname}" ]] \
        || sudo -n test -e "${inputs}" 2>/dev/null || return 0
    if sudo -n rm -f "${roots}/${vmname}.current" "${roots}/${vmname}.previous" "${roots}/${vmname}.new" \
            "${inputs}" "${inputs}.new" \
        && sudo -n rm -rf "${stage:?}/${vmname}"; then
        info "  ${GN}✓${CL} Dropped ${vmname}'s system build on the mothership (GC roots, staged /etc/nixos)"
    else
        warn "  could not drop ${roots}/${vmname}.* — remove it by hand"
    fi
}

# decommission_without_config <instance> — `--decommission` of a machine whose
# config is gone (a failed install removed it, an archive was moved away, #956).
# Its module is the one the instance is named after (the catalogue), and that
# module's delete.sh takes down what the Site still has under the name. There is
# nothing to unregister or archive.
decommission_without_config() {
    local instance="$1" dir mod
    dir="$(module_source_dir "${instance}" 2>/dev/null)" \
        || die "Module config not found: ${CONFIG_DIR}/${instance}.json, and no module is named '${instance}' — a machine instance named otherwise is decommissioned by its module's own delete.sh: <module-dir>/delete.sh ${instance} (a satellite: src/foundation/satellite/delete.sh ${instance})"
    mod="$(basename "${dir}")"
    [[ "$(jq -r '.kind // empty' "${dir}/${mod}.json" 2>/dev/null)" == machine ]] \
        || die "Module config not found: ${CONFIG_DIR}/${instance}.json — '${mod}' is not a machine, so --decommission does not apply"
    [[ -f "${dir}/delete.sh" ]] \
        || die "Module config not found: ${CONFIG_DIR}/${instance}.json — ${mod} has no delete.sh, there is nothing to decommission"
    info "  no config for '${instance}' — decommissioning what the Site still has under that name (module ${mod}); nothing to unregister or archive"
    ensure_scripts_executable "${dir}"
    ( cd "${dir}" && ./delete.sh "${instance}" ) || die "Module delete.sh failed"
    info "${GN}${BOLD}  '${instance}' decommissioned; config/ has nothing under that name — 'module-manager module add ${mod}' can use it again${CL}"
}

# release_machine_dns <machine> <zone> — best effort; a failure is a stale
# record, never a failed delete.
release_machine_dns() {
    local machine="$1" zone="$2" out
    if out="$(dns-manager --no-ssl-verify release "${machine}" "${zone}.internal" 2>&1)"; then
        info "  ${out##*$'\n'}"
    else
        warn "  could not release ${machine}.${zone}.internal — check it with: dns-manager release ${machine} ${zone}.internal"
    fi
}


# The module's health rules: merged into what the site runs; once no instance
# of the module is left its released rules go, and a rule the site edited stays
# as the site's. Never stops the delete.
health_rules_merge() {
    local mod="$1"
    command -v health-manager >/dev/null 2>&1 || return 0
    health-manager rules merge --origin "${mod}" --apply >/dev/null 2>&1 \
        || warn "  the health rules of ${mod} did not merge cleanly — health-manager rules merge --origin ${mod} shows why"
}

main() {
    local module=""

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "${1}" in
            -h|--help) usage; exit 0 ;;
            --force) OPT_FORCE=true; OPT_YES=true ;;
            -y|--yes) OPT_YES=true ;;
            --archive) OPT_MODE="archive"; OPT_MODE_EXPLICIT=true ;;
            --remove)  OPT_MODE="remove";  OPT_MODE_EXPLICIT=true ;;
            --decommission) OPT_DECOMMISSION=true ;;
            --vmid)
                [[ -n "${2:-}" ]] || die "--vmid requires a value"
                OPT_VMID="${2}"; shift ;;
            --environment)
                [[ -n "${2:-}" ]] || die "--environment requires a value"
                OPT_ENVIRONMENT="${2}"; shift ;;
            --variant)
                [[ -n "${2:-}" ]] || die "--variant requires a value"
                OPT_ENVIRONMENT="${2}"
                warn "--variant is deprecated; treating as --environment ${2}"
                shift ;;
            -*) die "Unknown option: ${1}" ;;
            *)
                if [[ -n "${module}" ]]; then
                    die "Unexpected argument: ${1} (module already set to '${module}')"
                fi
                module="${1}"
                ;;
        esac
        shift
    done

    # Validate module name argument
    if [[ -z "${module}" ]]; then
        error "Module name is required"
        usage
        exit 1
    fi

    if [[ -n "${OPT_VMID}" && ! "${OPT_VMID}" =~ ^[0-9]+$ ]]; then
        die "--vmid must be numeric (got '${OPT_VMID}')"
    fi

    # --force implies full removal (preserves the historical --force behaviour
    # and keeps test-cleanup callers working) unless --archive was explicit.
    if [[ "${OPT_FORCE}" == true && "${OPT_MODE_EXPLICIT}" == false ]]; then
        OPT_MODE="remove"
    fi
    # A decommissioned machine has nothing at the Site left to restore, and an
    # archived config would block adding it again under its name (#956).
    if [[ "${OPT_DECOMMISSION}" == true && "${OPT_MODE_EXPLICIT}" == false ]]; then
        OPT_MODE="remove"
    fi

    # ADR-007 P5: map a base module + --environment to the installed config name
    # (<module>-<env> for a non-default/non-mgmt env). Only remap when the plain
    # name has no config but the suffixed one does (so naming the suffixed module
    # directly still works).
    if [[ -n "${OPT_ENVIRONMENT}" && "${OPT_ENVIRONMENT}" != "mgmt" ]]; then
        local _default_env=""
        [[ -f "${CONFIG_DIR}/site.json" ]] && \
            _default_env="$(jq -r '.defaultEnvironment // .name // empty' "${CONFIG_DIR}/site.json" 2>/dev/null)"
        if [[ "${OPT_ENVIRONMENT}" != "${_default_env}" ]]; then
            local _eff="${module}-${OPT_ENVIRONMENT}"
            if [[ ! -f "${CONFIG_DIR}/${module}.json" && -f "${CONFIG_DIR}/${_eff}.json" ]]; then
                module="${_eff}"
            fi
        fi
    fi

    local module_json="${CONFIG_DIR}/${module}.json"

    info "${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${BOLD}║  TAPPaaS Module Delete: ${BL}${module}${CL}"
    info "${BOLD}╚══════════════════════════════════════════════╝${CL}"

    # ── Step 1: Validate module config ───────────────────────────────
    info "\n${BOLD}Step 1: Validate module configuration${CL}"

    if [[ ! -f "${module_json}" ]]; then
        [[ "${OPT_DECOMMISSION}" == true ]] && { decommission_without_config "${module}"; return 0; }
        die "Module config not found: ${module_json} — is the module installed?"
    fi

    info "  ${GN}✓${CL} Module config found: ${module_json}"

    # ── Site-scope protection (ADR-007 P5, ADR-022e D3) ──────────────
    # A site-scoped module (the foundation stack) is a platform component every
    # Environment relies on — refuse to delete it unless --force is given. A
    # foundation module declared per Environment (env-control, ADR-054 D3) is
    # protected the same way: environment-manager removes it with --force.
    if [[ "$(module_scope_of "${module_json}")" == "site" ]] \
       || [[ "$(jq -r '.stack // ""' "${module_json}" 2>/dev/null)" == "foundation" ]]; then
        if [[ "${OPT_FORCE}" != true ]]; then
            error "Cannot delete foundation module '${module}' without --force."
            die "Foundation modules are critical platform components — re-run with --force to proceed."
        fi
        warn "Deleting foundation module '${module}' with --force"
    fi

    # ── Step 2: Resolve & confirm target VM (issue #195) ─────────────
    info "\n${BOLD}Step 2: Resolve and confirm target VM${CL}"

    local config_vmid vmname target_vmid="" target_node="" vm_only=false is_machine=0
    local _cfg
    _cfg=$(read_module_config "${module}" 2>/dev/null) || _cfg=""
    config_vmid=$(echo "${_cfg}" | jq -r '.vmid // empty')
    vmname=$(echo "${_cfg}" | jq -r '.vmname // empty')
    [[ -z "${vmname}" ]] && vmname="${module}"

    # A machine (ADR-026) is not a VM TAPPaaS created: deleting its instance
    # UNREGISTERS it and never touches the machine. No VM lookup at all — and a
    # --vmid is refused, because naming one could only destroy something the
    # machine is not (a stand-in VM that happens to share its name, say).
    if [[ "$(echo "${_cfg}" | jq -r '.kind // empty')" == "machine" ]]; then
        [[ -z "${OPT_VMID}" ]] \
            || die "'${module}' is a machine (kind: machine) — delete unregisters it and never destroys anything; --vmid does not apply"
        if [[ "${OPT_DECOMMISSION}" == true ]]; then
            info "  '${module}' is a machine — decommissioning the Site's side of it, then unregistering; the machine itself is left untouched"
        else
            info "  '${module}' is a machine — unregistering only; the machine itself is left untouched"
        fi
        config_vmid=""
        is_machine=1
        # A machine that is still some module's Host (its `node`: a PBS placed
        # on it, VMs on a cluster node) is not unregistered from under them —
        # not even with --force, which every foundation-tier machine needs
        # anyway (#672). Move or delete them first.
        local _hosted
        _hosted="$(machine_hosted_modules "${module}")"
        [[ -z "${_hosted}" ]] \
            || die "'${module}' is still the Host (node) of: ${_hosted} — move or delete them first; unregistering it now would leave them pointing at a machine TAPPaaS no longer knows"
    elif [[ "${OPT_DECOMMISSION}" == true ]]; then
        die "--decommission is for a machine (kind: machine); '${module}' is not one — its delete already takes it down"
    elif [[ -z "${config_vmid}" && -z "${OPT_VMID}" ]]; then
        info "  Module declares no VMID — no VM to destroy (config-only delete)"
    else
        # Discover every cluster VM sharing this module's name.
        local matches match_count
        matches=$(find_vms_by_name "${vmname}")
        match_count=$(grep -c . <<< "${matches}" 2>/dev/null || echo 0)
        [[ -z "${matches}" ]] && match_count=0

        if [[ -n "${matches}" ]]; then
            info "  VM(s) named '${vmname}' in cluster:"
            while read -r mv mn ms; do
                [[ -z "${mv}" ]] && continue
                info "    • VMID ${BL}${mv}${CL} on ${mn} (${ms})"
            done <<< "${matches}"
        fi

        if [[ -n "${OPT_VMID}" ]]; then
            target_vmid="${OPT_VMID}"
        elif [[ "${match_count}" -gt 1 ]]; then
            die "Multiple VMs named '${vmname}' exist — refusing to guess. Re-run with --vmid <id> to choose the instance to destroy."
        else
            target_vmid="${config_vmid}"
        fi

        # Resolve the node for the target VMID from the cluster listing.
        target_node=$(awk -v id="${target_vmid}" '$1==id {print $2; exit}' <<< "${matches}")
        if [[ -z "${target_node}" ]]; then
            warn "  VMID ${target_vmid} not found in the cluster (already gone?) — will still attempt cleanup"
            target_node=$(echo "${_cfg}" | jq -r '.node // empty')
            [[ -z "${target_node}" || "${target_node}" == "null" ]] && target_node="$(get_node_hostname 0)"
        fi

        # If the operator targeted a VMID other than the module's own, destroy
        # ONLY that VM and leave the module config (it describes a different VM).
        if [[ -n "${config_vmid}" && "${target_vmid}" != "${config_vmid}" ]]; then
            vm_only=true
            warn "  Target VMID ${target_vmid} differs from config VMID ${config_vmid}:"
            warn "  destroying ONLY VM ${target_vmid}; module config '${module}' will be kept."
        fi

        confirm_destroy "${vmname}" "${target_vmid}" "${target_node}"

        # Hand the resolved target to the cluster:vm delete-service.
        export TAPPAAS_VMID_OVERRIDE="${target_vmid}"
        export TAPPAAS_NODE_OVERRIDE="${target_node}"

        # VM-only path: destroy the targeted VM and stop (no teardown, keep config).
        if [[ "${vm_only}" == true ]]; then
            local cluster_dir svc
            if cluster_dir=$(get_module_dir "cluster"); then
                svc="${cluster_dir}/services/vm/delete-service.sh"
                ensure_scripts_executable "${cluster_dir}"
                if [[ -x "${svc}" ]]; then
                    info "\n${BOLD}Destroying VM ${target_vmid} only (config preserved)${CL}"
                    "${svc}" "${module}" || die "VM destroy failed for VMID ${target_vmid}"
                else
                    die "cluster:vm delete-service.sh not found at ${svc}"
                fi
            else
                die "Cannot locate cluster module to destroy VM ${target_vmid}"
            fi
            info "${GN}${BOLD}VM ${target_vmid} destroyed; module '${module}' config left intact.${CL}"
            return 0
        fi
    fi

    # ── Step 3: Check reverse dependencies ───────────────────────────
    info "\n${BOLD}Step 3: Check reverse dependencies${CL}"

    local provides
    provides=$(read_module_config "${module}" 2>/dev/null | jq -r '.provides // [] | .[]' 2>/dev/null)

    if [[ -z "${provides}" ]]; then
        info "  Module provides no services — no reverse dependency check needed"
    else
        local rev_dep_count=0
        check_reverse_dependencies "${module}" || rev_dep_count=$?

        if [[ "${rev_dep_count}" -gt 0 ]]; then
            if [[ "${OPT_FORCE}" == "true" ]]; then
                warn "Proceeding with deletion despite ${rev_dep_count} dependent module(s) (--force)"
            else
                die "${rev_dep_count} module(s) depend on services from '${module}' — use --force to override"
            fi
        else
            info "  ${GN}✓${CL} No other modules depend on this module's services"
        fi

        # integratesWith consumers do NOT block deletion (they are optional) —
        # instead un-wire each one now, while our service scripts still exist, by
        # calling OUR delete-service.sh with the consumer's name (#501).
        local module_dir_uw _uw_rc=0
        module_dir_uw=$(get_module_dir "${module}") || _uw_rc=$?
        if [[ "${_uw_rc}" -eq 0 ]]; then
            for service in ${provides}; do
                local uw_script="${module_dir_uw}/services/${service}/delete-service.sh"
                [[ -x "${uw_script}" ]] || continue
                local consumer
                while IFS= read -r consumer; do
                    [[ -n "${consumer}" ]] || continue
                    info "  Un-wiring optional integrator '${consumer}' from ${BL}${module}:${service}${CL}..."
                    if "${uw_script}" "${consumer}"; then
                        info "  ${GN}✓${CL} un-wired '${consumer}'"
                    else
                        warn "  delete-service.sh returned non-zero for integrator '${consumer}' (continuing)"
                    fi
                done < <(find_integrateswith_consumers "${module}" "${service}")
            done
        fi
    fi

    # ── Step 3c: Stack credentials (ADR-054 D5) ──────────────────────
    # While both ends still run: a Stack manager's credentials are revoked at
    # every module it manages; a module's, at every manager that holds one.
    if jq -e '(.stackManager | type) == "object" or (.stackCredential | type) == "object"' \
            "${module_json}" >/dev/null 2>&1; then
        info "\n${BOLD}Step 3c: Revoke Stack credentials${CL}"
        stack_credentials_before_delete "${module}"
    fi

    # ── Step 4: Run the module's own delete.sh ───────────────────────
    info "\n${BOLD}Step 4: Run module delete.sh${CL}"

    local module_dir _gmd_rc=0
    module_dir=$(get_module_dir "${module}") || _gmd_rc=$?
    if [[ "${is_machine}" -eq 1 && "${OPT_DECOMMISSION}" != true ]]; then
        # A machine's delete.sh — where one exists — decommissions it: the
        # satellite's takes the Site's side down (OPNsense peer, tunnel, edge
        # rules). Deleting an instance only ever unregisters it (ADR-026 D8.1),
        # so it runs only when asked: --decommission (ADR-010 §8.4.5).
        info "  a machine: its module's delete.sh is not run — unregistering never decommissions (use --decommission)"
    elif [[ "${is_machine}" -eq 1 && "${_gmd_rc}" -ne 0 ]]; then
        die "--decommission: cannot find ${module}'s module directory (${module_dir:-no .moduleSource}) — nothing decommissioned, nothing deleted"
    elif [[ "${is_machine}" -eq 1 && ! -f "${module_dir}/delete.sh" ]]; then
        die "--decommission: ${module}'s module has no delete.sh — there is nothing to decommission; delete without --decommission to unregister it"
    elif [[ "${_gmd_rc}" -eq 0 ]]; then
        ensure_scripts_executable "${module_dir}"
        if [[ -x "${module_dir}/delete.sh" ]]; then
            info "  Running ${module_dir}/delete.sh..."
            cd "${module_dir}"
            ./delete.sh "${module}" || die "Module delete.sh failed"
            info "  ${GN}✓${CL} Module delete.sh completed"
        else
            info "  No delete.sh found in module directory — skipping"
        fi
    elif [[ "${_gmd_rc}" -eq 2 ]]; then
        # #460: recorded but gone — a moved/removed checkout, not a module that
        # never had a directory. Say which, so the operator can restore it.
        warn "Module directory recorded but missing: ${module_dir} — skipping delete.sh"
    else
        warn "Cannot find module directory (no .moduleSource in config) — skipping delete.sh"
    fi

    # ── Step 4b: The module's own controllers and managers (ADR-035 D5) ──
    # After its delete.sh (which takes the instance off its manager, D6): this
    # instance leaves their entries; a component no other instance uses goes,
    # with its links.
    cpc_unregister "${module}" || warn "  could not update config/control-plane.json for '${module}'"

    # ── Step 5: Call dependency delete-service.sh scripts (reverse) ──
    info "\n${BOLD}Step 5: Call dependency service deleters (reverse order)${CL}"

    # Tear down BOTH hard dependencies and optional integrations (#501): this
    # module's outgoing wiring to its providers, in reverse order.
    local depends_on
    depends_on=$(read_module_config "${module}" 2>/dev/null | jq -r '((.dependsOn // []) + (.integratesWith // [])) | .[]' 2>/dev/null)

    if [[ -z "${depends_on}" ]]; then
        info "  No dependency services to call"
    else
        # Reverse the dependency list
        local reversed_deps
        reversed_deps=$(echo "${depends_on}" | tac)

        # The consumer's environment picks the provider (#718), as it did when
        # install-module wired it: an environment's provider is
        # <provider>-<env>.json, and the bare prefix skipped its delete-service.sh,
        # leaving the provider-side wiring behind.
        local dep_environment
        dep_environment="$(read_module_config "${module}" 2>/dev/null | jq -r '.environment // empty' 2>/dev/null)" || dep_environment=""

        for dep in ${reversed_deps}; do
            local provider_module
            provider_module="$(resolve_provider_module "${dep%%:*}" "${dep_environment}")"
            local service_name="${dep##*:}"
            local provider_dir

            # Archive keeps the PBS backup so the module stays restorable —
            # skip the backup:vm deregistration (issue #215).
            if [[ "${OPT_MODE}" == "archive" && "${dep}" == "backup:vm" ]]; then
                info "  ${dep}: keeping PBS backup entry (--archive)"
                continue
            fi

            if ! provider_dir=$(get_module_dir "${provider_module}"); then
                warn "  Cannot find provider '${provider_module}' location — skipping ${dep}"
                continue
            fi

            ensure_scripts_executable "${provider_dir}"
            local svc_script="${provider_dir}/services/${service_name}/delete-service.sh"

            if [[ ! -x "${svc_script}" ]]; then
                info "  ${dep}: no delete-service.sh found — skipping"
                continue
            fi

            info "  Calling ${BL}${dep}${CL} delete-service.sh for module '${module}'..."
            if "${svc_script}" "${module}"; then
                info "  ${GN}✓${CL} ${dep} delete-service completed"
            else
                warn "${dep} delete-service returned non-zero (continuing)"
            fi
        done
    fi

    # ── Step 5b: A machine's Site-side DNS (#672) ────────────────────
    # The Host entry backup made for it when a PBS was placed there. `release`
    # removes only an entry TAPPaaS created ("TAPPaaS machine <name>") that is
    # no DHCP reservation and carries no alias — anything else survives.
    if [[ "${is_machine}" -eq 1 ]]; then
        release_machine_dns "${module}" "$(echo "${_cfg}" | jq -r '.zone0 // "mgmt"')"
    fi

    # ── Step 5c: The guest's build on the mothership (#774) ──────────
    # update-os.sh roots each NixOS guest's current and previous system here and
    # keeps a copy of its /etc/nixos; with the VM gone they only hold store space.
    # Only a module with a VM of its own (a VMID) drops it, and never while another
    # module still runs on that VM: an application on a host module carries the
    # host's vmname, and the build is the running host's rollback.
    if [[ "${is_machine}" -eq 0 && -n "${config_vmid}${target_vmid}" && "${vm_only}" != true ]]; then
        local _sharers
        _sharers="$(vmname_shared_by "${vmname}" "${module}")"
        if [[ -z "${_sharers}" ]]; then
            drop_guest_build "${vmname}"
        else
            info "  ${vmname}'s system build stays on the mothership: it is in use by ${_sharers}"
        fi
    fi
    # And the record of what its dependency services were last applied from.
    rm -f "${TAPPAAS_RECONCILE_STATE_DIR:-/var/lib/tappaas/reconcile}/${module}.json" 2>/dev/null || true

    # ── Step 5d: The instance's end in the CMDB (ADR-040 D7) ─────────
    # Here, not in `module-manager delete`: test teardowns and --reinstall call
    # this script directly. While the config can still say what the instance
    # was. The CMDB is a record: it never stops the delete.
    module-manager report --end "${module}" --config-dir "${CONFIG_DIR}" >/dev/null 2>&1 \
        || warn "  could not report the end of '${module}' to the CMDB"

    # The module the instance belongs to, while its config still says so: its
    # health rules go once no instance of it is left (after Step 6).
    local health_origin
    health_origin="$(basename "$(jq -r '.moduleSource // .location // empty' "${CONFIG_DIR}/${module}.json" 2>/dev/null || true)")"

    # ── Step 6: Archive (keep config) or Remove (delete config) ──────
    local config_orig="${CONFIG_DIR}/${module}.json.orig"

    if [[ "${OPT_MODE}" == "archive" ]]; then
        info "\n${BOLD}Step 6: Archive module configuration${CL}"
        # Pattern A-aware write (#207): status is a header field, stays at top.
        if jq_module_write "${module}" '.status = "archived"'; then
            info "  ${GN}✓${CL} Marked ${module_json} as ${BL}status=archived${CL} (config + PBS backup kept)"
        else
            warn "  Could not set status=archived on ${module_json} (config left as-is)"
        fi

        echo ""
        [[ -n "${health_origin}" ]] && health_rules_merge "${health_origin}"

        info "${GN}${BOLD}╔══════════════════════════════════════════════╗${CL}"
        info "${GN}${BOLD}║  Module '${module}' archived (VM removed, restorable)${CL}"
        info "${GN}${BOLD}╚══════════════════════════════════════════════╝${CL}"
        return 0
    fi

    info "\n${BOLD}Step 6: Remove module configuration${CL}"

    # The instance's escrowed secrets (#902), while the config still names its
    # module; --archive keeps them with the config.
    local _owner
    if _owner="$(module_of "${module}" 2>/dev/null)" \
        && [[ -e "${MODULE_SECRETS_ROOT}/${_owner}/${module}.env" || -d "${MODULE_SECRETS_ROOT}/${_owner}/${module}" ]]; then
        module_secrets_remove "${_owner}" "${module}" \
            && info "  Removed the secrets in ${MODULE_SECRETS_ROOT}/${_owner}/ for '${module}'" \
            || warn "  could not remove ${MODULE_SECRETS_ROOT}/${_owner}/${module}{.env,/} — remove it by hand"
    fi

    if [[ -f "${module_json}" ]]; then
        rm -f "${module_json}"
        info "  Removed ${module_json}"
    fi

    rm -f "${CONFIG_DIR}/${module}.json.operator"   # the operator's fields (#488)
    if [[ -f "${config_orig}" ]]; then
        rm -f "${config_orig}"
        info "  Removed ${config_orig}"
    fi

    # The guest's restore points stay in the datastore: --remove takes it out of
    # the backup job, it does not erase what was backed up (#789). Say so, with
    # the one command that does, rather than leave the data behind silently.
    if [[ -n "${target_vmid}" ]] && command -v pbs-controller >/dev/null 2>&1; then
        local _rp
        _rp="$(pbs-controller purge "${target_vmid}" --json 2>/dev/null | jq -r '.snapshots // empty' 2>/dev/null)"
        if [[ "${_rp}" =~ ^[0-9]+$ && "${_rp}" -gt 0 ]]; then
            warn "  ${_rp} restore point(s) of guest ${target_vmid} remain in the backup datastore."
            warn "  To erase them: backup-manager purge ${target_vmid}"
        fi
    fi

    # ── Done ─────────────────────────────────────────────────────────
    echo ""
    [[ -n "${health_origin}" ]] && health_rules_merge "${health_origin}"

    info "${GN}${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${GN}${BOLD}║  Module '${module}' deleted successfully        ${CL}"
    info "${GN}${BOLD}╚══════════════════════════════════════════════╝${CL}"
}

main "$@"
