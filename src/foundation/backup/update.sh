#!/usr/bin/env bash
#
# TAPPaaS Backup Module Update
#
# Three jobs (ADR-012):
#   * §2.2/§2.3 — migrate a legacy placement state in place (local → node:<name>,
#          remote-only → external), backfill a pre-ADR-012 install, and promote a
#          shim to a real PBS once a tankc pool appears.
#   * P3 — reconcile proxmox-backup-client across CURRENT cluster membership so
#          a node added after install gets its client (#382).
#   * Keep the managed PBS job consistent: alwaysBackup VMs, ZFS-mount ordering
#          (#230), datastore verification (#228).
#
# Per-module membership (dependsOn backup:vm) is maintained by the consuming
# modules' own update via backup:vm update-service.sh. See issues #200, #382.
#
# Usage: update.sh [module-name]
#

set -euo pipefail

MODULE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly MODULE_DIR

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
# shellcheck source=lib/pbs-job.sh disable=SC1091
. "${MODULE_DIR}/lib/pbs-job.sh"
# shellcheck source=lib/pbs-placement.sh disable=SC1091
. "${MODULE_DIR}/lib/pbs-placement.sh"
# shellcheck source=lib/pbs-client.sh disable=SC1091
. "${MODULE_DIR}/lib/pbs-client.sh"
# shellcheck source=lib/pbs-immutable.sh disable=SC1091
. "${MODULE_DIR}/lib/pbs-immutable.sh"
# shellcheck source=lib/pbs-dns.sh disable=SC1091
. "${MODULE_DIR}/lib/pbs-dns.sh"
# shellcheck source=lib/pbs-encryption.sh disable=SC1091
. "${MODULE_DIR}/lib/pbs-encryption.sh"
# shellcheck source=lib/pbs-storage.sh disable=SC1091
. "${MODULE_DIR}/lib/pbs-storage.sh"
# shellcheck source=lib/pbs-external.sh disable=SC1091
. "${MODULE_DIR}/lib/pbs-external.sh"
# shellcheck source=lib/pbs-host.sh disable=SC1091
. "${MODULE_DIR}/lib/pbs-host.sh"
# shellcheck source=lib/pbs-pulse.sh disable=SC1091
. "${MODULE_DIR}/lib/pbs-pulse.sh"

INSTANCE="$(pbs_instance "${1:-}")"

ZONE="$(get_config_value 'zone0' 'mgmt')"
IMAGE_LOCATION="$(get_config_value 'imageLocation' 'http://download.proxmox.com/debian/pbs')"

# Migrate a legacy state in place before anything reads it (ADR-012 §4.1, D22):
# local → node:<name> (datastore untouched), remote-only → external. A
# pre-ADR-012 install has no marker at all and is handled below.
LEGACY_NODE=""
if [[ "$(pbs_placement_state)" == "local" ]]; then
    LEGACY_NODE="$(pbs_legacy_pbs_node "${ZONE}")"

    # A legacy `local` state does not distinguish "PBS on a cluster node" from
    # "PBS on a standalone host that happens to answer at backup.mgmt.internal".
    # To the client modules those look identical, so the difference survives
    # unnoticed until a migration writes `node:<name>` and asserts a cluster
    # membership that was never true. Check before asserting it.
    if [[ -n "${LEGACY_NODE}" ]]; then
        # Tested context (`|| rc=$?`), not a bare call: under `set -e` a bare
        # call ends the script on the very returns this case exists to read —
        # 1 (not a member) and 2 (cluster unreachable) — so only the 0) branch
        # was ever reachable (#625).
        _member_rc=0
        pbs_node_is_cluster_member "${LEGACY_NODE}" "${ZONE}" || _member_rc=$?
        case "${_member_rc}" in
            0) : ;;   # a real cluster member — the ordinary node:<name> case
            1)
                # Not in the cluster: this PBS is not ours to place. `external`
                # (consume it by URL) is the truthful state, and it is what the
                # clients have been doing all along.
                _pbs_dns="$(pbs_dns_name "${INSTANCE}" "${ZONE}")"
                warn "PBS host '${LEGACY_NODE}' is NOT a member of this cluster."
                warn "  This is an externally-managed PBS, not one this module placed."
                warn "  Recording it as ${BL}placementState:external${CL} with pbsUrl ${BL}${_pbs_dns}${CL}"
                warn "  (nothing moves: the datastore, its contents and the backup job are untouched)."
                # Leave on failure rather than falling through: the migrate
                # below still sees `local` and would write the node:<name> this
                # branch exists to prevent (or `shim`, when .node was blanked).
                pbs_adopt_external_pbs "${_pbs_dns}" || {
                    warn "  Could not record the external placement — leaving the state as it was."
                    exit 0
                }
                LEGACY_NODE=""
                ;;
            *)
                warn "Could not reach the cluster to check whether '${LEGACY_NODE}' is a member —"
                warn "  leaving the placement state alone rather than guessing. Re-run when it is reachable."
                exit 0
                ;;
        esac
    fi
fi
pbs_migrate_placement_state "" "${LEGACY_NODE}" >/dev/null || warn "Could not migrate legacy placement state"
STATE="$(pbs_placement_state)"

# ── external: no local PBS to touch; clients push to the consumed PBS ──
if [[ "${STATE}" == "external" ]]; then
    debug "Backup placement is external ($(pbs_pbs_url)) — no local PBS to update."
    # Clients still push to it (§1.4), so keep client coverage in step with
    # current cluster membership (#382).
    pbs_client_reconcile "${ZONE}" "${IMAGE_LOCATION}" \
        || warn "One or more nodes could not be reconciled for proxmox-backup-client (see above)"
    # The consumed PBS must actually be wired (#456): its storage registered and
    # active, its contents listable. Otherwise every backup of every module fails
    # at 21:00 while this update reports success — so it fails here, named.
    _ext_store="$(get_config_value 'pbsStorageName' 'tappaas_backup')"
    if ! _pbs_pvesm_has "${_ext_store}" "${ZONE}"; then
        error "Placement is external (${BGN}$(pbs_pbs_url)${CL}) but storage ${_ext_store} is not registered — NOTHING IS BACKED UP."
        error "  Register it (prompts for the PBS credential): backup-manager placement use-external $(pbs_pbs_url)"
        exit 1
    fi
    pbs_external_verify "${_ext_store}" "${ZONE}" \
        || { error "The external PBS storage ${_ext_store} is registered but not usable (see above) — backups to $(pbs_pbs_url) will fail."; exit 1; }
    # An external PBS is the case ADR-012 encrypts FOR: its operator must hold
    # ciphertext only (#760).
    pbs_storage_key_ensure "${_ext_store}" "${ZONE}" \
        || { error "Backups to the external PBS (${_ext_store}) are NOT encrypted (see above)."; exit 1; }
    info "  ${GN}✓${CL} backup: external PBS $(pbs_pbs_url), storage ${_ext_store} registered, usable and encrypted"
    exit 0
fi

# ── empty or shim: (re-)derive the state (§2.2 rule 3) ────────────────
# Empty = a pre-ADR-012 install (a real local PBS with no marker) or a fresh
# config; shim = a placeholder waiting for storage. Both re-derive on every
# update, so a shim promotes in place the moment a tankc pool appears — and a
# legacy install is backfilled to node:<name> without a promotion-reinstall.
if [[ -z "${STATE}" ]]; then
    # Pre-ADR-012 install: a real local PBS with no marker. Name the Host it
    # actually runs on and record it — no discovery, no move, no reinstall.
    # Ask the Hosts themselves first (§2.2 rule 3, #602): the legacy guess below
    # ends at "the first mgmt node", which is wrong for a PBS on a machine that
    # is not a cluster member (§1.3).
    if SERVING="$(pbs_find_serving_pbs "$(get_config_value 'node' '')" "${ZONE}" "$(get_node_hostname 0)")"; then
        if [[ "${SERVING}" == unmanaged\ * ]]; then
            error "A PBS answers at ${SERVING#unmanaged } but no Host this Site manages holds the datastore — not recording a placement."
            error "  If that is the PBS to use: backup-manager placement use-external ${SERVING#unmanaged }"
            exit 1
        fi
        PNODE="${SERVING}"
    else
        PNODE="$(pbs_legacy_pbs_node "${ZONE}")"
    fi
    info "  ${GN}✓${CL} No placement state recorded — backfilled to ${BGN}node:${PNODE}${CL}; the datastore is left where it is."
    pbs_write_placement_state "node:${PNODE}"
    STATE="node:${PNODE}"
fi

if [[ "${STATE}" == "shim" ]]; then
    NODE_CONSTRAINT="$(get_config_value 'node' '')"
    read -r MODE PSTORAGE < <(pbs_resolve_placement_state "${STATE}" "${NODE_CONSTRAINT}" "${ZONE}" "$(get_node_hostname 0)")
    if PNODE="$(pbs_state_node "${MODE}")"; then
        info "  Storage now available (${BGN}${PNODE}:${PSTORAGE}${CL}) — promoting shim → real PBS"
        # install.sh is idempotent: it realizes the datastore + reconciles
        # clients and rewrites .placementState. Dependent modules
        # (dependsOn:backup) are untouched. (Run via `bash` — install.sh's
        # shebang isn't on line 1.)
        exec bash "${MODULE_DIR}/install.sh" "${INSTANCE}"
    else
        warn "Backup is still a shim (no usable tankc pool found) — nothing to update."
        exit 0
    fi
fi

# ── #749: heal a proxmox.sources this module itself broke ─────────────
# Installing backup on a PVE node used to append the PBS stanza with no blank
# line before it, which deb822 needs — so apt read one stanza, the later URIs
# won, and the node's PVE repository disappeared without a word. Both writers
# (install.sh on the PBS node, the client reconcile on EVERY node) are fixed;
# this repairs the sites already in that state, on every node. Idempotent and
# quiet when there is nothing to do: a site heals on its next sweep.
pbs_repair_sources_all "${ZONE}" "$(pbs_state_node "$(pbs_placement_state)" 2>/dev/null || true)" || true

# ── local PBS: the nodes can reach it — a satellite's is behind its tunnel
# (ADR-010 §8.4.3); a no-op for a node or a LAN machine.
pbs_host_path_ensure "$(pbs_state_node "$(pbs_placement_state)" || true)" \
    || warn "The path from the nodes to the PBS could not be ensured (see above)"

# ── local PBS: its name follows its Host (#612) — also migrates the A record
# every install before #612 wrote. Not fatal: clients keep resolving the old
# record until it is replaced, and the next update retries.
pbs_dns_ensure "${INSTANCE}" "${ZONE}" "$(pbs_state_node "$(pbs_placement_state)" || true)" \
    || warn "The PBS DNS name was not updated (see above) — clients still reach it by the old record"

# ── local PBS: something patches its Host (#603) — the cluster module for a
# node, the Host's own debianhost instance for a machine (adopted if needed).
pbs_host_ensure_patched "$(pbs_state_node "$(pbs_placement_state)" || true)" "${ZONE}" || true

# ── local PBS: its Host trusts the site's CAs — PBS pushes its numbers to the
# metrics store over TLS. A node has them from the cluster module already.
pbs_host_trust_site_ca "$(pbs_state_node "$(pbs_placement_state)" || true)" "${ZONE}"

# ── local PBS: heal client coverage (P3), then keep the job consistent ──
pbs_client_reconcile "${ZONE}" "${IMAGE_LOCATION}" \
    || warn "One or more nodes could not be reconciled for proxmox-backup-client (see above)"

debug "Ensuring every opted-in VM is registered in the managed backup job"
pbs_ensure_declared

# ── the pulse (ADR-031): the backup node watches our buddies and this site ──
# On a cluster node or a debianhost machine. A satellite needs a mail path of its
# own first (ADR-031 P3). Not fatal: it is a watcher, not the backup.
_pulse_host="$(pbs_state_node "$(pbs_placement_state)" || true)"
if [[ -n "${_pulse_host}" ]] && jq -e '(.moduleSource // "") | test("/satellite/?$")' \
        "${CONFIG_DIR:-/home/tappaas/config}/${_pulse_host}.json" >/dev/null 2>&1; then
    debug "  The pulse is not installed on ${_pulse_host}: a satellite needs a mail path of its own first (ADR-031 P3)"
elif [[ -n "${_pulse_host}" ]]; then
    debug "Ensuring the pulse on the backup node"
    pulse_ensure "${_pulse_host}" || warn "The pulse is not running on ${_pulse_host} (see above)"
fi

# ── #760: VM and container backups are encrypted (ADR-012 §2.5) ────────
# Registered without a key, the storage made vzdump write every VM and container
# backup in plaintext. This gives it one on the next update — or puts back the
# escrowed one on a rebuilt cluster — and escrows it. Fatal: an update that
# leaves backups unencrypted must not report success.
debug "Ensuring VM and container backups are encrypted"
pbs_storage_key_ensure "$(pbs_storage_name)" "${ZONE}" \
    || { error "Backups to $(pbs_storage_name) are NOT encrypted (see above)."; exit 1; }

# Retrofit the ZFS-mount ordering on already-deployed PBS servers (issue #230);
# idempotent, so this is a no-op once the drop-ins are in place.
pbs_ensure_zfs_ordering

# Retrofit datastore integrity verification (verify-job + verify-new, issue #228)
# on already-deployed PBS servers; idempotent.
pbs_ensure_verify

# Garbage collection weekly instead of nightly (#987); a schedule the operator
# chose is kept.
pbs_ensure_gc

# Apply/retrofit opt-in ZFS-snapshot immutability (ADR-012 §3.5 / #389); no-op
# unless backup.json .immutableSnapshots.enabled.
pbs_immutable_from_config "$(get_config_value 'storage' 'tankc1')" "$(pbs_storage_name)" \
    || warn "Could not configure immutable snapshots"

info "  ${GN}✓${CL} backup: PBS ${STATE}, storage $(pbs_storage_name) encrypted, opted-in VMs in the backup job"
