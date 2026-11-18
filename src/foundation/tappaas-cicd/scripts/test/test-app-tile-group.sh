#!/usr/bin/env bash
#
# test-app-tile-group.sh — the heading a module's tile is listed under on the
# identity start page (My applications).
#
# The same app installed in two environments (Forgejo in rossen and in tappaas)
# gets two tiles with the same name and icon. Each tile is listed under its
# environment: the environment's displayName, else its name; a module with no
# environment is listed under the default environment.
#
# Tabletop: fixture config dir, no Authentik.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROUTINES="${HERE}/../../lib/common-install-routines.sh"
APP_TILE="${HERE}/../../../identity/lib/app-tile.sh"
[[ -f "${ROUTINES}" && -f "${APP_TILE}" ]] || {
    echo "common-install-routines.sh or app-tile.sh not found beside this suite — cannot run here."; exit 77; }
command -v jq >/dev/null 2>&1 || { echo "jq not found — cannot run here."; exit 77; }

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
ckeq() { if [[ "$3" == "$2" ]]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/app-tile-group.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT INT TERM
mkdir -p "${TMP}/environments"
echo '{ "name": "rossen", "displayName": "Rossen" }'   > "${TMP}/environments/rossen.json"
echo '{ "name": "tappaas", "displayName": "TAPPaaS" }' > "${TMP}/environments/tappaas.json"
echo '{ "name": "lab" }'                               > "${TMP}/environments/lab.json"
echo '{ "name": "site", "defaultEnvironment": "rossen" }' > "${TMP}/site.json"

export CONFIG_DIR="${TMP}"
# shellcheck source=../../lib/common-install-routines.sh disable=SC1091
. "${ROUTINES}"
# shellcheck source=../../../identity/lib/app-tile.sh disable=SC1091
. "${APP_TILE}"

echo "app_tile_group:"
ckeq "an environment is listed under its displayName" "TAPPaaS" "$(app_tile_group tappaas)"
ckeq "two environments get two headings"              "Rossen"  "$(app_tile_group rossen)"
ckeq "no displayName: the environment's name"         "lab"     "$(app_tile_group lab)"
ckeq "no environment file: the name as given"         "gone"    "$(app_tile_group gone)"
ckeq "no environment: the default environment"        "Rossen"  "$(app_tile_group "")"

echo
echo "${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
