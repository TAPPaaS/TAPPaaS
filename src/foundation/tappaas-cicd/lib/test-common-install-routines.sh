#!/usr/bin/env bash
#
# test-common-install-routines.sh — hermetic unit tests for helpers in
# common-install-routines.sh. Covers ensure_scripts_executable()
# (#524): it must chmod +x only files that need it, skip ones already
# executable, and never abort the caller when a chmod cannot succeed (a
# root-owned file left by an earlier sudo run) under `set -euo pipefail`.
#
set -euo pipefail
# A run leaves nothing in /tmp: the suite runs once more inside a TMPDIR of
# its own, which this outer run removes when it ends (whatever traps the
# inner run sets, and however it ends). The temp files its tests make go there.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/lib-test-common-install-routines.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common-install-routines.sh disable=SC1091
. "${HERE}/common-install-routines.sh" >/dev/null 2>&1

pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail + 1)); }

echo "ensure_scripts_executable tests (#524):"

# 1. chmods the non-executable, leaves the already-executable, recurses services.
d="$(mktemp -d)"; mkdir -p "$d/services/foo"
printf '#!/bin/sh\n' > "$d/a.sh";              chmod 0644 "$d/a.sh"
printf '#!/bin/sh\n' > "$d/b.sh";              chmod 0755 "$d/b.sh"
printf '#!/bin/sh\n' > "$d/services/foo/s.sh"; chmod 0644 "$d/services/foo/s.sh"
rc=0; ensure_scripts_executable "$d" || rc=$?
[[ "$rc" -eq 0 ]]                    && ok "returns 0 (no abort)"          || bad "returns 0"
[[ -x "$d/a.sh" ]]                   && ok "non-exec root .sh -> +x"       || bad "a.sh +x"
[[ -x "$d/b.sh" ]]                   && ok "already-exec .sh left +x"      || bad "b.sh +x"
[[ -x "$d/services/foo/s.sh" ]]      && ok "service .sh -> +x"             || bad "svc +x"
rm -rf "$d"

# 2. an unavoidable chmod failure warns but does NOT abort (the #524 bug).
#    Stub chmod to fail so no root/foreign-owned file is needed.
d="$(mktemp -d)"; printf '#!/bin/sh\n' > "$d/x.sh"; chmod 0644 "$d/x.sh"
chmod() { return 1; }                       # override the builtin for this test
rc=0; out="$(ensure_scripts_executable "$d" 2>&1)" || rc=$?
unset -f chmod
[[ "$rc" -eq 0 ]]                                   && ok "chmod failure does not abort" || bad "no-abort on chmod fail (rc=$rc)"
grep -q 'cannot chmod +x' <<<"$out"                && ok "chmod failure is warned"       || bad "warns on chmod fail"
rm -rf "$d"

# 3. missing / empty directory is a clean no-op.
rc=0; ensure_scripts_executable "/nonexistent/$$/nope" || rc=$?
[[ "$rc" -eq 0 ]] && ok "missing dir -> 0" || bad "missing dir -> 0"


echo
echo "tappaas_ssh_target_host tests:"

t() { # t <expect> <desc> <argv...>
    local want="$1" desc="$2"; shift 2
    local got; got="$(tappaas_ssh_target_host "$@" 2>/dev/null || echo '<none>')"
    [[ "$got" == "$want" ]] && ok "$desc" || bad "$desc (want '$want' got '$got')"
}
t 10.0.0.110 "bare user@ip"                 tappaas@10.0.0.110 uptime
t host       "bare host, no user"           host
t host       "separate -o values skipped"   -o BatchMode=yes -o ConnectTimeout=10 tappaas@host cmd
t host       "attached -o value skipped"    -oBatchMode=yes root@host
t host       "-i path and -p port skipped"  -i /k/id -p 2222 user@host cmd
t host       "flag without value (-4)"      -4 -q user@host
t host       "':port' stripped"             user@host:22
t '<none>'   "options only -> rc 1"         -o BatchMode=yes
# The trap this parser exists to avoid: -p's VALUE must not be read as the host.
t host       "-p value not mistaken for host" -p 22 host

echo
echo "tappaas_ssh_repin_host tests:"

kh_home="$(mktemp -d)"; mkdir -p "$kh_home/.ssh"
OLD_HOME="$HOME"; HOME="$kh_home"
printf 'stale-entry-for-h\n' > "$kh_home/.ssh/known_hosts"

# Stub the two binaries: keyscan emits a banner comment plus a key (the banner
# is exactly what must NOT be appended); keygen -R clears, -F/-l report.
ssh-keygen() {
    case "${1:-}" in
        -R) : > "$kh_home/.ssh/known_hosts" ;;                       # scrub
        -F) grep -q 'pinned-key' "$kh_home/.ssh/known_hosts" 2>/dev/null && echo 'h ssh-ed25519 PINNED' ;;
        -lf) echo '256 SHA256:STUBFP h (ED25519)' ;;
    esac
    return 0
}
ssh-keyscan() { printf '# h:22 SSH-2.0-OpenSSH\n h ssh-ed25519 pinned-key\n'; }

rc=0; out="$(tappaas_ssh_repin_host h 2>&1)" || rc=$?
[[ "$rc" -eq 0 ]] && ok "repin returns 0" || bad "repin returns 0 (rc=$rc)"
grep -q 'pinned-key' "$kh_home/.ssh/known_hosts" && ok "new key appended"   || bad "new key appended"
grep -q '^#'         "$kh_home/.ssh/known_hosts" && bad "banner comment stripped" || ok "banner comment stripped"
grep -q 'stale-entry' "$kh_home/.ssh/known_hosts" && bad "stale entry removed" || ok "stale entry removed"
rc=0; tappaas_ssh_repin_host "" >/dev/null 2>&1 || rc=$?
[[ "$rc" -ne 0 ]] && ok "empty host -> non-zero" || bad "empty host -> non-zero"

echo
echo "tappaas_ssh_guest tests:"

# Stub ssh: fail the first call with the real OpenSSH message, succeed after.
calls_f="$(mktemp)"; : > "$calls_f"
ncalls() { wc -l < "$calls_f" | tr -d ' '; }
ssh() {
    echo x >> "$calls_f"
    if [[ "$(ncalls)" -eq 1 ]]; then
        echo "Host key verification failed." >&2
        return 255
    fi
    echo "COMMAND-OUTPUT"
    return 0
}

: > "$calls_f"
rc=0; out="$(tappaas_ssh_guest tappaas@h true 2>/dev/null)" || rc=$?
[[ "$rc" -eq 0 ]]              && ok "changed key is healed, caller sees success" || bad "healed (rc=$rc)"
[[ "$(ncalls)" -eq 2 ]]        && ok "retried exactly once"                       || bad "retried once (calls=$(ncalls))"
[[ "$out" == "COMMAND-OUTPUT" ]] && ok "stdout passed through to caller"          || bad "stdout passthrough (got '$out')"

# Opt-out: refuse to re-pin, and surface the original failure.
: > "$calls_f"
rc=0; out="$(TAPPAAS_SSH_NO_REPIN=1 tappaas_ssh_guest tappaas@h true 2>&1)" || rc=$?
[[ "$rc" -ne 0 ]]        && ok "NO_REPIN=1 keeps the failure"     || bad "NO_REPIN keeps failure"
[[ "$(ncalls)" -eq 1 ]]  && ok "NO_REPIN=1 does not retry"        || bad "NO_REPIN no retry (calls=$(ncalls))"
grep -q 'refusing to re-pin' <<<"$out" && ok "NO_REPIN=1 says why" || bad "NO_REPIN says why"

# A failure that is NOT a host-key problem must pass straight through, untouched.
ssh() { echo "Permission denied (publickey)." >&2; return 255; }
: > "$calls_f"
rc=0; tappaas_ssh_guest tappaas@h true >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 255 ]] && ok "non-hostkey failure preserved, no retry" || bad "non-hostkey preserved (rc=$rc)"

# #630: the caller passed -q, so ssh says NOTHING on stderr. The old wrapper
# grepped that empty file, found no reason, and handed the caller a bare
# failure. The pinned key no longer matches what the host offers, and THAT is
# the evidence the heal must run on.
ssh-keyscan() { printf ' h ssh-ed25519 a-brand-new-key\n'; }
ssh-keygen() { # -F reports the pin, -lf fingerprints whatever it is handed
    case "${1:-}" in
        -R)  : > "$kh_home/.ssh/known_hosts" ;;
        -F)  echo 'h ssh-ed25519 pinned-key' ;;
        -lf) if grep -q 'a-brand-new-key'; then echo '256 SHA256:NEWFP h (ED25519)'
             else echo '256 SHA256:OLDFP h (ED25519)'; fi ;;
    esac
    return 0
}
ssh() {
    echo x >> "$calls_f"
    [[ "$(ncalls)" -eq 1 ]] && return 255      # -q: no stderr, no reason given
    echo "COMMAND-OUTPUT"; return 0
}
: > "$calls_f"
rc=0; out="$(tappaas_ssh_guest -q tappaas@h true 2>/dev/null)" || rc=$?
[[ "$rc" -eq 0 ]]       && ok "-q: changed key healed with no stderr to match (#630)" || bad "-q healed (rc=$rc)"
[[ "$(ncalls)" -eq 2 ]] && ok "-q: retried exactly once"                              || bad "-q retried once (calls=$(ncalls))"

# …and the mirror image: silent failure, but the pin still matches what the
# host offers. Nothing to heal, so the failure must stand.
ssh-keyscan() { printf ' h ssh-ed25519 pinned-key\n'; }
: > "$calls_f"
rc=0; tappaas_ssh_guest -q tappaas@h true >/dev/null 2>&1 || rc=$?
[[ "$rc" -ne 0 ]]       && ok "-q: silent failure with a matching pin stays failed" || bad "-q matching pin stays failed (rc=$rc)"
[[ "$(ncalls)" -eq 1 ]] && ok "-q: matching pin does not retry"                     || bad "-q no retry (calls=$(ncalls))"

unset -f ssh ssh-keygen ssh-keyscan ncalls; rm -f "$calls_f"

echo
echo "tappaas_ssh_host_key_changed tests (#630):"

hk_home="$(mktemp -d)"; mkdir -p "$hk_home/.ssh"; HOME="$hk_home"
printf 'h ssh-ed25519 pinned-key\n' > "$hk_home/.ssh/known_hosts"
ssh-keygen() {
    local inp
    case "${1:-}" in
        -F)  cat "$hk_home/.ssh/known_hosts" ;;
        # Fingerprint what it is HANDED — an empty stdin must fingerprint to
        # nothing, or "no pin at all" is indistinguishable from a stale one.
        -lf) inp="$(cat)"; [[ -n "$inp" ]] || return 0
             if grep -q 'a-brand-new-key' <<<"$inp"; then echo '256 SHA256:NEWFP h (ED25519)'
             else echo '256 SHA256:OLDFP h (ED25519)'; fi ;;
    esac
    return 0
}

ssh-keyscan() { printf ' h ssh-ed25519 a-brand-new-key\n'; }
tappaas_ssh_host_key_changed h && ok "different key -> changed"        || bad "different key -> changed"

ssh-keyscan() { printf ' h ssh-ed25519 pinned-key\n'; }
tappaas_ssh_host_key_changed h && bad "same key -> not changed"        || ok "same key -> not changed"

# The two "I cannot tell" answers are NOT-changed: they must never provoke a
# re-pin, because neither is evidence that the key moved.
ssh-keyscan() { return 1; }                                  # host unreachable
tappaas_ssh_host_key_changed h && bad "unreachable -> not changed"     || ok "unreachable -> not changed"

ssh-keyscan() { printf ' h ssh-ed25519 a-brand-new-key\n'; }
: > "$hk_home/.ssh/known_hosts"                              # nothing pinned
tappaas_ssh_host_key_changed h && bad "nothing pinned -> not changed"  || ok "nothing pinned -> not changed"

tappaas_ssh_host_key_changed "" && bad "empty host -> not changed"     || ok "empty host -> not changed"

# #729 §3: the REMOTE command failed (`test -f` on a missing file, exit 1). That
# is an answer, not a connection problem: no keyscan — each scan is connections
# that never authenticate, which OpenSSH 10 penalises until the node drops us.
# Pinned, with a different key on offer: the old wrapper scanned AND re-pinned.
printf 'h ssh-ed25519 pinned-key\n' > "$hk_home/.ssh/known_hosts"
scanned_f="$(mktemp)"
ssh() { return 1; }
ssh-keyscan() { echo scan >> "$scanned_f"; printf ' h ssh-ed25519 a-brand-new-key\n'; }
rc=0; tappaas_ssh_guest tappaas@h test -f /missing >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 ]] && ok "a remote command's exit 1 is passed through" || bad "remote exit 1 (rc=$rc)"
[[ ! -s "$scanned_f" ]] && ok "…and never triggers a keyscan" || bad "remote exit 1 keyscanned ($(wc -l < "$scanned_f") times)"
rm -f "$scanned_f"; unset -f ssh

unset -f ssh-keygen ssh-keyscan; HOME="$OLD_HOME"; rm -rf "$hk_home"

echo
echo "tappaas_scp_target_host tests:"

ts() { # ts <expect> <desc> <argv...>
    local want="$1" desc="$2"; shift 2
    local got; got="$(tappaas_scp_target_host "$@" 2>/dev/null || echo '<none>')"
    [[ "$got" == "$want" ]] && ok "$desc" || bad "$desc (want '$want' got '$got')"
}
# scp's destination is NOT "the first non-option" — that is the LOCAL source.
ts host    "upload: remote is the 2nd operand"  -q /local/f.sh tappaas@host:/remote/f.sh
ts host    "download: remote is the 1st operand" -q tappaas@host:/remote/f /local/f
ts host    "separate -o values skipped"          -o BatchMode=yes /l/f tappaas@host:/r/
ts host    "-P port value not read as host"      -P 2222 /l/f user@host:/r/
ts host    "-i path value not read as host"      -i /k/id /l/f host:/r/
ts host    "relative local source skipped"       ./f.sh host:/r/
ts '<none>' "no remote operand -> rc 1"          -q /local/a /local/b

echo
echo "tappaas_scp_guest tests:"

kh_home="$(mktemp -d)"; mkdir -p "$kh_home/.ssh"; HOME="$kh_home"
printf 'stale\n' > "$kh_home/.ssh/known_hosts"
ssh-keygen() { case "${1:-}" in -R) : > "$kh_home/.ssh/known_hosts" ;; -F) echo 'h ssh-ed25519 PINNED' ;; -lf) echo '256 SHA256:STUBFP h (ED25519)' ;; esac; return 0; }
ssh-keyscan() { printf ' h ssh-ed25519 pinned-key\n'; }

calls_f="$(mktemp)"; : > "$calls_f"
ncalls() { wc -l < "$calls_f" | tr -d ' '; }
scp() {
    echo x >> "$calls_f"
    if [[ "$(ncalls)" -eq 1 ]]; then
        echo "Host key verification failed." >&2
        return 255
    fi
    return 0
}

: > "$calls_f"
rc=0; tappaas_scp_guest /l/f tappaas@h:/r/f >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 0 ]]       && ok "changed key is healed, transfer retried" || bad "healed (rc=$rc)"
[[ "$(ncalls)" -eq 2 ]] && ok "retried exactly once"                    || bad "retried once (calls=$(ncalls))"

# The #626 shape: a transfer that fails for any other reason must stay failed,
# so a caller cannot mistake it for a delivery.
scp() { echo "scp: Connection closed" >&2; return 1; }
: > "$calls_f"
rc=0; tappaas_scp_guest /l/f tappaas@h:/r/f >/dev/null 2>&1 || rc=$?
[[ "$rc" -ne 0 ]] && ok "non-hostkey failure preserved" || bad "non-hostkey preserved (rc=$rc)"

unset -f scp ssh-keygen ssh-keyscan ncalls; rm -f "$calls_f"
HOME="$OLD_HOME"; rm -rf "$kh_home"

echo
echo "tappaas_forget_guest_host_keys tests:"

# Real ssh-keygen on a throwaway known_hosts: the point is what OpenSSH itself
# matches, hashed entries and bracketed IPv6 included.
if command -v ssh-keygen >/dev/null 2>&1; then
    fk_home="$(mktemp -d)"; mkdir -p "$fk_home/.ssh"; HOME="$fk_home"
    fk_kh="$fk_home/.ssh/known_hosts"
    ssh-keygen -q -t ed25519 -N '' -f "$fk_home/k" >/dev/null
    key="$(cut -d' ' -f1-2 "$fk_home/k.pub")"
    {
        echo "10.6.0.152 ${key}"
        echo "fd00:6::152 ${key}"
        echo "nomad.dmz.internal ${key}"
        echo "keep.dmz.internal ${key}"
        echo "10.6.0.15 ${key}"
    } > "$fk_kh"
    ssh-keygen -H -f "$fk_kh" >/dev/null 2>&1; rm -f "$fk_kh.old"   # hash them, as ssh-keyscan -H does
    echo "10.6.0.153 ${key}" >> "$fk_kh"                             # and one plain
    rc=0; tappaas_forget_guest_host_keys nomad.dmz.internal 10.6.0.152 fd00:6::152 10.6.0.153 "" || rc=$?
    [[ "$rc" -eq 0 ]] && ok "returns 0" || bad "returns 0 (rc=$rc)"
    for h in nomad.dmz.internal 10.6.0.152 fd00:6::152 10.6.0.153; do
        ssh-keygen -F "$h" -f "$fk_kh" >/dev/null 2>&1 && bad "$h forgotten" || ok "$h forgotten"
    done
    for h in keep.dmz.internal 10.6.0.15; do
        ssh-keygen -F "$h" -f "$fk_kh" >/dev/null 2>&1 && ok "$h kept" || bad "$h kept"
    done
    rm -f "$fk_kh"
    rc=0; tappaas_forget_guest_host_keys 10.6.0.152 || rc=$?
    [[ "$rc" -eq 0 && ! -e "$fk_kh" ]] && ok "no known_hosts -> 0, none created" || bad "no known_hosts (rc=$rc)"
    HOME="$OLD_HOME"; rm -rf "$fk_home"
else
    echo "  (ssh-keygen not found — tappaas_forget_guest_host_keys not tested here)"
fi

echo "known_hosts lock, prune and changed-key heal:"
kl_home="$(mktemp -d)"; mkdir -p "$kl_home/.ssh"; KL_OLD_HOME="$HOME"; HOME="$kl_home"
kl_kh="$kl_home/.ssh/known_hosts"
# prune: banner comments go, keys stay, mode 600, nothing else touched
printf '# 10.0.0.5:22 SSH-2.0-OpenSSH_10.0\na.internal ssh-ed25519 AAAA1\n# 10.0.0.5:22 SSH-2.0-OpenSSH_10.0\nb.internal ssh-ed25519 AAAA2\n' > "$kl_kh"
tappaas_known_hosts_prune "$kl_kh"
[[ "$(grep -c '^#' "$kl_kh")" -eq 0 && "$(grep -c ssh-ed25519 "$kl_kh")" -eq 2 ]] \
    && ok "prune drops the banner lines and keeps every key" || bad "prune: $(tr '\n' '|' < "$kl_kh")"
[[ "$(stat -c %a "$kl_kh" 2>/dev/null || stat -f %Lp "$kl_kh")" == 600 ]] && ok "pruned file is 0600" || bad "pruned file mode"
[[ -z "$(find "$kl_home/.ssh" -name 'known_hosts.*' ! -name known_hosts.lock)" ]] && ok "no temp file left" || bad "temp file left"
# the lock: runs its command and hands back its exit code
rc=0; tappaas_known_hosts_locked bash -c 'exit 3' || rc=$?
[[ "$rc" -eq 3 ]] && ok "locked command's exit code comes back" || bad "locked rc ($rc)"
if command -v flock >/dev/null 2>&1; then
    # A holder keeps the lock 2 s; a second writer waits for it.
    ( exec 9>>"$kl_kh.lock"; flock 9; sleep 2 ) & kl_pid=$!
    sleep 0.3; t0=$SECONDS
    tappaas_known_hosts_locked true
    [[ $((SECONDS - t0)) -ge 1 ]] && ok "a second writer waits for the holder" || bad "the lock did not serialise"
    wait "$kl_pid" 2>/dev/null || true
else
    echo "  (flock not found — serialisation not tested here)"
fi
# forget prunes comments too
printf '# banner\nc.internal ssh-ed25519 AAAA3\n' >> "$kl_kh"
tappaas_forget_guest_host_keys not-pinned.internal
[[ "$(grep -c '^#' "$kl_kh")" -eq 0 ]] && ok "a forget also prunes banner lines" || bad "forget left banner lines"
# changed-key heal: only a changed key drops the pin
fc_calls="$kl_home/fc"
tappaas_forget_guest_host_keys() { echo "forget $*" >> "$fc_calls"; }
ssh() { return 0; }
: > "$fc_calls"; tappaas_forget_changed_host_key a.internal
[[ ! -s "$fc_calls" ]] && ok "a host that logs in keeps its pin" || bad "a valid pin was dropped"
ssh() { echo "Host key verification failed." >&2; return 255; }
: > "$fc_calls"; tappaas_forget_changed_host_key a.internal
[[ ! -s "$fc_calls" ]] && ok "a failure that is not a changed key keeps the pin" || bad "pin dropped on a plain failure"
ssh() { printf '@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@\nHost key verification failed.\n' >&2; return 255; }
: > "$fc_calls"; rc=0; tappaas_forget_changed_host_key a.internal "" b.internal 2>/dev/null || rc=$?
[[ "$rc" -eq 0 && "$(cat "$fc_calls")" == $'forget a.internal\nforget b.internal' ]] \
    && ok "a changed key drops that host's pin (empty names skipped)" || bad "changed key: rc $rc, $(tr '\n' '|' < "$fc_calls")"
unset -f ssh tappaas_forget_guest_host_keys
# shellcheck source=common-install-routines.sh disable=SC1091
. "${HERE}/common-install-routines.sh" >/dev/null 2>&1
HOME="$KL_OLD_HOME"; rm -rf "$kl_home"

echo "restart_units_on_change (guest side):"
# A stub systemctl: `cat` prints the unit's definition (DEF_<unit> overrides it),
# `show` reads its state from $UT/state.<unit>, `restart` logs and makes it active
# (or fails for the unit named in FAIL_UNIT).
UT="$(mktemp -d)"; mkdir -p "$UT/bin" "$UT/secrets" "$UT/nixos" "$UT/stamps"
cat > "$UT/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    cat) v="DEF_${2//[-.@]/_}"; echo "[Service] ExecStart=/nix/store/x-$2 ${!v:-}" ;;
    show) st="$(cat "$UT/state.$5" 2>/dev/null || echo "inactive success")"
          [[ "$3" == ActiveState ]] && echo "${st% *}" || echo "${st#* }" ;;
    restart) echo "$2" >> "$UT/restarts"; [[ "$2" == "${FAIL_UNIT:-}" ]] && exit 1
             [[ "$2" == u-b && -n "${LATE:-}" ]] && echo "written by u-b" > "$UT/secrets/late.env"
             echo "active success" > "$UT/state.$2" ;;
esac
STUB
chmod +x "$UT/bin/systemctl"
echo "OWNER=a@example.org" > "$UT/secrets/owner.env"; echo '{"a":1}' > "$UT/nixos/m.json"; echo '{ }' > "$UT/nixos/m.nix"
units() { : > "$UT/restarts"; env UT="$UT" PATH="$UT/bin:$PATH" UNIT_INPUTS_DIR="$UT/stamps" \
    UNIT_INPUT_PATHS="$UT/secrets $UT/nixos" "$@" sh -c "${_UNITS_ON_CHANGE_SH}" sh u-a u-b | paste -sd, -; }
[[ "$(units)" == "RAN u-a,RAN u-b" ]]                    && ok "first run: every unit runs"                 || bad "first run ($(units))"
[[ "$(units)" == "SKIP u-a,SKIP u-b" ]]                  && ok "nothing changed: nothing restarts"           || bad "unchanged run"
[[ ! -s "$UT/restarts" ]]                                && ok "  …and systemctl restart is not called"      || bad "no restarts"
echo "OWNER=b@example.org" > "$UT/secrets/owner.env"
[[ "$(units)" == "RAN u-a,RAN u-b" ]]                    && ok "a changed secret re-runs the units"          || bad "secret change"
echo '{"a":2}' > "$UT/nixos/m.json"
[[ "$(units)" == "RAN u-a,RAN u-b" ]]                    && ok "a changed rendered config re-runs them"      || bad "config change"
echo '{ x }' > "$UT/nixos/m.nix"
[[ "$(units)" == "SKIP u-a,SKIP u-b" ]]                  && ok "a .nix change alone does not (the switch handles it)" || bad ".nix ignored"
[[ "$(units DEF_u_b=v2)" == "SKIP u-a,RAN u-b" ]]        && ok "a changed unit definition re-runs that unit only" || bad "unit def change"
echo "failed failed" > "$UT/state.u-a"
[[ "$(units DEF_u_b=v2)" == "RAN u-a,SKIP u-b" ]]        && ok "a unit whose last run failed runs again"     || bad "failed unit"
touch -d '8 days ago' "$UT/stamps/u-b"
[[ "$(units DEF_u_b=v2)" == "SKIP u-a,RAN u-b" ]]        && ok "a week-old run is repeated"                  || bad "week-old"
echo "OWNER=c@example.org" > "$UT/secrets/owner.env"
rc=0; out="$(units FAIL_UNIT=u-a DEF_u_b=v2)" || rc=$?
[[ "$out" == "FAIL u-a" ]]                               && ok "a failed restart stops there"                || bad "fail stops ($out)"
[[ ! -f "$UT/stamps/u-a" ]]                              && ok "  …and leaves no stamp, so the next update retries" || bad "no stamp after fail"
# A unit that writes a file an earlier unit hashes settles in one run.
rm -f "$UT/stamps/"* "$UT/secrets/late.env"; out1="$(units LATE=1)"; out2="$(units LATE=1)"
[[ "$out1|$out2" == "RAN u-a,RAN u-b|SKIP u-a,SKIP u-b" ]] && ok "a file a later unit writes does not re-run an earlier one next time" || bad "stamp after all ($out1 / $out2)"
rc=0; restart_units_on_change host 'bad;name' >/dev/null 2>&1 || rc=$?
[[ "$rc" -ne 0 ]]                                        && ok "a unit name with shell characters is refused" || bad "unit name check"
rm -rf "$UT"

echo "----"
printf 'passed %d, failed %d\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
