#!/usr/bin/env bash
#
# Unit tests for the pure helpers behind backup:filesystem (ADR-012 §3.1, D17)
# — pbs-fs.sh. No cluster access: namespace/archive/authid derivation, the guest
# OS gate, the manifest shape and the declared-path reader.
#
# Usage: ./test-pbs-fs.sh   (exit 0 = all passed)
#
set -uo pipefail
# A run leaves nothing in /tmp: the suite runs once more inside a TMPDIR of
# its own, which this outer run removes when it ends (whatever traps the
# inner run sets, and however it ends). The temp files its tests make go there.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/lib-test-pbs-fs.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

info() { :; }; debug() { :; }; warn() { :; }; error() { echo "ERR: $*" >&2; }
BOLD=""; CL=""; BL=""; GN=""; BGN=""
get_node_hostname() { echo "tappaas1"; }
CONFIG_DIR="$(mktemp -d)"

# shellcheck source=pbs-job.sh disable=SC1091
. "${SCRIPT_DIR}/pbs-job.sh"
# shellcheck source=pbs-fs.sh disable=SC1091
. "${SCRIPT_DIR}/pbs-fs.sh"

PASS=0; FAIL=0
ck()    { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (exp '$2' got '$3')"; FAIL=$((FAIL+1)); fi; }
ck_rc() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (exp rc $2 got $3)"; FAIL=$((FAIL+1)); fi; }

# ── escrow without sudo (#742 follow-up) ──────────────────────────────
# update-tappaas.service runs with NoNewPrivileges: sudo cannot work there, and
# an escrow through sudo failed every scheduled sweep. With a writable escrow
# directory the key is escrowed with no sudo at all.
(
    # A guest that holds a key in GUEST_KEY_F (empty = none). `bash -s` gets the
    # remote block on stdin: a base64 payload in it is the escrowed key going
    # back; otherwise a new key is "created" as KEY-$FAKE_KEY.
    sudo() { echo "sudo called: $*" >> "${ESC_LOG}"; return 1; }
    ssh() {
        case "${*: -1}" in
            *"bash -s")
                local blk b64; blk="$(cat)"
                if [[ ! -s "${GUEST_KEY_F}" ]]; then
                    b64="$(sed -n "s/^ *printf '%s' '\([A-Za-z0-9+\/=]*\)' | base64 -d.*/\1/p" <<<"${blk}")"
                    if [[ -n "${b64}" ]]; then printf '%s' "${b64}" | base64 -d > "${GUEST_KEY_F}"; echo restored
                    else printf 'KEY-%s' "${FAKE_KEY}" > "${GUEST_KEY_F}"; echo created; fi
                fi ;;
            *cat*) cat "${GUEST_KEY_F}" ;;
        esac
    }
    ESC_LOG="$(mktemp)"; export ESC_LOG
    GUEST_KEY_F="$(mktemp)"; : > "${GUEST_KEY_F}"
    PBS_FS_ESCROW_DIR="$(mktemp -d)/backup-fs"; mkdir -p "${PBS_FS_ESCROW_DIR}"
    E="${PBS_FS_ESCROW_DIR}/tappaas-cicd.key"
    ensure() { pbs_fs_ensure_key tappaas-cicd tappaas@tappaas-cicd.mgmt.internal "tappaas:users" "sudo " >/dev/null 2>&1; }

    FAKE_KEY=one ensure
    ck_rc "escrow: a writable escrow needs no sudo (rc)" 0 $?
    ck "escrow: a new guest's new key is written"  "KEY-one" "$(cat "${E}" 2>/dev/null)"
    ck "escrow: 0600"                        "600"     "$(stat -c %a "${E}" 2>/dev/null || stat -f %Lp "${E}")"
    ck "escrow: sudo was never called"       ""        "$(cat "${ESC_LOG}")"

    # #729 §3: the machine was rebuilt — no key on it, one in escrow. The
    # escrowed key goes back; a new one would orphan every earlier capture.
    : > "${GUEST_KEY_F}"
    FAKE_KEY=two ensure
    ck "rebuilt: the escrowed key is put back on the guest" "KEY-one" "$(cat "${GUEST_KEY_F}")"
    ck "rebuilt: the escrow is unchanged"                   "KEY-one" "$(cat "${E}")"
    ck "rebuilt: nothing superseded"                        "0" "$(ls "${PBS_FS_ESCROW_DIR}" | grep -c superseded)"

    # A key with special characters survives the trip (it is JSON in real life).
    printf '{"kdf":null,"key":"a+b/c=$x`y"}' > "${E}"; : > "${GUEST_KEY_F}"
    ensure
    ck "rebuilt: a JSON key arrives byte for byte" '{"kdf":null,"key":"a+b/c=$x`y"}' "$(cat "${GUEST_KEY_F}")"

    # The guest's key was changed by hand: escrow it, and keep the old one.
    printf 'KEY-three' > "${GUEST_KEY_F}"
    ensure
    ck "changed: the guest's key is escrowed"  "KEY-three" "$(cat "${E}")"
    ck "changed: the old escrowed key is kept" '{"kdf":null,"key":"a+b/c=$x`y"}' \
       "$(cat "${PBS_FS_ESCROW_DIR}"/tappaas-cicd.superseded-*.key 2>/dev/null)"
    echo "${PASS} ${FAIL}" > "${ESC_LOG}.res"
    cp "${ESC_LOG}.res" "${CONFIG_DIR}/esc.res"
)
read -r PASS FAIL < "${CONFIG_DIR}/esc.res"

# ── namespace + authid: one isolated tree and login per module ───────
ck "namespace: fs/<module>"     "fs/nextcloud"     "$(pbs_fs_namespace nextcloud)"
ck "namespace: dashed module"   "fs/tappaas-cicd"  "$(pbs_fs_namespace tappaas-cicd)"
ck "authid: scoped per module"  "tappaas-cicd-fs@pbs" "$(pbs_fs_authid tappaas-cicd)"

# ── archive names: a flat identifier per captured path ───────────────
ck "archive name: nested path"   "home-tappaas-config" "$(pbs_fs_archive_name /home/tappaas/config)"
ck "archive name: trailing slash" "etc-secrets"        "$(pbs_fs_archive_name /etc/secrets/)"
ck "archive name: single segment" "srv"                "$(pbs_fs_archive_name /srv)"
ck "archive name: root"           "root"               "$(pbs_fs_archive_name /)"
ck "archive name: spaces folded"  "var-my-data"        "$(pbs_fs_archive_name '/var/my data')"
# A dot in the archive NAME is rejected by proxmox-backup-client at parameter
# verification ("'backupspec': value does not match the regex pattern" —
# checked against client 4.2.6 on a node, #662). This asserted the opposite
# until a path with a dotted last segment was finally declared.
ck "archive name: dots become dashes, or PBS refuses the spec" "etc-my-conf-d" "$(pbs_fs_archive_name /etc/my.conf.d)"
ck "archive spec"  "home-tappaas-config.pxar:/home/tappaas/config" "$(pbs_fs_archive_spec /home/tappaas/config)"

# ── the guest OS gate ────────────────────────────────────────────────
for good in nixos NixOS nix; do
    pbs_fs_os_supported "${good}" && r=0 || r=1
    ck_rc "os gate: '${good}' supported" 0 "$r"
done
for bad in debian ubuntu windows l26 ""; do
    pbs_fs_os_supported "${bad}" && r=0 || r=1
    ck_rc "os gate: '${bad:-<empty>}' NOT supported (fails loudly rather than half-capturing)" 1 "$r"
done

# ── declared paths ───────────────────────────────────────────────────
printf '%s\n' '{"backup":{"filesystemPaths":["/home/tappaas/config","/etc/secrets"]}}' > "${CONFIG_DIR}/m.json"
ck "paths: read from the module config" $'/home/tappaas/config\n/etc/secrets' "$(pbs_fs_paths m)"
printf '%s\n' '{"backup":{}}' > "${CONFIG_DIR}/none.json"
ck "paths: absent → empty" "" "$(pbs_fs_paths none)"
ck "paths: no such module → empty" "" "$(pbs_fs_paths ghost)"

# ── the manifest the guest-side runner reads ─────────────────────────
PBS_FS_CONFIG_DIR="${CONFIG_DIR}"
ck "manifest path" "${CONFIG_DIR}/m.fsbackup.json" "$(pbs_fs_manifest_path m)"
pbs_fs_write_manifest m "u@pbs@host:store" "fs/m" "weekly" "aa:bb:cc" /home/tappaas/config /etc/secrets
M="${CONFIG_DIR}/m.fsbackup.json"
ck "manifest: valid json"    "yes"    "$(jq -e . "${M}" >/dev/null 2>&1 && echo yes || echo no)"
ck "manifest: module"        "m"      "$(jq -r .module "${M}")"
ck "manifest: repository"    "u@pbs@host:store" "$(jq -r .repository "${M}")"
ck "manifest: namespace"     "fs/m"   "$(jq -r .namespace "${M}")"
ck "manifest: schedule"      "weekly" "$(jq -r .schedule "${M}")"
# The PBS cert fingerprint is PUBLIC and belongs in the manifest: without it the
# client refuses the self-signed certificate and every capture fails at connect.
ck "manifest: fingerprint"   "aa:bb:cc" "$(jq -r .fingerprint "${M}")"
ck "manifest: paths kept in order" $'/home/tappaas/config\n/etc/secrets' "$(jq -r '.paths[]' "${M}")"
# A manifest is config, not a secret store (§2.5): it must never carry one.
ck "manifest: carries no credential" "no" \
   "$(jq -e 'has("password") or has("key") or has("secret")' "${M}" >/dev/null 2>&1 && echo yes || echo no)"
# It must also not look like a module config to discovery (#544/P16).
ck "manifest: is not module-shaped" "no" \
   "$(jq -e 'has("dependsOn") or has("provides") or has("location") or .kind == "module"' "${M}" >/dev/null 2>&1 && echo yes || echo no)"

# ── a machine is a capture target too (#662) ────────────────────────
# A Proxmox host has no vmname and no tappaas user, so every assumption the
# service made about a guest has to resolve by kind instead.
PBS_FS_CONFIG_DIR="${CONFIG_DIR}"
cat > "${CONFIG_DIR}/tappaas1.json" <<'JSON'
{ "kind": "machine", "address": "tappaas1.mgmt.internal", "os": "debian",
  "backup": { "filesystemPaths": ["/etc", "/var/lib/pve-cluster/config.db", "/root"],
              "exclude": ["/root/*.iso"] } }
JSON
cat > "${CONFIG_DIR}/nextcloud.json" <<'JSON'
{ "kind": "vm", "vmname": "nextcloud", "zone0": "rossen", "os": "nixos",
  "backup": { "filesystemPaths": ["/var/lib/nextcloud"] } }
JSON

ck "target: a machine is root at its address" "root@tappaas1.mgmt.internal" "$(pbs_fs_target tappaas1)"
ck "target: a guest is tappaas at vmname.zone" "tappaas@nextcloud.rossen.internal" "$(pbs_fs_target nextcloud)"
cat > "${CONFIG_DIR}/nowhere.json" <<'JSON'
{ "kind": "vm" }
JSON
pbs_fs_target nowhere >/dev/null 2>&1; ck_rc "target: a module that says neither fails" 1 $?

ck "sudo: a guest needs it"      "sudo " "$(pbs_fs_sudo nextcloud)"
ck "sudo: root does not"         ""      "$(pbs_fs_sudo tappaas1)"
ck "runner: a machine has no /home/tappaas" "/usr/local/sbin/tappaas-fs-backup.sh" "$(pbs_fs_runner_for tappaas1)"
ck "runner: a guest keeps its path"         "/home/tappaas/bin/tappaas-fs-backup.sh" "$(pbs_fs_runner_for nextcloud)"
ck "manifest dir: machine"       "/etc/tappaas"          "$(pbs_fs_manifest_dir_for tappaas1)"
ck "manifest dir: guest"         "/home/tappaas/config"  "$(pbs_fs_manifest_dir_for nextcloud)"

# The OS gate is about a guest whose paths TAPPaaS chose; a machine declares
# its own, so Debian passes there and still fails for a guest.
pbs_fs_os_supported debian machine; ck_rc "os gate: debian passes for a machine" 0 $?
pbs_fs_os_supported debian;         ck_rc "os gate: debian still fails for a guest" 1 $?
pbs_fs_os_supported nixos;          ck_rc "os gate: nixos passes as before" 0 $?

# The exclusions travel in the manifest, or the host capture carries 3.2 GB of
# rebuildable ISOs.
ck "exclude: read from the policy" "/root/*.iso" "$(pbs_fs_exclude tappaas1)"
ck "exclude: none declared is empty" "" "$(pbs_fs_exclude nextcloud)"
pbs_fs_write_manifest tappaas1 repo fs/tappaas1 daily FP /etc /root >/dev/null
MF="$(pbs_fs_manifest_path tappaas1)"
ck "manifest: carries the paths"    "/etc /root"   "$(jq -r '.paths | join(" ")' "${MF}")"
ck "manifest: carries the excludes" "/root/*.iso"  "$(jq -r '.exclude | join(" ")' "${MF}")"
pbs_fs_write_manifest nextcloud repo fs/nextcloud daily FP /var/lib/nextcloud >/dev/null
ck "manifest: an empty exclude list is still an array" "0" \
   "$(jq -r '.exclude | length' "$(pbs_fs_manifest_path nextcloud)")"

# The release fallback: a module whose deployed config never adopted the policy
# (the grouper drops a service-owned field while dependsOn is pinned, #662) must
# still capture what its release declares.
mkdir -p "${CONFIG_DIR}/rel/pvehost"
cat > "${CONFIG_DIR}/rel/pvehost/pvehost.json" <<'JSON'
{ "kind": "machine",
  "backup": { "filesystemPaths": ["/etc", "/root"], "exclude": ["/root/*.iso"] } }
JSON
cat > "${CONFIG_DIR}/tappaas2.json" <<JSON
{ "kind": "machine", "address": "tappaas2.mgmt.internal",
  "moduleSource": "${CONFIG_DIR}/rel/pvehost" }
JSON
ck "paths: fall back to the release when the config never adopted them" "/etc /root" \
   "$(pbs_fs_paths tappaas2 | tr '\n' ' ' | sed 's/ $//')"
ck "exclude: falls back the same way" "/root/*.iso" "$(pbs_fs_exclude tappaas2)"
cat > "${CONFIG_DIR}/tappaas3.json" <<JSON
{ "kind": "machine", "address": "tappaas3.mgmt.internal",
  "moduleSource": "${CONFIG_DIR}/rel/pvehost",
  "backup": { "filesystemPaths": ["/etc"] } }
JSON
ck "paths: the deployed config wins when it HAS them" "/etc" "$(pbs_fs_paths tappaas3)"

# Pattern A: the same policy, grouped under the service because the module
# names it in dependsOn (#688). The reader must find it either way.
cat > "${CONFIG_DIR}/grouped.json" <<'JSON'
{ "kind": "machine", "address": "g.h", "dependsOn": ["backup:filesystem"],
  "config": { "backup:filesystem": { "backup": { "filesystemPaths": ["/etc", "/srv"],
                                                 "exclude": ["*.iso"] } } } }
JSON
ck "paths: read when Pattern A grouped them under the service" "/etc /srv" \
   "$(pbs_fs_paths grouped | tr '\n' ' ' | sed 's/ $//')"
ck "exclude: read from the grouped form too" "*.iso" "$(pbs_fs_exclude grouped)"

# A path whose last segment has a dot derived a dotted archive NAME, which PBS
# rejects outright ("parameter verification failed - 'backupspec'", #662).
ck "archive name: dots are not allowed in the name" "var-lib-pve-cluster-config-db.pxar:/var/lib/pve-cluster/config.db" \
   "$(pbs_fs_archive_spec /var/lib/pve-cluster/config.db)"
ck "archive name: a plain directory is unchanged" "etc.pxar:/etc" "$(pbs_fs_archive_spec /etc)"

# ── the generated /etc/nixos/tappaas-backup.nix carries the TRIGGER only ────
# It used to declare systemd.services.tappaas-fs-backup as well. The guest's own
# configuration already declares that service (tappaas-common.nix, or
# tappaas-cicd.nix on the mothership), so the option had two definitions at the
# same priority — not a merge but an evaluation error, which failed the
# mothership's rebuild and stopped every sweep before a single module updated.
GEN_OUT="$(mktemp -d)"
tappaas_scp_guest() { cp "${@: -2:1}" "${GEN_OUT}/generated.nix"; }
tappaas_ssh_guest() { :; }
pbs_fs_oncalendar() { echo "20:04"; }

cat > "${CONFIG_DIR}/gen.json" <<'JSON'
{ "kind": "vm", "dependsOn": ["backup:filesystem"],
  "backup": { "filesystemPaths": ["/etc"] } }
JSON
pbs_fs_install_timer_nix gen tappaas@gen.h >/dev/null 2>&1
GEN="$(cat "${GEN_OUT}/generated.nix" 2>/dev/null)"

if [[ -n "${GEN}" ]]; then
    ck "generated: it is written at all" "yes" "yes"
else
    ck "generated: it is written at all" "yes" "MISSING"
fi
ck "generated: the schedule is the cascade's" "1" "$(grep -c 'timerConfig.OnCalendar = "20:04"' <<< "${GEN}")"
# The whole point: it states ONE attribute. Anything else here is a second
# definition of something the guest already declares, which nix refuses to
# evaluate — it was the service's description first, then the timer's.
ck "generated: no service block"          "0" "$(grep -c 'systemd.services' <<< "${GEN}")"
ck "generated: no ExecStart"              "0" "$(grep -c 'ExecStart' <<< "${GEN}")"
ck "generated: no description of its own" "0" "$(grep -c 'description =' <<< "${GEN}")"
ck "generated: no wantedBy"               "0" "$(grep -c 'wantedBy' <<< "${GEN}")"
# RandomizedDelaySec is mkDefault in tappaas-common.nix but PLAIN in
# tappaas-cicd.nix, so restating it would break the mothership alone.
ck "generated: no RandomizedDelaySec"     "0" "$(grep -c 'RandomizedDelaySec' <<< "${GEN}")"
ck "generated: no Persistent"             "0" "$(grep -c 'Persistent' <<< "${GEN}")"
rm -rf "${GEN_OUT}"

rm -rf "${CONFIG_DIR}"

echo "RESULT: ${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
