#!/usr/bin/env bash
# env-fixture-server.sh — an Environment Console (ADR-054 D7) on this machine,
# for looking at its pages without an env-control: the fixture Stack managers
# (foundation, productivity, household, forge with lists of its own, and one
# without an executable) in a
# stack directory of their own, their verbs run directly (no sudo), the
# sign-in X-Console-Actor (default: admin). Development only.
#
#   env-fixture-server.sh [--port 9098] [--site-unreachable]
#
# --site-unreachable: the foundation-manager's reads fail as when the site
# cannot be reached (touch or remove <state>/stack/foundation-manager/site-unreachable
# while it runs to switch; the console asks again after half a minute).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT=9098
SITE_DOWN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --port) PORT="$2"; shift 2 ;;
        --site-unreachable) SITE_DOWN=1; shift ;;
        *) echo "usage: env-fixture-server.sh [--port 9098] [--site-unreachable]" >&2; exit 2 ;;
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
for _bin in "${STATE}"/stack/*/bin; do cp "${HERE}/test/env-fixtures/fixture-manager.js" "${_bin}/"; done
chmod +x "${STATE}"/stack/*/bin/*
if [[ "${SITE_DOWN}" -eq 1 ]]; then touch "${STATE}/stack/foundation-manager/site-unreachable"; fi
# The Environment CMDB's read API and the last sweep, from fixtures.
cp -R "${HERE}/test/env-fixtures/sweep" "${STATE}/sweep"
CPORT=$(( PORT + 1000 ))
echo fixture-reader-token >"${STATE}/cmdb-token"
node "${HERE}/test/env-fixtures/cmdb-fixture.js" "${CPORT}" &
CMDB_PID=$!
trap 'kill "${CMDB_PID}" 2>/dev/null' EXIT
export CONSOLE_RUNNER=fixtures CONSOLE_STATE_DIR="${STATE}" CONSOLE_CMDB_URL="http://127.0.0.1:${CPORT}" CONSOLE_CMDB_TOKEN_FILE="${STATE}/cmdb-token"
echo "http://127.0.0.1:${PORT}/  (Environment Console fixtures, stack ${STATE}/stack)"
node "${MAIN}" environment --name demo --group demo-admins --firewall 127.0.0.2 \
    --listen "127.0.0.1:${PORT}" --stack-dir "${STATE}/stack" --state-dir "${STATE}" --gate-key-file "${STATE}/none.json"
