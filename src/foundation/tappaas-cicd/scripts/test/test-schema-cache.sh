#!/usr/bin/env bash
# shellcheck disable=SC2015  # pass/fail never fail, so A && pass || fail is safe
#
# test-schema-cache.sh — the module-field schema cache is rebuilt when ANY
# source changes: an app module's own fields.json in a registered repository,
# its catalogue, or site.json — not only foundation's files.
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FOUNDATION_DIR="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
COMPOSER="${FOUNDATION_DIR}/tappaas-cicd/scripts/compose-fields.sh"

# shellcheck disable=SC1091
. "${SCRIPT_DIR}/../../lib/common-install-routines.sh"

PASS=0
FAIL=0
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
pass() { echo "  ✓ $*"; PASS=$((PASS + 1)); }
fail() { echo "  ✗ $*"; FAIL=$((FAIL + 1)); }

echo "── test-schema-cache.sh ──"

# An app repository registered in site.json, with one module and its own fields.
APP="${WORK}/apprepo"
mkdir -p "${APP}/src/someone/mail" "${WORK}/config"
cat > "${APP}/src/module-catalog.json" <<'EOF'
{ "applicationModules": [ { "name": "mail", "moduleJson": "src/someone/mail/mail.json" } ] }
EOF
echo '{}' > "${APP}/src/someone/mail/mail.json"
cat > "${WORK}/config/site.json" <<EOF
{ "repositories": [
    { "path": "$(cd "${FOUNDATION_DIR}/../.." && pwd)" },
    { "path": "${APP}" } ] }
EOF
export CONFIG_DIR="${WORK}/config" TAPPAAS_FOUNDATION="${FOUNDATION_DIR}"
unset TAPPAAS_SCHEMA_FILE

# --list-sources names the base, both catalogues, and is cheap (no composition).
src="$(bash "${COMPOSER}" "${FOUNDATION_DIR}" --list-sources)"
grep -qx "$(cd "${FOUNDATION_DIR}" && pwd -P)/schemas/module-fields.json" <<<"${src}" \
    && pass "--list-sources names the base schema" || fail "--list-sources misses the base schema"
grep -qx "${APP}/src/module-catalog.json" <<<"${src}" \
    && pass "--list-sources names the app repository's catalogue" || fail "--list-sources misses the app catalogue"

# First read builds the cache; the app field does not exist yet.
cache="$(tappaas_schema_file)"
[[ "${cache}" == "${WORK}/config/module-fields.json" && -s "${cache}" ]] \
    && pass "first read builds the cache" || fail "first read did not build ${WORK}/config/module-fields.json"
jq -e '.fields.mailQuota' "${cache}" >/dev/null 2>&1 \
    && fail "mailQuota present before the module defines it" || pass "no app field before the module defines it"

# The module gains its own fields.json AFTER the cache was built — the gap:
# the cache used to watch only foundation's files and kept serving the old schema.
sleep 1
cat > "${APP}/src/someone/mail/fields.json" <<'EOF'
{ "scope": "module", "fields": { "mailQuota": { "description": "Per-user quota.", "type": "string", "requiredBy": [], "usedBy": ["general"] } } }
EOF
cache="$(tappaas_schema_file)"
jq -e '.fields.mailQuota' "${cache}" >/dev/null 2>&1 \
    && pass "a new app-module fields.json reaches the cache on the next read" \
    || fail "the cache still lacks mailQuota after the module's fields.json appeared"

# Nothing changed: the cache is not rebuilt (its mtime stays).
before="$(stat -c %Y "${cache}" 2>/dev/null || stat -f %m "${cache}")"
sleep 1
tappaas_schema_file >/dev/null
after="$(stat -c %Y "${cache}" 2>/dev/null || stat -f %m "${cache}")"
[[ "${before}" == "${after}" ]] && pass "an unchanged source set leaves the cache alone" \
    || fail "the cache was rebuilt with nothing changed"

# A changed app fields.json is picked up too.
sleep 1
jq '.fields.virusScanning = {"description": "Scan mail.", "type": "boolean", "requiredBy": [], "usedBy": ["general"]}' \
    "${APP}/src/someone/mail/fields.json" > "${WORK}/f.json" && mv "${WORK}/f.json" "${APP}/src/someone/mail/fields.json"
cache="$(tappaas_schema_file)"
jq -e '.fields.virusScanning' "${cache}" >/dev/null 2>&1 \
    && pass "an edited app-module fields.json reaches the cache" || fail "an edit to the app fields.json was missed"

# A second module defining the same field differently: the cache stays as it
# was, and the warning gives the composer's reason, the field and both files.
sleep 1
mkdir -p "${APP}/src/someone/mail2"
echo '{}' > "${APP}/src/someone/mail2/mail2.json"
cat > "${APP}/src/someone/mail2/fields.json" <<'EOF'
{ "scope": "module", "fields": { "mailQuota": { "description": "Quota.", "type": "integer", "requiredBy": [], "usedBy": ["general"] } } }
EOF
jq '.applicationModules += [{ "name": "mail2", "moduleJson": "src/someone/mail2/mail2.json" }]' \
    "${APP}/src/module-catalog.json" > "${WORK}/c.json" && mv "${WORK}/c.json" "${APP}/src/module-catalog.json"
why="$(tappaas_schema_file 2>&1 >/dev/null || true)"
grep -q "could not compose" <<<"${why}" && grep -q "mailQuota: .*mail/fields.json and .*mail2/fields.json" <<<"${why}" \
    && pass "a clash names the field and both files" || fail "the clash warning lacks the reason: ${why}"
jq -e '.fields.mailQuota.type == "string"' "${cache}" >/dev/null 2>&1 \
    && pass "…and the cache keeps its last good schema" || fail "the cache changed on a failed compose"

# The same field again, differing only in description and example: it composes.
sleep 1
jq '.fields.mailQuota = {"description": "Quota per mailbox.", "type": "string", "requiredBy": [], "usedBy": ["general"], "example": "2G"}' \
    "${APP}/src/someone/mail2/fields.json" > "${WORK}/f.json" && mv "${WORK}/f.json" "${APP}/src/someone/mail2/fields.json"
why="$(tappaas_schema_file 2>&1 >/dev/null || true)"
[[ -z "${why}" ]] && jq -e '.fields.mailQuota.description == "Per-user quota."' "${cache}" >/dev/null 2>&1 \
    && pass "the same rule in two modules composes, keeping the first" || fail "an agreeing redefinition did not compose: ${why}"

echo
echo "schema-cache: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
