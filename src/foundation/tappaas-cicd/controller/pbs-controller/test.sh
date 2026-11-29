#!/usr/bin/env bash
# test.sh — pbs-controller offline test suite (ADR-007 P9).
#
# FAST + non-disruptive: the CLI parses, --help/help work, pure functions
# (retention args, namespace paths, CSV helpers reused from pbs-namespace.sh /
# pbs-job.sh) pass --selftest, and a live command degrades gracefully (exit 0)
# when PBS is unreachable. NEVER contacts a real PBS. Deep/live ops are not run
# here (they require a reachable cluster).
set -uo pipefail
# A run leaves nothing in /tmp: the suite runs once more inside a TMPDIR of
# its own, which this outer run removes when it ends (whatever traps the
# inner run sets, and however it ends). The temp files its tests make go there.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/pbs-controller-test.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BC="${HERE}/pbs-controller"
pass=0; fail=0
ok()  { echo "  ok: $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL: $1" >&2; fail=$((fail + 1)); }

# Syntax
for f in "${HERE}"/*.sh "${BC}"; do
    b="$(basename "$f")"
    if bash -n "$f"; then ok "${b} parses"; else bad "${b} syntax"; fi
done

# CLI loads + help
if "${BC}" help >/dev/null 2>&1; then ok "CLI help works"; else bad "help failed"; fi
if "${BC}" --selftest 2>&1 | grep -c "pure-function checks passed" >/dev/null; then
    ok "pure-function selftest passes (reuses pbs-job/pbs-namespace helpers)"
else
    bad "selftest failed"
fi

# Unknown command -> non-zero, usage
"${BC}" bogus >/dev/null 2>&1 && bad "unknown command should fail" || ok "unknown command rejected"

# Graceful degradation: against a fixture config with an unreachable PBS host,
# job-status / namespaces must exit 0 (skip), not error. Force unreachable by
# pointing get_node_hostname's resolution at a config dir whose nodes don't
# exist; the ssh probe times out fast (ConnectTimeout=5). To keep the test fast
# and hermetic we stub pbs_reachable via PBS_LIB_DIR pointing at a fake lib.
FAKELIB="$(mktemp -d "${TMPDIR:-/tmp}/bc-lib.XXXXXX")"
trap 'rm -rf "${FAKELIB}"' EXIT
# Minimal fake pbs-job.sh: defines the queried functions but pbs_reachable is
# provided by the controller; we instead make the node probe fail by overriding
# get_node_hostname to print an unroutable name (probe fails quickly).
cat > "${FAKELIB}/pbs-job.sh" <<'EOF'
# shellcheck shell=bash
pbs_managed_job_id() { echo ""; }
pbs_job_vmids() { echo ""; }
pbs_storage_name() { echo "tappaas_backup"; }
pbs_node() { echo "nonexistent-node-xyz"; }
EOF
cat > "${FAKELIB}/pbs-namespace.sh" <<'EOF'
# shellcheck shell=bash
pbs_ns_list() { echo ""; }
EOF
# Provide common routines stub so get_node_hostname returns an unroutable host.
FAKECOMMON="${FAKELIB}/common.sh"
cat > "${FAKECOMMON}" <<'EOF'
# shellcheck shell=bash
info()  { echo "[Info] $*"; }
warn()  { echo "[Warning] $*" >&2; }
error() { echo "[Error] $*" >&2; }
debug() { [[ "${TAPPAAS_DEBUG:-0}" == 1 ]] || return 0; echo "[Debug] $*" >&2; }
get_node_hostname() { echo "nonexistent-node-xyz"; }
EOF

run_offline() { PBS_LIB_DIR="${FAKELIB}" COMMON_ROUTINES="${FAKECOMMON}" "${BC}" "$@"; }

if run_offline job-status >/dev/null 2>&1; then
    ok "job-status degrades gracefully when PBS unreachable (exit 0)"
else
    bad "job-status did not degrade gracefully"
fi
if run_offline namespaces >/dev/null 2>&1; then
    ok "namespaces degrades gracefully when PBS unreachable (exit 0)"
else
    bad "namespaces did not degrade gracefully"
fi
if run_offline discover --json 2>/dev/null | jq -e '.reachable == false' >/dev/null; then
    ok "discover --json degrades to {reachable:false} when PBS unreachable"
else
    bad "discover --json did not degrade to the offline marker"
fi
if run_offline runs --json 2>/dev/null | jq -e '.reachable == false' >/dev/null; then
    ok "runs --json degrades to {reachable:false} when PBS unreachable"
else
    bad "runs --json did not degrade to the offline marker"
fi

# Containers (#913): list and purge see ct/<vmid>; a reused vmid is refused.
PBSFAKE="$(mktemp -d "${TMPDIR:-/tmp}/bc-pbs.XXXXXX")"
mkdir "${PBSFAKE}/bin" "${PBSFAKE}/lib" "${PBSFAKE}/cfg"
printf '#!/bin/sh\ncase "$*" in *datastore*snapshots*) cat "%s/snaps.json" ;; esac\n' "${PBSFAKE}" > "${PBSFAKE}/bin/ssh"
chmod +x "${PBSFAKE}/bin/ssh"
cat "${FAKELIB}/pbs-job.sh" > "${PBSFAKE}/lib/pbs-job.sh"
cat >> "${PBSFAKE}/lib/pbs-job.sh" <<'EOF'
pbs_job_coverage_json() { echo '[]'; }
pbs_node_addr() { echo "$1"; }
EOF
cat > "${PBSFAKE}/lib/pbs-namespace.sh" <<EOF
PBS_CONFIG_DIR="${PBSFAKE}/cfg"
pbs_ns_list() { echo ""; }
_pbs_node_run() { case "\$*" in *" delete "*) echo "\$*" >> "${PBSFAKE}/deleted" ;; *) cat "${PBSFAKE}/snaps.json" ;; esac; }
EOF
echo '{"vmname":"site","kind":"lxc","vmid":631}' > "${PBSFAKE}/cfg/site.json"
echo '{"node":"tappaas3","placementState":"placed"}' > "${PBSFAKE}/cfg/backup.json"
run_pbs() { PATH="${PBSFAKE}/bin:${PATH}" PBS_LIB_DIR="${PBSFAKE}/lib" COMMON_ROUTINES="${FAKECOMMON}" CONFIG_DIR="${PBSFAKE}/cfg" "${BC}" "$@"; }
snap() { printf '{"backup-type":"%s","backup-id":"%s","backup-time":%s,"size":100}' "$1" "$2" "$3"; }
echo "[$(snap ct 631 1000),$(snap ct 631 2000),$(snap vm 110 3000),$(snap host 631 4000)]" > "${PBSFAKE}/snaps.json"
if [[ "$(run_pbs list site --json 2>/dev/null | jq -c '.snapshots')" == '["1000","2000"]' ]]; then
    ok "list sees a container's snapshots"
else
    bad "list missed the container's snapshots"
fi
out="$(run_pbs purge 632 --json 2>/dev/null)"
[[ "$(jq -c '[.snapshots,.type]' <<<"${out}")" == '[0,"vm"]' ]] && ok "purge: a vmid without backups has nothing" || bad "purge empty: ${out}"
rm -f "${PBSFAKE}/cfg/site.json"
out="$(run_pbs purge 631 --json 2>/dev/null)"
[[ "$(jq -c '[.snapshots,.type,.purged]' <<<"${out}")" == '[2,"ct",false]' ]] \
    && ok "purge plan counts a container's restore points, and not a host group of that id" || bad "purge plan: ${out}"
run_pbs purge 631 --yes --json >/dev/null 2>&1
if grep -q -- "--backup-type ct --backup-id 631" "${PBSFAKE}/deleted" 2>/dev/null; then
    ok "purge --yes deletes the ct group"
else
    bad "purge --yes did not delete ct/631: $(cat "${PBSFAKE}/deleted" 2>/dev/null)"
fi
rm -f "${PBSFAKE}/deleted"
echo "[$(snap ct 631 1000),$(snap vm 631 2000)]" > "${PBSFAKE}/snaps.json"
if run_pbs purge 631 --yes --json >/dev/null 2>&1 || [[ -e "${PBSFAKE}/deleted" ]]; then
    bad "purge of a vmid with both a vm and a ct group must refuse"
else
    ok "purge refuses a vmid with both a vm and a ct group"
fi
rm -rf "${PBSFAKE}"

# list/verify with a fixture module resolve the vmid then skip offline (exit 0).
FIX="$(mktemp -d "${TMPDIR:-/tmp}/bc-fix.XXXXXX")"
echo '{"vmname":"foo","vmid":321}' > "${FIX}/foo.json"
if CONFIG_DIR="${FIX}" run_offline list foo >/dev/null 2>&1; then
    ok "list <module> resolves vmid + degrades gracefully"
else
    bad "list <module> failed"
fi
# list for a missing module -> non-zero (real error, not a skip)
if CONFIG_DIR="${FIX}" run_offline list nope >/dev/null 2>&1; then
    bad "list of missing module should fail"
else
    ok "list of missing module reports error"
fi

# ── backup <module>... (#759) ──────────────────────────────────────────
# Unlike the query verbs, an unreachable cluster is a FAILURE: someone asked for
# a backup, and none was taken. A quiet exit 0 would read as "backed up".
if CONFIG_DIR="${FIX}" run_offline backup foo >/dev/null 2>&1; then
    bad "backup with no reachable cluster exited 0 — it would read as a backup taken"
else
    ok "backup fails (non-zero) when the cluster is unreachable — no silent skip"
fi
"${BC}" backup >/dev/null 2>&1; _rc=$?
if [[ ${_rc} -eq 2 ]]; then ok "backup without a module is a usage error (2)"; else bad "backup without a module: rc ${_rc}, expected 2"; fi

# _bk_plan is pure: lift it out of the controller and feed it pvesh-shaped JSON.
_bk_fn="$(awk '/^_bk_plan\(\) \{$/{f=1} f{print} f&&/^}$/{exit}' "${BC}")"
if [[ -n "${_bk_fn}" ]]; then
    eval "${_bk_fn}"
    _M="TAPPaaS-backup-vm-managed"
    _jobs='[
      {"id":"aaaa1111","comment":"TAPPaaS-backup-vm-managed","vmid":"110,311,342","storage":"tappaas_backup","mode":"snapshot","compress":"zstd"},
      {"id":"bbbb2222","comment":"TAPPaaS-backup-vm-managed-weekly","vmid":"312","storage":"tappaas_backup","mode":"stop"},
      {"id":"cccc3333","comment":"someone else","vmid":"500","storage":"other","mode":"snapshot"}]'
    _res='[{"vmid":311,"node":"tappaas2","type":"qemu"},{"vmid":312,"node":"tappaas2","type":"lxc"},
           {"vmid":500,"node":"tappaas1","type":"qemu"},{"vmid":777,"node":"tappaas3","type":"qemu"}]'
    ck_bk() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }
    ck_bk "a daily-job VM: its node, type and the job's storage/mode/compress" \
          "tappaas2 qemu aaaa1111 tappaas_backup snapshot zstd" "$(_bk_plan "${_jobs}" "${_res}" 311 "${_M}" | tr '\t' ' ')"
    ck_bk "a weekly-job container: the WEEKLY job's settings (#627: membership is per bucket)" \
          "tappaas2 lxc bbbb2222 tappaas_backup stop " "$(_bk_plan "${_jobs}" "${_res}" 312 "${_M}" | tr '\t' ' ')"
    _out="$(_bk_plan "${_jobs}" "${_res}" 500 "${_M}")"; _rc=$?
    ck_bk "a guest only someone else's job covers is refused" "1 no TAPPaaS backup job covers vmid 500" "${_rc} ${_out}"
    _out="$(_bk_plan "${_jobs}" "${_res}" 777 "${_M}")"; _rc=$?
    ck_bk "a guest in no job at all is refused" "1" "${_rc}"
    _out="$(_bk_plan "${_jobs}" "${_res}" 342 "${_M}")"; _rc=$?
    ck_bk "a job member the cluster does not have is its own error" "2 the cluster has no guest with vmid 342" "${_rc} ${_out}"
    ck_bk "1 must not match 110 or 311 (whole VMIDs, not substrings)" "1" \
          "$(_bk_plan "${_jobs}" '[{"vmid":1,"node":"x","type":"qemu"}]' 1 "${_M}" >/dev/null; echo $?)"
else
    bad "could not lift _bk_plan out of ${BC}"
fi

# ADR-012 P7: backup-manager's CliClient puts `--pbs <host>` BEFORE the verb.
# Each call shape it emits must parse (it used to fail "Unknown command: --pbs").
for _args in "job-status --json" "list foo --json" "add-to-job 321 --bucket weekly" "remove-from-job 321 --bucket weekly" "remove-from-job 321" "apply-schedule daily" "key list"; do
    # shellcheck disable=SC2086  # word-split on purpose
    _out="$(TAPPAAS_KEY_ESCROW="${FIX}" CONFIG_DIR="${FIX}" run_offline --pbs sat1 ${_args} 2>&1)" && _rc=0 || _rc=$?
    if [[ ${_rc} -eq 0 ]] && ! grep -q 'Unknown command' <<<"${_out}"; then
        ok "--pbs <host> ${_args} parses (client call shape)"
    else
        bad "--pbs <host> ${_args} failed (rc ${_rc}): ${_out##*$'\n'}"
    fi
done
_rc=0; run_offline remove-from-job >/dev/null 2>&1 || _rc=$?
if [[ ${_rc} -eq 2 ]]; then ok "remove-from-job without a vmid is a usage error (2)"; else bad "remove-from-job without a vmid: rc ${_rc}, expected 2"; fi
if run_offline --pbs sat1 job-status --json 2>/dev/null | jq -e '.reachable == false' >/dev/null; then
    ok "--pbs before the verb keeps --json structured output"
else
    bad "--pbs before the verb lost the JSON offline marker"
fi
if run_offline --pbs >/dev/null 2>&1; then bad "--pbs without a host accepted"; else ok "--pbs without a host is refused"; fi
rm -rf "${FIX}"


# ── ADR-012 §2.5.1: encryption-key escrow export / import ─────────────
# The escrow lives inside the system a full-site DR is rebuilding, so it cannot
# be the only copy of a key. These verbs are the out-of-band copy and its way
# back in — tested end to end against a throwaway escrow, never the real one.
echo ""
echo "== key escrow: export -> media -> import onto a fresh escrow =="
_ke_src="$(mktemp -d)"; _ke_media="$(mktemp -d)"; _ke_dst="$(mktemp -d)/escrow"
# Every file here is this test's own, so sudo needs no password anywhere: a
# stand-in drops sudo's options and runs the command as this user. Without it
# the cases ran only on a mothership (passwordless sudo) and failed elsewhere.
_ke_sudo="$(mktemp -d)"
cat > "${_ke_sudo}/sudo" <<'SUDO'
#!/usr/bin/env bash
while [[ "${1:-}" == -* ]]; do case "$1" in -u|-g) shift 2 ;; --) shift; break ;; *) shift ;; esac; done
# Ownership is asserted only where a tappaas user exists; elsewhere a chown to
# root by this user cannot work and proves nothing.
[[ "$1" == chown && "$(id -u)" != 0 ]] && exit 0
exec "$@"
SUDO
chmod +x "${_ke_sudo}/sudo"
PATH="${_ke_sudo}:${PATH}"
printf 'FAKE-KEY-CONTENT\n' > "${_ke_src}/demo.key"
chmod 600 "${_ke_src}/demo.key"

_ke_out="$(TAPPAAS_KEY_ESCROW="${_ke_src}" "${BC}" key list 2>&1)"
if grep -q "demo" <<<"${_ke_out}"; then
    ok "key list names the escrowed key"
else
    bad "key list did not report the escrowed key [got: ${_ke_out}]"
fi

if TAPPAAS_KEY_ESCROW="${_ke_src}" "${BC}" key export "${_ke_media}" >/dev/null 2>&1 \
   && [[ -s "${_ke_media}/tappaas-backup-keys/demo.key" ]]; then
    ok "key export copies the key to the media"
else
    bad "key export did not produce ${_ke_media}/tappaas-backup-keys/demo.key"
fi

# The media must carry instructions: whoever needs them is rebuilding a site and
# will not have the repository to hand.
if grep -q "key import" "${_ke_media}/tappaas-backup-keys/README.txt" 2>/dev/null; then
    ok "the media carries restore instructions"
else
    bad "the exported media has no README naming the import step"
fi

if [[ "$(stat -c %a "${_ke_media}/tappaas-backup-keys/demo.key" 2>/dev/null)" == "600" ]]; then
    ok "the exported key is mode 600"
else
    bad "the exported key is not mode 600"
fi

if TAPPAAS_KEY_ESCROW="${_ke_dst}" "${BC}" key import "${_ke_media}" >/dev/null 2>&1 \
   && sudo cmp -s "${_ke_dst}/demo.key" "${_ke_src}/demo.key"; then
    ok "key import restores the key byte-identically onto a fresh escrow"
else
    bad "key import did not restore the key"
fi

# The escrow is the sweep's to write, without sudo (c53576a0): on a mothership
# it must come out tappaas-owned, 0700 — as tappaas-cicd.nix's tmpfiles rule
# makes it — not root's (#729, found rebuilding a mothership beside itself).
if id tappaas >/dev/null 2>&1; then
    _ke_own="$(sudo stat -c '%U %a' "${_ke_dst}") $(sudo stat -c '%U %a' "${_ke_dst}/demo.key")"
    if [[ "${_ke_own}" == "tappaas 700 tappaas 600" ]]; then
        ok "key import leaves the escrow tappaas-owned (dir 700, key 600)"
    else
        bad "key import left the escrow as '${_ke_own}' — the sweep cannot write it without sudo"
    fi
fi

# Re-importing must never silently replace an escrowed key: anywhere but a fresh
# mothership, that could strand every backup made with the key it replaced.
printf 'DIFFERENT\n' > "${_ke_media}/tappaas-backup-keys/demo.key"
TAPPAAS_KEY_ESCROW="${_ke_dst}" "${BC}" key import "${_ke_media}" >/dev/null 2>&1
if sudo cmp -s "${_ke_dst}/demo.key" "${_ke_src}/demo.key"; then
    ok "re-import leaves an already-escrowed key untouched"
else
    bad "re-import OVERWROTE an escrowed key — backups made with the old one would be unreadable"
fi

# #874: a key that changes after the last key stick was written is in no stick.
# `key status` compares the escrow's fingerprint with the one the stick's writer
# recorded, every time it is asked — not once, when the key changed.
echo ""
echo "== key status: the last key stick against the escrow as it is now =="
_ks() { TAPPAAS_KEY_ESCROW="${_ke_src}" "${BC}" --json key status 2>/dev/null | jq -r "$1"; }
if [[ "$(_ks '.current, .stick')" == $'false\nnull' ]]; then
    ok "no stick recorded: status is not current"
else
    bad "with no stick recorded, key status said: $(_ks -c .)"
fi
if TAPPAAS_KEY_ESCROW="${_ke_src}" "${BC}" key status 2>&1 | grep -c "NO key stick" >/dev/null; then
    ok "key status says no key stick has been written"
else
    bad "key status does not warn that no key stick was written"
fi
_ke_stick="$(mktemp -d)"
TAPPAAS_KEY_ESCROW="${_ke_src}" "${BC}" key export "${_ke_stick}" >/dev/null 2>&1
if TAPPAAS_KEY_ESCROW="${_ke_src}" "${BC}" key stamp --dir "${_ke_stick}" --label "test stick" >/dev/null 2>&1 \
   && [[ "$(_ks '.current, .stick.label, .stick.keys')" == $'true\ntest stick\n1' ]]; then
    ok "a stamp from the keys the stick holds makes the status current"
else
    bad "after key stamp, key status said: $(_ks -c .)"
fi
if [[ "$(_ks .fingerprint)" =~ ^[0-9a-f]{64}$ ]] && ! sudo grep -rq "FAKE-KEY-CONTENT" "${_ke_src}/usb-copy.json"; then
    ok "the fingerprint is a sha256, and the stamp carries no key"
else
    bad "the fingerprint is not a sha256, or the stamp holds key material"
fi
if TAPPAAS_KEY_ESCROW="${_ke_src}" "${BC}" key list 2>&1 | grep -c "holds these keys" >/dev/null; then
    ok "key list says the last stick holds the keys"
else
    bad "key list does not report the stick"
fi
# A rotation keeps the old key beside the new one: the set changed, so the stick
# that predates it lacks a key.
printf 'ROTATED\n' | sudo tee "${_ke_src}/demo.superseded-20261024.key" >/dev/null
if [[ "$(_ks .current)" == "false" ]] \
   && TAPPAAS_KEY_ESCROW="${_ke_src}" "${BC}" key status 2>&1 | grep -c "changed after the last key stick" >/dev/null; then
    ok "a key added after the stick: status is not current, and says so"
else
    bad "a key added after the stick went unnoticed: $(_ks -c .)"
fi
sudo rm -f "${_ke_src}/demo.superseded-20261024.key"
printf 'CHANGED\n' | sudo tee "${_ke_src}/demo.key" >/dev/null
if [[ "$(_ks .current)" == "false" ]]; then
    ok "a key whose content changed: status is not current"
else
    bad "a changed key under the same name went unnoticed"
fi
printf 'FAKE-KEY-CONTENT\n' | sudo tee "${_ke_src}/demo.key" >/dev/null
if [[ "$(_ks .current)" == "true" ]]; then
    ok "the key set back as the stick holds it: current again"
else
    bad "the fingerprint is not stable for the same key set"
fi
_ke_none="$(mktemp -d)"
if [[ "$(TAPPAAS_KEY_ESCROW="${_ke_none}" "${BC}" --json key status 2>/dev/null | jq -c '[.escrowed, .current]')" == "[0,true]" ]]; then
    ok "no keys escrowed: nothing for a stick to hold"
else
    bad "an empty escrow is reported as needing a stick"
fi
if TAPPAAS_KEY_ESCROW="${_ke_src}" "${BC}" key stamp --dir "${_ke_none}" >/dev/null 2>&1; then
    bad "key stamp of a directory with no keys was accepted"
else
    ok "key stamp refuses a directory with no keys"
fi
rm -rf "${_ke_none}" "${_ke_stick}"

if "${BC}" key bogus >/dev/null 2>&1; then
    bad "an unknown key subcommand is accepted"
else
    ok "an unknown key subcommand is rejected"
fi

# #644: --help in any position runs nothing (`key export <dest> --help` used to
# write the keys to <dest>); an option the verb does not take is refused.
_ke_help="$(mktemp -d "${TMPDIR:-/tmp}/bc-help.XXXXXX")"
_rc=0; TAPPAAS_KEY_ESCROW="${_ke_src}" "${BC}" key export "${_ke_help}" --help >/dev/null 2>&1 || _rc=$?
if [[ ${_rc} -eq 0 && ! -e "${_ke_help}/tappaas-backup-keys" ]]; then
    ok "key export <dest> --help prints help and writes nothing"
else
    bad "key export <dest> --help wrote to <dest> or failed (rc ${_rc})"
fi
_rc=0; TAPPAAS_KEY_ESCROW="${_ke_src}" "${BC}" key export "${_ke_help}" --force >/dev/null 2>&1 || _rc=$?
if [[ ${_rc} -ne 0 && ! -e "${_ke_help}/tappaas-backup-keys" ]]; then
    ok "key export <dest> --force is refused before anything is written"
else
    bad "key export <dest> --force was not refused (rc ${_rc})"
fi
for _args in "apply-schedule daily --help" "add-to-job 100 --bucket weekly -h"; do
    # shellcheck disable=SC2086  # word-split on purpose
    if "${BC}" ${_args} >/dev/null 2>&1; then ok "'${_args}': help, rc 0"; else bad "'${_args}' did not print help"; fi
done
if "${BC}" add-to-job --help | grep -c -- '--retention' >/dev/null; then
    ok "add-to-job --help prints add-to-job's usage"
else
    bad "add-to-job --help does not show its options"
fi
if "${BC}" job-status --jsn >/dev/null 2>&1; then bad "job-status --jsn accepted"; else ok "job-status --jsn is refused"; fi
rm -rf "${_ke_help}"
sudo rm -rf "${_ke_src}" "${_ke_media}" "${_ke_dst}"

echo ""
echo "pbs-controller test: ${pass} passed, ${fail} failed"
[[ "$fail" -eq 0 ]]
