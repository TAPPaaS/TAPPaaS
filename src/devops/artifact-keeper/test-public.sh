#!/usr/bin/env bash
# TAPPaaS Module: artifact-keeper — what the internet reaches
#
# Run from OUTSIDE the site (another site's cicd, a VPS, a laptop on a phone
# hotspot): from inside, the site's zones are allowed everything and nothing
# here proves the paths-only rule. Needs bash and curl, nothing of TAPPaaS.
#
# Usage: ./test-public.sh <https://name> <public-file-path> <private-file-path> [<sha256>]
#   <public-file-path>   a file in the public repository, e.g. /general/tappaas-images/canary.txt
#   <private-file-path>  a file in the private repository, e.g. /general/tappaas-private/canary.txt
#   <sha256>             the public file's SHA-256, checked on the download (optional)
#   AK_TOKEN             a token that may read the private repository (optional:
#                        without it the token download is skipped)
#
# Prints a line per check and, last, "Refused anonymous private download: HTTP <code>".

set -uo pipefail

BASE="${1:?usage: $0 <https://name> <public-file-path> <private-file-path> [<sha256>]}"
PUB="${2:?public file path missing}"
PRIV="${3:?private file path missing}"
SHA="${4:-}"
BASE="${BASE%/}"

PASSED=0; FAILED=0
pass() { printf '  \033[32m✓\033[0m %s\n' "$1"; PASSED=$((PASSED + 1)); }
fail() { printf '  \033[31m✗\033[0m %s\n' "$1"; FAILED=$((FAILED + 1)); }
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 30 "$@"; }
TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT

echo "What the internet reaches on ${BASE}"

# 1. The public file, anonymously, intact.
c="$(curl -s -o "${TMP}/pub" -w '%{http_code}' --max-time 300 "${BASE}${PUB}")"
if [[ "${c}" == 200 ]]; then
    pass "anonymous download of the public file (${PUB}): 200"
    if [[ -n "${SHA}" ]]; then
        have="$( (sha256sum "${TMP}/pub" 2>/dev/null || shasum -a 256 "${TMP}/pub") | awk '{print $1}')"
        [[ "${have}" == "$(tr '[:upper:]' '[:lower:]' <<<"${SHA}")" ]] && pass "its SHA-256 matches" || fail "its SHA-256 is ${have}, not ${SHA}"
    fi
else
    fail "anonymous download of the public file answers ${c}"
fi

# 2. The private file, anonymously: refused (the code is recorded).
PRIV_CODE="$(code "${BASE}${PRIV}")"
[[ "${PRIV_CODE}" == 401 || "${PRIV_CODE}" == 403 || "${PRIV_CODE}" == 404 ]] \
    && pass "anonymous download of the private file is refused (${PRIV_CODE})" \
    || fail "anonymous download of the private file answers ${PRIV_CODE}"

# 3. The private file with a token.
if [[ -n "${AK_TOKEN:-}" ]]; then
    c="$(code -H "Authorization: Bearer ${AK_TOKEN}" "${BASE}${PRIV}")"
    [[ "${c}" == 200 ]] && pass "token download of the private file: 200" || fail "token download of the private file answers ${c}"
    c="$(code -X PUT --data-binary x -H "Authorization: Bearer ${AK_TOKEN}" "${BASE}${PRIV%/*}/test-public-write")"
    [[ "${c}" == 403 ]] && pass "a write with the token on a download path is refused (403)" || fail "a write on a download path answers ${c}"
    key="${PRIV#/general/}"; key="${key%%/*}"
    c="$(code -X PUT --data-binary x -H "Authorization: Bearer ${AK_TOKEN}" "${BASE}/api/v1/repositories/${key}/artifacts/test-public-write")"
    [[ "${c}" == 403 ]] && pass "an upload through the API with the token is refused (403)" || fail "an upload through the API answers ${c}"
else
    echo "  - token download skipped (no AK_TOKEN)"
fi

# 4. Everything else answers 403: the UI, the API, sign-in, other protocols.
for p in / /login /api/v1/repositories /api/v1/auth/sso/providers /api/v1/admin/settings/system /v2/ /pypi/x/simple/ /general/other/x /health; do
    c="$(code "${BASE}${p}")"
    [[ "${c}" == 403 ]] && pass "${p} answers 403" || fail "${p} answers ${c}"
done
c="$(code -X POST -H 'content-type: application/json' -d '{"username":"admin","password":"x"}' "${BASE}/api/v1/auth/login")"
[[ "${c}" == 403 ]] && pass "the password sign-in answers 403" || fail "the password sign-in answers ${c}"
# The built-in admin's password on a public path never reaches Artifact Keeper
# (a wrong one here would count towards locking the account).
c="$(code -u 'admin:not-the-password' "${BASE}${PUB}")"
[[ "${c}" == 403 ]] && pass "the built-in admin's password on a public path answers 403" || fail "the admin's password on a public path answers ${c}"

echo ""
echo "Refused anonymous private download: HTTP ${PRIV_CODE}"
echo "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
