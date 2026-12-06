#!/usr/bin/env bash
#
# test-metrics-check.sh — offline tests for the logging:metrics check
# (test-service.sh): with no series from PBS, an untrusted certificate on the
# PBS host is named as the cause; a trusted one leaves the plain message.
# The store, the PBS host and the toolbox are fakes.
#
# Usage: test-metrics-check.sh   (prints "Results: N passed, M failed"; exit 1 on fail)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "${HERE}/../../../tappaas-cicd/lib" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/bin" "${T}/config" "${T}/cred"

cat > "${T}/bin/common-install-routines.sh" <<'SH'
BL='' CL='' GN='' YW='' RD=''
info()  { echo "$*"; }; debug() { :; }; warn() { echo "warn: $*"; }
error() { echo "error: $*"; }; die() { error "$@"; exit 1; }
read_module_config() { cat "${CONFIG_DIR}/$1.json"; }
SH
# The real library, with the store and the PBS host faked.
cat > "${T}/metrics-lib.sh" <<SH
. "${LIB}/metrics-shipping.sh"
metrics_curl_admin() { echo '{"data":{"result":[]}}'; }
fake_pbs() { [[ "\${*: -1}" == *ssl_verify_result* ]] && printf '%s' "\$(cat "${T}/verify")"; return 0; }
METRICS_NODE_SSH=fake_pbs
SH
export TAPPAAS_BIN="${T}/bin" CONFIG_DIR="${T}/config" METRICS_SHIPPING_LIB="${T}/metrics-lib.sh" \
       LOG_SHIPPING_CRED_DIR="${T}/cred" LOG_SHIPPING_ADMIN_FILE="${T}/admin"
echo '{}' > "${T}/config/site.json"
echo '{}' > "${T}/config/logging.json"
echo '{"moduleSource":"foundation/backup","kind":"application","vmname":"backup","placementState":"node","node":"tappaas2"}' > "${T}/config/backup.json"

pass=0; fail=0
has() { if [[ "$1" == *"$2"* ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $3 (got '$1')"; fi; }

echo 19 > "${T}/verify"
out="$(bash "${HERE}/test-service.sh" backup 2>&1)"; rc=$?
has "${out}" "the PBS host tappaas2.mgmt.internal does not trust the metrics store's certificate (TLS verify result 19)" "an untrusted CA is named"
has "rc=${rc}" "rc=1" "…and the check fails"

echo 0 > "${T}/verify"
out="$(bash "${HERE}/test-service.sh" backup 2>&1)"; rc=$?
has "${out}" "no series from host=backup" "a trusted CA: the plain no-series message"
has "rc=${rc}" "rc=1" "…and the check fails"

: > "${T}/verify"
out="$(bash "${HERE}/test-service.sh" backup 2>&1)"
has "${out}" "no series from host=backup" "the probe could not run: the plain no-series message"

# A backup that is only a placeholder (no PBS anywhere) sends nothing: not a failure.
echo '{"moduleSource":"foundation/backup","kind":"application","vmname":"backup","placementState":"shim"}' > "${T}/config/backup.json"
out="$(bash "${HERE}/test-service.sh" backup 2>&1)"; rc=$?
has "${out}" "placeholder with no backup server yet" "a placeholder backup: nothing expected"
has "rc=${rc}" "rc=0" "…and the check passes"

echo "Results: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
