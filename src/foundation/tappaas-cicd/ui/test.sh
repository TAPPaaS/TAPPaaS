#!/usr/bin/env bash
#
# ui/test.sh — tests for the console (ADR-034).
#
# FAST (default, offline): tsc --noEmit on the backend, then the unit suite over
# hrossen's captured outputs (test/fixtures) with a fake runner — the access
# filter and the gate's headers, the setup-token rule (T6), the reads and their
# cache, the routes, Activity and the jumps. No live service, no socket.
# The front end: its type-check and build when its node_modules are present.
#
# DEEP (TAPPAAS_TEST_DEEP=1 or --deep): the installed console answers
# /api/v1/status on loopback (tappaas-console.service).
#
# VISUAL (TAPPAAS_TEST_VISUAL=1 or --visual): web/e2e/run.sh, every page
# captured at four sizes and compared with the baseline, then the flows
# (web/e2e/flows), against the console in fixture mode; about 3 minutes, on a
# developer machine. Skipped without web/node_modules/@playwright or Chromium.
# Never part of an update: a developer and pre-push check.
#
# Prints "Results: N passed, M failed"; exits 1 on any failure.
set -uo pipefail
# A run leaves nothing in /tmp: the suite runs once more inside a TMPDIR of
# its own, which this outer run removes when it ends (whatever traps the
# inner run sets, and however it ends). The temp files its tests make go there.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/ui-test.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi
for _a in "$@"; do
    [[ "${_a}" == "--deep" ]] && export TAPPAAS_TEST_DEEP=1
    [[ "${_a}" == "--visual" ]] && export TAPPAAS_TEST_VISUAL=1
done

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0
FAIL=0
ok()  { echo "  ok: $*";   PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $*"; FAIL=$((FAIL + 1)); }

run_ts() {
    if command -v tsc >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
        bash -c "$1"
    elif command -v nix-shell >/dev/null 2>&1; then
        nix-shell -p typescript nodejs_22 --run "$1"
    else
        return 127
    fi
}

# visual_missing <web dir>: why the visual loop cannot run here (exit 1), or
# nothing (exit 0): Playwright's runner installed, and its Chromium.
visual_missing() {
    local web="$1" node=node
    [[ -x /opt/homebrew/bin/node ]] && node=/opt/homebrew/bin/node
    command -v "${node}" >/dev/null 2>&1 || { echo "node is not installed"; return 1; }
    [[ -d "${web}/node_modules/@playwright/test" ]] || { echo "web/node_modules/@playwright absent (cd web && npm ci)"; return 1; }
    (cd "${web}" && "${node}" -e 'const { chromium } = require("@playwright/test"); process.exit(require("fs").existsSync(chromium.executablePath()) ? 0 : 1)') 2>/dev/null \
        || { echo "Playwright's Chromium is not installed (cd web && npx playwright install chromium)"; return 1; }
}

DIST_TEST="${HERE}/dist-test"
cleanup() { [[ -n "${DIST_TEST:-}" && -d "${DIST_TEST}" ]] && rm -rf -- "${DIST_TEST}"; return 0; }
trap cleanup EXIT INT TERM

echo "== console backend: TypeScript build + unit tests =="
rm -rf -- "${DIST_TEST}"
if run_ts "tsc --noEmit -p '${HERE}/tsconfig.json'" >/dev/null 2>&1; then
    ok "tsc --noEmit clean (src)"
else
    bad "tsc --noEmit reported type errors (src): run tsc -p ${HERE}/tsconfig.json"
fi
if run_ts "tsc -p '${HERE}/test/unit/tsconfig.json'" >/dev/null 2>&1; then
    ok "unit tests compile"
    _ran=0
    for _js in "${DIST_TEST}/ui/test/unit/"*.test.js; do
        [[ -f "${_js}" ]] || continue
        _ran=$((_ran + 1))
        if run_ts "CONSOLE_FIXTURES='${HERE}/test/fixtures' node '${_js}'" >/dev/null 2>&1; then
            ok "$(basename "${_js}" .test.js) unit tests pass"
        else
            bad "$(basename "${_js}" .test.js) unit tests FAILED (rerun: CONSOLE_FIXTURES=${HERE}/test/fixtures node ${_js})"
        fi
    done
    [[ "${_ran}" -gt 0 ]] && ok "swept ${_ran} unit test file(s)" || bad "no compiled unit tests found to run"
else
    bad "unit tests failed to compile"
fi

echo ""
echo "== the foundation peer over mutual TLS (ADR-054 D14) =="
# Real certificates, a real handshake: an internal CA constrained as ca-manager's,
# the peer's own certificate, an env-control instance's client certificate, and
# certificates the peer must turn away.
if command -v openssl >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 && [[ -f "${DIST_TEST}/ui/src/peer.js" ]]; then
    PT="$(mktemp -d)"
    mkca() {   # <name> <constraint>
        openssl req -x509 -newkey rsa:2048 -nodes -keyout "${PT}/$1.key" -out "${PT}/$1.pem" -days 2 -subj "/CN=$1" \
            -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" \
            -addext "nameConstraints=critical,permitted;DNS:$2" >/dev/null 2>&1
    }
    sign() {   # <name> <dns> <ca>
        openssl req -newkey rsa:2048 -nodes -keyout "${PT}/$1.key" -out "${PT}/$1.csr" -subj "/CN=$2" >/dev/null 2>&1
        printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth,clientAuth\nkeyUsage=critical,digitalSignature\n' "$2" > "${PT}/$1.ext"
        openssl x509 -req -in "${PT}/$1.csr" -CA "${PT}/$3.pem" -CAkey "${PT}/$3.key" -CAcreateserial -days 1 -extfile "${PT}/$1.ext" -out "${PT}/$1.pem" >/dev/null 2>&1
    }
    mkca internal internal; mkca stranger internal
    sign peer tappaas-cicd.mgmt.internal internal
    sign home env-control-home.home.internal internal
    sign forged env-control-home.home.internal stranger
    sign other nextcloud.home.internal internal
    mkdir -p "${PT}/cfg"
    printf '{"moduleSource":"/x/src/foundation/env-control","environment":"home","zone0":"home"}' > "${PT}/cfg/env-control-home.json"
    PPORT=$(( 40000 + RANDOM % 20000 ))
    node -e '
      const { FoundationPeer } = require(process.argv[1]);
      const d = process.argv[2];
      new FoundationPeer({ configDir: d + "/cfg", key: d + "/peer.key", cert: d + "/peer.pem", ca: d + "/internal.pem", log: () => {} }, {
        identity: async () => ({ group: [{ name: "home-admins", environment: "home" }], user: [{ name: "anna", memberOf: ["home-admins"] }] }),
        refreshIdentity: async () => {}, modules: async () => ({ rows: [], health: null, backup: null }),
      }, null).listen("127.0.0.1", Number(process.argv[3]));
    ' "${DIST_TEST}/ui/src/peer.js" "${PT}" "${PPORT}" &
    PPID_PEER=$!
    pc() { curl -s -m 5 --cacert "${PT}/internal.pem" --resolve "tappaas-cicd.mgmt.internal:${PPORT}:127.0.0.1" "$@" "https://tappaas-cicd.mgmt.internal:${PPORT}/api/v1/users"; }
    for _ in $(seq 1 50); do pc --cert "${PT}/home.pem" --key "${PT}/home.key" -o /dev/null && break; sleep 0.1; done
    pc --cert "${PT}/home.pem" --key "${PT}/home.key" | grep -c '"anna"' >/dev/null \
        && ok "peer: an env-control instance's certificate from the internal CA is answered, for its Environment" || bad "peer: the instance's certificate was not answered"
    pc -o /dev/null && bad "peer: a call without a client certificate got through" || ok "peer: no client certificate, no connection"
    pc --cert "${PT}/forged.pem" --key "${PT}/forged.key" -o /dev/null && bad "peer: a certificate of another CA got through" || ok "peer: the same name from another CA is turned away in the handshake"
    [[ "$(pc --cert "${PT}/other.pem" --key "${PT}/other.key" -o /dev/null -w '%{http_code}')" == "403" ]] \
        && ok "peer: the internal CA's certificate of anything but an env-control instance: 403" || bad "peer: a module's certificate was let in"
    kill "${PPID_PEER}" 2>/dev/null; wait "${PPID_PEER}" 2>/dev/null
    rm -rf -- "${PT}"
else
    echo "  skip: openssl, curl or the compiled peer is missing"
fi

echo ""
echo "== console front end =="
if [[ -d "${HERE}/web/node_modules" ]]; then
    if (cd "${HERE}/web" && run_ts "npx tsc --noEmit -p tsconfig.json") >/dev/null 2>&1; then
        ok "front end type-checks"
    else
        bad "front end type errors (cd web && npx tsc --noEmit)"
    fi
else
    echo "  skip: web/node_modules absent (the nix build installs and builds the front end)"
fi

if [[ "${TAPPAAS_TEST_DEEP:-0}" == "1" ]]; then
    echo ""
    echo "== DEEP: the installed console answers =="
    if systemctl is-active --quiet tappaas-console.service 2>/dev/null; then
        if curl -fsS --max-time 10 "http://127.0.0.1:9097/api/v1/status" | grep -c '"version"' >/dev/null; then
            ok "tappaas-console answers /api/v1/status on loopback"
        else
            bad "tappaas-console is active but /api/v1/status does not answer"
        fi
    else
        echo "  SKIP: tappaas-console.service is not active here"
    fi
fi

if [[ "${TAPPAAS_TEST_VISUAL:-0}" == "1" ]]; then
    echo ""
    echo "== VISUAL: every page at four sizes, and the flows =="
    if ! visual_why="$(visual_missing "${HERE}/web")"; then
        echo "  SKIP: ${visual_why}"
    else
        _log="${HERE}/web/e2e/out/run.log"
        mkdir -p "$(dirname "${_log}")"
        if "${HERE}/web/e2e/run.sh" >"${_log}" 2>&1; then
            ok "web/e2e/run.sh: no route differs, every flow passes ($(grep -E '^## Flows' -A2 "${HERE}/web/e2e/out/report.md" | tail -1))"
        else
            bad "web/e2e/run.sh failed: read ${HERE}/web/e2e/out/report.md (log ${_log})"
            tail -15 "${_log}" | sed 's/^/      /'
        fi
    fi
fi

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
