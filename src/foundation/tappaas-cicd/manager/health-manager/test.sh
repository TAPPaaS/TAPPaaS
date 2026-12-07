#!/usr/bin/env bash
# manager/health-manager/test.sh
#
# Two tiers:
#   1. Bash smoke — every legacy entry script parses (bash -n) and resolves on PATH.
#   2. TypeScript — `tsc --noEmit` clean (src) + the offline unit suite passes
#      (FakeClusterClient; no SSH / no Proxmox). Mirrors identity-manager/test.sh.
# Exit non-zero on any failure.
set -uo pipefail
# A run leaves nothing in /tmp: the suite runs once more inside a TMPDIR of
# its own, which this outer run removes when it ends (whatever traps the
# inner run sets, and however it ends). The temp files its tests make go there.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/health-manager-test.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi
# The verbs under test report to the CMDB (ADR-040); never the live one.
export TAPPAAS_CMDB=off
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rc=0

ok()  { echo "  ok: $*"; }
bad() { echo "  FAIL: $*"; rc=1; }

echo "== health-manager bash smoke =="
for f in "${here}"/*.sh; do
    b="$(basename "${f}")"
    case "${b}" in install.sh|update.sh|test.sh|validate.sh) continue ;; esac
    if bash -n "${f}"; then ok "${b} parses"; else bad "${b} syntax"; fi
    command -v "${b}" >/dev/null 2>&1 && ok "${b} on PATH" || bad "${b} not on PATH"
done

echo ""
echo "== check-ha-health threshold logic (offline, #146) =="
# Exercises the wedge detector without touching the cluster: TAPPAAS_HA_STATUS_FILE
# substitutes a canned `ha-manager status`, TAPPAAS_HA_STATE isolates the history.
CHH="${here}/check-ha-health.sh"
if [[ -x "$CHH" ]]; then
    _tmp="$(mktemp -d)"
    _status="${_tmp}/status"
    _state="${_tmp}/state"

    # A steady cluster must be silent and exit 0.
    cat >"${_status}" <<'EOF'
quorum OK
master tappaas3 (active, Tue Aug 11 15:50:33 2026)
service vm:110 (tappaas1, started)
service vm:130 (tappaas1, started)
EOF
    # Run the checker and report the exit code we got vs the one we wanted.
    _chh() {  # _chh <expected-rc> <label> [extra args...]
        local want="$1" label="$2"; shift 2
        local got=0
        TAPPAAS_HA_STATUS_FILE="${_status}" TAPPAAS_HA_STATE="${_state}" \
            "$CHH" --quiet "$@" >/dev/null 2>&1 || got=$?
        if [[ "$got" -eq "$want" ]]; then ok "${label}"; else bad "${label} (rc ${got}, want ${want})"; fi
    }

    _chh 0 "steady cluster → exit 0"

    # A service that has JUST entered 'migrate' is within the grace period.
    cat >"${_status}" <<'EOF'
service vm:110 (tappaas1, started)
service vm:130 (tappaas2, migrate)
EOF
    _chh 0 "new 'migrate' within threshold → exit 0" --threshold 600
    if grep -q 'vm:130' "${_state}"; then ok "transitional state recorded in history"
    else bad "history did not record vm:130"; fi

    # Backdate the first-seen stamp: the same state is now wedged.
    awk -F'\t' 'BEGIN{OFS="\t"} {print $1, $2, $3 - 4000}' "${_state}" >"${_state}.bak" \
        && mv "${_state}.bak" "${_state}"
    _chh 2 "long-running 'migrate' → exit 2 (wedged)" --threshold 600

    # Once it settles, the history is cleared so the next episode starts fresh.
    cat >"${_status}" <<'EOF'
service vm:110 (tappaas1, started)
service vm:130 (tappaas1, started)
EOF
    _chh 0 "settled service → exit 0"
    if [[ -s "${_state}" ]]; then bad "history not cleared after settling"
    else ok "history cleared after settling"; fi

    # 'freeze' is deliberate (node maintenance), not a wedge — even at threshold 0.
    cat >"${_status}" <<'EOF'
service vm:130 (tappaas1, freeze)
EOF
    _chh 0 "'freeze' treated as steady → exit 0" --threshold 0

    # A node held in HA maintenance: quiet within the grace period, stuck past it.
    cat >"${_status}" <<'EOF'
lrm tappaas1 (maintenance mode, watchdog standby, Thu Oct  8 09:12:57 2026)
lrm tappaas3 (active, watchdog active, Thu Oct  8 09:12:57 2026)
service vm:110 (tappaas3, started)
EOF
    : > "${_state}"
    _chh 0 "new maintenance within threshold → exit 0" --maintenance-threshold 1800
    if grep -q '^node:tappaas1' "${_state}"; then ok "maintenance recorded in history"
    else bad "history did not record node:tappaas1"; fi
    awk -F'\t' 'BEGIN{OFS="\t"} {print $1, $2, $3 - 4000}' "${_state}" >"${_state}.bak" \
        && mv "${_state}.bak" "${_state}"
    _out=$(TAPPAAS_HA_STATUS_FILE="${_status}" TAPPAAS_HA_STATE="${_state}" "$CHH" --quiet 2>&1); _rc=$?
    if [[ "${_rc}" -eq 2 && "${_out}" == *"tappaas-ha-stuck: node=tappaas1 "* ]]; then
        ok "maintenance past threshold → exit 2 with the tappaas-ha-stuck line"
    else bad "stuck maintenance not reported (rc ${_rc}): ${_out}"; fi
    sed -i.bak 's/maintenance mode/active/' "${_status}"
    _chh 0 "maintenance cleared → exit 0"
    if [[ -s "${_state}" ]]; then bad "maintenance history not cleared"
    else ok "maintenance history cleared"; fi

    # --repair sweeps as soon as a service is moving, before the threshold: a
    # failback blocked by a stale cloud-init volume freezes the guest every retry.
    _sweep="${_tmp}/sweep"; _calls="${_tmp}/sweep.calls"
    printf '#!/usr/bin/env bash\necho "$*" >> %q\n' "${_calls}" > "${_sweep}"; chmod +x "${_sweep}"
    _chr() {  # _chr <expected-rc> <label> [extra args...]: --repair with the stub sweep
        local want="$1" label="$2"; shift 2
        local got=0
        TAPPAAS_HA_STATUS_FILE="${_status}" TAPPAAS_HA_STATE="${_state}" TAPPAAS_CI_SWEEP="${_sweep}" \
            "$CHH" --quiet --repair "$@" >/dev/null 2>&1 || got=$?
        if [[ "$got" -eq "$want" ]]; then ok "${label}"; else bad "${label} (rc ${got}, want ${want})"; fi
    }
    : > "${_state}"; : > "${_calls}"
    cat >"${_status}" <<'EOF'
service vm:130 (tappaas2, migrate)
service vm:140 (tappaas2, migrate)
EOF
    _chr 0 "--repair, new 'migrate' → exit 0 (within threshold)" --threshold 600
    if [[ "$(cat "${_calls}")" == "--execute --quiet" ]]; then ok "--repair sweeps once at the first sight of a move"
    else bad "early sweep calls: '$(cat "${_calls}")'"; fi
    : > "${_calls}"
    TAPPAAS_HA_STATUS_FILE="${_status}" TAPPAAS_HA_STATE="${_state}" TAPPAAS_CI_SWEEP="${_sweep}" \
        "$CHH" --quiet >/dev/null 2>&1 || true
    if [[ ! -s "${_calls}" ]]; then ok "without --repair no sweep runs"; else bad "sweep ran without --repair"; fi
    cat >"${_status}" <<'EOF'
service vm:130 (tappaas1, freeze)
service vm:140 (tappaas1, started)
EOF
    : > "${_state}"; : > "${_calls}"
    _chr 0 "--repair, nothing moving → exit 0"
    if [[ ! -s "${_calls}" ]]; then ok "no sweep when nothing is moving"; else bad "sweep ran with nothing moving"; fi

    rm -rf -- "${_tmp}"
else
    bad "check-ha-health.sh not executable"
fi

echo ""
echo "== health-manager TypeScript unit tests =="

run_ts() {
    # Prefer a tsc/node already on PATH, else fall back to nix-shell.
    if command -v tsc >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
        bash -c "$1"
    elif command -v nix-shell >/dev/null 2>&1; then
        nix-shell -p typescript nodejs_22 --run "$1"
    else
        return 127
    fi
}

UNIT_TSCONFIG="${here}/test/unit/tsconfig.json"
DIST_TEST="${here}/dist-test"
if [[ -f "$UNIT_TSCONFIG" ]]; then
    rm -rf -- "$DIST_TEST"
    if run_ts "tsc --noEmit -p '${here}/tsconfig.json'" >/dev/null 2>&1; then
        ok "tsc --noEmit clean (src)"
    else
        bad "tsc --noEmit reported type errors (src)"
    fi
    if run_ts "tsc -p '${UNIT_TSCONFIG}'" >/dev/null 2>&1; then
        ok "TypeScript unit tests compile"
        # dist-test mirrors the tree from the tappaas-cicd root (shared
        # lib/ts/tsconfig.base.json sets rootDir there), so the compiled test
        # lives under manager/health-manager/.
        _ht_ran=0
        for _htjs in "${DIST_TEST}/manager/health-manager/test/unit/"*.test.js; do
            [[ -f "${_htjs}" ]] || continue
            _ht_ran=$((_ht_ran + 1))
            if run_ts "node '${_htjs}'"; then
                ok "TypeScript $(basename "${_htjs}" .test.js) unit tests pass"
            else
                bad "TypeScript $(basename "${_htjs}" .test.js) unit tests FAILED"
            fi
        done
        if [[ "${_ht_ran}" -gt 0 ]]; then
            ok "swept ${_ht_ran} unit test file(s) — a new one runs without being listed here"
        else
            bad "no compiled unit tests found to run"
        fi
    else
        bad "TypeScript unit tests failed to compile"
    fi
    rm -rf -- "$DIST_TEST"
else
    bad "unit test tsconfig not found: ${UNIT_TSCONFIG}"
fi

echo ""
echo "== resolve_nixos_config: N-part vmname + location-dir resolution (offline, #440/#495) =="
UPDATE_OS="${here}/update-os.sh"
if [[ -f "$UPDATE_OS" ]]; then
    _tmp="$(mktemp -d)"
    _cfgdir="${_tmp}/config"
    mkdir -p "${_cfgdir}"

    # Sourced in a subshell each call: update-os.sh has `set -euo pipefail`,
    # which would otherwise leak into the rest of this test file once sourced
    # and silently change how later sections handle non-zero exit codes.
    _rnc() {  # _rnc <label> <vmname> <expect-basename-or-empty>
        local label="$1" vmname="$2" expect="$3" got
        got=$(
            source "$UPDATE_OS"
            resolve_nixos_config "${vmname}" "${_tmp}" "${_cfgdir}"
        ) 2>/dev/null || got=""
        if [[ -z "$expect" ]]; then
            [[ -z "$got" ]] && ok "${label}" || bad "${label} (got '${got}', want unresolved)"
        else
            [[ "$(basename "${got}" 2>/dev/null)" == "${expect}" ]] && ok "${label}" \
                || bad "${label} (got '${got}', want basename ${expect})"
        fi
    }

    # 1. Direct match: vmname's own .nix file exists.
    : > "${_tmp}/euro-office-test.nix"
    _rnc "direct match: ./<vmname>.nix" "euro-office-test" "euro-office-test.nix"
    rm -f "${_tmp}/euro-office-test.nix"

    # 2. Legacy 2-part fallback (regression guard for #286's original fix):
    # <source>-<environment>, source module ships only <source>.nix.
    : > "${_tmp}/euro-office.nix"
    cat > "${_cfgdir}/euro-office-test.json" <<'EOF'
{"environment": "test"}
EOF
    _rnc "legacy 2-part fallback (<source>-<environment>)" "euro-office-test" "euro-office.nix"
    rm -f "${_tmp}/euro-office.nix" "${_cfgdir}/euro-office-test.json"

    # 3. The actual #440 bug: 3-part vmname <source>-<environment>-<instance>.
    # environment sits BEFORE the instance name here, so the legacy
    # suffix-strip can never match it (it only strips a trailing component) —
    # this only resolves correctly via the `location` field.
    : > "${_tmp}/hermes.nix"
    cat > "${_cfgdir}/hermes-gridtefy-bizops.json" <<'EOF'
{"environment": "gridtefy", "location": "/home/tappaas/repos/gdty-apps/src/apps/tappaas/private/hermes"}
EOF
    _rnc "3-part vmname resolves via location (#440)" "hermes-gridtefy-bizops" "hermes.nix"
    rm -f "${_tmp}/hermes.nix" "${_cfgdir}/hermes-gridtefy-bizops.json"

    # 4. #495: the .nix lives at the module `location`, NOT in the caller's
    # directory. This is the cwd dependency that made `module reconcile --apply`
    # fail from anywhere but the module dir, while update-module.sh (which cd's
    # there first) always worked. nix_dir here is deliberately EMPTY.
    _locdir="${_tmp}/modules/nextcloud"
    mkdir -p "${_locdir}"
    : > "${_locdir}/nextcloud.nix"
    cat > "${_cfgdir}/nextcloud-test.json" <<EOF
{"environment": "test", "location": "${_locdir}"}
EOF
    _rnc "location-dir resolution, cwd has no .nix (#495)" "nextcloud-test" "nextcloud.nix"

    # 4b. Same layout, instance-named .nix at the location dir: prefer it over
    # the source-named one, so a per-instance override is honoured.
    : > "${_locdir}/nextcloud-test.nix"
    _rnc "instance-named .nix at location wins (#495)" "nextcloud-test" "nextcloud-test.nix"
    rm -rf -- "${_locdir}" "${_cfgdir}/nextcloud-test.json"

    # 4c. Legacy -<environment> strip also searches the location dir (#495).
    # The location BASENAME deliberately differs from the .nix name, so neither
    # the direct match nor the location-basename branch can resolve it — only
    # the env-strip candidate under the location dir does.
    _locdir2="${_tmp}/modules/eo-src"
    mkdir -p "${_locdir2}"
    : > "${_locdir2}/euro-office.nix"
    cat > "${_cfgdir}/euro-office-test.json" <<EOF
{"environment": "test", "location": "${_locdir2}"}
EOF
    _rnc "env-strip fallback searches the location dir (#495)" "euro-office-test" "euro-office.nix"
    rm -rf -- "${_locdir2}" "${_cfgdir}/euro-office-test.json"

    # 5. Genuinely unresolvable: no .nix, no config, no location.
    _rnc "unresolvable vmname returns nothing" "totally-unknown-thing" ""

    rm -rf -- "${_tmp}"

    echo ""
    echo "== reboot_guest opens a maintenance window first, closes it when no reboot ran =="
    _tmp="$(mktemp -d)"
    cat > "${_tmp}/tappaas-maintenance.sh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${_tmp}/mw.log"
EOF
    chmod +x "${_tmp}/tappaas-maintenance.sh"
    _rg() {  # _rg <vmname> <ssh-rc>: run reboot_guest with every remote step stubbed
        (
            export TAPPAAS_BIN="${here}/../../lib" PATH="${_tmp}:${PATH}"
            source "$UPDATE_OS"
            set +e
            _ssh_rc="$2"
            ssh() { echo "reboot" >> "${_tmp}/mw.log"; return "${_ssh_rc}"; }
            wait_for_vm_unlock() { :; }; update_ssh_known_hosts() { :; }; wait_for_ssh() { :; }
            wait_for_guest_settled() { :; }; wait_for_module_ready() { :; }; vm_lock_holder() { echo ""; }
            die() { echo "die" >> "${_tmp}/mw.log"; return 1; }
            info() { :; }
            reboot_guest "$1" 361 tappaas1 10.0.0.9
        ) >/dev/null 2>&1 || true
    }
    _rg immich 0
    [[ "$(sed -n '1p;2p' "${_tmp}/mw.log" | tr '\n' '|')" == "open --name restart-immich --scope immich --minutes 60 --reason immich rebooted to take its new configuration|reboot|" ]] \
        && ok "the window opens before the reboot, on the guest" || bad "window before reboot (got: $(tr '\n' '|' < "${_tmp}/mw.log"))"
    : > "${_tmp}/mw.log"; _rg network 0
    grep -q -- "--scope site" "${_tmp}/mw.log" && ok "the firewall's reboot holds the whole site" || bad "firewall scope (got: $(tr '\n' '|' < "${_tmp}/mw.log"))"
    : > "${_tmp}/mw.log"; _rg immich 1
    grep -q "^close --name restart-immich" "${_tmp}/mw.log" && ok "a reboot that did not run closes its window" || bad "close on failed reboot (got: $(tr '\n' '|' < "${_tmp}/mw.log"))"
    rm -rf -- "${_tmp}"
else
    bad "update-os.sh not found"
fi

echo ""
echo "== check-disk-threshold routes the grow through modify (ADR-020 D9) =="
# The auto-grow must be expressed as a DECLARED-FIELD change, not as a direct
# resize-disk.sh call. A direct call moves the cluster without moving the
# config, and the converge then reads config-behind-actual as a SHRINK, which
# `grow-only` refuses on that pass and on every pass after it — nothing in the
# loop can move config forward. These assertions are what keep it from
# regressing back to the side door.
CDT="${here}/check-disk-threshold.sh"
if [[ ! -x "${CDT}" ]]; then
    bad "check-disk-threshold.sh not found"
else
    # Static: the side door is gone and the sanctioned verb is used. Comments
    # are stripped first so the explanatory prose does not satisfy the grep.
    _code="$(sed 's/#.*//' "${CDT}")"
    if grep -q 'resize-disk\.sh' <<< "${_code}"; then
        bad "check-disk-threshold.sh still calls resize-disk.sh directly"
    else
        ok "no direct resize-disk.sh call"
    fi
    if grep -qE 'module-manager module modify .* --set "?diskSize=' <<< "${_code}"; then
        ok "the grow is issued as module modify --set diskSize="
    else
        bad "check-disk-threshold.sh does not issue module modify --set diskSize="
    fi
    # A disk-usage threshold must never authorize downtime (ADR-020 D8): a grow
    # is grow-only and non-disruptive, so --force has no business here.
    if grep -qE 'module-manager module modify[^|;&]*--force' <<< "${_code}"; then
        bad "check-disk-threshold.sh forwards --force to modify (would authorize downtime)"
    else
        ok "modify is called without --force (a grow needs no disruption authorization)"
    fi

    # Behavioural: with a stub first on PATH, the real command line is captured
    # and nothing is resized. Needs a reachable cluster:vm guest; skipped if
    # none answers, because this asserts the CALL, not the cluster.
    _probe=""
    for _j in /home/tappaas/config/*.json; do
        [[ -f "${_j}" ]] || continue
        if jq -e '(.dependsOn // []) | index("cluster:vm") != null' "${_j}" >/dev/null 2>&1; then
            _probe="$(basename "${_j}" .json)"; break
        fi
    done
    if [[ -z "${_probe}" ]]; then
        ok "SKIP stub call-through (no cluster:vm module deployed)"
    else
        _stub="$(mktemp -d)"
        # `module resolve` is a read the decision needs (auto-grow.sh): the
        # real one answers it; everything else is captured, never performed.
        _real_mm="$(command -v module-manager || echo /home/tappaas/bin/module-manager)"
        printf '#!/usr/bin/env bash\nif [ "$1 $2" = "module resolve" ]; then exec %q "$@"; fi\necho "CALL: $*" >> "%s/calls"\n' "${_real_mm}" "${_stub}" > "${_stub}/module-manager"
        chmod +x "${_stub}/module-manager"
        # The script logs a success line on the stubbed (i.e. never-performed)
        # grow. Snapshot the real log so the test restores it exactly, instead
        # of deleting a file that may hold genuine resize history.
        _rlog=/home/tappaas/logs/disk-resize.log
        _rlog_bak=""
        [[ -f "${_rlog}" ]] && { _rlog_bak="${_stub}/disk-resize.log.bak"; cp -p "${_rlog}" "${_rlog_bak}"; }
        # threshold 1 => always over, so the grow path always runs.
        PATH="${_stub}:${PATH}" bash "${CDT}" "${_probe}" 1 >/dev/null 2>&1 || true
        if [[ ! -s "${_stub}/calls" ]]; then
            ok "SKIP stub call-through (${_probe} unreachable — no grow attempted)"
        elif grep -qE '^CALL: module modify '"${_probe}"' --set diskSize=[0-9]+G$' "${_stub}/calls"; then
            ok "grow calls: $(cat "${_stub}/calls")"
            # The new size must be derived from the LIVE disk, not from the
            # schema's 8G default — deriving from actual is what also repairs a
            # config that has fallen behind.
            if grep -q 'diskSize=8G' "${_stub}/calls"; then
                bad "new size looks like the schema default, not a grow from the live size"
            else
                ok "new size is derived from the live disk size"
            fi
        else
            bad "unexpected grow call: $(cat "${_stub}/calls")"
        fi
        # Restore the log to exactly its pre-test state: the line the stubbed
        # run appended describes a resize that never happened.
        if [[ -n "${_rlog_bak}" ]]; then
            cp -p "${_rlog_bak}" "${_rlog}"
        else
            rm -f "${_rlog}"
        fi
        rm -rf -- "${_stub}"
    fi
fi

echo ""
echo "== check-egress-baseline: the flow baseline (offline, ADR-050 P3) =="
(
    METRICS_SHIPPING_LIB="${here}/../../lib/metrics-shipping.sh"
    # shellcheck source=check-egress-baseline.sh
    . "${here}/check-egress-baseline.sh"
    G='{"10.2.0.5":{"host":"web","ci":"c1"},"10.2.0.6":{"host":"db","ci":"c2"}}'
    R='[{"metric":{"src":"10.2.0.5","proto":"tcp","dport":"443"},"value":[0,"7"]},
        {"metric":{"src":"10.2.0.6","proto":"tcp","dport":"25"},"value":[0,"2"]},
        {"metric":{"src":"10.9.9.9","proto":"tcp","dport":"22"},"value":[0,"1"]}]'
    now=1800000000
    o="$(egress_compare '{}' "${R}" "${G}" "${now}")"
    [[ "$(jq '.new | length' <<<"${o}")" == 0 && "$(jq -r '.state.started' <<<"${o}")" == "${now}" ]] \
        && ok "the first run only learns" || bad "the first run raised: ${o}"
    [[ "$(jq '.state.seen | length' <<<"${o}")" == 2 ]] && ok "an address that is no guest is left out" || bad "seen: ${o}"
    st="$(jq -c '.state | .started -= 8*86400 | .seen = {"c1|tcp/443": 1800000000}' <<<"${o}")"
    o2="$(egress_compare "${st}" "${R}" "${G}" "${now}")"
    [[ "$(jq -r '[.new[] | .host + " " + .port + " " + (.count|tostring)] | join(",")' <<<"${o2}")" == "db tcp/25 2" ]] \
        && ok "after the learning days, only the pair not seen in 7 days is new" || bad "new: ${o2}"
    st3="$(jq -c '.state.seen["c2|tcp/25"] = (1800000000 - 8*86400) | .state' <<<"${o2}")"
    o3="$(egress_compare "${st3}" "[]" "${G}" "${now}")"
    [[ "$(jq -r '.state.seen | has("c2|tcp/25")' <<<"${o3}")" == false ]] && ok "a pair unused for 7 days is forgotten" || bad "kept: ${o3}"
    q="$(egress_query "${G}")"
    grep -qF 'src =~ `^(10\.2\.0\.5|10\.2\.0\.6)$`' <<<"${q}" && grep -qF '|= ",pass,in,4,"' <<<"${q}" && ok "the query reads the guests' egress passes" || bad "query: ${q}"
    grep -qE 'dst !~ `\^\(10\\\..*\)\.\*`' <<<"${q}" && ok "the private destinations are left out by the whole address (.* after the prefixes)" || bad "dst filter: ${q}"
    exit "${rc}"
) || rc=1

echo ""
echo "== check-pve-unmanaged and check-siem-coverage (offline, ADR-050 P4, D9) =="
(
    TAPPAAS_BIN="${here}/../../lib" LOG_SHIPPING_LIB="${here}/../../lib/log-shipping.sh"
    # shellcheck source=check-pve-unmanaged.sh
    . "${here}/check-pve-unmanaged.sh"
    R='[{"vmid":110,"name":"network","node":"tappaas1","type":"qemu"},{"vmid":8080,"name":"tpl","template":1,"node":"tappaas1","type":"qemu"},{"vmid":999,"name":"handmade","node":"tappaas2","type":"qemu"}]'
    T='[{"type":"qmcreate","id":"999","user":"root@pam"}]'
    o="$(pve_compare '{}' "${R}" "${T}" " 110 " 1000)"
    [[ "$(jq '.tell | length' <<<"${o}")" == 0 && "$(jq -c '.state.seen | keys' <<<"${o}")" == '["999"]' ]] && ok "an undeclared guest waits out the grace; declared and templates are left alone" || bad "first: ${o}"
    o2="$(pve_compare "$(jq -c .state <<<"${o}")" "${R}" "${T}" " 110 " 2000)"
    [[ "$(jq -r '.tell[0] | "\(.vmid) \(.node) \(.made)"' <<<"${o2}")" == "999 tappaas2 qmcreate by root@pam" ]] && ok "after it: told, with the task that made it" || bad "second: ${o2}"
    o3="$(pve_compare "$(jq -c .state <<<"${o2}")" "${R}" "${T}" " 110 " 3000)"
    [[ "$(jq '.tell | length' <<<"${o3}")" == 0 ]] && ok "told once" || bad "third: ${o3}"
    o4="$(pve_compare "$(jq -c .state <<<"${o3}")" "[]" "[]" " 110 " 4000)"
    [[ "$(jq -c '.state.seen' <<<"${o4}")" == '{}' ]] && ok "a guest gone is forgotten" || bad "fourth: ${o4}"
    exit "${rc}"
) || rc=1
(
    # shellcheck source=check-siem-coverage.sh
    METRICS_SHIPPING_LIB="${here}/../../lib/metrics-shipping.sh" . "${here}/check-siem-coverage.sh"
    E='{"web":{"module":"web","kind":"nixos","fqdn":"web.dmz.internal"},"db":{"module":"db","kind":"nixos","fqdn":"db.dmz.internal"},"network":{"module":"network","kind":"opnsense","fqdn":"network.mgmt.internal"}}'
    M='{"hosts":{"web":"c1","db":"c2","network":"c3"}}'
    o="$(siem_report "${E}" '["web","network","ghost"]' "${M}" '{"web":true}' "2026-11-18T00:00:00Z")"
    [[ "$(jq -r '.lines | join(",")' <<<"${o}")" == "tappaas-siem-unmonitored: host=db ci=c2 why=no-logs" ]] && ok "a host that wrote nothing is unmonitored" || bad "lines: ${o}"
    o="$(siem_report "${E}" '["web","network","db"]' "${M}" '{"web":true}' "2026-11-18T00:00:00Z")"
    [[ "$(jq -r '.lines | join(",")' <<<"${o}")" == "tappaas-siem-unmonitored: host=db ci=c2 why=no-audit-rules" ]] && ok "a NixOS guest without its audit rules is unmonitored; the firewall needs none" || bad "lines: ${o}"
    o="$(siem_report "${E}" '["web","network","db","ghost"]' "${M}" '{"web":true,"db":true}' "2026-11-18T00:00:00Z")"
    [[ "$(jq -c '.lines' <<<"${o}")" == '[]' && "$(jq -c '.report.unknown' <<<"${o}")" == '["ghost"]' ]] && ok "covered: no line; a host without a CI is in the report" || bad "report: ${o}"
    exit "${rc}"
) || rc=1

exit "${rc}"
