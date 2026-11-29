#!/usr/bin/env bash
#
# Offline tests for setup-switches.sh — the #351 switch-setup bootstrap step.
# Sources it (source-guarded) for unit checks, and drives the brand-first menu
# through a pty (util-linux `script`) with switch-manager + install-module stubbed
# to call logs. Covers: validated menu input, controller detection, the manual
# switch loop, and the final auto `reconcile --apply`.
#
# Usage: ./test-setup-switches.sh   — exit 0 all passed, 1 otherwise.

set -uo pipefail
# The verbs under test report to the CMDB (ADR-040); never the live one.
export TAPPAAS_CMDB=off
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
SUT="${SCRIPT_DIR}/setup-switches.sh"

PASS=0; FAIL=0
ck() { local d="$1" e="$2" g="$3"; if [[ "$e" == "$g" ]]; then echo "  ok: $d"; PASS=$((PASS+1)); else echo "  FAIL: $d (expected '$e', got '$g')"; FAIL=$((FAIL+1)); fi; }

TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
SMLOG="${TMP}/sm.log"; IMLOG="${TMP}/im.log"
STUB_SM="${TMP}/switch-manager"; STUB_IM="${TMP}/install-module.sh"
cat > "${STUB_SM}" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${SMLOG}"; exit 0
EOF
cat > "${STUB_IM}" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${IMLOG}"; exit 0
EOF
chmod +x "${STUB_SM}" "${STUB_IM}"
EMPTY='{"controllers":{},"switches":{},"accessPoints":{}}'
ACTFILE="${TMP}/actual.json"; echo "${EMPTY}" > "${ACTFILE}"
NOCRED="${TMP}/none.txt"
CREDS="${TMP}/creds.txt"; echo "url=https://ctrl" > "${CREDS}"

echo "test-setup-switches:"

# The brands come from the registry: one module's controller for unifi (a stub
# answering describe, as the real one ships with the Community unifi-os module).
CTLD="${TMP}/unifi-os/controller/unifi-controller"; mkdir -p "${CTLD}"
cat > "${CTLD}/unifi-controller" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  describe) echo '{"contracts":["switch/1","ap/1"],"vendors":["unifi"],"arch":"controller","module":"unifi-os"}' ;;
  supports) [[ "$2" == unifi ]] || exit 3 ;;
  *) exit 3 ;;
esac
EOF
chmod +x "${CTLD}/unifi-controller"
export CONTROL_PLANE_REGISTRY="${TMP}/control-plane.json"
jq -n --arg s "${CTLD}" '{version: 1, components: [
  {name: "unifi-controller", kind: "controller", module: "unifi-os", source: $s,
   plugsInto: ["switch-manager", "ap-manager"], instances: ["unifi-os"]}]}' > "${CONTROL_PLANE_REGISTRY}"

# ── Unit: source (guarded → main not run) and check helpers ─────────
# shellcheck source=setup-switches.sh disable=SC1091
SWITCH_MANAGER="${STUB_SM}" . "${SUT}"
for fn in discover_brands plugin_arch_of plugin_module_of register_uplinks do_manual \
          do_existing_controller do_use_registered_controller do_install_controller \
          do_controller_brand annotate_controller_switches ask_choice print_inventory \
          controllers_of_vendor register_one_brand run_loop main; do
    ck "function ${fn} defined" "function" "$(type -t "$fn")"
done
ck "discover_brands lists unifi"     "unifi"      "$(discover_brands | tr '\n' ' ' | sed 's/ $//')"
ck "plugin_arch_of unifi"            "controller" "$(plugin_arch_of unifi)"
ck "plugin_module_of unifi"          "unifi-os"   "$(plugin_module_of unifi)"
ck "plugin_arch_of other (none)"     ""           "$(plugin_arch_of netgear)"

# print_inventory renders a switch + its ports (condensed)
cat > "${TMP}/inv.json" <<'JSON'
{"controllers":{},"switches":{"sw1":{"vendor":"tplink","managed":"manual","controller":null,
  "ports":{"9":{"type":"node","target":"tappaas1","targetPort":"eth0","mode":"trunk","taggedVlans":[200,310]}}}},
  "accessPoints":{}}
JSON
ACTUAL="${TMP}/inv.json"
inv="$(print_inventory 2>&1)"
ck "print_inventory lists switch"    "yes" "$(grep -q 'sw1' <<<"$inv" && echo yes || echo no)"
ck "print_inventory indents port"    "yes" "$(grep -qE 'port 9: node . tappaas1/eth0' <<<"$inv" && echo yes || echo no)"
ck "print_inventory shows vlans"     "yes" "$(grep -q 'trunk 200,310' <<<"$inv" && echo yes || echo no)"

# --non-interactive skips cleanly.
( SWITCH_MANAGER="${STUB_SM}" "${SUT}" --non-interactive >/dev/null 2>&1 ); ck "--non-interactive rc 0" "0" "$?"

# pty driver with explicit creds + actual files. Someone answers here: the inputs
# are the operator, so TAPPAAS_NONINTERACTIVE from the test run does not apply.
# The timeout is the check that a question nobody answers cannot loop. Its rc in
# PTY_RC: the sourced script left set -e on.
run_pty() { # run_pty <inputs> <cred-file> <actual-file>
    : > "${SMLOG}"; : > "${IMLOG}"; PTY_RC=0
    printf '%b' "$1" | TAPPAAS_NONINTERACTIVE=0 SWITCH_MANAGER="${STUB_SM}" INSTALL_MODULE="${STUB_IM}" \
        UNIFI_CRED="$2" ACTUAL="$3" \
        timeout -k 5 60 script -qec "${SUT}" /dev/null >/dev/null 2>&1 || PTY_RC=$?
}

if command -v script >/dev/null 2>&1 && script --version 2>&1 | grep -c util-linux >/dev/null; then  # util-linux script (-qec); BSD script differs
    # A terminal and nobody at it (TAPPAAS_NONINTERACTIVE=1): skips like no terminal,
    # never reaches a prompt, touches nothing.
    : > "${SMLOG}"; rc=0
    out="$(TAPPAAS_NONINTERACTIVE=1 SWITCH_MANAGER="${STUB_SM}" UNIFI_CRED="${NOCRED}" ACTUAL="${ACTFILE}" \
        timeout -k 5 60 script -qec "${SUT}" /dev/null </dev/null 2>&1)" || rc=$?
    ck "nobody there: rc 0"                "0" "${rc}"
    ck "nobody there: says it skipped"     "yes" "$(grep -q 'Switch setup skipped' <<<"${out}" && echo yes || echo no)"
    ck "nobody there: no switch change"    "0" "$(wc -l < "${SMLOG}" | tr -d ' ')"

    # Input runs out at the menu: the script ends and names its flag, no re-prompting
    # for ever (a ten-hour loop, 2026-10-31) and no reconcile on a half-finished walk.
    rc=0
    out="$(printf '' | TAPPAAS_NONINTERACTIVE=0 SWITCH_MANAGER="${STUB_SM}" UNIFI_CRED="${NOCRED}" ACTUAL="${ACTFILE}" \
        timeout -k 5 60 script -qec "${SUT}" /dev/null 2>&1)" || rc=$?
    ck "no answer: rc 1, not the timeout"  "1" "${rc}"
    ck "no answer: names its flag"         "yes" "$(grep -q -- '--non-interactive' <<<"${out}" && echo yes || echo no)"
    run_pty '2\nnetgear\n' "${NOCRED}" "${ACTFILE}"
    ck "no answer midway: rc 1"            "1" "${PTY_RC}"
    ck "no answer midway: no reconcile"    "0" "$(grep -c -- '^reconcile' "${SMLOG}")"

    # Other brand → manual (free-text vendor; no controller menu). Final reconcile --apply.
    run_pty '2\nnetgear\nnsw\n\n\nn\n' "${NOCRED}" "${ACTFILE}"
    ck "other→manual add-switch"           "1" "$(grep -c -- 'add-switch nsw --vendor netgear --managed manual' "${SMLOG}")"
    ck "ends with reconcile --apply"       "1" "$(grep -c -- '^reconcile --apply$' "${SMLOG}")"

    # Manual loop: two switches of one brand in a single visit.
    run_pty '2\nnetgear\nsw-a\n\nsw-b\n\n\nn\n' "${NOCRED}" "${ACTFILE}"
    ck "manual loops multiple switches"    "2" "$(grep -c -- 'add-switch sw-[ab] --vendor netgear --managed manual' "${SMLOG}")"

    # Invalid menu input re-prompts instead of exiting (foo → then 2=Other).
    run_pty 'foo\n2\nnetgear\nvsw\n\n\nn\n' "${NOCRED}" "${ACTFILE}"
    ck "invalid choice re-prompts"         "1" "$(grep -c -- 'add-switch vsw --vendor netgear --managed manual' "${SMLOG}")"

    # unifi + creds present → menu: 1 use ctrl / 2 manual / 3 install. Pick 2 (manual).
    run_pty '1\n2\ncore-sw\ntappaas1\n9\neth0\n\n\nn\n' "${CREDS}" "${ACTFILE}"
    ck "unifi→manual add-switch"           "1" "$(grep -c -- 'add-switch core-sw --vendor unifi --managed manual' "${SMLOG}")"
    ck "unifi→manual no --ip"              "0" "$(grep -c -- 'add-switch core-sw .*--ip' "${SMLOG}")"
    ck "unifi→manual add-port"             "1" "$(grep -c -- 'add-port core-sw 9 --type node --target tappaas1 --target-port eth0' "${SMLOG}")"

    # unifi + creds present, none registered → pick 1 (use that controller) → add-controller + interrogate.
    run_pty '1\n1\n\n\nn\n' "${CREDS}" "${ACTFILE}"
    ck "creds→use: add-controller w/ url"  "1" "$(grep -c -- 'add-controller unifi-controller --vendor unifi --ip https://ctrl' "${SMLOG}")"
    ck "creds→use: interrogate"            "1" "$(grep -c -- '^interrogate$' "${SMLOG}")"

    # unifi + a controller ALREADY registered → pick 1 (use it) → NO add-controller, just interrogate.
    REGFILE="${TMP}/reg.json"
    echo '{"controllers":{"ctrlX":{"vendor":"unifi","managementIp":"https://ctrl","managed":"auto"}},"switches":{},"accessPoints":{}}' > "${REGFILE}"
    run_pty '1\n1\nn\n' "${CREDS}" "${REGFILE}"
    ck "registered→use: no add-controller" "0" "$(grep -c -- 'add-controller' "${SMLOG}")"
    ck "registered→use: interrogate"       "1" "$(grep -c -- '^interrogate$' "${SMLOG}")"

    # unifi + no creds, none registered → menu: 1 manual / 2 existing / 3 install. Pick 3.
    run_pty '1\n3\nn\n' "${NOCRED}" "${ACTFILE}"
    ck "no-ctrl→install module"            "1" "$(grep -c -- 'unifi-os' "${IMLOG}")"
    ck "no-ctrl→install adds no switch"    "0" "$(grep -c -- 'add-switch' "${SMLOG}")"

    # REGRESSION: fresh system — the ACTUAL state file does NOT exist yet ("No
    # switches registered yet"). controllers_of_vendor must degrade to empty, not
    # abort the script under `set -e` (the observed failure: the SSH session to
    # cicd closed silently right after the vendor prompt, so setup never ran).
    # unifi + creds + MISSING actual, pick 1 (use controller) must still reach
    # add-controller — pre-fix it crashed at controllers_of_vendor and logged nothing.
    MISSING="${TMP}/missing-actual.json"; rm -f "${MISSING}"
    run_pty '1\n1\n\n\nn\n' "${CREDS}" "${MISSING}"
    ck "missing-actual survives to add-controller" "1" "$(grep -c -- 'add-controller unifi-controller --vendor unifi --ip https://ctrl' "${SMLOG}")"
else
    echo "  skip: pty menu tests (util-linux 'script' not available)"
fi

echo ""
echo "test-setup-switches: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
