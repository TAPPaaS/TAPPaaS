#!/usr/bin/env bash
#
# TAPPaaS Module Updater with Dependency Management
#
# Updates a TAPPaaS module safely: snapshots the VM, runs pre-update
# tests, performs the update, then verifies with post-update tests.
# Rolls back automatically on fatal post-update failure.
#
# Usage: update-module.sh [options] <module-name>
#
# Arguments:
#   module-name   Name of the module to update (must have a
#                 <module-name>.json in /home/tappaas/config/)
#
# Options:
#   -h, --help       Show this help message
#   --force          Proceed even if pre-update test fails
#   --allow-disruption  Authorize a disruptive change (guest reboot, node move)
#                    during the converge — see ADR-020 D8
#   --no-snapshot    Skip pre-update test, snapshot, and rollback
#   --debug          Show Debug-level messages
#   --silent         Suppress Info-level messages
#
# Exit codes:
#   0  Update succeeded, all tests passed
#   1  Update completed but post-update test failed (non-fatal)
#   2  Fatal error (rollback attempted if snapshot exists)
#
# Examples:
#   update-module.sh vaultwarden
#   update-module.sh --force litellm
#   update-module.sh --no-snapshot nextcloud
#   update-module.sh --debug openwebui
#
# The script performs these steps:
#   1. Create pre-update VM snapshot
#   2. Run pre-update tests (test-module.sh)
#   3. Run pre-update.sh hook (if present)
#   3.5. Apply the dependsOn delta with the right verb: install-service.sh for a
#        newly-added dependency, delete-service.sh for a removed one (#511)
#   4+5. Apply the merged config via `module-manager reconcile --apply`
#        (each dependency's update-service.sh, then the module's update.sh) —
#        the SAME apply reconcile performs, not a second copy of it (#495)
#   6. Run post-update tests (rollback on fatal failure)
#   7. On success, prune old snapshots to tappaas.snapshotRetention (#353)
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

# ── Options ──────────────────────────────────────────────────────────

OPT_FORCE=0
OPT_NO_SNAPSHOT=0
OPT_ALLOW_DISRUPTION=0

# ── Usage ────────────────────────────────────────────────────────────

usage() {
    cat << EOF
Usage: ${SCRIPT_NAME} [options] <module-name>

Update a TAPPaaS module with snapshot, testing, and rollback support.

Arguments:
    module-name    Name of the module (must have config in ${CONFIG_DIR}/)

Options:
    -h, --help        Show this help message
    --environment <name>  Target environment. The installed config
                          is <module>-<env>.json for a non-default/non-mgmt env;
                          <module>.json otherwise. Equivalent to naming the
                          suffixed module directly.
    --variant <name>      DEPRECATED alias for --environment.
    --force           Proceed although something says no: a pre-update test
                      that failed fatally (exit 2), or an archived/external
                      module. Never reboots, never overwrites the deployed
                      config. A non-fatal test failure (exit 1) never
                      blocks the update anyway
    --allow-disruption
                      Authorize downtime for this module now — a reboot or an
                      offline migrate. Without it such a change is deferred
    --rebuild-os      Build and switch the NixOS guest's system and re-apply
                      every dependency service, although nothing that goes
                      into them changed
    --no-snapshot     Skip pre-update test, snapshot, and rollback
    --debug           Show Debug-level messages
    --silent          Suppress Info-level messages

Exit codes:
    0  Update succeeded, all tests passed
    1  Update completed but post-update test failed (non-fatal)
    2  Fatal error (rollback attempted if snapshot exists)

Examples:
    ${SCRIPT_NAME} vaultwarden
    ${SCRIPT_NAME} --force litellm
    ${SCRIPT_NAME} nextcloud --environment foo
    ${SCRIPT_NAME} --no-snapshot nextcloud
    ${SCRIPT_NAME} --debug openwebui
EOF
}

# Compute the installed (effective) module name from a base module + environment
# (ADR-007 P5). No suffix for an empty env, 'mgmt', or the default environment;
# otherwise <module>-<env>. Mirrors install-module.sh's computation.
resolve_effective_module_name() {
    local mod="$1" env="$2"
    local site_file="${CONFIG_DIR}/site.json"
    local default_env=""
    if [[ -n "$env" ]]; then
        if [[ -f "$site_file" ]]; then
            default_env="$(jq -r '.defaultEnvironment // .name // empty' "$site_file" 2>/dev/null)"
        fi
        if [[ "$env" != "mgmt" && ( -z "$default_env" || "$env" != "$default_env" ) ]]; then
            printf '%s\n' "${mod}-${env}"
            return 0
        fi
    fi
    printf '%s\n' "${mod}"
}

# ── Helpers ──────────────────────────────────────────────────────────

# Update the module JSON: set updateTime and re-render in canonical Pattern A.
# Field reordering is now handled by regroup_to_pattern_a (called inside
# jq_module_write), so the explicit reorder step is no longer needed (#207).
# #584: the deployed config is part of what an update changes — `--set` writes a
# field, the 3-way merge folds in the new release — so it is part of what a
# rollback must put back. Taken before the first write, restored beside the VM
# snapshot (and on its own for a module that has no VM).
#
# They live as long as this run, which is as long as a rollback can need them:
# cleanup_update_files removes them on every exit. The one exception is a
# restore that FAILED — then they are the operator's only copy, the error names
# the file, and it is kept. Under ${TMPDIR:-/tmp}, so a test confines them to
# its own work directory. (Before this, every update left two files in /tmp:
# 225 on the test site in two weeks.)
CONFIG_BACKUP=""
ORIG_BACKUP=""
KEEP_CONFIG_BACKUP=0
CONFIG_BACKUP_WHAT="pre-update"


backup_module_config() {
    local module="$1"
    local src="${CONFIG_DIR}/${module}.json"
    [[ -f "${src}" ]] || return 0
    # `module modify --set` writes the config before it runs this update, and
    # names its copy from before that write: a rollback restores that one, so a
    # rolled-back modify leaves no --set behind.
    local orig_src="${src}.orig"
    if [[ -n "${TAPPAAS_PRE_MODIFY_CONFIG:-}" && -f "${TAPPAAS_PRE_MODIFY_CONFIG}" ]]; then
        src="${TAPPAAS_PRE_MODIFY_CONFIG}"
        orig_src="${TAPPAAS_PRE_MODIFY_ORIG:-}"
        CONFIG_BACKUP_WHAT="pre-modify"
    fi
    # A copy that could not be written in full (a full disk) is no copy: the
    # caller refuses the update rather than run it without a way back.
    CONFIG_BACKUP="$(mktemp "${TMPDIR:-/tmp}/tappaas-config-${module}.XXXXXX")" || { CONFIG_BACKUP=""; return 1; }
    if ! cp -p "${src}" "${CONFIG_BACKUP}" 2>/dev/null || ! cmp -s "${src}" "${CONFIG_BACKUP}"; then
        rm -f "${CONFIG_BACKUP}"; CONFIG_BACKUP=""
        return 1
    fi
    debug "  Config backed up to ${CONFIG_BACKUP}"

    # The merge baseline goes with it (#688). Step 0 advances <module>.json.orig
    # to the release it just merged; restoring the config alone leaves the
    # baseline claiming fields the config never received, and the NEXT merge
    # reads that as "the operator removed them" — rule 2a then DROPS what the
    # release still declares, or rule 5 pins a value the operator never chose.
    ORIG_BACKUP=""
    if [[ -n "${orig_src}" && -f "${orig_src}" ]]; then
        ORIG_BACKUP="$(mktemp "${TMPDIR:-/tmp}/tappaas-orig-${module}.XXXXXX")" || { ORIG_BACKUP=""; return 1; }
        if ! cp -p "${orig_src}" "${ORIG_BACKUP}" 2>/dev/null || ! cmp -s "${orig_src}" "${ORIG_BACKUP}"; then
            rm -f "${ORIG_BACKUP}"; ORIG_BACKUP=""
            return 1
        fi
    fi
    return 0
}

# Put <copy> back as <dest> without ever leaving <dest> half-written: copied
# beside it, checked, then renamed over it. Usage: _restore_file <copy> <dest>
_restore_file() {
    local copy="$1" dest="$2" t
    t="$(mktemp "${dest}.new.XXXXXX" 2>/dev/null)" || return 1
    if cp -p "${copy}" "${t}" 2>/dev/null && cmp -s "${copy}" "${t}"; then
        mv "${t}" "${dest}"
        return 0
    fi
    rm -f "${t}"
    return 1
}

# Free space on the filesystem holding the configs, in MiB (empty if unknown).
config_fs_free_mb() {
    df -Pm "${CONFIG_DIR}" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

restore_module_config() {
    local module="$1"
    local dst="${CONFIG_DIR}/${module}.json"
    [[ -n "${CONFIG_BACKUP}" && -f "${CONFIG_BACKUP}" ]] || { warn "No pre-update config copy — ${dst} left as it is"; return 1; }
    if _restore_file "${CONFIG_BACKUP}" "${dst}"; then
        info "  ${GN}✓${CL} Config restored to its ${CONFIG_BACKUP_WHAT:-pre-update} content (${dst})"
        # …and with it the baseline, so the next merge judges against the state
        # the config is actually in (#688).
        if [[ -n "${ORIG_BACKUP}" && -f "${ORIG_BACKUP}" ]]; then
            if _restore_file "${ORIG_BACKUP}" "${dst}.orig"; then
                info "     …and its merge baseline, so the next update re-adopts what this one discarded"
            else
                KEEP_CONFIG_BACKUP=1
                warn "     could NOT restore ${dst}.orig — the next merge will judge against a baseline this config never reached; the pre-update baseline is kept at ${ORIG_BACKUP}"
            fi
        elif [[ -f "${dst}.orig" ]]; then
            warn "     no pre-update baseline was captured — ${dst}.orig may be ahead of the config"
        fi
    else
        KEEP_CONFIG_BACKUP=1
        fatal "Could not restore ${dst} from ${CONFIG_BACKUP} — do it by hand (the copy is kept)"
    fi
}

# On every exit: the run's own temporary files. The config backups go too,
# unless a restore from them failed (KEEP_CONFIG_BACKUP) — see above.
cleanup_update_files() {
    rm -f "${PRE_TEST_LOG:-}"
    [[ "${KEEP_CONFIG_BACKUP}" == 1 ]] && return 0
    rm -f "${CONFIG_BACKUP:-}" "${ORIG_BACKUP:-}"
    return 0
}

finalize_config() {
    local module="$1"

    # Set updateTime (local time, YYYYMMDD-HH:MM:SS). Pattern A-aware write.
    local update_time
    update_time=$(date +'%Y%m%d-%H:%M:%S')
    if jq_module_write "${module}" '.updateTime = $t' --arg t "${update_time}"; then
        debug "  Set updateTime = ${update_time}"
    else
        warn "Could not set updateTime"
    fi
}

# Roll back to the pre-update snapshot after a fatal failure (#307). Mirrors the
# post-update-test fatal handling so that ANY mutating step — the pre-update
# hook, the dependency updaters, the module's own update.sh, or the post-update
# test — recovers the same way instead of leaving a half-updated module. The VM
# is reachable for the restore via the node FQDNs pinned in the cicd's
# /etc/hosts (networking.hosts in tappaas-cicd.nix), so rollback works even when
# a firewall update has taken DNS down. Does NOT exit — the caller exits.
# Args: <module> <snapshot_created: true|false>
attempt_rollback() {
    local module="$1" snap_created="$2"
    # The config comes back either way: it is this script's own write, and a
    # module without a VM has nothing else to roll back (#584).
    restore_module_config "${module}" || true
    # What its services were applied from no longer describes the rolled-back
    # guest: the next update re-applies them all (#943).
    rm -f "${TAPPAAS_RECONCILE_STATE_DIR:-/var/lib/tappaas/reconcile}/${module}.json" 2>/dev/null || true
    if [[ "${OPT_NO_SNAPSHOT}" -eq 1 ]]; then
        warn "VM rollback skipped (--no-snapshot) — manual intervention required"
        return
    fi
    if [[ "${snap_created}" == true ]]; then
        warn "Attempting rollback to pre-update snapshot..."
        if /home/tappaas/bin/snapshot-vm.sh "${module}" --restore 1; then
            info "  ${GN}✓${CL} Rollback completed — VM restored to pre-update state"
            # The restore returns once the guest agent answers, which is boot,
            # not service: the module's own services are still starting. Gate
            # the test as Step 6 does, or a healthy rollback fails it (#808).
            local rb_host
            rb_host="$(module_guest_host "${module}")"
            if [[ -n "${rb_host}" ]]; then
                { settle_guest "${module}" "${rb_host}" 180 \
                  && wait_for_module_ready "${module}" "${rb_host}" 180 hook-only; } \
                    || warn "  '${module}' not ready after rollback — post-rollback tests may see a starting service"
            fi
            info "  Running post-rollback verification..."
            local rollback_test_exit=0 rb_log
            rb_log="$(mktemp)"
            # Runtime-only, like the baseline it is graded against (Step 2).
            run_graded_test "${rb_log}" --runtime-only "${module}" || rollback_test_exit=$?
            case "$(rollback_verdict "${rb_log}" "${rollback_test_exit}")" in
                pass) info "  ${GN}✓${CL} Post-rollback tests passed — module is back to working state" ;;
                same) warn "  Post-rollback tests fail only checks that already failed before the update — the module is back where it was"
                      echo "TEST-WARN: ${module}: after the rollback $(failed_checks "${rb_log}" | paste -sd ';' -)" ;;
                *)    fatal "Post-rollback tests also failed (exit ${rollback_test_exit})$(failed_checks "${rb_log}" | comm -13 <(failed_checks "${PRE_TEST_LOG}") - | paste -sd ';' - | sed 's/^./ — new since before the update: &/')" ;;
            esac
            rm -f "${rb_log}"
        else
            fatal "Rollback failed — manual intervention required"
        fi
    elif [[ -f "${CONFIG_DIR}/${module}.json" ]] \
         && ! jq -e '.dependsOn // [] | index("cluster:vm")' "${CONFIG_DIR}/${module}.json" &>/dev/null; then
        # Step 1's test: no cluster:vm, no snapshot. A device fleet, a policy
        # module: the restored config is all there was to roll back.
        info "  No VM of its own — restoring its config was the whole rollback"
    else
        error "  No VM snapshot available for rollback — manual intervention required"
    fi
}

# fatal() + rollback + exit 2, for any failure AFTER the pre-update snapshot
# (#307). Use at every post-snapshot fatal exit so a broken update is rolled
# back rather than left in place.
# Args: <module> <snapshot_created> <message>
fatal_with_rollback() {
    local module="$1" snap_created="$2" message="$3"
    fatal "${message}"
    attempt_rollback "${module}" "${snap_created}"
    exit 2
}

# Prune old pre-update snapshots down to tappaas.snapshotRetention (#353). Every
# update creates a snapshot (Step 1) but nothing pruned them, so per-VM chains
# grew without bound (observed on vm:130). Runs only on the success paths — never
# after a rollback, which wants the history kept — and only when this run
# actually created a snapshot. Best-effort: a cleanup failure is a warning, not
# fatal, so it can never fail an otherwise-successful update. snapshot-vm.sh
# --cleanup keeps the newest N, so this run's snapshot (and --restore 1) is safe.
# Args: <module> <snapshot_created: true|false>
prune_snapshots() {
    local module="$1" snap_created="$2"
    [[ "${snap_created}" == true ]] || return 0
    local keep
    keep="$(snapshot_retention)"
    debug "  Pruning old snapshots, keeping last ${keep}..."
    if /home/tappaas/bin/snapshot-vm.sh "${module}" --cleanup "${keep}"; then
        debug "  ${GN}✓${CL} Snapshot retention enforced (keeping last ${keep})"
    else
        warn "Snapshot cleanup failed — old snapshots may remain (non-fatal)"
    fi
}

# Apply the dependsOn delta between two states with the correct lifecycle verb
# (#511). reconcile (update-module Steps 4+5) runs update-service.sh — a RE-WIRE
# — blanket over the whole current dependsOn list. That is correct for a
# dependency already provisioned on this install, but wrong for one the release
# just ADDED: it has never been set up here, so it needs install-service.sh
# (create) first; one the release REMOVED needs delete-service.sh to tear the
# integration down. Both run here — called after the snapshot so an
# install-service failure rolls back — before the blanket reconcile, which then
# converges the freshly-created integration via update-service.sh as usual.
# Adopting the released list itself is unchanged; the merge already reported it.
#
# Args: <module> <snapshot_created> <dep_env> <deps_before> <deps_after> [integ_after]
#   deps_before/deps_after: newline-separated coordinates — the UNION of dependsOn
#   and integratesWith (#501), so a coordinate that merely moves between the two
#   lists is neither added nor removed. integ_after: the integratesWith subset,
#   used only to soften an added coordinate's failure from rollback to a warning.
apply_dependson_delta() {
    local module="$1" snap_created="$2" dep_env="$3" deps_before="$4" deps_after="$5"
    # integ_after (#501): the coordinates that are OPTIONAL after the merge. An
    # added coordinate in this set whose install-service.sh fails only warns —
    # an optional integration must never roll back the whole update.
    local integ_after="${6:-}"

    # added = in deps_after, not in deps_before (order preserved from deps_after).
    local deps_added deps_removed dep
    deps_added=""
    if [[ -n "${deps_after}" ]]; then
        while IFS= read -r dep; do
            [[ -n "${dep}" ]] || continue
            grep -Fxq -- "${dep}" <<<"${deps_before}" || deps_added+="${dep}"$'\n'
        done <<<"${deps_after}"
    fi
    deps_removed=""
    if [[ -n "${deps_before}" ]]; then
        while IFS= read -r dep; do
            [[ -n "${dep}" ]] || continue
            grep -Fxq -- "${dep}" <<<"${deps_after}" || deps_removed+="${dep}"$'\n'
        done <<<"${deps_before}"
    fi

    if [[ -z "${deps_added}${deps_removed}" ]]; then
        debug "  No dependsOn changes — nothing to install or delete"
        return 0
    fi

    # A release does not drop several dependencies of a module and leave it
    # with none; a config that lost them all was damaged, not changed. Tear
    # nothing down for it.
    if [[ -z "${deps_after}" && "$(grep -c . <<<"${deps_removed}")" -ge 2 ]]; then
        fatal_with_rollback "${module}" "${snap_created}" "the merged config lists no dependencies at all — refusing to delete every integration of '${module}'"
    fi

    # Removed first: tear the old integration down before the module re-converges.
    while IFS= read -r dep; do
        [[ -n "${dep}" ]] || continue
        local rprovider rservice rdir rscript
        rprovider="$(resolve_provider_module "${dep%%:*}" "${dep_env}")"
        rservice="${dep##*:}"
        if ! rdir="$(get_module_dir "${rprovider}" 2>/dev/null)"; then
            warn "  Cannot find provider '${rprovider}' for removed dependency '${dep}' — skipping delete-service.sh"
            continue
        fi
        ensure_scripts_executable "${rdir}"
        rscript="${rdir}/services/${rservice}/delete-service.sh"
        if [[ ! -x "${rscript}" ]]; then
            info "  ${dep}: removed, but provider ships no delete-service.sh — skipping"
            continue
        fi
        info "  Removed dependency ${BL}${dep}${CL} — running delete-service.sh for '${module}'..."
        if run_provider_service "${rprovider}" "${rscript}" "${module}"; then
            info "  ${GN}✓${CL} ${dep} delete-service completed"
        else
            warn "  ${dep} delete-service returned non-zero (continuing)"
        fi
    done <<<"${deps_removed}"

    # Added next: create the integration so reconcile's update-service.sh converges it.
    while IFS= read -r dep; do
        [[ -n "${dep}" ]] || continue
        local aprovider aservice adir ascript
        aprovider="$(resolve_provider_module "${dep%%:*}" "${dep_env}")"
        aservice="${dep##*:}"
        if ! adir="$(get_module_dir "${aprovider}" 2>/dev/null)"; then
            warn "  Cannot find provider '${aprovider}' for added dependency '${dep}' — skipping install-service.sh"
            continue
        fi
        ensure_scripts_executable "${adir}"
        ascript="${adir}/services/${aservice}/install-service.sh"
        if [[ ! -x "${ascript}" ]]; then
            info "  ${dep}: added, but provider ships no install-service.sh — reconcile will converge via update-service.sh"
            continue
        fi
        local a_optional=false
        grep -Fxq -- "${dep}" <<<"${integ_after}" && a_optional=true
        if [[ "${a_optional}" == "true" ]]; then
            info "  Newly-added integration ${BL}${dep}${CL} — running install-service.sh (create) for '${module}'..."
            if run_provider_service "${aprovider}" "${ascript}" "${module}"; then
                info "  ${GN}✓${CL} ${dep} integration wired"
            elif [[ "${dep}" == identity:* ]]; then
                fatal_with_rollback "${module}" "${snap_created}" \
                    "sign-in could not be wired: install-service.sh failed for '${dep}' — the module is rolled back; see the lines above"
            else
                warn "  ${dep} install-service returned non-zero — optional integration not wired (continuing)"
            fi
        else
            info "  Newly-added dependency ${BL}${dep}${CL} — running install-service.sh (create) for '${module}'..."
            if run_provider_service "${aprovider}" "${ascript}" "${module}"; then
                info "  ${GN}✓${CL} ${dep} install-service completed"
            else
                fatal_with_rollback "${module}" "${snap_created}" \
                    "install-service.sh failed for newly-added dependency '${dep}'"
            fi
        fi
    done <<<"${deps_added}"
}

# run_provider_service <provider-module> <script> <module> — a provider's
# install/delete-service.sh, under the same per-provider lock reconcile takes
# when a sweep updates several modules at once (TAPPAAS_PROVIDER_LOCKS=1): two
# modules never write one provider's shared state together. Not the OS
# templates, and not when this process already holds that provider's lock.
run_provider_service() {
    local provider="$1" script="$2" module="$3"
    if [[ "${TAPPAAS_PROVIDER_LOCKS:-0}" == "1" && "${provider}" != templates* \
          && ",${TAPPAAS_PROVIDER_LOCK_HELD:-}," != *",${provider},"* ]]; then
        local lockdir="${TAPPAAS_LOCK_DIR:-/var/lib/tappaas/locks}"
        if mkdir -p "${lockdir}" 2>/dev/null; then
            TAPPAAS_PROVIDER_LOCK_HELD="${TAPPAAS_PROVIDER_LOCK_HELD:+${TAPPAAS_PROVIDER_LOCK_HELD},}${provider}" \
                flock -w 3600 "${lockdir}/provider-${provider}.lock" "${script}" "${module}"
            return
        fi
    fi
    "${script}" "${module}"
}

# ── Graded tests (#635) ──────────────────────────────────────────────

# Pre-update test output, the baseline Step 6 compares against. Empty when the
# pre-update test did not run (--no-snapshot): then every failure is new.
PRE_TEST_LOG="$(mktemp)"
trap cleanup_update_files EXIT

# run_graded_test <log> <test-module.sh args...> — run it, show its output as
# before, keep a copy in <log>; returns test-module.sh's exit code.
# settle_guest <module> <host> <timeout> — wait_for_guest_settled, unless the
# module's guest takes no ssh ("sshAccess": false: an appliance such as Home
# Assistant OS). The wait asks over ssh, so for such a guest it only ever heard
# "Connection refused" and spent its whole timeout (300 s before an update,
# 180 s after a rollback). Its ready.sh, if any, still says when it is up. A
# container is asked through its node, sshd or not (#910).
settle_guest() {
    local module="$1" host="$2" timeout="$3"
    if jq -e '.kind == "lxc" or ((.dependsOn // []) | index("cluster:lxc") != null)' \
            "${CONFIG_DIR}/${module}.json" >/dev/null 2>&1; then
        wait_for_container_settled "$(jq -r '.vmid // empty' "${CONFIG_DIR}/${module}.json")" "${timeout}"
        return
    fi
    if jq -e '[.sshAccess, (.config["cluster:vm"] // {}).sshAccess] | any(. == false)' \
            "${CONFIG_DIR}/${module}.json" >/dev/null 2>&1; then
        debug "  ${host} takes no ssh (sshAccess=false) — not asking whether it has booted"
        return 0
    fi
    wait_for_guest_settled "${host}" "${timeout}"
}

# The module's guest as <vmname>.<zone0>.internal; empty for a module without
# one (cluster, templates — nothing to wait for). A device module (a bridge, a
# camera) sets vmname and zone0 as the device's alias but has no vmid: no guest
# either (#879) — waiting for it cost every such module its full timeout. An
# optional second argument names the zone to use instead of the config's.
module_guest_host() {
    local cfg vm zone
    cfg="$(read_module_config "$1")" || return 0
    [[ -n "$(jq -r '.vmid // empty' <<<"${cfg}")" ]] || return 0
    vm="$(jq -r '.vmname // empty' <<<"${cfg}")"
    zone="${2:-$(jq -r '.zone0 // empty' <<<"${cfg}")}"
    [[ -n "${vm}" && -n "${zone}" ]] && printf '%s.%s.internal\n' "${vm}" "${zone}"
    return 0
}

run_graded_test() {
    local log="$1"; shift
    local rc=0
    "${TAPPAAS_TEST_MODULE_BIN:-/home/tappaas/bin/test-module.sh}" "$@" \
        > >(tee -a "${log}") 2> >(tee -a "${log}" >&2) || rc=$?
    wait
    return "${rc}"
}

# failed_checks <log> — one line per failed check, colour and prefix removed,
# sorted. A check is a ✗ line, or a line of a module's own test.sh that starts
# with [FAIL] or FAIL: — test-module.sh reports a failing test.sh as ONE ✗ line
# and passes its output through, so without these a check that newly fails
# inside a test.sh that already failed would be graded old. Digit runs become
# '#', so the same check with another timing, count or version compares equal;
# what is left of a bare count ("FAIL: 3" in a summary) is no check at all.
failed_checks() {
    sed 's/\x1b\[[0-9;]*m//g' "$1" 2>/dev/null \
        | sed -n -e 's/.*✗[[:space:]]*//p' \
                 -e 's/^[[:space:]]*\[FAIL\][[:space:]]*//p' \
                 -e 's/^[[:space:]]*FAIL:[[:space:]]*//p' \
        | sed -E 's/[0-9]+/#/g; s/[[:space:]]+$//' | grep -vxE '#?' | sort -u
}

# rollback_verdict <log> <exit> — grade the post-rollback test against the
# pre-update baseline: pass (exit 0), same (it fails, but only checks that also
# failed before the update — the rollback put the module back where it was), or
# fatal (a check the baseline did not fail, or a failure with no check named).
rollback_verdict() {
    local log="$1" rc="$2" now
    [[ "${rc}" -eq 0 ]] && { echo pass; return; }
    now="$(failed_checks "${log}")"
    if [[ -n "${now}" && -z "$(comm -13 <(failed_checks "${PRE_TEST_LOG}") <(printf '%s\n' "${now}"))" ]]; then
        echo same
    else
        echo fatal
    fi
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
    local module=""
    local environment=""

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)   usage; exit 0 ;;
            --force)        OPT_FORCE=1; shift ;;
            --no-snapshot)  OPT_NO_SNAPSHOT=1; shift ;;
            --allow-disruption) OPT_ALLOW_DISRUPTION=1; shift ;;
            --rebuild-os)   export TAPPAAS_REBUILD_OS=1; shift ;;
            --debug)        OPT_DEBUG=1; export TAPPAAS_DEBUG=1; shift ;;
            --silent)    OPT_SILENT=1; export TAPPAAS_SILENT=1; shift ;;
            --environment)
                [[ -n "${2:-}" ]] || { fatal "--environment requires a value"; exit 2; }
                environment="$2"; shift 2 ;;
            --variant)
                [[ -n "${2:-}" ]] || { fatal "--variant requires a value"; exit 2; }
                environment="$2"
                warn "--variant is deprecated; treating as --environment ${2}"
                shift 2 ;;
            -*)          fatal "Unknown option: $1"; usage; exit 2 ;;
            *)
                if [[ -z "${module}" ]]; then
                    module="$1"
                else
                    fatal "Unexpected argument: $1"
                    usage
                    exit 2
                fi
                shift
                ;;
        esac
    done

    if [[ -z "${module}" ]]; then
        fatal "Module name is required"
        usage
        exit 2
    fi

    # ADR-007 P5: map a base module + --environment to the installed config name
    # (<module>-<env> for a non-default env). If the caller already passed the
    # suffixed name, this leaves it unchanged.
    if [[ -n "${environment}" ]]; then
        local _eff
        _eff="$(resolve_effective_module_name "${module}" "${environment}")"
        if [[ "${_eff}" != "${module}" && ! -f "${CONFIG_DIR}/${module}.json" ]]; then
            module="${_eff}"
        fi
    fi

    local module_json="${CONFIG_DIR}/${module}.json"

    # Quick sanity check — config must exist
    if [[ ! -f "${module_json}" ]]; then
        fatal "Module config not found: ${module_json} — is the module installed?"
        exit 2
    fi

    # A full disk turns every write of this update into an empty file, and an
    # emptied config reads as "every dependency removed". Not tonight, then.
    local free_mb min_mb="${TAPPAAS_UPDATE_MIN_FREE_MB:-256}"
    free_mb="$(config_fs_free_mb)"
    if [[ "${free_mb}" =~ ^[0-9]+$ && "${free_mb}" -lt "${min_mb}" ]]; then
        error "Not updating '${module}': only ${free_mb} MiB free on the disk holding ${CONFIG_DIR} (needs ${min_mb} MiB)"
        error "  Free space on this machine, then run the update again."
        exit 1
    fi

    # Before the first write to it (#584).
    if ! backup_module_config "${module}"; then
        error "Not updating '${module}': its config could not be copied for a rollback (is the disk full?)"
        exit 1
    fi

    info "${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${BOLD}║  TAPPaaS Module Update: ${BL}${module}${CL}"
    if [[ "${OPT_FORCE}" -eq 1 ]]; then
        info "${BOLD}║  Mode: ${YW}--force${CL}"
    fi
    if [[ "${OPT_ALLOW_DISRUPTION}" -eq 1 ]]; then
        info "${BOLD}║  Mode: ${YW}--allow-disruption${CL}"
    fi
    if [[ "${OPT_NO_SNAPSHOT}" -eq 1 ]]; then
        info "${BOLD}║  Mode: ${YW}--no-snapshot${CL}"
    fi
    info "${BOLD}╚══════════════════════════════════════════════╝${CL}"

    # ── Lifecycle guard (#441) ───────────────────────────────────────
    # archived (#215) and external (#216) modules are not in the update
    # lifecycle: the first has no VM (delete-module.sh --archive removed it and
    # kept the config for restore), the second is managed outside TAPPaaS. Both
    # used to run the whole update: Step 0 rewrote the config and advanced its
    # .orig baseline, Step 1's snapshot failed with only a warning, and Step 2's
    # pre-update test then aborted with exit 2 — so a decommissioned module was
    # reported as a FAILED update after its config had already been rewritten.
    #
    # Must sit BEFORE Step 0; that is the step doing the write. exit 0, because
    # "correctly not updated" is a success for every caller (update-tappaas
    # counts a non-zero rc as a failed module). --force is the escape hatch for
    # a deliberate restore-then-update.
    local module_status
    module_status="$(read_module_config "${module}" | jq -r '.status // ""' | tr '[:upper:]' '[:lower:]')"
    if [[ "${module_status}" == "archived" || "${module_status}" == "external" ]]; then
        if [[ "${OPT_FORCE}" -eq 1 ]]; then
            warn "Module '${module}' has status=${module_status} — updating anyway (--force)"
        else
            info "  Module '${module}' has ${BL}status=${module_status}${CL} — not in the update lifecycle; skipping."
            info "  Use ${YW}--force${CL} to update it anyway (e.g. after restoring an archived VM)."
            exit 0
        fi
    fi

    # ── Licence (paid modules) ───────────────────────────────────────
    # A paid module the licence no longer lists, or on a site whose key is
    # revoked, keeps running at its version: not updated, and not a failure.
    local _lic_dir
    _lic_dir="$(module_source_dir "${module}" 2>/dev/null || true)"
    if ! licence_gate "${module_json}" "$( [[ -n "${_lic_dir}" ]] && basename "${_lic_dir}" || echo "${module}")" update "${_lic_dir}"; then
        warn "  '${module}' keeps running at its version, without updates"
        exit 0
    fi

    # ── Step 0: 3-way merge module config against new release source (#207) ──
    # Reconciles operator customizations with release updates BEFORE we
    # snapshot or run hooks, so the snapshot and all hooks see the merged
    # config. Per-leaf rule: adopt release for fields the operator hasn't
    # touched; pin fields the operator has customized. .orig advances to the
    # current release. If .orig is missing (pre-#207 install) we backfill it
    # from source so existing customizations remain pinned.
    info "${BOLD}Update Step 0: Reconcile module config (3-way merge)${CL}"
    # Capture dependsOn + integratesWith BEFORE the merge so Step 3.5 can act on
    # the delta with the correct verb: a newly-added coordinate has never been
    # provisioned on this install, so it needs install-service.sh (create), not
    # the update-service.sh re-wire reconcile runs blanket over the list (#511).
    # The delta is computed over the UNION of both lists so that RECLASSIFYING a
    # coordinate dependsOn⇄integratesWith (e.g. #501 migrating vllm-amd:inference
    # to optional) is a no-op — the wiring already in place is neither torn down
    # nor recreated, only the guard semantics change (#501).
    local deps_before
    deps_before="$(read_module_config "${module}" 2>/dev/null | jq -r '((.dependsOn // []) + (.integratesWith // [])) | .[]' 2>/dev/null || true)"
    # None of the three ways this can go wrong is a "skip" any more (#659). An
    # update whose Step 0 did not run has not reconciled the deployed config
    # with the release, so reporting success for it tells the operator a change
    # landed when it did not — and the next one will be just as invisible.
    local module_dir_pre
    if ! module_dir_pre="$(module_source_dir "${module}")"; then
        error "Cannot locate the source of '${module}': its config records no ${BL}.moduleSource${CL} and no registered repository's catalog lists it."
        error "  Step 0 (the 3-way merge) cannot run, so this update would not bring release changes into the deployed config."
        error "  Refusing to report success for an update that reconciles nothing."
        error "  Fix: add the repository the module comes from, or reinstall it from its source directory."
        exit 1
    fi
    if [[ ! -f /home/tappaas/bin/apply-json-merge.sh ]]; then
        error "apply-json-merge.sh is not installed — the 3-way merge cannot run for '${module}'"
        exit 1
    fi
    # shellcheck disable=SC1091
    . /home/tappaas/bin/apply-json-merge.sh
    if apply_three_way_merge "${module}" "${module_dir_pre}"; then
        debug "  ${GN}✓${CL} Config reconciliation complete"
    else
        error "The 3-way merge failed for '${module}' — the deployed config was NOT reconciled with the release."
        error "  Refusing to continue: an update that keeps the old config and reports success is how a module"
        error "  silently falls out of the release stream."
        exit 1
    fi

    # dependsOn + integratesWith AFTER the merge — the delta vs deps_before is
    # applied in Step 3.5. integ_after alone classifies which added coordinates
    # are OPTIONAL, so their install-service.sh failure warns instead of rolling
    # back the whole update (#501).
    # The merged config must read back as an object before anything acts on
    # it: an unreadable one would look like "every dependency removed", and
    # Step 3.5 would tear down each of them.
    local deps_after integ_after cfg_after
    if ! cfg_after="$(read_module_config "${module}" 2>/dev/null)" \
       || ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"${cfg_after}"; then
        error "The merged config of '${module}' cannot be read back — stopping before anything acts on it."
        restore_module_config "${module}"
        exit 1
    fi
    deps_after="$(jq -r '((.dependsOn // []) + (.integratesWith // [])) | .[]' <<<"${cfg_after}")"
    integ_after="$(jq -r '.integratesWith // [] | .[]' <<<"${cfg_after}")"

    # ── Step 1: Pre-update snapshot (only for modules with a VM) ─────
    local snapshot_created=false
    local has_vm=false
    if read_module_config "${module}" | jq -e '.dependsOn // [] | index("cluster:vm")' &>/dev/null; then
        has_vm=true
    fi
    # A machine (or any module without a VM) has nothing to snapshot: no step
    # header that promises one (#665).
    if [[ "${has_vm}" == true ]]; then
        info "${BOLD}Update Step 1: Create pre-update snapshot: ${BL}${module}${CL}"
    else
        debug "Update Step 1: no pre-update snapshot — ${module} has no VM"
    fi

    local self_vm; self_vm="$(read_module_config "${module}" | jq -r '.vmname // empty')"
    [[ -n "${self_vm}" ]] || self_vm="${module}"

    if [[ "${OPT_NO_SNAPSHOT}" -eq 1 ]]; then
        debug "  Skipped (--no-snapshot)"
    elif [[ "${self_vm}" == "$(hostname)" || "${self_vm}" == "$(hostname -s)" ]]; then
        # SELF-UPDATE GUARD (#352, incident 2026-06-15): never snapshot the VM that
        # is running THIS updater. `qm snapshot` fsfreezes the guest via the QEMU
        # agent; freezing the controller's own root FS mid-update can hang the thaw
        # and strand the VM for hours (same class as the #275 self-reboot guard).
        # Proceed WITHOUT a snapshot — so snapshot_created stays false and no later
        # rollback will try to stop/restore this VM from inside. Info, not a
        # warning: every sweep takes this path, so there is nothing to act on.
        debug "  No pre-update snapshot: ${self_vm} is this controller VM (a self-snapshot fsfreezes its own root FS)"
    elif [[ "${has_vm}" == true ]]; then
        # A guest a backup is holding cannot be snapshotted (#686). Wait for the
        # lock rather than failing on it: the two schedules simply met.
        local _vmid _node
        _vmid="$(read_module_config "${module}" | jq -r '(.vmid // (.config? // {} | to_entries[]?.value.vmid?)) // empty' | head -1)"
        # The node the guest is on, which a --set node= (or a failover) can make
        # differ from the declared one; a lock looked for elsewhere is never seen.
        _node=""
        [[ -n "${_vmid}" ]] && declare -F vm_node_holding >/dev/null 2>&1 \
            && _node="$(vm_node_holding "${_vmid}" </dev/null)"
        [[ -n "${_node}" ]] || _node="$(read_module_config "${module}" | jq -r '.node // empty')"
        if [[ -n "${_vmid}" && -n "${_node}" ]] \
            && declare -F wait_for_vm_unlock >/dev/null 2>&1 \
            && ! wait_for_vm_unlock "${_vmid}" "${_node}" "${TAPPAAS_LOCK_WAIT:-600}"; then
            # DEFERRED, not failed: nothing is wrong with the module, and an
            # update without a rollback point is not worth taking tonight.
            info "DEFERRED: ${module} — its VM is locked by another Proxmox task; no pre-update snapshot could be taken"
            info "  It updates on the next sweep, when the lock is gone."
            exit 0
        fi

        # Capture snapshot-vm.sh (+ qm) output → [Debug] when green; surfaced on failure.
        local _snap_out _snap_rc _sl
        _snap_out="$(/home/tappaas/bin/snapshot-vm.sh "${module}" 2>&1)" && _snap_rc=0 || _snap_rc=$?
        if [[ ${_snap_rc} -eq 0 ]]; then
            if [[ -n "${_snap_out}" ]]; then while IFS= read -r _sl; do debug "  ${_sl}"; done <<<"${_snap_out}"; fi
            debug "  ${GN}✓${CL} Snapshot created"
            snapshot_created=true
        else
            # No snapshot means no way back. Updating anyway was the old
            # behaviour and it is how a module ends up half-changed with
            # "manual intervention required" and nothing to restore from.
            if [[ -n "${_snap_out}" ]]; then printf '%s\n' "${_snap_out}" >&2; fi
            info "DEFERRED: ${module} — its pre-update snapshot could not be taken, so the update was not started"
            info "  Fix what stopped the snapshot, or run with --no-snapshot to update deliberately without one."
            exit 0
        fi
    fi

    # ── Step 2: Pre-update test ───────────────────────────────────────
    info "${BOLD}Update Step 2: Run pre-update tests${CL}"

    if [[ "${OPT_NO_SNAPSHOT}" -eq 1 ]]; then
        info "  Skipped (--no-snapshot)"
    else
        # --runtime-only: this test is a GATE on a mutation, so it must ask
        # "is this module healthy enough to update", not "is the source tree
        # correct". A module's offline unit suites and generated-doc checks say
        # nothing about the former, and failing one here aborts the update of a
        # perfectly healthy module — which is how a stale generated README
        # stopped the mothership updating itself for three nights (#595). Those
        # checks still run for an operator, and in the deep sweep.
        #
        # The gate honours the suite's own grading (#635): exit 2 is fatal and
        # aborts; exit 1 is failed assertions, often in other modules' records,
        # and the update proceeds. Those failures become the baseline Step 6
        # compares against, so only a failure the update introduced fails it.
        # Settled first (#700): a guest still booting — the sweep's own node
        # reboots and OS updates leave them so — is "not healthy YET", and
        # failing the gate on it skipped a healthy module's update for the
        # night. A timeout does not stop the gate; it says which it was.
        # A `modify --set zone0=…` has already written the NEW zone; the guest is
        # still in the old one until the converge moves it. modify hands the old
        # zone over (TAPPAAS_PRE_GATE_ZONE0), so the baseline tests the guest
        # where it is — measured on hrossen 2026-10-17, the gate otherwise waited
        # 300 s for a name that did not exist yet and failed fatally.
        local pre_test_exit=0 gate_host gate_note="" pre_zone="${TAPPAAS_PRE_GATE_ZONE0:-}"
        local -a pre_zone_arg=()
        [[ -n "${pre_zone}" ]] && pre_zone_arg=(--zone0 "${pre_zone}")
        gate_host="$(module_guest_host "${module}" "${pre_zone}")"
        if [[ -n "${gate_host}" ]]; then
            if ! settle_guest "${module}" "${gate_host}" "${TAPPAAS_READY_WAIT:-300}" \
               || ! wait_for_module_ready "${module}" "${gate_host}" "${TAPPAAS_READY_WAIT:-300}" hook-only; then
                gate_note=" — the guest had NOT become ready within ${TAPPAAS_READY_WAIT:-300}s, so this may be a module still starting"
            fi
        fi
        run_graded_test "${PRE_TEST_LOG}" --runtime-only "${pre_zone_arg[@]}" "${module}" || pre_test_exit=$?

        if [[ "${pre_test_exit}" -eq 0 ]]; then
            debug "  ${GN}✓${CL} Pre-update tests passed"
        elif [[ "${pre_test_exit}" -eq 1 ]]; then
            warn "Pre-update tests failed (exit 1, not fatal)${gate_note} — updating anyway; these failures are the baseline for the post-update test"
        elif [[ "${OPT_FORCE}" -eq 1 ]]; then
            warn "Pre-update tests failed fatally (exit ${pre_test_exit})${gate_note} — continuing due to --force"
        else
            fatal "Pre-update tests failed fatally (exit ${pre_test_exit})${gate_note} — aborting update"
            error "  Use --force to override"
            exit 2
        fi
    fi

    # ── Step 3: Run pre-update.sh if present ─────────────────────────
    info "${BOLD}Update Step 3: Run pre-update hook${CL}"

    local module_dir=""
    if module_dir=$(get_module_dir "${module}" 2>/dev/null); then
        ensure_scripts_executable "${module_dir}"
        if [[ -x "${module_dir}/pre-update.sh" ]]; then
            debug "  Running ${module_dir}/pre-update.sh..."
            cd "${module_dir}"
            if ./pre-update.sh "${module}"; then
                debug "  ${GN}✓${CL} pre-update.sh completed"
            else
                fatal_with_rollback "${module}" "${snapshot_created}" "Module pre-update.sh failed"
            fi
        else
            debug "  No pre-update.sh found — skipping"
        fi
    else
        info "  Module location not set — skipping"
    fi

    # ── Step 3.4: The module's own controllers and managers (ADR-035 D5) ──
    # Rebuilt, relinked and recorded for this instance before the module's
    # update.sh runs (inside reconcile, below), which registers the instance
    # with their manager (D6). Two copies of one module both get here: the
    # second finds the entry and only adds itself to it.
    if [[ -n "${module_dir}" && -r "${module_dir}/$(basename "${module_dir}").json" ]] \
       && jq -e '(.controllers // []) + (.managers // []) | length > 0' "${module_dir}/$(basename "${module_dir}").json" >/dev/null 2>&1; then
        info "${BOLD}Update Step 3.4: Register the module's controllers and managers${CL}"
        cpc_register "${module_dir}" "$(basename "${module_dir}")" "${module}" \
            || fatal_with_rollback "${module}" "${snapshot_created}" "the module's controllers/managers could not be registered"
    fi

    # ── Step 3.5: Apply the dependsOn delta with the correct verb (#511) ──
    # The delta between the pre-merge and post-merge dependsOn is applied here —
    # install-service.sh for an added dependency, delete-service.sh for a removed
    # one — after the snapshot (so a failure rolls back) and before the blanket
    # reconcile. See apply_dependson_delta for the full rationale.
    info "${BOLD}Update Step 3.5: Apply dependsOn delta (install added / delete removed)${CL}"
    local dep_env
    dep_env="$(read_module_config "${module}" 2>/dev/null | jq -r '.environment // ""')"
    apply_dependson_delta "${module}" "${snapshot_created}" "${dep_env}" "${deps_before}" "${deps_after}" "${integ_after}"

    # ── Steps 4+5: Apply the (now merged) config — delegated to reconcile ──
    #
    # `module reconcile --apply` IS this apply: it calls each dependency's
    # update-service.sh from the module directory, then the module's own
    # update.sh. This used to be re-implemented here, which is how the two paths
    # drifted apart — reconcile called install-service.sh (create semantics) and
    # was broken on every VM-backed module while this one worked (#495).
    # One apply, one place, exercised by both verbs.
    #
    # What stays HERE is everything that makes `modify` more than a re-apply:
    # the 3-way merge (Step 0), the snapshot, the pre/post tests, rollback, the
    # updateTime bump and snapshot pruning. reconcile deliberately does none of
    # those — see DESIGN.md, "reconcile vs modify".
    #
    # Behaviour delta worth knowing: this loop used to abort the update when a
    # provider shipped no update-service.sh. reconcile SKIPS such a dependency
    # instead (several dependsOn entries name providers with no services/
    # directory at all, e.g. sonos:audio, alfen:ui — those modules could not be
    # modified at all before). A dependency naming a provider that cannot serve
    # it is a config error, reported by `module validate`, not a runtime abort.
    info "${BOLD}Update Steps 4+5: Apply config via reconcile${CL}"

    # --allow-disruption is the operator's DOWNTIME authorization (ADR-020 v0.10
    # D8) — a different lever from --force ("proceed past a refusal"). Forwarded,
    # it lets a change whose class needs downtime — a subnet change that reboots,
    # an offline migrate — apply now instead of waiting for a maintenance window.
    # The unattended sweep never passes it: a module that declares rebootOk is
    # disrupted in the scheduled window, and nothing else is.
    reconcile_args=("${module}" --apply)
    [[ "${OPT_ALLOW_DISRUPTION}" -eq 1 ]] && reconcile_args+=(--allow-disruption)
    # #768: with a snapshot, a failed dependency (the guest's OS rebuild above
    # all) stops the apply at once and the rollback below runs — not after the
    # module's own update.sh has waited minutes on a guest that is about to be
    # reverted. Without one there is no way back, and #495 holds: Step 3 runs.
    [[ "${snapshot_created}" == "true" ]] && reconcile_args+=(--fail-fast)
    # #943: a dependency whose inputs are as at its last apply is verified, not
    # re-applied. --rebuild-os (TAPPAAS_REBUILD_OS=1) re-applies everything.
    [[ "${TAPPAAS_REBUILD_OS:-0}" == "1" ]] || reconcile_args+=(--skip-unchanged)

    if ! module-manager reconcile "${reconcile_args[@]}"; then
        fatal_with_rollback "${module}" "${snapshot_created}" \
            "Apply failed (reconcile --apply did not converge '${module}')"
    fi
    debug "  ${GN}✓${CL} reconcile --apply converged"

    # ── Step 5.5: Wait for the module to be able to serve again (#509) ──
    #
    # The apply above can restart the module's services — a dependency's
    # update-service.sh re-wiring an integration, or the module's own update.sh
    # — and the post-update tests run immediately after. Readiness was only ever
    # gated on the REBOOT paths (cluster:vm subnet change, update-os), so a
    # restart triggered mid-apply had no gate at all: euro-office failed its own
    # /healthcheck with HTTP 502 on 2026-08-25 while the DocumentServer was
    # still starting after the OnlyOffice connector was re-wired, and passed
    # when re-checked seconds later.
    #
    # hook-only: a module with a ready.sh asserts real service health; one
    # without is not held up. The generic port fallback is the module's DECLARED
    # surface, not a readiness contract — unifi-os declares UDP ports a TCP
    # connect can never satisfy, network's 80/443 live on the firewall — so
    # after EVERY apply it costs the full timeout and still proves nothing (both
    # burned 180s here and then passed their own tests). The reboot callers keep
    # the port fallback, where it is a reasonable "did the guest come back".
    #
    # A timeout WARNS — "tests may be flaky", not "the update failed" —
    # matching how the reboot callers treat it.
    local ready_host
    ready_host="$(module_guest_host "${module}")"
    if [[ -n "${ready_host}" ]]; then
        # An apply that rebooted the guest leaves it booting (#700).
        { settle_guest "${module}" "${ready_host}" 180 \
          && wait_for_module_ready "${module}" "${ready_host}" 180 hook-only; } \
            || warn "  '${module}' not ready after apply — post-update tests may see a starting service"
    else
        debug "  no vmname/zone0 for '${module}' — skipping the post-apply readiness gate"
    fi

    # ── Step 6: Post-update test ──────────────────────────────────────
    info "${BOLD}Update Step 6: Run post-update tests: ${BL}${module}${CL}"

    local post_test_exit=0 post_log new_failures old_failures
    post_log="$(mktemp)"
    # --runtime-only, MATCHING THE BASELINE. Step 2's gate runs runtime-only
    # (#595), so a source-tree check never appears in PRE_TEST_LOG — and the
    # `comm -13` below therefore counted every source-tree failure as one this
    # update introduced, however long it had been failing. #635's grading cannot
    # classify what the baseline could not contain.
    #
    # Measured 2026-09-17 on makerfloss: `test-self-prepare.sh` fails whenever
    # the suite runs inside a TIMER-triggered sweep, before and after the update
    # alike. It was graded "new", the module was marked failed, and the site
    # owner was mailed — for a defect the update did not cause and could not fix.
    # Comparing like with like is what makes the verdict mean anything; the
    # source-tree checks still run for an operator and in the deep sweep, which
    # is where #595 put them.
    run_graded_test "${post_log}" --runtime-only "${module}" || post_test_exit=$?
    new_failures="$(comm -13 <(failed_checks "${PRE_TEST_LOG}") <(failed_checks "${post_log}"))"
    old_failures="$(comm -12 <(failed_checks "${PRE_TEST_LOG}") <(failed_checks "${post_log}"))"
    rm -f "${post_log}"

    if [[ "${post_test_exit}" -eq 0 ]]; then
        debug "  ${GN}✓${CL} Post-update tests passed"
    elif [[ "${post_test_exit}" -eq 2 ]]; then
        # Fatal test failure — roll back (shared helper, #307).
        fatal_with_rollback "${module}" "${snapshot_created}" "Post-update tests reported a fatal error"
    elif [[ "${post_test_exit}" -eq 1 && -z "${new_failures}" && -n "${old_failures}" ]]; then
        # Only checks that were already failing before the update (#635): the
        # update is not what broke them. One machine-readable line for the
        # sweep summary, then success.
        warn "Post-update tests: only checks that already failed before the update are still failing"
        echo "TEST-WARN: ${module}: $(wc -l <<<"${old_failures}" | tr -d ' ') check(s) failing before and after the update — $(paste -sd ';' <<<"${old_failures}")"
    else
        # Non-fatal test failure — warn but don't rollback
        warn "Post-update tests failed (exit ${post_test_exit}) — update completed but module may have issues"
        finalize_config "${module}"
        prune_snapshots "${module}" "${snapshot_created}"
        exit 1
    fi

    # ── Success ───────────────────────────────────────────────────────
    finalize_config "${module}"
    prune_snapshots "${module}" "${snapshot_created}"

    health_rules_merge "$(basename "$(jq -r '.moduleSource // .location // empty' "${CONFIG_DIR}/${module}.json" 2>/dev/null || true)")"

    info "${GN}${BOLD}Module '${module}' updated successfully${CL}"
}

# Sourced by the fast-tier tests for its helpers (run_graded_test, failed_checks).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then main "$@"; fi
