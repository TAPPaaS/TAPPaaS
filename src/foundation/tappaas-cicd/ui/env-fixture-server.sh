#!/usr/bin/env bash
# env-fixture-server.sh — an Environment Console (ADR-054 D7) on this machine,
# for looking at its pages without an env-control: the fixture Stack managers
# (foundation, productivity, household, forge with lists of its own, and one
# without an executable) in a
# stack directory of their own, their verbs run directly (no sudo), the
# sign-in X-Console-Actor (default: admin). Development only.
#
#   env-fixture-server.sh [--port 9098] [--site-unreachable] [--large] [--with <dir>]…
#
# --large: a CMDB of hundreds of objects (test/env-fixtures/large-cmdb.js adds
# people, each with an account, a storage, repositories and a key), to look at
# how the Model page's Functional CMDB folds one.
#
# --with <dir>: a manager kept elsewhere joins the fixtures: <dir>/stack/<manager>
# (its descriptor, manifest, model and bin/<manager> starting fixture-manager.js)
# is put in the stack directory, and <dir>/cmdb.json (classes, objects,
# relations, health) is added to the CMDB's. A manager whose source is not in
# this repository brings its own this way.
#
# --site-unreachable: the foundation-manager's reads fail as when the site
# cannot be reached (touch or remove <state>/stack/foundation-manager/site-unreachable
# while it runs to switch; the console asks again after half a minute).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT=9098
SITE_DOWN=0
LARGE=0
WITH=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --port) PORT="$2"; shift 2 ;;
        --site-unreachable) SITE_DOWN=1; shift ;;
        --large) LARGE=1; shift ;;
        --with) [[ -d "${2:-}" ]] || { echo "--with: no directory ${2:-}" >&2; exit 2; }; WITH+=("$(cd "$2" && pwd)"); shift 2 ;;
        *) echo "usage: env-fixture-server.sh [--port 9098] [--site-unreachable] [--large] [--with <dir>]" >&2; exit 2 ;;
    esac
done
[[ -x /opt/homebrew/bin/node ]] && PATH="${PATH}:/opt/homebrew/bin"
MAIN="${HERE}/dist/ui/src/main.js"
if [[ ! -f "${MAIN}" ]] || [[ -n "$(find "${HERE}/src" "${HERE}/../lib/ts/src" -name '*.ts' -newer "${MAIN}" -print -quit)" ]]; then
    echo "building ui/src ..."
    tsc -p "${HERE}/tsconfig.json"
fi
STATE="/tmp/tappaas-env-console-fixtures-${PORT}"
rm -rf -- "${STATE}"
mkdir -p "${STATE}/stack"
cp -R "${HERE}/test/env-fixtures/stack/." "${STATE}/stack/"
CMDB_EXTRA=""
for _w in "${WITH[@]}"; do
    [[ -d "${_w}/stack" ]] && cp -R "${_w}/stack/." "${STATE}/stack/"
    [[ -f "${_w}/cmdb.json" ]] && CMDB_EXTRA="${CMDB_EXTRA:+${CMDB_EXTRA}:}${_w}/cmdb.json"
done
if [[ "${LARGE}" -eq 1 ]]; then
    mkdir -p "${STATE}/large"
    node "${HERE}/test/env-fixtures/large-cmdb.js" >"${STATE}/large/cmdb.json"
    CMDB_EXTRA="${CMDB_EXTRA:+${CMDB_EXTRA}:}${STATE}/large/cmdb.json"
fi
for _bin in "${STATE}"/stack/*/bin; do cp "${HERE}/test/env-fixtures/fixture-manager.js" "${_bin}/"; done
chmod +x "${STATE}"/stack/*/bin/*
if [[ "${SITE_DOWN}" -eq 1 ]]; then touch "${STATE}/stack/foundation-manager/site-unreachable"; fi
# The Environment CMDB's read API and the last sweep, from fixtures.
cp -R "${HERE}/test/env-fixtures/sweep" "${STATE}/sweep"
CPORT=$(( PORT + 1000 ))
echo fixture-reader-token >"${STATE}/cmdb-token"
CMDB_FIXTURE_EXTRA="${CMDB_EXTRA}" node "${HERE}/test/env-fixtures/cmdb-fixture.js" "${CPORT}" &
CMDB_PID=$!
trap 'kill "${CMDB_PID}" 2>/dev/null' EXIT
export CONSOLE_RUNNER=fixtures CONSOLE_STATE_DIR="${STATE}" CONSOLE_CMDB_URL="http://127.0.0.1:${CPORT}" CONSOLE_CMDB_TOKEN_FILE="${STATE}/cmdb-token"
echo "http://127.0.0.1:${PORT}/  (Environment Console fixtures, stack ${STATE}/stack)"
node "${MAIN}" environment --name demo --group demo-admins --firewall 127.0.0.2 \
    --listen "127.0.0.1:${PORT}" --stack-dir "${STATE}/stack" --state-dir "${STATE}" --gate-key-file "${STATE}/none.json"
