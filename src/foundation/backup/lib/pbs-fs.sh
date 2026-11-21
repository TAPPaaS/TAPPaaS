# shellcheck shell=bash
# pbs-fs.sh — file-level backup of a subset of a guest (ADR-012 §3.1, D17).
#
# `backup:filesystem` captures NAMED PATHS inside a guest rather than the whole
# guest. A module opts in with `dependsOn: ["backup:filesystem"]` (or
# integratesWith) and declares `backup.filesystemPaths`.
#
# Where it differs from backup:vm, and why:
#
#   backup:vm          Proxmox snapshots the guest from the OUTSIDE. Nothing is
#                      needed inside the guest.
#   backup:filesystem  only the guest can read its own files, so the capture
#                      runs INSIDE it: a proxmox-backup-client push into the
#                      namespace fs/<module>, on a timer, with a write-no-delete
#                      login and a client-side encryption key (§2.5).
#
# The credential shape is the one §2.5 already defines for every client — write,
# no delete, PBS owns prune — so a compromised guest can add snapshots of its
# own files but never erase its history. Nothing here is a new mechanism.
#
# GUEST OS GATE. Selecting and restoring named paths reliably needs TAPPaaS to
# know the guest's layout, so this is offered only where it does: NixOS guests.
# Any other ostype FAILS the service install with a clear message rather than
# capturing something half-right — a filesystem backup that quietly missed the
# paths that mattered is worse than no filesystem backup.
#
# Requires: common-install-routines.sh, lib/pbs-job.sh and lib/pbs-namespace.sh
# sourced first.

# What each step established is worth reading once, when a module is wired
# for the first time; on every update after, the service's closing line says
# it (install_note, from common-install-routines.sh).
declare -F install_note >/dev/null 2>&1 || install_note() { info "$@"; }

PBS_FS_CONFIG_DIR="${CONFIG_DIR:-/home/tappaas/config}"
# Where the guest's encryption key is escrowed centrally (ADR-012 §2.5.1). A key
# held only by the guest cannot restore that guest.
PBS_FS_ESCROW_DIR="/etc/secrets/backup-fs"

# Where a module's capture manifest lives: what to capture, where to send it.
# Deliberately NOT a <module>.json — that namespace belongs to module configs.
pbs_fs_manifest_path() { printf '%s/%s.fsbackup.json\n' "${PBS_FS_CONFIG_DIR}" "$1"; }

# ── Pure helpers (no cluster access — unit-testable) ─────────────────

# The namespace a module's file backups live in. One per module, under a single
# `fs` parent, so file captures never mix with the VM snapshots in the root
# namespace or with the remote/external peer trees (#227).
pbs_fs_namespace() { printf 'fs/%s\n' "$1"; }

# A PBS archive name derived from a path: leading slash dropped, separators and
# anything exotic folded to '-', so /home/tappaas/config -> home-tappaas-config.
pbs_fs_archive_name() {
    local p="${1#/}"
    p="${p%/}"
    p="${p//\//-}"
    # No dot: PBS's backupspec is <name>.pxar:<path> and a dot in the NAME is
    # rejected at parameter verification — /var/lib/pve-cluster/config.db
    # derived one (#662). The runner applies the same rule; they must agree.
    p="$(printf '%s' "${p}" | tr -c 'A-Za-z0-9_-' '-')"
    [[ -n "${p}" ]] || p="root"
    printf '%s\n' "${p}"
}

# One proxmox-backup-client archive argument: <name>.pxar:<path>
pbs_fs_archive_spec() { printf '%s.pxar:%s\n' "$(pbs_fs_archive_name "$1")" "$1"; }

# The guest OS types whose layout TAPPaaS knows well enough to select and
# restore named paths. rc 0 = supported.
#
# The gate is about a GUEST, whose paths TAPPaaS chose on the module's behalf.
# A machine (ADR-026 D8) declares its own paths explicitly — a Proxmox host's
# /etc, its pmxcfs database, its /root (#662) — so the layout is the operator's
# statement, not an assumption about the distribution, and Debian passes.
pbs_fs_os_supported() {
    case "${1,,}" in
        nixos|nix) return 0 ;;
        debian|pve|proxmox) [[ "${2:-}" == machine ]] && return 0 || return 1 ;;
        *) [[ "${2:-}" == machine ]] && return 0 || return 1 ;;
    esac
}

# ── where a module's files are, and who we are when we get there ──────
#
# A guest is reached as tappaas@<vmname>.<zone>.internal and needs sudo for the
# privileged reads. A machine has no vmname, and a Proxmox host has no tappaas
# user at all (verified on the test cluster, #662), so it is reached as
# root@<address> — where sudo is neither present nor needed.
pbs_fs_kind() {
    jq -r '.kind // "vm"' "${PBS_FS_CONFIG_DIR}/$1.json" 2>/dev/null || printf 'vm'
}

# user@host for <module>, or rc 1 when the config does not say where it is.
pbs_fs_target() {
    local module="$1" cfg="${PBS_FS_CONFIG_DIR}/$1.json" addr vmname zone
    if [[ "$(pbs_fs_kind "${module}")" == "machine" ]]; then
        addr="$(jq -r '.address // empty' "${cfg}" 2>/dev/null)"
        [[ -n "${addr}" ]] || return 1
        printf 'root@%s\n' "${addr}"
    else
        vmname="$(jq -r '.vmname // empty' "${cfg}" 2>/dev/null)"
        [[ -n "${vmname}" ]] || return 1
        zone="$(jq -r '.zone0 // "mgmt"' "${cfg}" 2>/dev/null)"
        printf 'tappaas@%s.%s.internal\n' "${vmname}" "${zone}"
    fi
}

# The privilege prefix for a command on <module>'s host: none as root.
pbs_fs_sudo() {
    [[ "$(pbs_fs_kind "$1")" == "machine" ]] && printf '' || printf 'sudo '
}

# Where the runner and its manifest live ON the target. A machine has no
# /home/tappaas, so both go where root's PATH already looks.
pbs_fs_runner_for()   { [[ "$(pbs_fs_kind "$1")" == "machine" ]] && printf '/usr/local/sbin/tappaas-fs-backup.sh' || printf '%s' "${PBS_FS_RUNNER_PATH}"; }
pbs_fs_manifest_dir_for() { [[ "$(pbs_fs_kind "$1")" == "machine" ]] && printf '/etc/tappaas' || printf '/home/tappaas/config'; }

# The backup login a module's guest uses to push its file captures. Distinct
# from the VM-backup login: it is scoped to this module's namespace only, so a
# compromised guest cannot even write into another module's file backups.
pbs_fs_authid() { printf '%s-fs@pbs\n' "$1"; }

# ── PBS-side provisioning ────────────────────────────────────────────

# Ensure the module's namespace exists and its login can WRITE BUT NOT DELETE
# there (§2.5: DatastoreBackup scoped to one namespace; PBS owns prune).
# Args: <module> [password]
pbs_fs_ensure_target() {
    local module="$1" pw="${2:-}" store ns authid
    store="$(pbs_storage_name)"
    ns="$(pbs_fs_namespace "${module}")"
    authid="$(pbs_fs_authid "${module}")"

    pbs_ns_ensure "${ns}" || { error "  could not create namespace ${ns}"; return 1; }

    # Whether the login already existed is the caller's business: the password
    # it just generated is only the live one if the login was created here.
    # Setting a password on an existing login is not an option — on PBS 4.2.6
    # `user update --password` returns 0 and the new password does not
    # authenticate, so a rotation that looks successful silently breaks every
    # later capture (#662). Recreating is the only change that takes effect,
    # and that is the caller's decision: pbs_fs_recreate_login.
    PBS_FS_LOGIN_EXISTED=0
    if _pbs_node_run proxmox-backup-manager user list --output-format json 2>/dev/null \
        | jq -e --arg u "${authid}" '.[] | select(.userid==$u)' >/dev/null 2>&1; then
        debug "  PBS login ${authid} already exists"
        PBS_FS_LOGIN_EXISTED=1
    else
        [[ -n "${pw}" ]] || { error "  pbs_fs_ensure_target: a password is required to create ${authid}"; return 1; }
        _pbs_node_run proxmox-backup-manager user create "${authid}" --password "${pw}" \
            || { error "  could not create PBS login ${authid}"; return 1; }
        info "  ${GN}✓${CL} created PBS login ${BL}${authid}${CL}"
    fi

    pbs_fs_grant_ns "${module}" || return 1
}

# Remove the login and create it again with <pw>. The only way to change a PBS
# login's password that actually takes effect; the grant is re-applied after,
# because removing the user drops its ACL entries with it.
pbs_fs_recreate_login() {
    local module="$1" pw="$2" authid
    authid="$(pbs_fs_authid "${module}")"
    [[ -n "${pw}" ]] || { error "  pbs_fs_recreate_login: no password given"; return 1; }
    _pbs_node_run proxmox-backup-manager user remove "${authid}" >/dev/null 2>&1 || true
    _pbs_node_run proxmox-backup-manager user create "${authid}" --password "${pw}" \
        || { error "  could not re-create PBS login ${authid}"; return 1; }
    info "  ${GN}✓${CL} re-created PBS login ${BL}${authid}${CL} (a password can only be set at creation)"
    pbs_fs_grant_ns "${module}"
}

# pbs_fs_ensure_password <module> <target> <owner-spec> <sudo-prefix> — the guest
# holds its PBS login's password, or gets a new one. A rebuilt machine has none,
# and PBS can only set a password when it creates a login, so the login is
# re-created with a fresh one and the guest is given it (#729 §3: a reinstalled
# tappaas2 had a runner, a timer and a key, and every capture failed on the
# missing password). install-service.sh made this repair; the update never did.
# The password goes over the pipe, never through the remote shell's text or argv.
pbs_fs_ensure_password() {
    local module="$1" target="$2" owner="$3" sudo_p="$4" pw
    ssh -n -o ConnectTimeout=15 -o BatchMode=yes "${target}" "${sudo_p}test -s /etc/secrets/backup-fs.pw" \
        >/dev/null 2>&1 && return 0
    warn "  ${target#*@} has no backup login password — re-creating the PBS login with a new one"
    pw="$(head -c 4096 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"; pw="${pw:0:32}"
    [[ "${#pw}" -ge 8 ]] || { error "  could not generate a PBS password"; return 1; }
    pbs_fs_recreate_login "${module}" "${pw}" || return 1
    printf '%s' "${pw}" | ssh -o ConnectTimeout=15 -o BatchMode=yes -o StrictHostKeyChecking=accept-new "${target}" \
        "${sudo_p}bash -c 'mkdir -p /etc/secrets; chmod 755 /etc/secrets; umask 077; cat > /etc/secrets/backup-fs.pw; chown ${owner} /etc/secrets/backup-fs.pw'" \
        || { error "  could not write the backup login password on ${target#*@}"; return 1; }
    info "  ${GN}✓${CL} backup login password in place on ${BL}${target#*@}${CL}"
}

# DatastoreBackup on this module's namespace only: create + read its own
# snapshots, no delete, no prune, nothing outside fs/<module>.
pbs_fs_grant_ns() {
    local module="$1" store ns authid
    store="$(pbs_storage_name)"
    ns="$(pbs_fs_namespace "${module}")"
    authid="$(pbs_fs_authid "${module}")"
    _pbs_node_run proxmox-backup-manager acl update \
        "/datastore/${store}/${ns}" DatastoreBackup --auth-id "${authid}" \
        || { error "  could not grant DatastoreBackup on ${ns} to ${authid}"; return 1; }
    install_note "  ${GN}✓${CL} ${authid} may write (not delete) in ${BL}${ns}${CL}"
}

# The PBS server certificate fingerprint. NOT a secret — it is the public half
# of the TLS identity, and the client needs it because a TAPPaaS PBS serves a
# self-signed certificate. Without it the capture fails at connect with
# "Certificate fingerprint was not confirmed".
pbs_fs_fingerprint() {
    _pbs_node_run proxmox-backup-manager cert info 2>/dev/null \
        | sed -n 's/^Fingerprint (sha256): //p' | head -1
}

# Print the unix time of <module>'s newest capture, or nothing if it has never
# captured one.
#
# PBS is the authority here, and that is the point (#742). A capture that has
# NEVER succeeded looked exactly like one that failed last night: the unit's own
# state is all there was, and on a mothership the nightly rebuild resets that —
# so the difference was invisible for eighteen hours a day, and a site whose
# config had never once been backed up reported zero failed units. A namespace
# with no snapshot in it cannot be mistaken for either.
#
# Read through the PBS admin API on the node, so it needs no per-module
# credential — the module's own password lives on the guest, not here. A
# namespace that does not exist errors, which prints nothing: never captured.
pbs_fs_last_capture() {
    local module="$1" store ns
    store="$(pbs_storage_name)"
    ns="$(pbs_fs_namespace "${module}")"
    _pbs_node_run proxmox-backup-debug api get \
        "/admin/datastore/${store}/snapshots" --ns "${ns}" --output-format json \
        2>/dev/null | jq -r 'map(.["backup-time"]) | max // empty' 2>/dev/null
}

# Every installed module that declares backup:filesystem, one per line.
pbs_fs_consumers() {
    local j name
    for j in "${PBS_FS_CONFIG_DIR}"/*.json; do
        [[ -f "${j}" ]] || continue
        name="$(basename "${j}" .json)"
        # An archived module has no guest to capture (its config is kept for a
        # restore): not a consumer.
        jq -e '(((.status // "") | ascii_downcase) != "archived")
               and (((.dependsOn // []) + (.integratesWith // []))
                    | index("backup:filesystem") != null)' "${j}" >/dev/null 2>&1 \
            && printf '%s\n' "${name}"
    done
}

# Make sure the guest holds a client encryption key, and that it is escrowed.
#
# Never rotate (#742), and never replace an escrowed key (#729 §3):
#   guest has none, escrow has one  → a REBUILT machine: the escrowed key goes
#                                     back, so its earlier captures stay readable
#   guest has none, escrow has none → create it, escrow it
#   guest has one                   → left exactly alone; escrowed when missing,
#                                     and when it differs the old escrowed key is
#                                     kept beside it (older archives need it)
# Only install-service.sh used to create one, so a guest that reached
# backup:filesystem by another route never got a key (#742). Creating whenever
# the GUEST lacked one then gave a reinstalled tappaas2 a new key and overwrote
# the escrowed one — every earlier capture of it unreadable but for the
# out-of-band copy (#729 §3, 2026-10-03).
#
# Args: <module> <target> <owner-spec> <sudo-prefix>
pbs_fs_ensure_key() {
    local module="$1" target="$2" owner="$3" sudo_p="$4"
    local guest="${target#*@}" outcome=""

    # The escrow belongs to tappaas on the mothership (tappaas-cicd.nix tmpfiles),
    # and update-tappaas.service may write it (ReadWritePaths). It has to: that
    # unit runs with NoNewPrivileges, where sudo cannot work at all, so an escrow
    # through sudo failed every scheduled sweep for every filesystem capture —
    # the mothership and all three nodes on hrossen, 2026-09-27. sudo stays only
    # for an escrow directory this user cannot write (a mothership built before
    # the tmpfiles rule, run by hand).
    local esc_sudo="sudo "
    [[ -d "${PBS_FS_ESCROW_DIR}" && -w "${PBS_FS_ESCROW_DIR}" ]] && esc_sudo=""
    [[ -d "${PBS_FS_ESCROW_DIR}" ]] || ${esc_sudo}mkdir -p "${PBS_FS_ESCROW_DIR}"
    local escrowed="${PBS_FS_ESCROW_DIR}/${module}.key" old="" old_b64=""
    old="$(${esc_sudo}cat "${escrowed}" 2>/dev/null)" || old=""
    # base64 in the heredoc: the key reaches the guest on stdin, never on a
    # command line, and no character of it can be read as shell.
    [[ -n "${old}" ]] && old_b64="$(printf '%s' "${old}" | base64 | tr -d '\n')"

    # The outcome comes back on stdout so the caller can say which happened; the
    # remote block is otherwise quiet. The directory must stay traversable by the
    # service user — the secrets are protected by their own 0600, not by the
    # parent (the 0700 form produced a "cannot read <file>" that blamed the file).
    outcome="$(ssh -o ConnectTimeout=15 -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
        "${target}" "${sudo_p}bash -s" <<REMOTE
set -euo pipefail
mkdir -p /etc/secrets
chmod 755 /etc/secrets
umask 077
if [[ ! -s /etc/secrets/backup-fs.key ]]; then
    if [[ -n "${old_b64}" ]]; then
        printf '%s' '${old_b64}' | base64 -d > /etc/secrets/backup-fs.key
        printf restored
    else
        proxmox-backup-client key create /etc/secrets/backup-fs.key --kdf none >/dev/null
        printf created
    fi
fi
chmod 600 /etc/secrets/backup-fs.key
chown ${owner} /etc/secrets/backup-fs.key
# The password is the install's to write; only tidy its mode when it is there.
if [[ -s /etc/secrets/backup-fs.pw ]]; then
    chmod 600 /etc/secrets/backup-fs.pw
    chown ${owner} /etc/secrets/backup-fs.pw
fi
REMOTE
    )" || { warn "  could not ensure the encryption key on ${guest}"; return 1; }

    case "${outcome}" in
        created)  info "  ${GN}✓${CL} created the client encryption key on ${BL}${guest}${CL}" ;;
        restored) info "  ${GN}✓${CL} put the escrowed encryption key back on ${BL}${guest}${CL} — its earlier captures stay readable" ;;
    esac

    local remote_key
    remote_key="$(ssh -n -o BatchMode=yes "${target}" "${sudo_p}cat /etc/secrets/backup-fs.key" 2>/dev/null)" \
        || { warn "  could not read ${guest}'s key back to escrow it"; return 1; }
    [[ -n "${remote_key}" ]] || { warn "  ${guest}'s encryption key is empty"; return 1; }
    [[ "${remote_key}" == "${old}" ]] && return 0

    if [[ -n "${old}" ]]; then
        # Never overwrite an escrowed key: the archives made with it need it.
        local kept="${PBS_FS_ESCROW_DIR}/${module}.superseded-$(date +%Y%m%d-%H%M%S).key"
        ( umask 077; printf '%s' "${old}" | ${esc_sudo}tee "${kept}" >/dev/null ) \
            || { warn "  ${guest}'s key is not the escrowed one, and the old one could not be kept — escrow left as it is"; return 1; }
        ${esc_sudo}chmod 600 "${kept}"
        warn "  ${guest}'s encryption key is NOT the escrowed one — the old one is kept: ${kept}"
    fi
    # umask: the key is never readable by anyone else, not even between the
    # write and the chmod.
    ( umask 077; printf '%s' "${remote_key}" | ${esc_sudo}tee "${escrowed}" >/dev/null ) \
        || { warn "  could not escrow ${module}'s encryption key"; return 1; }
    ${esc_sudo}chmod 600 "${escrowed}"
    info "  ${GN}✓${CL} encryption key escrowed → ${escrowed}"
    warn "  Take the mandatory OUT-OF-BAND copy now: backup-manager key export --usb"
    return 0
}

# Write the capture manifest the guest-side runner reads. Carries no secret:
# the login's password and the encryption key live in the guest's /etc/secrets
# and are escrowed centrally (§2.5.1), never in config. The fingerprint is
# public and belongs here — it is configuration, not a credential.
# Args: <module> <repository> <namespace> <schedule> <fingerprint> <path>...
pbs_fs_write_manifest() {
    local module="$1" repo="$2" ns="$3" schedule="$4" fp="$5"; shift 5
    local f tmp excl
    f="$(pbs_fs_manifest_path "${module}")"
    tmp="$(mktemp)"
    # The module's declared exclusions travel with the paths: a host capture
    # that took /root whole would carry 3.2 GB of rebuildable netboot ISOs
    # (#662), and the runner cannot know which of a path's contents are worth
    # storing — the module says so.
    excl="$(pbs_fs_exclude "${module}" | jq -R . | jq -sc .)"
    printf '%s\n' "$@" | jq -R . | jq -s \
        --arg m "${module}" --arg r "${repo}" --arg n "${ns}" --arg s "${schedule}" --arg fp "${fp}" \
        --argjson x "${excl:-[]}" \
        '{module: $m, repository: $r, namespace: $n, schedule: $s, fingerprint: $fp, paths: ., exclude: $x}' >"${tmp}" \
        && mv "${tmp}" "${f}" || { rm -f "${tmp}"; return 1; }
    chmod 644 "${f}"
    install_note "  ${GN}✓${CL} capture manifest → ${f}"
}

# The module's own release JSON, via .moduleSource (ADR-026 D6.2), or empty.
_pbs_fs_release_json() {
    local src
    src="$(jq -r '.moduleSource // empty' "${PBS_FS_CONFIG_DIR}/$1.json" 2>/dev/null)"
    [[ -n "${src}" && -f "${src}/$(basename "${src}").json" ]] || return 1
    printf '%s/%s.json' "${src}" "$(basename "${src}")"
}

# Read one field of the `backup` policy: the DEPLOYED config first, then the
# module's own release JSON.
#
# The fallback is not belt-and-braces, it is the only way a release can
# introduce this capability to a module that already exists. `backup` is
# service-owned (usedBy backup:filesystem), and the Pattern A grouper drops a
# service-owned field when the deployed `dependsOn` does not name that service
# — while `dependsOn` is header-pinned, so a release cannot add itself there
# either. The merge duly reports "added (new in release): backup.filesystemPaths"
# and writes a config without it (#662). Same shape as kind.ts reading an
# authored `kind` the deployed config has not adopted yet (#669).
# Flatten Pattern A before reading: a service-owned field lives at the top level
# OR under config.<service>, depending on how the module declares the capability
# (#688). `backup` is usedBy backup:vm/backup:filesystem, so a consumer that
# names the service in dependsOn gets its policy grouped under
# config["backup:filesystem"] — and a reader that only looked at `.backup` saw
# nothing, then reported "declares the capability but no backup.filesystemPaths"
# about a config that declared them plainly.
_pbs_fs_flat() {
    # backup: the top-level copy wins key by key over a block copy.
    jq '(if (.config | type) == "object"
         then (.backup) as $hb
              | reduce (.config | to_entries[]) as $s (.; . * $s.value) | del(.config)
              | if ($hb | type) == "object" then .backup = ((.backup // {}) * $hb) else . end
         else . end)' "$1" 2>/dev/null
}

_pbs_fs_backup_field() {
    local module="$1" field="$2" out rel
    out="$(_pbs_fs_flat "${PBS_FS_CONFIG_DIR}/${module}.json" \
        | jq -r --arg f "${field}" '.backup[$f] // [] | .[]' 2>/dev/null || true)"
    if [[ -z "${out}" ]] && rel="$(_pbs_fs_release_json "${module}")"; then
        out="$(_pbs_fs_flat "${rel}" | jq -r --arg f "${field}" '.backup[$f] // [] | .[]' 2>/dev/null || true)"
    fi
    printf '%s' "${out}"
    [[ -n "${out}" ]] && printf '\n'
    return 0
}

# The declared exclusions for <module>, one per line (empty when none). Read
# from the same `backup` policy object as the paths (backup/fields.json).
pbs_fs_exclude() { _pbs_fs_backup_field "$1" exclude; }

# The declared paths for <module>, one per line (empty when none).
pbs_fs_paths() { _pbs_fs_backup_field "$1" filesystemPaths; }

# Where the guest-side runner lives once delivered, and where it ships from.
# Resolved from this library's own location so every caller agrees on it.
PBS_FS_RUNNER_PATH="/home/tappaas/bin/tappaas-fs-backup.sh"
PBS_FS_SERVICE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../services/filesystem" && pwd)"
pbs_fs_runner_path() { printf '%s\n' "${PBS_FS_RUNNER_PATH}"; }

# Deliver the runner + manifest to a guest and PROVE they arrived (#626).
#
# Both install-service.sh and update-service.sh call exactly this, so the two
# cannot drift: the install path used to `die` on a failed transfer while the
# update path only warned and then printed its success line, so a capture that
# had never been delivered reported as re-applied.
#
# Two rules this encodes:
#   * the transfer goes through tappaas_scp_guest / tappaas_ssh_guest, so a
#     guest that legitimately changed its SSH host key (recreate, reinstall,
#     cloud-init re-instantiation — #473) is re-pinned and retried rather than
#     failing the delivery. These were the last raw scp call sites left after
#     the helpers landed in 12b5fcf.
#   * success is a PROPERTY OF THE GUEST, not an exit code. The runner must be
#     executable at its target path and the manifest readable, checked on the
#     guest after the copy, before any caller may claim the capture is wired.
#
# A machine has no NixOS baseline to declare the trigger, so the units are
# installed here — the same two halves tappaas-common.nix gives a guest, with
# the same schedule (20:30, ahead of the 21:00 VM job, persistent so a night
# missed while the host was down is caught up) and the same reason for running
# as root: a capture set names paths its owner cannot read, and an unprivileged
# run skips them while proxmox-backup-client still exits 0 (#626).
# Args: <module> <target user@host>
pbs_fs_install_timer() {
    local module="$1" target="$2" runner host oncal
    runner="$(pbs_fs_runner_for "${module}")"
    host="${target#*@}"
    oncal="$(pbs_fs_oncalendar "${module}")" || return 1
    tappaas_ssh_guest -o BatchMode=yes "${target}" "bash -s" <<EOF || { error "  could not install the capture timer on ${host}"; return 1; }
set -euo pipefail
cat > /etc/systemd/system/tappaas-fs-backup.service <<'UNIT'
[Unit]
Description=TAPPaaS file-level backup of this host's declared paths
ConditionPathExists=${runner}

[Service]
Type=oneshot
ExecStart=${runner}
NoNewPrivileges=true
PrivateTmp=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
UNIT
cat > /etc/systemd/system/tappaas-fs-backup.timer <<'UNIT'
[Unit]
Description=Daily trigger for this host's file-level backup

[Timer]
OnCalendar=${oncal}
RandomizedDelaySec=2min
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now tappaas-fs-backup.timer
EOF
    install_note "  ${GN}✓${CL} capture timer installed and armed on ${BL}${host}${CL}"
}

# The same two units for a NixOS guest, as a generated fragment it imports.
#
# A guest cannot be handed units imperatively (/etc/systemd/system is a
# read-only store symlink), and it no longer inherits them from
# tappaas-common.nix either — module .nix files stopped importing the baseline
# when #324 was split out, which left a guest with a delivered runner and
# nothing to trigger it. So the trigger travels the way the site's other
# generated facts do (#472): a file in /etc/nixos that the module imports.
#
# Takes effect at the guest's next nixos-rebuild, which the same update runs
# a step later.
# This file carries ONE attribute: when the capture runs. The service is declared by the
# guest's own configuration — templates/tappaas-common.nix for an ordinary
# guest, tappaas-cicd.nix for the mothership — because a systemd unit has to be
# declarative on NixOS, and that declaration carries an Environment PATH which
# this generated file has no business restating.
#
# It used to emit the whole service, and then the whole timer. Two definitions
# of one option at the same priority is not a merge, it is an evaluation error
# — first on the service's description, then on the timer's:
#
#   error: The option `systemd.services.tappaas-fs-backup.description' has
#   conflicting definition values
#
# The mothership was simply the first guest to declare filesystemPaths and so
# the first to receive a real file rather than the `{ }` placeholder. Its own
# nixos-rebuild then failed, and per ADR-017 D3 the sweep stopped before a
# single module was updated — on every site, every run. Each guest that adopts
# filesystemPaths would have followed it.
#
# OnCalendar alone is safe to state plainly, and it is the only one that is:
# both guest-side declarations mark it lib.mkDefault precisely so the cascade
# wins. RandomizedDelaySec is mkDefault in tappaas-common.nix but PLAIN in
# tappaas-cicd.nix, so restating it here breaks the mothership and nothing
# else — the asymmetry that makes "just override the timer" wrong.
# Args: <module> <target user@host>
pbs_fs_install_timer_nix() {
    local module="$1" target="$2" oncal host tmp
    host="${target#*@}"
    oncal="$(pbs_fs_oncalendar "${module}")" || return 1
    tmp="$(mktemp)" || return 1
    cat > "${tmp}" <<EOF
# tappaas-backup.nix — GENERATED by backup:filesystem. Do not edit here.
#
# When this guest captures its declared paths (#691). The time comes from the
# backup schedule cascade (ADR-012 §3.2): this module's own slot inside the
# window that ends before the whole-guest job starts.
# ONE attribute: the time. The unit and its timer are declared by the guest's
# own configuration, which is where a NixOS unit has to live (#626); every
# other attribute stated here would be a second definition of something the
# guest already defines, and that is an evaluation error, not a merge.
{ lib, ... }:
{
  systemd.timers.tappaas-fs-backup.timerConfig.OnCalendar = "${oncal}";
}
EOF
    if ! tappaas_scp_guest -o BatchMode=yes "${tmp}" "${target}:/tmp/tappaas-backup.nix"; then
        rm -f "${tmp}"; error "  could not copy the capture timer to ${host}"; return 1
    fi
    rm -f "${tmp}"
    tappaas_ssh_guest -o BatchMode=yes "${target}" \
        "sudo install -m 0644 /tmp/tappaas-backup.nix /etc/nixos/tappaas-backup.nix && rm -f /tmp/tappaas-backup.nix" \
        || { error "  could not install the capture timer on ${host}"; return 1; }
    install_note "  ${GN}✓${CL} capture timer ${BL}${oncal}${CL} written for ${BL}${host}${CL} (applied by its next rebuild)"
}

# Args: <module> <target user@host> <manifest-path>
pbs_fs_deploy_runner() {
    local module="$1" target="$2" manifest="$3"
    local runner mdir host
    runner="$(pbs_fs_runner_for "${module}")"
    mdir="$(pbs_fs_manifest_dir_for "${module}")"
    host="${target#*@}"
    local src="${PBS_FS_SERVICE_DIR}/tappaas-fs-backup.sh"
    [[ -f "${src}" ]] || { error "  backup:filesystem: runner source missing at ${src}"; return 1; }

    # A machine's directories are root's to make; a guest's already exist.
    tappaas_ssh_guest -o BatchMode=yes "${target}" "$(pbs_fs_sudo "${module}")mkdir -p '${mdir}' '$(dirname "${runner}")'" \
        || { error "  could not prepare ${mdir} on ${host}"; return 1; }

    # No -q: scp's progress meter is off for a non-tty anyway, so it bought
    # nothing here and cost the operator the reason a transfer failed (#630).
    tappaas_scp_guest -o BatchMode=yes "${src}" "${target}:${runner}" \
        || { error "  could not deploy the capture runner to ${host}"; return 1; }
    tappaas_scp_guest -o BatchMode=yes "${manifest}" "${target}:${mdir}/" \
        || { error "  could not deploy the capture manifest to ${host}"; return 1; }
    tappaas_ssh_guest -o BatchMode=yes "${target}" "chmod +x '${runner}'" \
        || { error "  could not make the capture runner executable on ${host}"; return 1; }

    # The verification the success line was missing. `test -x` on the target is
    # the only thing that distinguishes "delivered" from "reported delivered".
    tappaas_ssh_guest -o BatchMode=yes "${target}" \
        "test -x '${runner}' && test -r '${mdir}/$(basename "${manifest}")'" \
        || { error "  ${runner} is not present/executable on ${host} after delivery"; return 1; }

    install_note "  ${GN}✓${CL} runner + manifest deployed and verified on ${BL}${host}${CL}"
}
