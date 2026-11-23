#!/usr/bin/env bash
#
# Unit tests for the token file of forgejo's services (service-lib.sh): one
# file per Forgejo instance, picked from the consumer's environment, and the
# shared file of before taken over by the instance that accepts its token.
# Forgejo is replaced by stubs: fsvc_api accepts a token made for the instance
# it is asked, forgejo_run issues one and counts it.
#
# Usage: ./test-service-lib.sh   (exit 0 = all passed)
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
info() { :; }; warn() { :; }; debug() { :; }
die() { echo "die: $*" >&2; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/fsvctok.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT
export CONFIG_DIR="${TMP}/config" FSVC_SECRETS_DIR="${TMP}/secrets"
mkdir -p "${CONFIG_DIR}" "${FSVC_SECRETS_DIR}"
ISSUED="${TMP}/issued"; : > "${ISSUED}"

# shellcheck source=service-lib.sh disable=SC1091
. "${SCRIPT_DIR}/service-lib.sh"

mod() { jq -n --arg v "$1" --arg e "$2" '{vmname: $v, zone0: "srv", environment: $e}' > "${CONFIG_DIR}/$1.json"; }
mod forgejo rossen; mod forgejo-tappaas tappaas
mod lazysite rossen; mod vikunja-tappaas tappaas
resolve_provider_module() { [[ "$2" == tappaas ]] && echo forgejo-tappaas || echo forgejo; }
fsvc_api() { [[ "${TOKEN}" == "tok:${PROVIDER_MODULE}:"* ]]; }
forgejo_run() { cat >/dev/null; echo "${PROVIDER_MODULE}" >> "${ISSUED}"; echo "tok:${PROVIDER_MODULE}:$(wc -l < "${ISSUED}" | tr -d ' ')"; }

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (exp '$2' got '$3')"; FAIL=$((FAIL+1)); fi; }
issued() { wc -l < "${ISSUED}" | tr -d ' '; }
run() { fsvc_init "$1"; fsvc_token; }
S="${FSVC_SECRETS_DIR}"
keep() { printf '%s' "$1" > "$2"; printf '%s' "${FSVC_SCOPES}" > "$2.scopes"; }

echo "path per instance"
fsvc_init lazysite;        ck "rossen consumer"  "${S}/forgejo-sites.forgejo.token" "${FSVC_TOKEN_FILE}"
fsvc_init vikunja-tappaas; ck "tappaas consumer" "${S}/forgejo-sites.forgejo-tappaas.token" "${FSVC_TOKEN_FILE}"
ck "fsvc_token_file" "${S}/forgejo-sites.x.token" "$(fsvc_token_file x)"

echo "the shared file goes to the instance that accepts it"
keep "tok:forgejo-tappaas:old" "${S}/forgejo-sites.token"
run lazysite   # forgejo refuses it: a new token, the shared file stays
ck "forgejo issued one" "1" "$(issued)"
ck "forgejo's own file" "tok:forgejo:1" "$(cat "${S}/forgejo-sites.forgejo.token")"
ck "shared file kept" "tok:forgejo-tappaas:old" "$(cat "${S}/forgejo-sites.token" 2>/dev/null)"
run vikunja-tappaas   # forgejo-tappaas accepts it: taken over, nothing issued
ck "forgejo-tappaas issued none" "1" "$(issued)"
ck "forgejo-tappaas took it over" "tok:forgejo-tappaas:old" "$(cat "${S}/forgejo-sites.forgejo-tappaas.token")"
ck "its scopes moved too" "${FSVC_SCOPES}" "$(cat "${S}/forgejo-sites.forgejo-tappaas.token.scopes")"
ck "shared file gone" "no" "$([[ -e "${S}/forgejo-sites.token" ]] && echo yes || echo no)"

echo "a second run in each environment issues nothing"
run lazysite; run vikunja-tappaas; run lazysite
ck "still one issued" "1" "$(issued)"
ck "two files" "2" "$(find "${S}" -name 'forgejo-sites.*.token' | wc -l | tr -d ' ')"

echo "a token missing a scope is replaced"
printf '%s' "write:repository" > "${S}/forgejo-sites.forgejo.token.scopes"
run lazysite
ck "replaced" "2" "$(issued)"; ck "new token kept" "tok:forgejo:2" "$(cat "${S}/forgejo-sites.forgejo.token")"

echo "fsvc_saved_token (delete and test read without checking)"
rm -f "${S}"/forgejo-sites.*
keep "tok:forgejo:shared" "${S}/forgejo-sites.token"
fsvc_saved_token forgejo; ck "falls back to the shared file" "tok:forgejo:shared" "${TOKEN}"
keep "tok:forgejo:own" "${S}/forgejo-sites.forgejo.token"
fsvc_init lazysite; fsvc_saved_token; ck "own file first" "tok:forgejo:own" "${TOKEN}"
rm -f "${S}"/forgejo-sites.*
fsvc_saved_token forgejo; ck "none kept: non-zero" "1" "$?"
ck "none kept: TOKEN empty" "" "${TOKEN}"

echo; echo "passed ${PASS}, failed ${FAIL}"
[[ ${FAIL} -eq 0 ]]
