#!/usr/bin/env bash
#
# test-unbound-prune.sh — unit tests for the per-name Unbound helpers in
# common-install-routines.sh.
#
# Stubs `unbound-manager` on PATH and asserts:
#   - unbound_prune_host_override deletes <host>.<zone> when it exists, is a
#     no-op when absent or on an empty host, and never deletes a '*' row;
#   - unbound_set_inside_name writes the name's own record, and on a site with a
#     leftover '*' record retires it first (deepest first), never writing the
#     name below a '*' that stays;
#   - unbound_prune_owned removes only the record carrying the owner's
#     description.
#
# Never touches the live firewall or the cluster.
#
# Usage: test-unbound-prune.sh
# Prints "Results: N passed, M failed"; exits 1 on any failure.
#
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${HERE}/common-install-routines.sh"

PASS=0
FAIL=0
ok()  { echo "  ok: $*";   PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $*"; FAIL=$((FAIL + 1)); }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/unbound-prune.XXXXXX")"
cleanup() { [[ -n "${WORK:-}" && -d "$WORK" ]] && rm -rf -- "$WORK"; return 0; }
trap cleanup EXIT INT TERM

# ── Stub unbound-manager on PATH ─────────────────────────────────────
# `list` prints a header + one row per FIXTURE line (host<TAB>zone[<TAB>desc]),
# read from $FIXTURE_FILE when set (retire-wildcard then rewrites it), else from
# $FIXTURE; `delete <host> <zone>` appends "<host> <zone>" to DELETED_LOG; `add`
# and `retire-wildcard` append their arguments to CALLS_LOG and exit ADD_RC /
# RETIRE_RC. Flags are ignored.
export DELETED_LOG="${WORK}/deleted.log" CALLS_LOG="${WORK}/calls.log"
: > "${DELETED_LOG}"
mkdir -p "${WORK}/bin"
cat > "${WORK}/bin/unbound-manager" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
sub=""
args=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-ssl-verify|--from-caddy) shift ;;
        --port) shift 2 ;;
        --name|--description) args+=("$1" "$2"); shift 2 ;;
        *) if [[ -z "${sub}" ]]; then sub="$1"; else args+=("$1"); fi; shift ;;
    esac
done
case "${sub}" in
    list)
        printf '%-20s %-28s %-6s %-16s %s\n' "HOST" "DOMAIN" "TYPE" "VALUE" "DESCRIPTION"
        fx="${FIXTURE:-}"
        [[ -n "${FIXTURE_FILE:-}" ]] && fx="$(cat "${FIXTURE_FILE}")"
        if [[ -n "${fx}" ]]; then
            while IFS=$'\t' read -r h z d; do
                [[ -z "${h}" ]] && continue
                printf '%-20s %-28s %-6s %-16s %s\n' "${h}" "${z}" "A" "10.6.0.1" "${d:-stub}"
            done <<< "${fx}"
        fi
        ;;
    add)
        echo "ADD ${args[*]}" >> "${CALLS_LOG}"
        exit "${ADD_RC:-0}"
        ;;
    retire-wildcard)
        echo "RETIRE ${args[*]}" >> "${CALLS_LOG}"
        [[ "${RETIRE_RC:-0}" -ne 0 ]] && { echo "ERROR: stub refused"; exit "${RETIRE_RC}"; }
        if [[ -n "${FIXTURE_FILE:-}" ]]; then
            awk -F'\t' -v d="${args[0]}" '!($1 == "*" && $2 == d)' "${FIXTURE_FILE}" > "${FIXTURE_FILE}.new"
            mv "${FIXTURE_FILE}.new" "${FIXTURE_FILE}"
        fi
        echo "Retired *.${args[0]}: 1 record(s) written"
        ;;
    delete)
        printf '%s %s\n' "${args[0]:-}" "${args[1]:-}" >> "${DELETED_LOG}"
        ;;
esac
STUB
chmod +x "${WORK}/bin/unbound-manager"
export PATH="${WORK}/bin:${PATH}"

# Source the library under test (no $1 → no module JSON auto-load).
# shellcheck source=common-install-routines.sh disable=SC1091
. "${LIB}"

# ── Test 1: prunes an existing per-service override ───────────────────
: > "${DELETED_LOG}"
export FIXTURE=$'*\tmakerfloss.eu\nidentity\tmakerfloss.eu'
unbound_prune_host_override "identity" "makerfloss.eu" >/dev/null 2>&1
if grep -qx "identity makerfloss.eu" "${DELETED_LOG}"; then
    ok "prunes stale identity.makerfloss.eu"
else
    bad "did not prune existing identity.makerfloss.eu (log: $(cat "${DELETED_LOG}"))"
fi

# ── Test 2: no-op when the record is absent ──────────────────────────
: > "${DELETED_LOG}"
export FIXTURE=$'*\tmakerfloss.eu'
unbound_prune_host_override "identity" "makerfloss.eu" >/dev/null 2>&1
if [[ ! -s "${DELETED_LOG}" ]]; then
    ok "no-op when the record is absent"
else
    bad "deleted despite absent record: $(cat "${DELETED_LOG}")"
fi

# ── Test 3: never deletes the '*' wildcard ───────────────────────────
: > "${DELETED_LOG}"
export FIXTURE=$'*\tmakerfloss.eu'
unbound_prune_host_override "*" "makerfloss.eu" >/dev/null 2>&1
if [[ ! -s "${DELETED_LOG}" ]]; then
    ok "never deletes the '*' wildcard"
else
    bad "deleted the '*' wildcard: $(cat "${DELETED_LOG}")"
fi

# ── Test 4: empty host is a no-op ────────────────────────────────────
: > "${DELETED_LOG}"
unbound_prune_host_override "" "makerfloss.eu" >/dev/null 2>&1
if [[ ! -s "${DELETED_LOG}" ]]; then
    ok "empty host is a no-op"
else
    bad "deleted on empty host: $(cat "${DELETED_LOG}")"
fi

# ── unbound_set_inside_name ──────────────────────────────────────────
unset FIXTURE
export FIXTURE_FILE="${WORK}/fixture"
setup() { printf '%s\n' "$@" > "${FIXTURE_FILE}"; : > "${CALLS_LOG}"; : > "${DELETED_LOG}"; }

# No wildcard: just the name's own record.
setup $'cloud\texample.org'
if unbound_set_inside_name "mail.example.org" "10.6.0.20" "TAPPaaS: mail natDomain" >/dev/null 2>&1 \
   && [[ "$(cat "${CALLS_LOG}")" == "ADD mail example.org 10.6.0.20 --description TAPPaaS: mail natDomain" ]]; then
    ok "no wildcard: writes the name's own record, nothing else"
else
    bad "no-wildcard write: $(cat "${CALLS_LOG}")"
fi

# A leftover '*': retired first (with the name), then the record is written.
setup $'*\texample.org' $'auth\texample.org'
unbound_set_inside_name "cloud.example.org" "10.6.0.1" "TAPPaaS: nextcloud" >/dev/null 2>&1
if [[ "$(sed -n 1p "${CALLS_LOG}")" == "RETIRE example.org --name cloud.example.org" \
   && "$(sed -n 2p "${CALLS_LOG}")" == "ADD cloud example.org 10.6.0.1 --description TAPPaaS: nextcloud" ]]; then
    ok "a leftover wildcard is retired before the name's record is written"
else
    bad "retire-then-add order: $(cat "${CALLS_LOG}")"
fi

# Nested wildcards: deepest first, then the parent.
setup $'*\texample.org' $'*\tdemo.example.org'
unbound_set_inside_name "svc.demo.example.org" "10.6.0.1" "TAPPaaS: svc" >/dev/null 2>&1
if [[ "$(grep -c '^RETIRE' "${CALLS_LOG}")" == "2" \
   && "$(sed -n 1p "${CALLS_LOG}")" == "RETIRE demo.example.org --name svc.demo.example.org" \
   && "$(sed -n 2p "${CALLS_LOG}")" == "RETIRE example.org --name svc.demo.example.org" ]]; then
    ok "nested wildcards are retired deepest first"
else
    bad "nested retire: $(cat "${CALLS_LOG}")"
fi

# A wildcard elsewhere is not touched.
setup $'*\texample.com'
unbound_set_inside_name "cloud.example.org" "10.6.0.1" "x" >/dev/null 2>&1
if ! grep -q '^RETIRE' "${CALLS_LOG}"; then
    ok "a wildcard of another domain is left alone"
else
    bad "retired an unrelated wildcard: $(cat "${CALLS_LOG}")"
fi

# A retirement that fails: no record is written below the wildcard (fatal to Unbound).
setup $'*\texample.org'
if ! RETIRE_RC=1 unbound_set_inside_name "cloud.example.org" "10.6.0.1" "x" >/dev/null 2>&1 \
   && ! grep -q '^ADD' "${CALLS_LOG}"; then
    ok "a failed retirement writes nothing and reports failure"
else
    bad "wrote below a wildcard that stayed: $(cat "${CALLS_LOG}")"
fi

# A failed add is reported.
setup ""
if ! ADD_RC=1 unbound_set_inside_name "cloud.example.org" "10.6.0.1" "x" >/dev/null 2>&1; then
    ok "a failed add is reported"
else
    bad "a failed add returned success"
fi

# ── unbound_prune_owned ──────────────────────────────────────────────
setup $'mail\texample.org\tTAPPaaS: mail natDomain' $'cloud\texample.org\tTAPPaaS: nextcloud'
unbound_prune_owned "mail" "example.org" "TAPPaaS: mail natDomain" >/dev/null 2>&1
unbound_prune_owned "cloud" "example.org" "TAPPaaS: mail natDomain" >/dev/null 2>&1
if [[ "$(cat "${DELETED_LOG}")" == "mail example.org" ]]; then
    ok "unbound_prune_owned removes only the owner's record"
else
    bad "owned prune: $(cat "${DELETED_LOG}")"
fi

echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
