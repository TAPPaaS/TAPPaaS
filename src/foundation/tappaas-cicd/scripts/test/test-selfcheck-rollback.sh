#!/usr/bin/env bash
#
# test-selfcheck-rollback.sh — the control plane verifies itself, and undoes a
# bad generation (#713, ADR-028 D10).
#
# Every guest has a net: update-module.sh snapshots it, rebuilds, tests, and
# rolls the guest back when the tests fail. The mothership had none, and it
# rebuilds FIRST — so it is both the most exposed machine and the only one that
# could not undo a bad nixpkgs revision. A `nixos-rebuild switch` returning 0
# into a control plane that cannot resolve a config was simply not noticed.
#
# Two halves are asserted here:
#   1. tappaas-selfcheck.sh actually fails when the control plane is broken —
#      driven with stubs, since a real bad generation cannot be built in a test;
#   2. tappaas-self-rebuild.sh captures the way back BEFORE switching and uses
#      it when the check fails.
#
# Tabletop: stubs and greps, no rebuild, nothing switched.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELFCHECK="${HERE}/../tappaas-selfcheck.sh"
REBUILD="${HERE}/../tappaas-self-rebuild.sh"
[[ -x "${SELFCHECK}" && -f "${REBUILD}" ]] || {
    echo "self-rebuild scripts not found beside this suite — cannot run here."; exit 77; }

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/selfcheck.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT INT TERM
BIN="${TMP}/bin"; mkdir -p "${BIN}"

# A control plane that works: every manager answers --help, the catalogue lists,
# systemctl reports whatever we put in FAILED_UNITS.
# The system PATH as this machine really has it, minus the stub directory: on
# NixOS /bin and /usr/bin hold `env` and no shell, so a fabricated
# "/usr/bin:/bin" cannot start bash and every check fails for the wrong reason.
SYS_PATH="$(printf '%s' "${PATH}" | tr ':' '\n' | grep -v "^${BIN}$" | paste -sd: -)"

make_stubs() {
    local mgr_rc="${1:-0}" list_rc="${2:-0}"
    # The self-check's standard list, all of it: on a mothership the real ones
    # missing here sat on the system PATH and hid a short list.
    for mgr in module-manager site-manager network-manager backup-manager \
               health-manager identity-manager environment-manager \
               storage-manager asset-manager ca-manager; do
        cat > "${BIN}/${mgr}" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == "--help" ]]; then exit ${mgr_rc}; fi
if [[ "\$1" == "module" && "\$2" == "list" ]]; then exit ${list_rc}; fi
exit 0
EOF
        chmod +x "${BIN}/${mgr}"
    done
    cat > "${BIN}/systemctl" <<EOF
#!/usr/bin/env bash
# \`show update-tappaas.service -p Environment --value\`: the unit's PATH, which
# holds the managers; \`--failed --no-legend --plain\`: FAILED_UNITS.
if [[ "\$1" == "show" ]]; then echo "LOCALE_ARCHIVE=/x PATH=${BIN}:${SYS_PATH} TZDIR=/y"; exit 0; fi
printf '%s\n' \${FAILED_UNITS:-}
EOF
    chmod +x "${BIN}/systemctl"
    # `timeout` must stay real, but the stubs must win over the system managers.
    # Faithful to the real runuser in the two ways that broke #713 on a live
    # site: the child starts from ROOT's system-only PATH (no ~tappaas/bin),
    # and argv is executed directly — no shell, so a builtin or a function
    # passed through it does not exist.
    cat > "${BIN}/runuser" <<EOF
#!/usr/bin/env bash
shift 2; [[ "\$1" == "--" ]] && shift
export PATH=${SYS_PATH}
exec "\$@"
EOF
    chmod +x "${BIN}/runuser"
}

run_check() {  # $1 = baseline file (or ""), sets RC/OUT
    local baseline="$1" args=()
    [[ -n "${baseline}" ]] && args=(--baseline "${baseline}")
    # Check 4 (#719) is driven by its own cases below; here there is no flake.
    # TAPPAAS_DEBUG: each passed check is a [Debug] ✓ line; the cases read them.
    OUT="$(PATH="${BIN}:${PATH}" TAPPAAS_DEBUG=1 TAPPAAS_USER="$(id -un)" SELFCHECK_FLAKE="${SELFCHECK_FLAKE_T:-/nonexistent}" \
           SELFCHECK_REGISTRY="${SELFCHECK_REGISTRY_T:-/nonexistent}" \
           SELFCHECK_BIN="${SELFCHECK_BIN_T:-${TMP}/nobin}" SELFCHECK_STORE="${SELFCHECK_STORE_T:-/nix/store}" \
           "${SELFCHECK}" "${args[@]}" 2>&1)"
    RC=$?
}

echo "── a healthy control plane passes ──"
make_stubs 0 0
: > "${TMP}/base"
FAILED_UNITS="" run_check "${TMP}/base"
[[ "${RC}" -eq 0 ]] && ok "exit 0 when everything answers" || bad "exit ${RC} on a healthy plane: ${OUT}"

echo "── the managers checked are the registry's (ADR-035 D5) ──"
# The registry names the seven stubbed managers and one a module contributed;
# the contributed one is not on PATH, so the check must name it.
jq -n '{version: 1, components: ([
    "module-manager","site-manager","network-manager","backup-manager",
    "health-manager","identity-manager","environment-manager"]
    | map({name: ., kind: "manager", module: "tappaas-cicd"}))
  + [{name: "foo-manager", kind: "manager", module: "foo"}, {name: "bar-controller", kind: "controller", module: "bar"}]}' > "${TMP}/registry.json"
SELFCHECK_REGISTRY_T="${TMP}/registry.json" FAILED_UNITS="" run_check "${TMP}/base"
[[ "${RC}" -ne 0 && "${OUT}" == *"foo-manager is not on"* ]] && ok "a manager the registry lists is checked — a module's included" \
    || bad "the registry's foo-manager was not checked (rc ${RC}): ${OUT}"
[[ "${OUT}" != *"bar-controller"* ]] && ok "…and only managers: a registered controller is not run with --help" || bad "a controller was checked as a manager"
[[ "${OUT}" != *"storage-manager"* ]] && ok "…instead of the built-in list (no storage-manager in this registry)" || bad "the built-in list was used beside the registry"
SELFCHECK_REGISTRY_T="${TMP}/missing.json" FAILED_UNITS="" run_check "${TMP}/base"
[[ "${OUT}" == *"no control-plane registry"* ]] && ok "no registry: says so, and checks the standard managers" || bad "a missing registry was not reported: ${OUT}"

echo "── what the generation implies is what is linked (#719) ──"
# A fake store and ~/bin: two components, each built and linked. `nix eval`
# is stubbed to answer the implied paths from IMPLIED_JSON.
# On the resolved path: links are resolved with readlink -f, and on macOS /var
# is itself a link (/private/var) — /nix/store has no such indirection.
_TR="$(cd "${TMP}" && pwd -P)"
ST="${_TR}/store"; HB="${_TR}/home/bin"; FL="${_TR}/flake"
mkdir -p "${ST}/aaa-mgr-1/bin" "${ST}/bbb-ctl-1/bin" "${ST}/old-mgr-0/bin" "${HB}" "${FL}"
: > "${FL}/flake.nix"; : > "${ST}/aaa-mgr-1/bin/mgr"; : > "${ST}/bbb-ctl-1/bin/ctl"; : > "${ST}/old-mgr-0/bin/mgr"
cat > "${BIN}/nix" <<'EOF'
#!/usr/bin/env bash
[[ -n "${IMPLIED_JSON:-}" ]] || { echo "error: opening Git repository: not owned by current user" >&2; exit 1; }
printf '%s\n' "${IMPLIED_JSON}"
EOF
chmod +x "${BIN}/nix"
GOOD="{\"mgr\":\"${ST}/aaa-mgr-1\",\"ctl\":\"${ST}/bbb-ctl-1\"}"
c4() {  # links as "name=target ..."; sets RC/OUT
    find "${HB:?}" -mindepth 1 -maxdepth 1 -delete
    local x
    for x in "$@"; do ln -s "${x#*=}" "${HB}/${x%%=*}"; done
    SELFCHECK_FLAKE_T="${FL}" SELFCHECK_BIN_T="${HB}" SELFCHECK_STORE_T="${ST}" run_check "${TMP}/base"
}
make_stubs 0 0
IMPLIED_JSON="${GOOD}" c4 "mgr=${ST}/aaa-mgr-1/bin/mgr" "ctl=${ST}/bbb-ctl-1/bin/ctl"
[[ "${RC}" -eq 0 && "${OUT}" == *"all 2 components are built as this generation implies"* ]] \
    && ok "built and linked as implied: passes" || bad "matching plane failed (exit ${RC}): ${OUT}"
IMPLIED_JSON="${GOOD}" c4 "mgr=${ST}/old-mgr-0/bin/mgr" "ctl=${ST}/bbb-ctl-1/bin/ctl"
[[ "${RC}" -ne 0 && "${OUT}" == *"mgr: links to old-mgr-0, which this generation does not build"* ]] \
    && ok "a link into an older build fails, naming it" || bad "stale link passed (exit ${RC}): ${OUT}"
# A module's own component (ADR-035 D2) is built by its install, not by the
# generation: its link is not stale when the registry names it, and is otherwise.
mkdir -p "${ST}/ccc-bar-1/bin"; : > "${ST}/ccc-bar-1/bin/bar-controller"
jq -n '{version: 1, components: ([
    "module-manager","site-manager","network-manager","backup-manager","health-manager",
    "identity-manager","environment-manager","storage-manager"] | map({name: ., kind: "manager", module: "tappaas-cicd"}))
  + [{name: "bar-controller", kind: "controller", module: "bar"}]}' > "${TMP}/registry-bar.json"
SELFCHECK_REGISTRY_T="${TMP}/registry-bar.json" IMPLIED_JSON="${GOOD}" c4 "mgr=${ST}/aaa-mgr-1/bin/mgr" "ctl=${ST}/bbb-ctl-1/bin/ctl" "bar-controller=${ST}/ccc-bar-1/bin/bar-controller"
[[ "${RC}" -eq 0 && "${OUT}" != *"bar-controller: links to"* ]] \
    && ok "a registered module component's link is its module's, not stale" || bad "a module's component link failed (exit ${RC}): ${OUT}"
IMPLIED_JSON="${GOOD}" c4 "mgr=${ST}/aaa-mgr-1/bin/mgr" "ctl=${ST}/bbb-ctl-1/bin/ctl" "bar-controller=${ST}/ccc-bar-1/bin/bar-controller"
[[ "${RC}" -ne 0 && "${OUT}" == *"bar-controller: links to ccc-bar-1"* ]] \
    && ok "…and the same link is stale when no registry names it" || bad "an unregistered store link passed (exit ${RC}): ${OUT}"
IMPLIED_JSON="{\"mgr\":\"${ST}/new-mgr-2\",\"ctl\":\"${ST}/bbb-ctl-1\"}" c4 "mgr=${ST}/aaa-mgr-1/bin/mgr" "ctl=${ST}/bbb-ctl-1/bin/ctl"
[[ "${RC}" -ne 0 && "${OUT}" == *"mgr: not built — this generation implies new-mgr-2"* ]] \
    && ok "an implied path prepare could not build fails" || bad "unbuilt component passed (exit ${RC}): ${OUT}"
IMPLIED_JSON="${GOOD}" c4 "mgr=${ST}/aaa-mgr-1/bin/mgr"
[[ "${RC}" -ne 0 && "${OUT}" == *"ctl: built (bbb-ctl-1) but nothing in"* ]] \
    && ok "a built component nothing links to fails" || bad "unlinked component passed (exit ${RC}): ${OUT}"
IMPLIED_JSON="" c4 "mgr=${ST}/aaa-mgr-1/bin/mgr" "ctl=${ST}/bbb-ctl-1/bin/ctl"
[[ "${RC}" -ne 0 && "${OUT}" == *"cannot be evaluated: error: opening Git repository: not owned by current user"* ]] \
    && ok "a flake that cannot evaluate its packages fails, and says nix's own reason" || bad "unevaluable flake (exit ${RC}): ${OUT}"
# 2026-10-04: as root in the unit, libgit2 refused the tappaas-owned checkout
# without the rebuild's HOME; a healthy generation was rolled back for it.
grep -q 'env HOME=/var/lib/tappaas-rebuild' "${SELFCHECK}" \
    && ok "as root, nix runs with the rebuild's HOME (root's safe.directory grant)" \
    || bad "check 4 runs nix as root without the rebuild's HOME"
IMPLIED_JSON="${GOOD}" c4 "mgr=${ST}/aaa-mgr-1/bin/mgr" "ctl=${ST}/bbb-ctl-1/bin/ctl" "gone.sh=${TMP}/nowhere.sh"
[[ "${RC}" -eq 0 && "${OUT}" == *"dangling link in ${HB}: gone.sh"* ]] \
    && ok "a dangling link is reported, and does not fail the check" || bad "dangling link handling (exit ${RC}): ${OUT}"
IMPLIED_JSON="${GOOD}" c4 "mgr=${ST}/aaa-mgr-1/bin/mgr" "ctl=${ST}/bbb-ctl-1/bin/ctl" "script.sh=${FL}/flake.nix"
[[ "${RC}" -eq 0 ]] && ok "a link into the checkout is not compared (it follows the pull)" || bad "checkout link failed the check: ${OUT}"
unlink "${BIN}/nix"

echo "── run as root: the managers are checked through runuser (#713) ──"
# The rebuild runs this as root. The first live run (hrossen, 2026-09-23)
# failed 8 of 9 checks on a healthy mothership — every manager "not on
# tappaas's PATH" — rolled the generation back and aborted the sweep, because
# the check passed a builtin and a function through runuser, into a child that
# had root's PATH. Driven here with a different TAPPAAS_USER, so as_tappaas
# takes the runuser branch the tests above never reached.
make_stubs 0 0
OUT="$(PATH="${BIN}:${PATH}" TAPPAAS_USER="not-$(id -un)" "${SELFCHECK}" --baseline "${TMP}/base" 2>&1)"; RC=$?
[[ "${RC}" -eq 0 ]] && ok "a healthy control plane passes when checked through runuser" \
                    || bad "healthy plane failed through runuser (exit ${RC}): ${OUT}"
make_stubs 1 0
OUT="$(PATH="${BIN}:${PATH}" TAPPAAS_USER="not-$(id -un)" "${SELFCHECK}" --baseline "${TMP}/base" 2>&1)"; RC=$?
[[ "${RC}" -ne 0 && "${OUT}" == *"will not run"* ]] \
    && ok "…and a dead manager still fails it there" \
    || bad "dead manager passed through runuser (exit ${RC})"
grep -qE 'as_tappaas (command|bounded)' "${SELFCHECK}" \
    && bad "a builtin or function is passed to as_tappaas (runuser cannot run it)" \
    || ok "only programs are passed to as_tappaas"

echo "── a manager that will not run fails the check ──"
# This is the shape a bad nixpkgs revision takes: the CLIs are built from the
# same revision as the system, so they stop starting.
make_stubs 1 0
FAILED_UNITS="" run_check "${TMP}/base"
[[ "${RC}" -ne 0 ]] && ok "non-zero when a manager will not run" || bad "passed with a dead manager"
[[ "${OUT}" == *"will not run"* ]] && ok "and says which one" || bad "no diagnosis in output"

echo "── a config cascade that stops resolving fails the check ──"
make_stubs 0 1
FAILED_UNITS="" run_check "${TMP}/base"
[[ "${RC}" -ne 0 ]] && ok "non-zero when the catalogue will not resolve" || bad "passed with an unresolvable catalogue"

echo "── newly failed units are caught; pre-existing ones are not ──"
make_stubs 0 0
printf 'already-broken.service\n' > "${TMP}/base2"
FAILED_UNITS="already-broken.service" run_check "${TMP}/base2"
[[ "${RC}" -eq 0 ]] && ok "a unit that was already failing is not a regression" \
                    || bad "pre-existing failure treated as new: ${OUT}"
FAILED_UNITS="already-broken.service
freshly-broken.service" run_check "${TMP}/base2"
[[ "${RC}" -ne 0 ]] && ok "a unit that failed during the switch is caught" || bad "missed a newly failed unit"
[[ "${OUT}" == *"freshly-broken.service"* ]] && ok "and names it" || bad "did not name the new failure"

echo "── the sweep's own unit never counts as a regression ──"
# tappaas-selfcheck runs INSIDE update-tappaas.service, whose last-run state is
# whatever the previous sweep left; counting it would fail every rebuild that
# follows a failed sweep.
: > "${TMP}/base3"
FAILED_UNITS="update-tappaas.service" run_check "${TMP}/base3"
[[ "${RC}" -eq 0 ]] && ok "update-tappaas.service is excluded" || bad "the sweep's own unit failed the check"

echo "── the rebuild captures the way back before switching ──"
_pre="$(sed -n '1,/nixos-rebuild switch --flake/p' "${REBUILD}")"
[[ "${_pre}" == *"GEN_BEFORE="* ]] \
    && ok "the previous generation is captured before the switch" \
    || bad "GEN_BEFORE is not captured before the rebuild — nothing to roll back to"
[[ "${_pre}" == *"--record"* ]] \
    && ok "the failed-unit baseline is recorded before the switch" \
    || bad "no baseline recorded before the switch"
grep -q 'switch-to-configuration" switch' "${REBUILD}" \
    && ok "the rebuild rolls back by switching the captured generation" \
    || bad "the rebuild has no rollback"
grep -q 'readlink -f /nix/var/nix/profiles/system' "${REBUILD}" \
    && ok "it rolls back to the generation it replaced, not a relative --rollback" \
    || bad "rollback target is not the captured generation"
# A rollback that fails must not look like a rollback that worked.
grep -q 'ROLLBACK FAILED' "${REBUILD}" \
    && ok "a failed rollback says so, with the manual command" \
    || bad "a failed rollback is silent"

echo "── a failed switch may already have switched (hrossen, 2026-09-23) ──"
# Proven on the mothership: a unit that fails during activation makes
# `nixos-rebuild switch` exit 4 — AFTER it has activated. The machine moved to
# the broken generation and the old code just aborted, leaving it there. The
# clean failure needs the same way back as the subtle one.
grep -q 'The rebuild failed after it had already switched' "${REBUILD}" \
    && ok "a failed rebuild rolls back when the profile shows it switched" \
    || bad "a failed rebuild leaves the machine on the generation it failed to build"
grep -q 'did not switch — it is still on' "${REBUILD}" \
    && ok "…and says so plainly when it did NOT switch" \
    || bad "no distinction between switched-then-failed and never-switched"

echo "── the profile must move with the running system ──"
# switch-to-configuration activates and updates the bootloader but does NOT
# move /nix/var/nix/profiles/system. Leave it naming the bad build and the NEXT
# rebuild captures that as its way back — one bad night poisons the one after.
grep -q 'nix-env --profile /nix/var/nix/profiles/system --set' "${REBUILD}" \
    && ok "rollback moves the system profile, not just the running system" \
    || bad "rollback leaves the profile pointing at the bad generation"
grep -q 'still names the bad generation' "${REBUILD}" \
    && ok "and warns, with the command, if the pointer could not be moved" \
    || bad "a half-done rollback is silent"
# One rollback, reached from both failure paths — not two that can drift.
_rb="$(grep -c 'roll_back_to "\${GEN_BEFORE}"' "${REBUILD}")"
[[ "${_rb}" -eq 2 ]] \
    && ok "both failure paths call the one rollback (${_rb} call sites)" \
    || bad "expected 2 calls to the shared rollback, found ${_rb}"

echo "── a rollback that cannot finish is killed, not waited on ──"
# hrossen 2026-09-23: rolling 26.05 back to 25.11, the OLD generation's
# switch-to-configuration spun at 100% CPU and never returned, holding
# /run/nixos/switch-to-configuration.lock. The operator saw a hang, not a
# verdict. This runs the REAL function against a switch tool that never exits.
if ! command -v timeout >/dev/null 2>&1; then
    echo "  skip: no timeout(1) here"
else
    sed -n '/^roll_back_to()/,/^}/p' "${REBUILD}" > "${TMP}/rb.sh"
    mkdir -p "${TMP}/gen/bin"
    printf '#!/usr/bin/env bash\nwhile :; do :; done\n' > "${TMP}/gen/bin/switch-to-configuration"
    chmod +x "${TMP}/gen/bin/switch-to-configuration"
    cat > "${TMP}/rbtest.sh" <<'HARNESS'
error() { echo "$*"; }
warn()  { echo "$*"; }
REBUILD_LOG=/dev/null
ROLLBACK_TIMEOUT=3
. "${1}"
roll_back_to "${2}" "a deliberately unfinishable rollback"
echo "returned rc=$?"
HARNESS
    _t0=$(date +%s)
    # An outer bound, so a rollback that lost its own bound makes this suite
    # FAIL rather than hang the run it is part of.
    _out="$(timeout 30 bash "${TMP}/rbtest.sh" "${TMP}/rb.sh" "${TMP}/gen" 2>&1)"
    _el=$(( $(date +%s) - _t0 ))
    [[ "${_el}" -lt 30 ]] && ok "the rollback returns instead of spinning (${_el}s)" \
        || bad "the rollback ran ${_el}s — it is not bounded"
    [[ "${_out}" == *"ROLLBACK TIMED OUT"* ]] && ok "…and says it timed out" \
        || bad "a killed rollback does not say so: ${_out}"
    [[ "${_out}" == *"returned rc=1"* ]] && ok "…and reports failure to the caller" \
        || bad "a killed rollback reported success"
    [[ "${_out}" == *"boot the previous generation"* ]] \
        && ok "…and tells the operator the one thing that still works" \
        || bad "no manual recovery given for a timed-out rollback"
    # The profile must NOT be moved when the rollback did not complete: that
    # would name a generation the machine is not running.
    [[ "${_out}" != *"--set"* ]] && ok "a timed-out rollback does not move the profile" \
        || bad "the profile was moved after a rollback that never finished"
fi

echo "── rc 4 with a healthy control plane is not a reason to roll back ──"
# `switch-to-configuration` exit 4 means SOME UNIT FAILED, not that the switch
# did not happen. On a release move dbus-broker cannot be reloaded in place, so
# the switch applies correctly and rc 4 is reported over it. Undoing a
# generation that passes its own check is the more dangerous of the two moves —
# and on hrossen the rollback then live-locked attempting exactly that.
_fail_block="$(sed -n '/if (( rc != 0 ))/,/^fi$/p' "${REBUILD}")"
[[ "${_fail_block}" == *'"${SELFCHECK}" --baseline'* ]] \
    && ok "a failed rebuild consults the self-check before rolling back" \
    || bad "a failed rebuild rolls back without asking whether the new plane works"
[[ "${_fail_block}" == *"NOT rolling back"* ]] \
    && ok "…and says plainly when it keeps the generation" \
    || bad "keeping a verified generation is silent"
[[ "${_fail_block}" == *"The sweep still stops"* ]] \
    && ok "…while still refusing to sweep from a rebuild that reported failure" \
    || bad "a rebuild that reported failure could still drive a sweep"

echo "── a release move is staged for a boot, never switched in place (#725) ──"
# Both decisions run for real: release_of parses what it is given, and
# reboot_authorized reads a real site.json.
# release_of is a ONE-LINER, so a /start/,/^}/ range would run past it to the
# next function's closing brace and duplicate everything between. Take it by
# its own line, and only the multi-line function by a range.
{ grep '^release_of()' "${REBUILD}"
  sed -n '/^reboot_authorized()/,/^}/p' "${REBUILD}"; } > "${TMP}/rel.sh"
mkdir -p "${TMP}/g2511" "${TMP}/g2605"
echo "25.11.20260522.b77b3de" > "${TMP}/g2511/nixos-version"
echo "26.05.20260922.1bc55b9" > "${TMP}/g2605/nixos-version"

_rel() { bash -c '. "$1"; release_of "$2"' _ "${TMP}/rel.sh" "$1" 2>/dev/null; }
[[ "$(_rel "${TMP}/g2511")" == "25.11" ]] && ok "the release is read off a generation" \
    || bad "release_of returned '$(_rel "${TMP}/g2511")'"
[[ -z "$(_rel "${TMP}/nowhere")" ]] && ok "an unreadable generation gives no release" \
    || bad "release_of invented a release for a missing path"
# Equal releases must NOT take the boot path, or every ordinary patch refresh
# would start rebooting the control plane.
[[ "$(_rel "${TMP}/g2511")" == "$(_rel "${TMP}/g2511")" ]] \
    && ok "a patch refresh within one release compares equal" || bad "same release compared unequal"
[[ "$(_rel "${TMP}/g2511")" != "$(_rel "${TMP}/g2605")" ]] \
    && ok "…and a release move does not" || bad "25.11 and 26.05 compared equal"

_auth() { bash -c '. "$1"; SITE_JSON="$2"; reboot_authorized' _ "${TMP}/rel.sh" "$1"; }
printf '%s\n' '{"automaticReboot":false}' > "${TMP}/site-no.json"
printf '%s\n' '{"automaticReboot":true}'  > "${TMP}/site-yes.json"
printf '%s\n' '{}'                        > "${TMP}/site-silent.json"
_auth "${TMP}/site-no.json"     && bad "automaticReboot=false still authorized a reboot" \
                                || ok "automaticReboot=false refuses the reboot"
_auth "${TMP}/site-yes.json"    && ok "automaticReboot=true authorizes it" \
                                || bad "automaticReboot=true was refused"
_auth "${TMP}/site-silent.json" && ok "…and an unset value keeps the documented default (enabled)" \
                                || bad "a missing automaticReboot was read as false"

echo "── and the wiring around those two decisions ──"
_rm="$(sed -n '/a release move is a REBOOT/,/^# the tail of the log/p' "${REBUILD}")"
[[ "${_rm}" == *"nixos-rebuild boot"* ]] && ok "a release move is staged with boot, not switch" \
    || bad "a release move still switches in place"
[[ "${_rm}" != *"nixos-rebuild switch"* ]] && ok "…and the switch path is not reached on that branch" \
    || bad "the release-move branch also switches"
[[ "${_rm}" == *"systemctl reboot"* ]] && ok "an authorized release move reboots into it" \
    || bad "nothing takes the staged generation"
[[ "${_rm}" == *"staged but NOT taken"* ]] && ok "…and an unauthorized one says what is pending" \
    || bad "a refused reboot is silent about the staged generation"
[[ "${_rm}" == *"boundary --resume"* ]] && ok "…and how to resume the boundary after the reboot" \
    || bad "no route back into the interrupted boundary"
[[ "${_rm}" == *".boundary != null"*"release-train.json"* ]] \
    && ok "…said only when a boundary is running (the sweep resumes itself, #744)" \
    || bad "the boundary hint is not tied to a running boundary"
# Staging activates nothing, so self-checking the OLD system would be a lie.
[[ "${_rm}" == *"nothing to self-check yet"* ]] \
    && ok "staging does not pretend to verify a generation that is not running" \
    || bad "the staged path claims a verification it cannot have done"

echo "── summary: ${PASS} pass, ${FAIL} fail ──"
[[ "${FAIL}" -eq 0 ]]
