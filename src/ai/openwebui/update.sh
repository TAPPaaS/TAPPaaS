#!/usr/bin/env bash
#
# TAPPaaS OpenWebUI Module Update
#
# Post-rebuild steps for the OpenWebUI module. Called after update-os.sh
# has applied nixos-rebuild switch and the VM has rebooted.
#
# Runs health checks to verify the upgrade succeeded, then prunes
# unused container images. If health checks fail, old images are
# preserved for rollback.
#
# Usage: ./update.sh <vmname>
# Example: ./update.sh openwebui
#

set -euo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_NAME
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

# shellcheck source=../../foundation/tappaas-cicd/lib/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

# ── Configuration ─────────────────────────────────────────────────────

VMNAME="$(get_config_value 'vmname' "${1:-}")"
VMID="$(get_config_value 'vmid')"
NODE="$(get_config_value 'node' "$(get_node_hostname 0)")"
ZONE0NAME="$(get_config_value 'zone0' 'mgmt')"
HANODE="$(get_config_value 'HANode' "$(get_default_ha_node "$NODE")")"
readonly VMNAME VMID NODE ZONE0NAME HANODE

VM_HOST="${VMNAME}.${ZONE0NAME}.internal"
readonly VM_HOST

# SSH options: accept changed host keys after reboot, hard timeout, no interactive prompts
readonly SSH_OPTS="-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes"

# ── Helper functions ──────────────────────────────────────────────────

usage() {
    cat << EOF
Usage: ${SCRIPT_NAME} <vmname>

Post-rebuild update steps for OpenWebUI module.

Arguments:
    vmname    Name of the VM (must have config in /home/tappaas/config/)

Examples:
    ${SCRIPT_NAME} openwebui
EOF
}

# ── Main ──────────────────────────────────────────────────────────────

main() {
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        usage
        exit 0
    fi

    if [[ -z "${1:-}" ]]; then
        error "Module name is required"
        usage
        exit 1
    fi

    debug "OpenWebUI update"
    debug "VM: ${VMNAME} (VMID: ${VMID}) at ${VM_HOST}"

    # ── Step 1: PostgreSQL version migration (if needed) ─────────────
    debug "Step 1: Check for PostgreSQL version migration"

    # shellcheck disable=SC2086
    local pg_migration_result
    pg_migration_result=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" bash << 'REMOTE'
        set -euo pipefail

        CURRENT_VER=$(sudo -u postgres psql --version 2>/dev/null | grep -oP '\d+(?=\.\d+)' | head -1)
        OLD_DIRS=$(sudo find /var/lib/postgresql -mindepth 1 -maxdepth 1 -type d \
            ! -name "${CURRENT_VER}" 2>/dev/null | sort -V)

        if [[ -z "${OLD_DIRS}" ]]; then
            echo "NO_MIGRATION_NEEDED"; exit 0
        fi

        USER_COUNT=$(sudo -u postgres psql -d openwebui -tAc \
            "SELECT COUNT(*) FROM auth;" 2>/dev/null || echo "0")
        CHAT_COUNT=$(sudo -u postgres psql -d openwebui -tAc \
            "SELECT COUNT(*) FROM chat;" 2>/dev/null || echo "0")

        if [[ "${USER_COUNT}" -gt 0 || "${CHAT_COUNT}" -gt 0 ]]; then
            echo "DATA_ALREADY_PRESENT:users=${USER_COUNT},chats=${CHAT_COUNT}"; exit 0
        fi

        OLD_VER=$(echo "${OLD_DIRS}" | tail -1 | xargs basename)
        OLD_DATA="/var/lib/postgresql/${OLD_VER}"
        OLD_PG=$(find /nix/store -name 'pg_ctl' -path "*postgresql-${OLD_VER}*" 2>/dev/null \
            | head -1 | xargs dirname 2>/dev/null)

        if [[ -z "${OLD_PG}" ]]; then
            echo "ERROR:pg${OLD_VER}_binary_not_found"; exit 0
        fi

        echo "MIGRATING:pg${OLD_VER}→pg${CURRENT_VER}"

        # Start old PG temporarily, dump live data, restore into new PG
        sudo rm -f "${OLD_DATA}/postmaster.pid"
        sudo -u postgres "${OLD_PG}/pg_ctl" start \
            -D "${OLD_DATA}" -o "-p 5498 -k /tmp" -l /tmp/pg-migration.log
        sleep 3
        sudo -u postgres "${OLD_PG}/pg_dump" -h /tmp -p 5498 -d openwebui \
            | sudo -u postgres psql -d openwebui -q 2>&1 | grep -c "^ERROR" || true
        sudo -u postgres "${OLD_PG}/pg_ctl" stop -D "${OLD_DATA}" -m fast

        NEW_USERS=$(sudo -u postgres psql -d openwebui -tAc "SELECT COUNT(*) FROM auth;")
        NEW_CHATS=$(sudo -u postgres psql -d openwebui -tAc "SELECT COUNT(*) FROM chat;")
        echo "MIGRATED:users=${NEW_USERS},chats=${NEW_CHATS}"
REMOTE
    )

    case "${pg_migration_result}" in
        NO_MIGRATION_NEEDED)
            debug "  No PostgreSQL migration needed"
            ;;
        DATA_ALREADY_PRESENT:*)
            debug "  PostgreSQL already has data (${pg_migration_result#*:}) — skipping migration"
            ;;
        MIGRATING:*)
            debug "  ${pg_migration_result}"
            ;;
        MIGRATED:*)
            info "  ${GN}✓${CL} OpenWebUI PostgreSQL data migrated to the new major version: ${pg_migration_result#*:}"
            ;;
        ERROR:*)
            warn "  Migration warning: ${pg_migration_result#*:}"
            ;;
        *)
            warn "  Unexpected migration status: ${pg_migration_result}"
            ;;
    esac

    # ── Step 2: Run health checks ─────────────────────────────────────
    debug "Step 2: Verify upgrade health"

    # The health check narrates every check; on success that is detail, shown
    # under TAPPAAS_DEBUG=1, and on failure it is printed in full.
    local _hc_out
    if _hc_out="$("${SCRIPT_DIR}/test.sh" "${VMNAME}" 2>&1)"; then
        [[ "${OPT_DEBUG:-0}" -eq 1 ]] && printf '%s\n' "${_hc_out}"
        info "  ${GN}✓${CL} OpenWebUI on ${VM_HOST} passes its health checks"
    else
        printf '%s\n' "${_hc_out}" >&2
        error "Health checks FAILED — skipping image prune to preserve rollback capability"
        error "Old container images retained on ${VM_HOST}"
        exit 1
    fi

    # ── Step 3: Prune unused container images ─────────────────────────
    debug "Step 3: Prune unused container images"

    local prune_output
    # shellcheck disable=SC2086
    prune_output=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "sudo podman image prune -a -f" 2>&1) || true

    if [[ -n "${prune_output}" ]]; then
        info "  ${GN}✓${CL} pruned $(grep -c . <<<"${prune_output}") unused container image(s) on ${VM_HOST}"
        debug "Pruned images:"
        echo "${prune_output}" | while IFS= read -r line; do
            debug "  ${line}"
        done
    else
        debug "No unused images to prune"
    fi

    # ── Environment owner → OpenWebUI admin ───────────────────────────
    #
    # OpenWebUI makes the FIRST account an admin, so without this the instance is
    # owned by whoever logs in first. Resolve the environment's owner on the
    # TAPPaaS side (the VM has no access to people data) and push the identity
    # down; openwebui-seed-admin.service creates the account before anyone can
    # log in, and OAUTH_MERGE_ACCOUNTS_BY_EMAIL adopts it at the owner's first
    # SSO login.
    #
    # Chain: <module>.environment -> environments/<env>.json .ownerOrg
    #        -> people org .owner -> user .primaryEmail
    #
    # Runs on every converge, so a changed owner propagates (it only takes effect
    # on an instance with no accounts yet — see the seeding service).
    #
    # `restart`, NOT `start`: both units are Type=oneshot with RemainAfterExit,
    # so once they have run at boot they stay "active" and `systemctl start` is a
    # silent no-op. Seeding then never happens — the owner file lands on the VM
    # and nothing consumes it, with every step still reporting success.
    debug "Step 4: Push environment-owner identity"

    local _env _owner_org _owner_user _owner_email _owner_name _units=""
    _env="$(get_config_value 'environment' '')"
    _owner_org="$(get_variant_config "${_env}" 2>/dev/null | jq -r '.ownerOrg // empty' 2>/dev/null || true)"
    [[ -z "${_owner_org}" ]] && _owner_org="$(jq -r '.owner // empty' /home/tappaas/config/site.json 2>/dev/null || true)"

    _owner_user=""
    if [[ -n "${_owner_org}" ]]; then
        _owner_user="$(identity-manager org show "${_owner_org}" 2>/dev/null \
            | awk -F': *' '/^[[:space:]]*owner:/{print $2; exit}' | tr -d '[:space:]')"
    fi

    if [[ -z "${_owner_user}" ]]; then
        warn "  Could not resolve an environment owner (env='${_env:-default}', org='${_owner_org:-unset}') — admin seeding skipped"
    else
        _owner_email="$(identity-manager user show "${_owner_user}" 2>/dev/null \
            | awk -F': *' '/^[[:space:]]*primaryEmail:/{print $2; exit}' | tr -d '[:space:]')"
        _owner_name="$(identity-manager user show "${_owner_user}" 2>/dev/null \
            | awk -F': *' '/^[[:space:]]*displayName:/{print $2; exit}' | sed 's/[[:space:]]*$//')"
        if [[ -z "${_owner_email}" ]]; then
            warn "  Owner '${_owner_user}' has no primaryEmail — admin seeding skipped"
        else
            debug "  Owner: ${BL}${_owner_user}${CL} <${_owner_email}>"
            if printf 'OPENWEBUI_OWNER_EMAIL=%s\nOPENWEBUI_OWNER_NAME=%s\n' \
                    "${_owner_email}" "${_owner_name:-${_owner_user}}" \
                | ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
                    "{ [ -d /etc/secrets ] || sudo install -d -m 700 /etc/secrets; } && \
                     sudo install -m600 -o root -g root /dev/stdin /etc/secrets/openwebui-owner.env" 2>/dev/null \
                && _units="$(restart_units_on_change "${VM_HOST}" \
                    openwebui-integrations.service openwebui-apply-connection.service openwebui-seed-admin.service)"
            then
                debug "  ${_units//$'\n'/; }"
                if [[ "${_units}" == *RAN* ]]; then
                    info "  ${GN}✓${CL} OpenWebUI owner ${_owner_user} pushed; admin seeded if the instance has no accounts yet"
                else
                    debug "  ${GN}✓${CL} OpenWebUI owner ${_owner_user} unchanged — nothing re-run"
                fi
            else
                warn "  Could not push owner identity to ${VM_HOST} (is the VM up?)"
            fi
        fi
    fi

    # ── Done ──────────────────────────────────────────────────────────
    debug "=== Update Complete ==="
    debug "VM: ${VMNAME} (VMID: ${VMID})"
    debug "Node: ${NODE}"
    debug "Zone: ${ZONE0NAME}"
    if [[ -n "${HANODE}" ]]; then
        debug "HA Node: ${HANODE}"
    fi
}

main "$@"
