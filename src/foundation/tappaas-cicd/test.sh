#!/usr/bin/env bash
#
# TAPPaaS CI/CD Module Test
#
# Validates the tappaas-cicd foundation module: scripts, binaries,
# configuration, SSH connectivity to cluster nodes, and Python tools.
#
# Called by test-module.sh as the module's own test.sh, or run standalone.
#
# Standard mode: quick sanity checks (~seconds)
# Deep mode:     additionally runs VM creation test suite (~minutes)
#
# Usage: ./test.sh <module-name>
#
# Environment:
#   TAPPAAS_TEST_DEEP=1  Run deep tests (VM creation suite) — or pass --deep
#   TAPPAAS_TEST_RUNTIME_ONLY=1
#                        Skip the source-tree checks (Tests 7-10b) and test only
#                        the live system — or pass --runtime-only. Set by the
#                        pre-update gate so a source-tree defect cannot abort a
#                        healthy module's update (#595).
#   TAPPAAS_DEBUG=1      Show debug output
#

set -euo pipefail

# shellcheck source=lib/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DEEP="${TAPPAAS_TEST_DEEP:-0}"

# Honour --deep as well as the environment variable. Every "use --deep to run"
# skip below said so already, but only the variable was read, so `test.sh --deep`
# ran the FAST suite while reporting six deep tests as skipped — a run that looks
# deep and is not. Exported, so the dispatched component suites inherit it (the
# same contract test-module.sh --deep and network/test.sh already use).
# --runtime-only (TAPPAAS_TEST_RUNTIME_ONLY=1, set by test-module.sh when this
# file is used as update-module.sh's pre-update GATE): run only checks that say
# something about the LIVE system, and skip the source-tree region below. See
# the block comment at Test 7 for why.
RUNTIME_ONLY="${TAPPAAS_TEST_RUNTIME_ONLY:-0}"

for _arg in "$@"; do
    case "${_arg}" in
        --deep)         DEEP=1 ;;
        --runtime-only) RUNTIME_ONLY=1 ;;
        --help|-h)      echo "Usage: $0 [--deep] [--runtime-only]"; exit 0 ;;
        *)              ;;
    esac
done
[[ "${DEEP}" == "1" ]] && export TAPPAAS_TEST_DEEP=1
# --deep runs everything: the deep sweep is a human-supervised regression run,
# not a gate on a mutation, so the source-tree checks belong in it.
[[ "${DEEP}" == "1" ]] && RUNTIME_ONLY=0
PASS=0
FAIL=0
SKIP=0

pass() { info "  ${GN}✓${CL} $1"; PASS=$((PASS + 1)); }
fail() { error "  ✗ $1"; FAIL=$((FAIL + 1)); }
skip() { info "  ${YW}⊘${CL} $1 (skipped)"; SKIP=$((SKIP + 1)); }

# Steps (test_step, common-install-routines.sh): where a long run is, and how
# long each part took. Nine with --deep, five without; the --runtime-only gate
# has no tabletop step.
TEST_STEPS=$(( DEEP == 1 ? 9 : 5 ))
if [[ "${RUNTIME_ONLY}" == "1" ]]; then TEST_STEPS=$(( TEST_STEPS - 1 )); fi
test_step "basics: pin, scripts, tools, config, git, SSH, scheduler"

# ── Test 0: how old is the nixpkgs this site would rebuild from? ─────
#
# ONE lock decides the estate (ADR-028 D1): templates/flake.lock is what
# update-os.sh forces onto every NixOS guest, and the mothership's flake now
# FOLLOWS it rather than carrying a pin of its own. Both facts are checked here
# — the age, because a lock only ever gets older, and the follows, because a
# second pin re-added by hand is exactly the divergence D1 removes.
#
# The age PASSES either way: a stale pin is a release decision, not a broken
# system, and failing here would abort the update of a healthy mothership over
# it. It is reported so that "nobody noticed" stops being the reason it is four
# months old. 45 days, not 90: the cadence is a fortnight (D2), and a tripwire
# looser than the policy it guards can never catch a missed cycle.
_pin_lock="${SCRIPT_DIR}/../templates/flake.lock"
_cicd_lock="${SCRIPT_DIR}/flake.lock"
if [[ -r "${_pin_lock}" ]] && command -v jq >/dev/null 2>&1; then
    _pin_epoch="$(jq -r '.nodes.nixpkgs.locked.lastModified // empty' "${_pin_lock}" 2>/dev/null)"
    _pin_rev="$(jq -r '.nodes.nixpkgs.locked.rev // empty' "${_pin_lock}" 2>/dev/null)"
    if [[ -n "${_pin_epoch}" ]]; then
        _pin_age=$(( ( $(date -u +%s) - _pin_epoch ) / 86400 ))
        if [[ "${_pin_age}" -gt "${TAPPAAS_PIN_MAX_AGE_DAYS:-45}" ]]; then
            info "  ${YW}⚠${CL} the estate's nixpkgs pin ${_pin_rev:0:12} is ${_pin_age} days old — every NixOS guest and the mothership build from it"
            info "      refresh it deliberately: nix flake update --flake ${SCRIPT_DIR}/../templates, then rebuild and deep-test a site"
        fi
        pass "estate nixpkgs pin recorded: ${_pin_rev:0:12} (${_pin_age}d old)"
    fi
    # D1: the mothership must FOLLOW that pin, never hold its own.
    if [[ -r "${_cicd_lock}" ]]; then
        _follows="$(jq -r '(.nodes.root.inputs.nixpkgs | if type == "array" then join("/") else . end) // ""' "${_cicd_lock}" 2>/dev/null)"
        if [[ "${_follows}" == "templates/nixpkgs" ]]; then
            pass "the mothership follows the estate pin (one lock, ADR-028 D1)"
        else
            fail "tappaas-cicd/flake.lock pins nixpkgs itself ('${_follows}') — two locks can diverge (ADR-028 D1)"
        fi
        unset _follows
    fi
    unset _pin_epoch _pin_rev _pin_age
fi
unset _pin_lock _cicd_lock

# ── Test 1: Required scripts in ~/bin ────────────────────────────────

info "${BOLD}Test 1: Required scripts installed${CL}"

required_scripts=(
    common-install-routines.sh
    copy-update-json.sh
    install-module.sh
    update-module.sh
    delete-module.sh
    test-module.sh
    migrate-vm.sh
    migrate-node.sh
    snapshot-vm.sh
    update-os.sh
    resize-disk.sh
    check-disk-threshold.sh
    setup-caddy.sh
    repository.sh
    create-configuration.sh
)

missing=0
for script in "${required_scripts[@]}"; do
    if [[ ! -f "/home/tappaas/bin/${script}" ]]; then
        fail "Missing: ~/bin/${script}"
        missing=$((missing + 1))
    fi
done
if [[ "${missing}" -eq 0 ]]; then
    pass "All ${#required_scripts[@]} required scripts present in ~/bin"
fi

# ── Test 2: Python CLI tools ────────────────────────────────────────

info "${BOLD}Test 2: Python CLI tools available${CL}"

python_tools=(
    caddy-manager
    opnsense-firewall
#    update-tappaas
)

for tool in "${python_tools[@]}"; do
    if command -v "${tool}" &>/dev/null; then
        pass "${tool} found in PATH"
    else
        fail "${tool} not found in PATH"
    fi
done

info "  Commands a module hook may use here (mothership-tools.sh):"
. "${SCRIPT_DIR}/mothership-tools.sh"
missing=""
for tool in "${MOTHERSHIP_TOOLS[@]}"; do command -v "${tool}" &>/dev/null || missing+=" ${tool}"; done
[[ -z "${missing}" ]] && pass "every command a module hook may use is here" \
    || fail "commands a module hook may use are missing:${missing}"

# ── Test 3: Configuration files ─────────────────────────────────────

info "${BOLD}Test 3: Configuration files${CL}"

# ADR-007: site.json is the source of truth (configuration.json retired).
if [[ -x /home/tappaas/bin/validate-site.sh ]]; then
    if /home/tappaas/bin/validate-site.sh --quiet 2>/dev/null; then
        pass "site.json passes all validation checks"
    else
        fail "site.json validation failed (run: validate-site.sh)"
    fi
elif [[ -f /home/tappaas/config/site.json ]]; then
    if jq empty /home/tappaas/config/site.json 2>/dev/null; then
        pass "site.json exists and is valid JSON"
    else
        fail "site.json exists but is not valid JSON"
    fi
else
    fail "site.json not found"
fi

if [[ -f /home/tappaas/TAPPaaS/src/foundation/schemas/module-fields.json ]]; then
    if jq -e '.fieldOrder' /home/tappaas/TAPPaaS/src/foundation/schemas/module-fields.json &>/dev/null; then
        pass "module-fields.json has fieldOrder"
    else
        fail "module-fields.json missing fieldOrder"
    fi
else
    fail "module-fields.json not found"
fi

# Verify at least one module config exists (exclude the foundation/system files)
config_count=$(find /home/tappaas/config -maxdepth 1 -name '*.json' \
    -not -name 'configuration.json' -not -name 'site.json' \
    -not -name 'zones.json' -not -name 'zones.json.orig' -not -name 'zones.rename.json' \
    -not -name 'cert-refids.json' | wc -l)
if [[ "${config_count}" -gt 0 ]]; then
    pass "${config_count} module config(s) in ~/config"
else
    fail "No module configs found in ~/config"
fi

# ── Test 4: Git repository ──────────────────────────────────────────

info "${BOLD}Test 4: Git repository${CL}"

if [[ -d /home/tappaas/TAPPaaS/.git ]]; then
    pass "TAPPaaS repository present"
else
    fail "TAPPaaS repository not found at /home/tappaas/TAPPaaS"
fi

if git -C /home/tappaas/TAPPaaS rev-parse --abbrev-ref HEAD &>/dev/null; then
    branch=$(git -C /home/tappaas/TAPPaaS rev-parse --abbrev-ref HEAD)
    pass "On branch: ${branch}"
else
    fail "Cannot determine git branch"
fi

# ── Test 5: SSH connectivity to Proxmox nodes ───────────────────────

info "${BOLD}Test 5: SSH connectivity to Proxmox nodes${CL}"

readonly SSH_OPTS="-o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o BatchMode=yes"

nodes_reachable=0
for node in $(get_all_node_hostnames); do
    fqdn="${node}.mgmt.internal"
    # shellcheck disable=SC2086
    if ssh ${SSH_OPTS} "root@${fqdn}" "true" &>/dev/null; then
        pass "SSH to ${node}"
        nodes_reachable=$((nodes_reachable + 1))
    else
        skip "${node} not reachable"
    fi
done

if [[ "${nodes_reachable}" -eq 0 ]]; then
    fail "No Proxmox nodes reachable via SSH"
fi

# ── Test 5b: sshd is key-only ───────────────────────────────────────
# The mothership's sshd can be WAN-exposed, so password AND keyboard-interactive
# (PAM) must both be off. Reads the generated config (world-readable; no sudo).
# In the pre-update gate (--runtime-only) drift is reported, not failed: the
# update's rebuild is what converges it, so failing here would block the fix.

info "${BOLD}Test 5b: sshd key-only authentication${CL}"

sshd_cfg=/etc/ssh/sshd_config
for _opt in PasswordAuthentication KbdInteractiveAuthentication PermitRootLogin; do
    _val=$(awk -v k="${_opt}" 'tolower($1) == tolower(k) { print $2; exit }' "${sshd_cfg}" 2>/dev/null || true)
    if [[ "${_val}" == "no" ]]; then
        pass "sshd ${_opt} no"
    elif [[ "${RUNTIME_ONLY}" == "1" ]]; then
        skip "sshd ${_opt} is '${_val:-unset}', not 'no' — this update's rebuild should converge it"
    else
        fail "sshd ${_opt} is '${_val:-unset}', expected 'no' (tappaas-cicd.nix services.openssh.settings)"
    fi
done
# A satellite's sshPort relays every login from its tunnel end: exempt from penalties.
_val=$(awk 'tolower($1) == "persourcepenaltyexemptlist" { print $2; exit }' "${sshd_cfg}" 2>/dev/null || true)
if [[ ",${_val}," == *",10.255.0.0/32,"* ]]; then
    pass "sshd PerSourcePenaltyExemptList ${_val} (a satellite's tunnel end)"
elif [[ "${RUNTIME_ONLY}" == "1" ]]; then
    skip "sshd PerSourcePenaltyExemptList is '${_val:-unset}' — this update's rebuild should converge it"
else
    fail "sshd PerSourcePenaltyExemptList is '${_val:-unset}', expected 10.255.0.0/32 (tappaas-cicd.nix services.openssh.settings)"
fi

# ── Test 6: Cron job ────────────────────────────────────────────────

info "${BOLD}Test 6: Update scheduler (systemd timer)${CL}"

# cron was retired in issue #150. Since ADR-017 D2 the timer is rendered from
# site.json .updateSchedule into /run by update-tappaas-schedule.service; check
# that it runs the schedule site.json asks for, and that no stale crontab entry
# survives to re-create a dual scheduler.
# shellcheck source=lib/update-schedule.sh
. "${SCRIPT_DIR}/lib/update-schedule.sh"
_want_cal="$(update_schedule_oncalendar "$(jq -c '.updateSchedule // null' /home/tappaas/config/site.json 2>/dev/null || echo null)" 2>/dev/null)" || _want_cal="?"
_have_cal="$(systemctl cat update-tappaas.timer 2>/dev/null | sed -n 's/^OnCalendar=//p' | head -1)"
if [[ "${_have_cal}" == "hourly" ]]; then
    skip "update-tappaas.timer is still the hourly nix timer — rendered after the first self-rebuild (ADR-017 Bootstrap)"
elif [[ -z "${_want_cal}" ]]; then
    if systemctl is-active --quiet update-tappaas.timer; then
        fail "updateSchedule is 'none' but update-tappaas.timer is active (re-run: systemctl start update-tappaas-schedule.service)"
    else
        pass "updateSchedule is 'none' — no update timer"
    fi
elif ! systemctl is-active --quiet update-tappaas.timer; then
    fail "update-tappaas.timer not active (systemctl status update-tappaas-schedule.service)"
elif [[ "${_have_cal}" == "${_want_cal}" ]]; then
    pass "update-tappaas.timer is active with OnCalendar=${_have_cal} (from site.json)"
else
    fail "update-tappaas.timer runs '${_have_cal}', site.json asks for '${_want_cal}' (systemctl start update-tappaas-schedule.service)"
fi

if crontab -l 2>/dev/null | grep -c "update-tappaas" >/dev/null; then
    fail "stale update-tappaas crontab entry present (cron retired in #150; remove it)"
else
    pass "no legacy update-tappaas cron entry"
fi

# Store garbage (#813): nix collects when free space drops under min-free, and
# nix-gc runs daily keeping a week — the 63G store filled between weekly GCs.
_minfree="$(sed -n 's/^min-free *= *//p' /etc/nix/nix.conf 2>/dev/null | head -1)"
if [[ "${_minfree:-0}" =~ ^[0-9]+$ ]] && (( ${_minfree:-0} > 0 )); then
    pass "nix min-free is $(( _minfree / 1024 / 1024 / 1024 )) GiB (GC on low space)"
else
    fail "nix min-free is '${_minfree:-unset}' — the store can fill the disk between GCs (#813)"
fi
_gccal="$(systemctl cat nix-gc.timer 2>/dev/null | sed -n 's/^OnCalendar=//p' | head -1)"
# NixOS puts the options in the unit's start script, not in the unit itself.
_gcexec="$(systemctl show -P ExecStart nix-gc.service 2>/dev/null | sed -n 's/.*path=\([^ ;]*\).*/\1/p')"
if [[ "${_gccal}" == "daily" ]] && grep -qs -- '--delete-older-than 7d' "${_gcexec:-/nonexistent}"; then
    pass "nix-gc runs daily, keeping 7 days of generations"
else
    fail "nix-gc runs '${_gccal:-?}' (want daily, --delete-older-than 7d; #813)"
fi

# ── Source-tree checks (Tests 7-10b) ────────────────────────────────────────
# Everything from here to Test 11 is an OFFLINE check of the repository: unit
# suites over temp fixtures, stubbed libraries, the scripts/test tabletop sweep,
# and grep guards over tracked files. Not one of them contacts the running
# system, so not one of them answers "is this module healthy enough to update".
#
# That distinction is the whole point. update-module.sh Step 2 runs this file as
# a GATE on a mutation and passes --runtime-only; a source-tree defect there
# aborts the update of a healthy module. A stale generated README did exactly
# that on three consecutive nightly sweeps (2026-09-07..09): the mothership
# stopped updating itself, and the shared manager binaries the whole fleet
# reconciles through went unrebuilt (#595).
#
# So they are skipped for that one caller and run for every other — operator,
# deep sweep, CI. The body below is intentionally left unindented so this guard
# reads as a gate over existing tests rather than a rewrite of them.
if [[ "${RUNTIME_ONLY}" == "1" ]]; then
    test_step "source-tree checks — skipped (the update gate)"
    skip "Tests 7-10b: source-tree unit + tabletop suites (--runtime-only gate, #595)"
else
test_step "source-tree unit tests (Tests 7-9f)"
# ── Test 7: Repository management ───────────────────────────────────

info "${BOLD}Test 7: Repository management${CL}"

cd "${SCRIPT_DIR}"
if [[ -x test-repository/test.sh ]]; then
    if test-repository/test.sh --skip-network &>/dev/null; then
        pass "Repository management tests passed"
    else
        fail "Repository management tests failed"
    fi
else
    skip "test-repository/test.sh not found"
fi

# ── Test 8: module_exists / install guard (Issue #187) ──────────────

info "${BOLD}Test 8: module_exists installed-detection logic${CL}"

# Unit-test module_exists in isolation: a temp CONFIG_DIR holds fixture
# configs and vm_exists_on_cluster is stubbed, so no cluster is contacted.
me_tmp=$(mktemp -d)
trap 'rm -rf "${me_tmp}"' EXIT

# Fixtures
printf '{"dependsOn":["cluster:vm","backup:vm"],"vmid":140}\n' > "${me_tmp}/vmmod.json"
printf '{"dependsOn":["network:proxy"]}\n'                    > "${me_tmp}/svcmod.json"
printf '{"dependsOn":["cluster:vm"]}\n'                        > "${me_tmp}/novmid.json"

# Helper: run module_exists in a subshell with overridden CONFIG_DIR and a
# stubbed vm_exists_on_cluster ($2 = "found" | "gone"). Echoes the exit code.
me_run() {
    local module="$1" vm_state="$2"
    (
        CONFIG_DIR="${me_tmp}"
        if [[ "${vm_state}" == "found" ]]; then
            vm_exists_on_cluster() { echo "tappaas1"; return 0; }
        else
            vm_exists_on_cluster() { return 1; }
        fi
        module_exists "${module}" >/dev/null 2>&1
    )
}

# (a) No config in CONFIG_DIR => not installed (rc 1)
if ! me_run "ghost" found; then pass "absent config -> not installed"; else fail "absent config should be not installed"; fi

# (b) VM module + VM present on cluster => installed (rc 0)
if me_run "vmmod" found; then pass "vm module + live VM -> installed"; else fail "vm module + live VM should be installed"; fi

# (c) VM module + VM gone => not installed / stale (rc 1)
if ! me_run "vmmod" gone; then pass "vm module + missing VM -> not installed (stale)"; else fail "vm module + missing VM should be not installed"; fi

# (d) Non-VM module + config present => installed (rc 0), never probes cluster
if me_run "svcmod" gone; then pass "non-VM module + config -> installed"; else fail "non-VM module + config should be installed"; fi

# (e) cluster:vm declared but no vmid => trust config, installed (rc 0)
if me_run "novmid" gone; then pass "cluster:vm without vmid -> installed (trust config)"; else fail "cluster:vm without vmid should be installed"; fi

rm -rf "${me_tmp}"
trap - EXIT

# #453: `add` installs; it never re-writes a deployed config. --force is gone,
# and the refusal names the paths that do exist.
_IM="${SCRIPT_DIR}/manager/module-manager/install-module.sh"
if "${_IM}" --help 2>&1 | grep -c -- '--reinstall' >/dev/null; then
    pass "install-module.sh --help documents --reinstall"
else
    fail "install-module.sh --help missing --reinstall"
fi
if "${_IM}" --help 2>&1 | grep -cE '^[[:space:]]+--force\b' >/dev/null; then
    fail "install-module.sh still advertises --force (#453)"
else
    pass "install-module.sh no longer advertises --force (#453)"
fi
_if_out="$("${_IM}" nosuchmodule --force 2>&1 || true)"
if grep -q 'no --force' <<<"${_if_out}" && grep -q 'module update' <<<"${_if_out}"; then
    pass "install-module.sh --force is refused and names 'module update' (#453)"
else
    fail "install-module.sh --force not refused with the ADR-020 v0.10 message: ${_if_out}"
fi

# ── Test 9: snapshot_retention config reader (Issue #353) ───────────

info "${BOLD}Test 9: snapshot_retention reader & cleanup wiring${CL}"

# Unit-test snapshot_retention against a temp site.json (ADR-007: site.json is the
# source; configuration.json retired): configured value is honoured; unset /
# non-integer / zero / missing-file fall back to 5.
sr_tmp=$(mktemp -d)
trap 'rm -rf "${sr_tmp}"' EXIT
sr_run() {
    ( CONFIG_DIR="${sr_tmp}"; snapshot_retention )
}

printf '{"snapshotRetention":3}\n' > "${sr_tmp}/site.json"
[[ "$(sr_run)" == "3" ]] && pass "configured retention honoured (3)" || fail "configured retention should be 3"

printf '{}\n' > "${sr_tmp}/site.json"
[[ "$(sr_run)" == "5" ]] && pass "unset retention -> default 5" || fail "unset retention should default to 5"

printf '{"snapshotRetention":"abc"}\n' > "${sr_tmp}/site.json"
[[ "$(sr_run)" == "5" ]] && pass "non-integer retention -> default 5" || fail "non-integer retention should default to 5"

printf '{"snapshotRetention":0}\n' > "${sr_tmp}/site.json"
[[ "$(sr_run)" == "5" ]] && pass "zero retention -> default 5" || fail "zero retention should default to 5"

rm -f "${sr_tmp}/site.json"
[[ "$(sr_run)" == "5" ]] && pass "missing config file -> default 5" || fail "missing config file should default to 5"

rm -rf "${sr_tmp}"
trap - EXIT

# ── Test 9b: site.json + environments reader cutover (ADR-007 S3b) ──────────
# Unit-tests the central config readers against TEMP fixtures: NEW sources
# (site.json / environments / cert-refids.json) win when present; fall back to
# configuration.json when absent. Never touches the live config or the cluster.
info "${BOLD}Test 9b: site.json/environments reader cutover${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-config-readers.sh" ]]; then
    if "${SCRIPT_DIR}/lib/test-config-readers.sh" >/dev/null 2>&1; then
        pass "config readers: site.json/environments/cert-refids + configuration.json fallback"
    else
        fail "config-readers cutover test failed (run lib/test-config-readers.sh)"
    fi
else
    skip "lib/test-config-readers.sh not found"
fi

# Test 9c: repo-sync reconciler (forge/branch switch) — the fix for a site.json
# repository url/branch change silently pulling the OLD forge. Temp bare repos only.
info "${BOLD}Test 9c: repo-sync reconcile (forge + branch switch)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-repo-sync.sh" ]]; then
    if "${SCRIPT_DIR}/lib/test-repo-sync.sh" >/dev/null 2>&1; then
        pass "repo-sync: re-points origin + checks out branch at new forge tip"
    else
        fail "repo-sync test failed (run lib/test-repo-sync.sh)"
    fi
else
    skip "lib/test-repo-sync.sh not found"
fi

# Test 9c1: journal client renderers (#770, #903) — the NixOS fragment and the
# Debian/container client carry one pipeline. Offline.
info "${BOLD}Test 9c1: log shipping — one pipeline for NixOS, Debian and containers${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-log-shipping.sh" ]]; then
    if ls_out="$("${SCRIPT_DIR}/lib/test-log-shipping.sh" 2>&1)"; then
        pass "log-shipping: $(tail -1 <<< "${ls_out}")"
    else
        fail "log-shipping test failed"
        sed 's/^/    /' <<< "${ls_out}"
    fi
else
    skip "lib/test-log-shipping.sh not found"
fi

# Test 9c1m: metrics shipping (ADR-046 P1) — the level, the identity module the
# logging VM stamps series with, the Proxmox metric server's state. Offline.
info "${BOLD}Test 9c1m: metrics shipping — level, identity, metric server state${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-metrics-shipping.sh" ]]; then
    if ms_out="$("${SCRIPT_DIR}/lib/test-metrics-shipping.sh" 2>&1)"; then
        pass "metrics-shipping: $(tail -1 <<< "${ms_out}")"
    else
        fail "metrics-shipping test failed"
        sed 's/^/    /' <<< "${ms_out}"
    fi
else
    skip "lib/test-metrics-shipping.sh not found"
fi

# Security monitoring (ADR-050): the switch by size and the security log retention. Offline.
info "${BOLD}Test 9c1s: security monitoring — switch, retention, Loki runtime config${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-security-monitoring.sh" ]]; then
    if sm_out="$("${SCRIPT_DIR}/lib/test-security-monitoring.sh" 2>&1)"; then
        pass "security-monitoring: $(tail -1 <<< "${sm_out}")"
    else
        fail "security-monitoring test failed"
        sed 's/^/    /' <<< "${sm_out}"
    fi
else
    skip "lib/test-security-monitoring.sh not found"
fi

# Test 9c1s: the service level (ADR-046 P3) — Caddy and probes for the routes at
# service, a module's declared exporters, route identity, dashboards. Offline.
info "${BOLD}Test 9c1s: service metrics — routes, exporters, identity, dashboards${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-service-metrics.sh" ]]; then
    if sm_out="$("${SCRIPT_DIR}/lib/test-service-metrics.sh" 2>&1)"; then
        pass "service-metrics: $(tail -1 <<< "${sm_out}")"
    else
        fail "service-metrics test failed"
        sed 's/^/    /' <<< "${sm_out}"
    fi
else
    skip "lib/test-service-metrics.sh not found"
fi

# Test 9c2: signed releases (ADR-033) — a staging/production checkout moves only to
# a release tag signed by a key the last verified release lists. Temp repos and
# throwaway keys only.
info "${BOLD}Test 9c2: release verification (ADR-033)${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-verify-repo.sh" ]]; then
    if "${SCRIPT_DIR}/lib/test-verify-repo.sh" >/dev/null 2>&1; then
        pass "verify-repo: signed tags, signer rule, tree hash, rollback, the reconcile gate"
    else
        fail "verify-repo test failed (run lib/test-verify-repo.sh)"
    fi
else
    skip "lib/test-verify-repo.sh not found"
fi

# Test 9d: HA-aware stop/start (#434) — a stop against a slow CRM must be waited
# out and confirmed, and a transition that never happens must fail rather than
# report success. Stubbed cluster only; no ssh, no node, no VM.
info "${BOLD}Test 9d: HA-aware VM stop/start${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-ha-vm-lib.sh" ]]; then
    if "${SCRIPT_DIR}/lib/test-ha-vm-lib.sh" >/dev/null 2>&1; then
        pass "ha-vm-lib: CRM stop/start confirmed, timeouts fail loudly"
    else
        fail "ha-vm-lib test failed (run lib/test-ha-vm-lib.sh)"
    fi
else
    skip "lib/test-ha-vm-lib.sh not found"
fi

# Test 9dd: the ADR-020 drift-record runner — what it batches, what it
# dispatches, in what order, and what verdict it returns. Stubbed provider
# callbacks and stub hooks only; no cluster.
info "${BOLD}Test 9dd: converge-lib drift-record runner${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-converge-lib.sh" ]]; then
    if "${SCRIPT_DIR}/lib/test-converge-lib.sh" >/dev/null 2>&1; then
        pass "converge-lib: one batched set, migrate last, side effects once, deferral is not failure"
    else
        fail "converge-lib test failed (run lib/test-converge-lib.sh)"
    fi
else
    skip "lib/test-converge-lib.sh not found"
fi

# Test 9e: per-name Unbound records — pruning one never deletes a '*' row, and a
# leftover '*' is replaced with per-name records before a name's own record is
# written. Stubbed unbound-manager only.
info "${BOLD}Test 9e: Unbound per-name records${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-unbound-prune.sh" ]]; then
    if "${SCRIPT_DIR}/lib/test-unbound-prune.sh" >/dev/null 2>&1; then
        pass "unbound per-name: prunes <host>.<zone>, retires a '*' before writing a name"
    else
        fail "unbound-prune test failed (run lib/test-unbound-prune.sh)"
    fi
else
    skip "lib/test-unbound-prune.sh not found"
fi

# Test 9f: the shared install/update helpers — host-key self-heal included. The
# heal used to be decided by grepping ssh's stderr, which a caller's -q emptied
# (#630), so this suite is also the one that keeps the -q call sites honest.
info "${BOLD}Test 9f: common-install-routines helpers${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-common-install-routines.sh" ]]; then
    if "${SCRIPT_DIR}/lib/test-common-install-routines.sh" >/dev/null 2>&1; then
        pass "common-install-routines: script perms, ssh/scp target parsing, host-key self-heal"
    else
        fail "common-install-routines test failed (run lib/test-common-install-routines.sh)"
    fi
else
    skip "lib/test-common-install-routines.sh not found"
fi

info "${BOLD}Test 9f3: TAPPAAS_SIMULATE coverage of the tree${CL}"
if "${SCRIPT_DIR}/scripts/test/test-simulate-coverage.sh" >/dev/null 2>&1 \
    && "${SCRIPT_DIR}/scripts/test/test-simulate-coverage.sh" --self-test >/dev/null 2>&1; then
    pass "simulate coverage: no direct mutator or raw config write outside the guarded paths"
else
    fail "simulate coverage failed (run scripts/test/test-simulate-coverage.sh)"
fi

info "${BOLD}Test 9f2: TAPPAAS_SIMULATE gate of the bash lib${CL}"
if [[ -x "${SCRIPT_DIR}/lib/test-simulate.sh" ]]; then
    if "${SCRIPT_DIR}/lib/test-simulate.sh" >/dev/null 2>&1; then
        pass "simulate gate: mutators logged and skipped, reads run"
    else
        fail "simulate gate test failed (run lib/test-simulate.sh)"
    fi
else
    skip "lib/test-simulate.sh not found"
fi

# update-module.sh wires cleanup into the success path (prune_snapshots calls
# snapshot-vm.sh --cleanup); guard against the wiring silently disappearing.
if grep -q 'snapshot-vm.sh.*--cleanup' /home/tappaas/bin/update-module.sh; then
    pass "update-module.sh invokes snapshot-vm.sh --cleanup"
else
    fail "update-module.sh no longer invokes --cleanup (snapshot retention unwired)"
fi

# ── Test 10: P10 manager/controller dispatch contract (ADR-007 S1) ───────────

test_step "tabletop suites and contract checks (Tests 9z-10c)"

# ── Test 9z: every tabletop test under scripts/test/ ─────────────────────────
#
# A SWEEP, not a list. This suite used to name three of the eleven files in
# scripts/test/ one `if [[ -x … ]]` block at a time, so the other eight ran
# nowhere — including test-json-merge.sh, which had aborted at load since a file
# move (#570), and test-migrate-zone-keys.sh, which failed 9 of 11 for the same
# reason. Roughly 60 assertions were present in the tree and executed by nothing.
#
# Naming them individually is what made that possible: a file added to the
# directory is not added here, and nothing notices. Sweeping the directory means
# a new test runs the day it lands, and a test that stops working is a failure
# rather than a silence.
#
# EXCLUSIONS are explicit and must carry a reason. An unexplained skip is the
# same invisibility in a different costume.
#
# A suite may also skip ITSELF by exiting 77 with its reason as the last line —
# for a check that needs something this environment does not have. The two
# source-tree suites use it: they read the git checkout, and the test harness
# ships a scratch COPY of the working tree, so they were failing on every run
# through it. A permanent red teaches everyone to stop reading the result,
# which costs more than the check is worth. 77 is for "cannot run here", never
# for "would fail here".
info "${BOLD}Test 9z: scripts/test tabletop suites${CL}"

# test-install-overrides.sh: wraps test-vm-creation/test-variant.sh, 10 of whose
# 43 cases assert vmname/zone0/proxyDomain derivation that moved out of
# copy-update-json.sh with the #438 variant retirement. Re-include once those
# are updated or retired.
_TT_EXCLUDE=" test-install-overrides.sh "

# The generated field sections in each service README must match the manifests
# they come from. Generated docs that can drift are worse than none: they read
# as authoritative (#567).
#
# DEEP-only. This is a source-tree check — it compares two files in the repo and
# says nothing about the running system. Failing it in the nightly aborts the
# update of a healthy module over a docs edit, which is what happened for three
# nights running: a commit touched a generated block, and the mothership stopped
# updating itself. Drift belongs to whoever edits the tree, not to the machine
# applying tonight's packages.
if [[ "${DEEP}" == "1" ]]; then
    if [[ -x "${SCRIPT_DIR}/scripts/gen-service-fields-doc.py" ]]; then
        # Two failures, not one. Exit 1 is drift — a README disagrees with its
        # manifest and regenerating settles it. Exit 2 is a COLLISION — two
        # registered repositories define the same field, nothing could be
        # composed, and no README was examined at all. The output carries which
        # file and which field, so it is reported rather than discarded.
        _gsf_out="$("${SCRIPT_DIR}/scripts/gen-service-fields-doc.py" --check 2>&1)" \
            && _gsf_rc=0 || _gsf_rc=$?
        case "${_gsf_rc}" in
            0) pass "service README field sections match their manifests" ;;
            2) fail "field collision across registered repositories — one definition, one home"
               printf '%s\n' "${_gsf_out}" | while IFS= read -r _l; do info "      ${_l}"; done ;;
            *) fail "service README field sections are stale — regenerate: scripts/gen-service-fields-doc.py"
               printf '%s\n' "${_gsf_out}" | while IFS= read -r _l; do info "      ${_l}"; done ;;
        esac
        unset _gsf_out _gsf_rc
    fi
else
    skip "service README field sections (use --deep to run)"
fi

# tabletop_verdict <name> <rc> <output> — one suite's result.
#
# A function, not three lines inside the loop, so scripts/test/test-tabletop-sweep.sh
# can exercise it directly: the sweep's own verdict is the one piece of this
# suite that nothing else could reach.
#
# 77 = "I cannot run here, and here is why" (the automake convention), and the
# reason — the suite's last line — is PRINTED. Any other non-zero is a failure.
tabletop_verdict() {
    local name="$1" rc="$2" out="$3"
    if [[ "${rc}" -eq 0 ]]; then
        pass "${name}"
    elif [[ "${rc}" -eq 77 ]]; then
        skip "${name} — $(printf '%s\n' "${out}" | tail -1)"
    else
        fail "${name} failed — rerun: scripts/test/${name}"
        # The failing checks first, wherever they are in the output: a long suite
        # failed one check of 308 on two deep runs, out of sight of the last 12
        # lines. Then the tail, for a suite that died without naming a check.
        printf '%s\n' "${out}" | grep -E '^[[:space:]]*(FAIL|✗)' | head -10 | sed 's/^/      /' >&2 || true
        printf '%s\n' "${out}" | tail -12 | sed 's/^/      /' >&2
    fi
}

_tt_dir="${SCRIPT_DIR}/scripts/test"
if [[ ! -d "${_tt_dir}" ]]; then
    fail "scripts/test/ not found"
else
    _tt_ran=0
    for _tt in "${_tt_dir}"/test-*.sh; do
        [[ -f "${_tt}" ]] || continue
        _tt_name="$(basename "${_tt}")"
        case "${_TT_EXCLUDE}" in *" ${_tt_name} "*) skip "${_tt_name} (excluded, see test.sh)"; continue ;; esac
        _tt_ran=$((_tt_ran + 1))
        if [[ ! -x "${_tt}" ]]; then
            # #565 made the tracked mode authoritative; a test committed 100644
            # would otherwise be skipped here and vanish from the count.
            fail "${_tt_name} is not executable (commit it 100755)"
        else
            # No stdin: run by hand from a terminal, a suite (or a stub) that
            # reads it would wait on the terminal for good; the nightly has none.
            _tt_out="$("${_tt}" 2>&1 < /dev/null)" && _tt_rc=0 || _tt_rc=$?
            tabletop_verdict "${_tt_name}" "${_tt_rc}" "${_tt_out}"
        fi
    done
    if [[ "${_tt_ran}" -gt 0 ]]; then
        pass "swept ${_tt_ran} tabletop suite(s) — a new one runs without being listed here"
    else
        fail "no tabletop suites found to run"
    fi
fi

info "${BOLD}Test 10: P10 dispatch contract${CL}"

if [[ -x "${SCRIPT_DIR}/scripts/test/test-dispatch-contract.sh" ]]; then
    if "${SCRIPT_DIR}/scripts/test/test-dispatch-contract.sh" >/dev/null 2>&1; then
        pass "P10 dispatch contract holds (dropped-in component dispatches, TEMPLATE/ skipped)"
    else
        fail "P10 dispatch contract test failed (run scripts/test/test-dispatch-contract.sh)"
    fi
else
    skip "scripts/test/test-dispatch-contract.sh not found"
fi

# ── Test 10b: post-reboot module readiness gate (#468) ───────────────────────
# Offline: temp fixtures only, no VM contact (the port-probe branch needs a live
# guest and is exercised by a real module update instead).

info "${BOLD}Test 10b: module readiness gate${CL}"

if [[ -x "${SCRIPT_DIR}/scripts/test/test-module-ready.sh" ]]; then
    if "${SCRIPT_DIR}/scripts/test/test-module-ready.sh" >/dev/null 2>&1; then
        pass "readiness port list + ready.sh polling behave (module_ready_ports/wait_for_module_ready)"
    else
        fail "module readiness test failed (run scripts/test/test-module-ready.sh)"
    fi
else
    skip "scripts/test/test-module-ready.sh not found"
fi
info "${BOLD}Test 10b2: module-field schema cache follows every repository${CL}"

if [[ -x "${SCRIPT_DIR}/scripts/test/test-schema-cache.sh" ]]; then
    if "${SCRIPT_DIR}/scripts/test/test-schema-cache.sh" >/dev/null 2>&1; then
        pass "schema cache rebuilds when an app module's fields.json or its catalogue changes"
    else
        fail "schema cache test failed (run scripts/test/test-schema-cache.sh)"
    fi
else
    skip "scripts/test/test-schema-cache.sh not found"
fi
# ── Test 10c: no test-service.sh hand-builds a pinhole rule (#689) ───────────
# A provider's test asserted `tappaas-svcdep:<consumer>:…` directly, which
# assumes a rule is due. Several legitimate topologies mean no rule is ever
# written — a consumer in the provider's own zone, or one the zone's access-to
# already covers — so a correctly-wired consumer failed, every sweep. The rule
# name also had to be rebuilt by hand, and `grep -F ':80'` matches ':8080'.
# check_service_pinholes asks rules-manager for both the verdict and the exact
# rule strings; nothing should be constructing them locally any more.

info "${BOLD}Test 10c: pinhole assertions go through the shared predicate${CL}"

_svcdep_builders=""
while IFS= read -r _t; do
    # The prefix in a COMMENT is fine; an assignment or a grep argument is not.
    grep -qE '^[^#]*tappaas-svcdep' "${_t}" && _svcdep_builders+="${_t}"$'\n'
done < <(find "${SCRIPT_DIR}/../.." -name test-service.sh -not -path '*/.claude/*' 2>/dev/null)
_svcdep_builders="${_svcdep_builders%$'\n'}"

if [[ -z "${_svcdep_builders}" ]]; then
    pass "no test-service.sh builds a tappaas-svcdep rule name itself"
else
    fail "test-service.sh scripts still hand-build pinhole rule names — use check_service_pinholes:"
    while IFS= read -r _b; do
        [[ -n "${_b}" ]] && info "    ${_b#"${SCRIPT_DIR}/../../"}"
    done <<<"${_svcdep_builders}"
fi

if grep -q 'check_service_pinholes()' "${SCRIPT_DIR}/lib/common-install-routines.sh"; then
    pass "check_service_pinholes is available to every provider test"
else
    fail "check_service_pinholes is missing from common-install-routines.sh"
fi

fi   # end source-tree checks (Tests 7-10b)

test_step "component smoke (Test 11)"

# ── Test 11: ADR-007 component smoke (lightweight, non-disruptive) ───────────
# A sub-second sanity check that the new ADR-007 components' BASIC functionality
# is present — using the already-built bins. NO compile, NO nix-build, NO live
# Authentik, NO cluster. The components' FULL suites (offline unit tiers + the
# live Authentik tiers) run under --deep via the dispatchers below. Add new
# fast/deep-aware components' smokes here as they land (see tappaas-cicd/README.md).

info "${BOLD}Test 11: component smoke (lightweight)${CL}"

# opnsense-controller + update-tappaas: the linked CLIs load. This is the gate
# that surfaces a broken compiled-component build — refresh-control-plane.sh
# deliberately reports a build failure as STALE rather than aborting (the
# previous bins keep working), so a build regression must fail HERE, not block
# the fleet update.
if [[ -x /home/tappaas/bin/opnsense-controller ]]; then
    if /home/tappaas/bin/opnsense-controller --help >/dev/null 2>&1; then
        pass "opnsense-controller: linked CLI loads"
    else
        fail "opnsense-controller: linked CLI fails to load (broken/stale build)"
    fi
else
    skip "opnsense-controller not installed"
fi
# The console (ADR-034): the linked bin loads, and the service answers on loopback.
if [[ -x /home/tappaas/bin/console ]]; then
    if /home/tappaas/bin/console --help >/dev/null 2>&1; then
        pass "console: linked CLI loads"
    else
        fail "console: linked CLI fails to load (broken/stale build)"
    fi
    if systemctl is-active --quiet tappaas-console.service 2>/dev/null; then
        curl -fsS --max-time 10 http://127.0.0.1:9097/api/v1/status >/dev/null 2>&1 \
            && pass "console: tappaas-console answers /api/v1/status" \
            || fail "console: tappaas-console is active but does not answer on 127.0.0.1:9097"
    else
        skip "console: tappaas-console.service not active"
    fi
else
    skip "console not installed"
fi
if [[ -x /home/tappaas/bin/update-tappaas ]]; then
    if /home/tappaas/bin/update-tappaas --help >/dev/null 2>&1; then
        pass "update-tappaas: linked CLI loads"
    else
        fail "update-tappaas: linked CLI fails to load (broken/stale build)"
    fi
else
    skip "update-tappaas not installed"
fi

_min_org="${SCRIPT_DIR}/manager/identity-manager/minimal-org"
_pm_fix="${SCRIPT_DIR}/manager/identity-manager/test/fixtures/people"
# people: schemas + validator work (minimal-org validates) — catches schema breakage
if [[ -x /home/tappaas/bin/validate-identities.sh ]]; then
    if /home/tappaas/bin/validate-identities.sh --quiet "${_min_org}" >/dev/null 2>&1; then
        pass "people: schemas valid + minimal-org validates"
    else
        fail "people: validate-people on minimal-org failed"
    fi
else
    skip "validate-identities.sh not installed"
fi
# identity-manager TS bin loads + reads config (no Authentik contact)
if command -v identity-manager >/dev/null 2>&1; then
    if identity-manager role list --config-dir "${_pm_fix}" >/dev/null 2>&1; then
        pass "identity-manager CLI loads + reads config (role list)"
    else
        fail "identity-manager role list failed"
    fi
else
    skip "identity-manager not installed"
fi
# authentik-controller CLI loads
if command -v authentik-controller >/dev/null 2>&1; then
    if authentik-controller --help >/dev/null 2>&1; then
        pass "authentik-controller CLI (authentik-controller) loads"
    else
        fail "authentik-controller --help failed"
    fi
else
    skip "authentik-controller not installed"
fi
# network-manager TS bin loads + reads zones.json (no reconcile — read-only)
if command -v network-manager >/dev/null 2>&1; then
    if network-manager list >/dev/null 2>&1; then
        pass "network-manager CLI loads + reads zones.json (list)"
    else
        fail "network-manager list failed"
    fi
else
    skip "network-manager not installed"
fi
# backup-manager: cascade resolves on a temp fixture (site 7y -> env 5y -> mod 1y),
# never touching the live config or PBS. Uses the installed TS bin (the legacy
# backup-manager.sh was retired in the ADR-007 post-implementation refactor 7.4).
if command -v backup-manager >/dev/null 2>&1; then
    _bf="$(mktemp -d "${TMPDIR:-/tmp}/backup-smoke.XXXXXX")"
    mkdir -p "${_bf}/environments"
    printf '{"backup":{"target":"pbs1","defaultRetention":"7y"}}\n' > "${_bf}/site.json"
    printf '{"name":"bar","backup":{"retention":"5y"}}\n' > "${_bf}/environments/bar.json"
    printf '{"vmid":210,"environment":"bar","backup":{"retention":"1y"}}\n' > "${_bf}/m.json"
    if [[ "$(backup-manager resolve m --config-dir "${_bf}" | jq -r .retention)" == "1y" ]]; then
        pass "backup-manager: cascade resolves module override (7y->5y->1y)"
    else
        fail "backup-manager: cascade resolution wrong"
    fi
    rm -rf "${_bf}"
else
    skip "backup-manager not present"
fi
# pbs-controller: pure-function selftest (no PBS contact)
_bc="${SCRIPT_DIR}/controller/pbs-controller/pbs-controller"
if [[ -x "${_bc}" ]]; then
    if "${_bc}" --selftest 2>&1 | grep -c "pure-function checks passed" >/dev/null; then
        pass "pbs-controller: pure-function selftest passes"
    else
        fail "pbs-controller: selftest failed"
    fi
else
    skip "pbs-controller not present"
fi

# ── Deep Test: VM creation suite ────────────────────────────────────

if [[ "${DEEP}" -eq 1 ]]; then
    test_step "VM creation suite"
    info "${BOLD}Deep Test: VM creation suite${CL}"

    cd "${SCRIPT_DIR}"
    if [[ -x test-vm-creation/test.sh ]]; then
        info "  Running VM creation tests (this takes several minutes)..."
        if test-vm-creation/test.sh; then
            pass "VM creation test suite passed"
        else
            fail "VM creation test suite failed"
        fi
    else
        skip "test-vm-creation/test.sh not found"
    fi

    test_step "reinstall round-trip and snapshot rollback"

    # ── Deep Test: --reinstall round-trip (issue #301) ───────────────
    info "${BOLD}Deep Test: install-module.sh --reinstall round-trip${CL}"

    if [[ -x test-vm-creation/test-reinstall.sh ]]; then
        info "  Verifying --reinstall deletes then recreates the VM..."
        if test-vm-creation/test-reinstall.sh; then
            pass "--reinstall round-trip test passed"
        else
            fail "--reinstall round-trip test failed"
        fi
    else
        skip "test-vm-creation/test-reinstall.sh not found"
    fi

    # ── Deep Test: update -> snapshot rollback (issue #307) ──────────
    info "${BOLD}Deep Test: update-module.sh snapshot rollback${CL}"

    if [[ -x test-vm-creation/test-rollback.sh ]]; then
        info "  Verifying a broken update rolls back to the pre-update snapshot..."
        if test-vm-creation/test-rollback.sh; then
            pass "update->rollback test passed"
        else
            fail "update->rollback test failed"
        fi
    else
        skip "test-vm-creation/test-rollback.sh not found"
    fi

    test_step "alias names and the variant suite"

    # ── Deep Test: vmname -> OPNsense alias length guard (issue #300) ─
    info "${BOLD}Deep Test: vmname alias-name length validation${CL}"

    if [[ -x scripts/test/test-alias-name-validation.sh ]]; then
        if scripts/test/test-alias-name-validation.sh; then
            pass "alias-name length validation test passed"
        else
            fail "alias-name length validation test failed"
        fi
    else
        skip "scripts/test/test-alias-name-validation.sh not found"
    fi

    # ── Deep Test: variant architecture suite (ADR-005 / #316) ───────
    info "${BOLD}Deep Test: variant architecture suite${CL}"

    if [[ -x test-variants/test.sh ]]; then
        if TAPPAAS_TEST_DEEP=1 test-variants/test.sh; then
            pass "variant architecture suite passed"
        else
            fail "variant architecture suite failed"
        fi
    else
        skip "test-variants/test.sh not found"
    fi

    test_step "manager, controller and console suites"

    # ── Deep Test: relocated component dispatchers (ADR-007 S0 P4 3d, option A) ─
    # The cicd module test additionally drives the manager/ + controller/ parent
    # dispatchers, so every relocated component's own test.sh runs as part of the
    # cicd deep gate. Placed in the deep section so the fast unit gate stays green;
    # a known pre-existing component failure (e.g. ap-manager ADR-008 WIP) is
    # judged against the batch baseline ("no NEW failures"), not absolute zero.
    info "${BOLD}Deep Test: manager/ + controller/ component dispatchers, and the console${CL}"
    for _disp in manager controller ui; do
        if [[ -x "${SCRIPT_DIR}/${_disp}/test.sh" ]]; then
            # TAPPAAS_TEST_DEEP=1 so fast/deep-aware components also run their
            # live tiers (Authentik mutation etc.) in the deep gate.
            if TAPPAAS_TEST_DEEP=1 "${SCRIPT_DIR}/${_disp}/test.sh"; then
                pass "${_disp}/ component test dispatcher passed"
            else
                fail "${_disp}/ component test dispatcher reported failures (see above)"
            fi
        else
            skip "${_disp}/test.sh not found"
        fi
    done
else
    test_step "deep tests — skipped (use --deep)"
    info "${BOLD}Deep Test: VM creation suite${CL}"
    skip "VM creation tests (use --deep to run)"
    info "${BOLD}Deep Test: install-module.sh --reinstall round-trip${CL}"
    skip "--reinstall round-trip test (use --deep to run)"
    info "${BOLD}Deep Test: update-module.sh snapshot rollback${CL}"
    skip "update->rollback test (use --deep to run)"
    info "${BOLD}Deep Test: vmname alias-name length validation${CL}"
    skip "alias-name length validation test (use --deep to run)"
    info "${BOLD}Deep Test: variant architecture suite${CL}"
    skip "variant architecture suite (use --deep to run)"
fi

if [[ "${DEEP}" == "1" ]]; then test_step "exec mode and the sweep's own context"; fi

# ── Deep Test: tracked exec-mode is authoritative (#565) ────────────
# The lifecycle chmod paths must honour the tracked git mode: restore +x on a
# script committed 100755, but never widen a sourced library committed 100644
# (even one carrying a shebang) — widening shows as spurious `git` mode drift on
# the control-plane checkout. Exercises the real ensure_scripts_executable in a
# throwaway git repo, so it asserts behaviour, not just the tracked modes.
info "${BOLD}Deep Test: tracked exec-mode is authoritative${CL}"
if [[ "${DEEP}" == "1" ]]; then
    _e565="$(mktemp -d)"
    (
        cd "${_e565}" || exit 1
        git init -q && git config user.email t@t && git config user.name t
        printf '#!/usr/bin/env bash\necho run\n' > runme.sh   # genuine executable
        printf '#!/usr/bin/env bash\n: lib\n'    > lib.sh      # sourced lib — has a shebang
        git add runme.sh lib.sh
        git update-index --chmod=+x runme.sh                  # runme.sh tracked 100755
        git commit -qm init
        chmod -x runme.sh lib.sh                              # simulate a mode-losing checkout
    )
    ensure_scripts_executable "${_e565}"
    if [[ -x "${_e565}/runme.sh" ]]; then
        pass "tracked-755 script restored to executable"
    else
        fail "#565: tracked-755 script was left non-executable"
    fi
    if [[ -x "${_e565}/lib.sh" ]]; then
        fail "#565: tracked-644 lib (with shebang) was wrongly widened to 755"
    else
        pass "tracked-644 lib left 644 (no spurious mode drift)"
    fi
    rm -rf "${_e565}"
else
    skip "tracked exec-mode guard (use --deep to run)"
fi

# ── Deep Test: the sweep's own context (#767) ───────────────────────
# Three sweeps failed on code that worked from the tappaas console (#713, #742,
# #719). The unit now gives each step the console's context, and what a systemd
# service still differs in (no TTY, no agent, a timer start) is tested HERE, in
# that context, through tappaas-unit-run.sh — read-only: the self-check as the
# rebuild runs it (root, through sudo), and the sweep's own plan (--dry-run).
info "${BOLD}Deep Test: the sweep's own context (#767)${CL}"
_ur="${SCRIPT_DIR}/scripts/tappaas-unit-run.sh"
if [[ "${DEEP}" != "1" ]]; then
    skip "the sweep's context (use --deep to run)"
elif ! command -v systemd-run >/dev/null 2>&1 || ! systemctl cat update-tappaas.service >/dev/null 2>&1; then
    skip "the sweep's context (no update-tappaas.service here — not a mothership)"
else
    if "${_ur}" -- bash -c '[ -t 0 ] && echo TTY || echo NOTTY' 2>/dev/null | grep -cx NOTTY >/dev/null; then
        pass "tappaas-unit-run runs as a service: no terminal"
    else
        fail "tappaas-unit-run did not reproduce the unit's context (a terminal, or it did not run)"
    fi
    if _o="$("${_ur}" --root -- tappaas-selfcheck.sh 2>&1)"; then
        pass "the self-check passes as the rebuild runs it (root, through sudo, as a service)"
    else
        fail "the self-check FAILS as the rebuild runs it — the next sweep would roll back:"
        grep -E '✗|Error' <<<"${_o}" | head -5 | sed 's/^/      /'
    fi
    if "${_ur}" -- update-tappaas --dry-run >/dev/null 2>&1; then
        pass "the sweep plans in its own context (update-tappaas --dry-run)"
    else
        fail "update-tappaas --dry-run fails in the unit's context"
    fi
fi

# ── Summary ─────────────────────────────────────────────────────────
test_steps_done

info "  Results: ${GN}${PASS} passed${CL}, ${RD}${FAIL} failed${CL}, ${YW}${SKIP} skipped${CL}"

if [[ "${FAIL}" -gt 0 ]]; then
    exit 1
fi
exit 0
