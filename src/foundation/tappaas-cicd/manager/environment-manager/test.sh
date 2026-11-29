#!/usr/bin/env bash
#
# test.sh — tests for environment-manager (ADR-007 P3).
#
# FAST (default): non-disruptive, runs entirely on TEMP fixtures. Compiles the
#   TypeScript (tsc --noEmit on src + the unit tsconfig), runs the TS unit
#   tests, then drives the compiled `environment-manager validate` verb — the
#   native schema + reference gate that replaced validate-environment.sh —
#   over fixture trees: schema validation, the tlsCertRefid reject rule,
#   reference checks, plus the `add` minimal-set bootstrap and idempotency
#   (native since Phase 8.1 — create-minimal-environments.sh is retired).
# DEEP (TAPPAAS_TEST_DEEP=1): additionally read-only-validates the LIVE
#   config/environments (if present) against the schema. Never writes to live.
#
# Prints "Results: N passed, M failed"; exits 1 on any failure.
#
set -uo pipefail
# A run leaves nothing in /tmp: the suite runs once more inside a TMPDIR of
# its own, which this outer run removes when it ends (whatever traps the
# inner run sets, and however it ends). The temp files its tests make go there.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/environment-manager-test.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi
# No test reports to a live CMDB (ADR-040): the ones about reporting say so.
export TAPPAAS_CMDB=off

# Accept --deep as well as TAPPAAS_TEST_DEEP=1. Every gate below reads the
# variable, so exporting it here is all a flag needs to do — and exporting (not
# just setting) is what carries it into any suite this one dispatches. Without
# this, `test.sh --deep` silently ran the fast path.
for _a in "$@"; do [[ "${_a}" == "--deep" ]] && export TAPPAAS_TEST_DEEP=1; done


HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FOUNDATION_DIR="$(cd "${HERE}/../../.." && pwd)"
SCHEMA_DIR="${FOUNDATION_DIR}/schemas"

FIX="${HERE}/test/fixtures"

PASS=0
FAIL=0
ok()  { echo "  ok: $*"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $*"; FAIL=$((FAIL + 1)); }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/env-test.XXXXXX")"
DIST_TEST="${HERE}/dist-test"
cleanup() {
    [[ -n "${WORK:-}" && -d "$WORK" ]] && rm -rf -- "$WORK"
    [[ -n "${DIST_TEST:-}" && -d "$DIST_TEST" ]] && rm -rf -- "$DIST_TEST"
    return 0
}
trap cleanup EXIT INT TERM

run_ts() {
    # Run a command, preferring a tsc/node already on PATH, else nix-shell.
    if command -v tsc >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
        bash -c "$1"
    elif command -v nix-shell >/dev/null 2>&1; then
        nix-shell -p typescript nodejs_22 --run "$1"
    else
        return 127
    fi
}

# ===========================================================================
# A. TypeScript build + unit tests (compile once; the compiled CLI also
#    drives every validate test below — validate-environment.sh is retired).
# ===========================================================================
echo "== environment-manager TypeScript build + unit tests =="

EM_JS="${DIST_TEST}/manager/environment-manager/src/main.js"
UNIT_TSCONFIG="${HERE}/test/unit/tsconfig.json"
TS_OK=0
rm -rf -- "$DIST_TEST"
if run_ts "tsc --noEmit -p '${HERE}/tsconfig.json'" >/dev/null 2>&1; then
    ok "tsc --noEmit clean (src)"
else
    bad "tsc --noEmit reported type errors (src)"
fi
if run_ts "tsc -p '${UNIT_TSCONFIG}'" >/dev/null 2>&1; then
    ok "TypeScript unit tests compile"
    TS_OK=1
    # tsconfig rootDir is the tappaas-cicd root (shared lib/ts base), so the
    # compiled tree mirrors manager/environment-manager/ under dist-test.
    for t in config reconcile validate main cmdb-report; do
        if run_ts "node '${DIST_TEST}/manager/environment-manager/test/unit/${t}.test.js'" >/dev/null 2>&1; then
            ok "TypeScript ${t} unit tests pass"
        else
            bad "TypeScript ${t} unit tests FAILED"
        fi
    done
else
    bad "TypeScript unit tests failed to compile — validate CLI tests below cannot run"
fi

# Validate a file/dir quietly via the compiled `environment-manager validate`
# verb (the native schema + reference gate). $1 = config dir, $2 = target
# (default: $1/environments).
run_validate() {
    [[ "$TS_OK" == "1" ]] || return 1
    run_ts "node '${EM_JS}' validate --schema-dir '${SCHEMA_DIR}' --config-dir '$1' --quiet '${2:-$1/environments}'" >/dev/null 2>&1
}

# Seed the minimal environment set via the compiled `environment-manager add`
# (no positional <env> ⇒ bootstrap; create-minimal-environments.sh is retired —
# ADR-007 refactor Phase 8.1). $@ = the bootstrap flags (--name/--domain/
# --config-dir/--force), single-quoted into the run_ts command line.
run_bootstrap() {
    [[ "$TS_OK" == "1" ]] || return 1
    local cmd="node '${EM_JS}' add" a
    for a in "$@"; do cmd+=" '${a}'"; done
    run_ts "$cmd" >/dev/null 2>&1
}

echo ""
echo "== environment-manager FAST tests =="

# ---------------------------------------------------------------------------
# 0. Build a fixture config dir (zones.json + people org). The variant registry
#    (configuration.json) is retired (ADR-007 Phase D) — environments are the
#    only source. CFG provides the zone/ownerOrg targets the reference checks
#    below resolve against.
# ---------------------------------------------------------------------------
CFG="${WORK}/config"
mkdir -p "${CFG}/identities/organizations"
cp "${FIX}/zones.json" "${CFG}/zones.json"
cp "${FIX}/identities/organizations/test2.json" "${CFG}/identities/organizations/test2.json"

# ---------------------------------------------------------------------------
# 4. Schema REJECTS an authored tlsCertRefid
# ---------------------------------------------------------------------------
BADENV="${WORK}/badenv"
mkdir -p "$BADENV"
cat > "${BADENV}/evil.json" <<'JSON'
{
  "name": "evil",
  "displayName": "Evil",
  "ownerOrg": "test2",
  "domains": { "primary": "evil.example", "tlsCertRefid": "abc123" }
}
JSON
if run_validate "$CFG" "${BADENV}/evil.json"; then
    bad "schema/validator should REJECT an authored tlsCertRefid"
else
    ok "schema/validator REJECTS an authored tlsCertRefid"
fi

# 4b. tlsCertRefid at top level also rejected
cat > "${BADENV}/evil2.json" <<'JSON'
{
  "name": "evil2",
  "displayName": "Evil2",
  "ownerOrg": "test2",
  "tlsCertRefid": "topbeef"
}
JSON
if run_validate "$CFG" "${BADENV}/evil2.json"; then
    bad "schema should REJECT a top-level tlsCertRefid"
else
    ok "schema REJECTS a top-level tlsCertRefid"
fi

# ---------------------------------------------------------------------------
# 5. Reference checks catch a missing zone / dangling ownerOrg
# ---------------------------------------------------------------------------
cat > "${BADENV}/badzone.json" <<'JSON'
{ "name": "badzone", "displayName": "Bad Zone", "ownerOrg": "test2" }
JSON
if run_validate "$CFG" "${BADENV}/badzone.json"; then
    bad "should catch an environment no zone names"
else
    ok "catches an environment no zone names"
fi

# badorg has its zone, so only the organization is wrong
jq '. + {"badorgZone":{"type":"Service","vlantag":220,"bridge":"lan","environment":"badorg"}}' \
    "${CFG}/zones.json" > "${CFG}/zones.json.tmp" && mv "${CFG}/zones.json.tmp" "${CFG}/zones.json"
cat > "${BADENV}/badorg.json" <<'JSON'
{ "name": "badorg", "displayName": "Bad Org", "ownerOrg": "no-such-org" }
JSON
if run_validate "$CFG" "${BADENV}/badorg.json"; then
    bad "should catch ownerOrg referencing an unknown organization"
else
    ok "catches dangling ownerOrg reference"
fi

# ---------------------------------------------------------------------------
# 6. `add` bootstrap --name <N> produces mgmt + <N> (ADR-007 S6 N6)
# ---------------------------------------------------------------------------
CFG2="${WORK}/bootstrap"
mkdir -p "${CFG2}/identities/organizations"
cp "${FIX}/identities/organizations/test2.json" "${CFG2}/identities/organizations/test2.json"
cp "${FIX}/zones.json" "${CFG2}/zones.json"
# zones.json fixture has no 'acme' zone — add one naming the default env (as
# `network-manager init` writes it) so the default env validates.
jq '. + {"acme":{"type":"Service","vlantag":210,"bridge":"lan","environment":"acme","description":"acme (fixture)"}}' \
    "${CFG2}/zones.json" > "${CFG2}/zones.json.tmp" && mv "${CFG2}/zones.json.tmp" "${CFG2}/zones.json"
if run_bootstrap --name acme --config-dir "$CFG2"; then
    ok "environment-manager add --name acme (bootstrap) runs"
else
    bad "environment-manager add --name acme (bootstrap) should succeed"
fi
M="${CFG2}/environments/mgmt.json"
DD="${CFG2}/environments/acme.json"
[[ -f "$M" ]]  && ok "bootstrap produced mgmt.json"  || bad "expected mgmt.json"
[[ -f "$DD" ]] && ok "bootstrap produced acme.json (default env named after system)" || bad "expected acme.json"
[[ ! -f "${CFG2}/environments/default.json" ]] && ok "no literal default.json emitted" || bad "should not emit literal default.json"
if [[ -f "$DD" ]]; then
    [[ "$(jq -r '.name' "$DD")" == "acme" ]]         && ok "acme.json name=acme" || bad "acme.json name"
    [[ "$(jq -r 'has("network")' "$DD")" == "false" ]] && ok "acme.json names no zone (the zone names it)" || bad "acme.json still names a zone"
    [[ "$(jq -r '.ownerOrg' "$DD")" == "test2" ]]    && ok "acme.json ownerOrg <- site owner (test2)" || bad "acme.json ownerOrg"
fi
# --domain sets the default env's domains.primary (the site-native install path:
# site.json carries no domain, so install.sh passes --domain here).
if run_bootstrap --name acme --domain acme.example.net --config-dir "$CFG2" --force \
   && [[ "$(jq -r '.domains.primary' "$DD")" == "acme.example.net" ]]; then
    ok "add bootstrap --domain sets the default env domains.primary"
else
    bad "add bootstrap --domain should set the default env domains.primary"
fi
if [[ -f "$M" ]]; then
    [[ "$(jq -r 'has("network")' "$M")" == "false" ]] && ok "mgmt.json names no zone (the zone names it)" || bad "mgmt.json still names a zone"
    # mgmt takes the site domain on the same terms as the default environment:
    # without it every mgmt module resolves domain="" and network:proxy skips
    # the reverse-proxy reconcile, silently discarding a declared dependsOn
    # network:proxy + proxyPort. Publishing still needs a per-host DNS record
    # under dnsMode=per-service, so this is capability, not exposure.
    if [[ "$(jq -r '.domains.primary // ""' "$M")" == "acme.example.net" ]]; then
        ok "mgmt.json domains.primary follows --domain (same as default env)"
    else
        bad "mgmt.json domains.primary should follow --domain (got: $(jq -c '.domains // "absent"' "$M"))"
    fi
fi
if run_validate "$CFG2"; then
    ok "bootstrap environments validate"
else
    bad "bootstrap environments should validate"
fi

# 6b. --name omitted → derive from site.json '.defaultEnvironment' (#426; NOT .name)
CFG3="${WORK}/bootstrap-site"
mkdir -p "${CFG3}/identities/organizations"
cp "${FIX}/identities/organizations/test2.json" "${CFG3}/identities/organizations/test2.json"
cp "${CFG2}/zones.json" "${CFG3}/zones.json"   # has acme + base zones
# .name is the neutral site code; .defaultEnvironment names the default env (#426).
cat > "${CFG3}/site.json" <<'JSON'
{ "name": "acme-site1", "defaultEnvironment": "acme", "displayName": "Acme Site", "owner": "test2",
  "location": { "country": "NL", "timezone": "Europe/Amsterdam" },
  "repositories": [ { "name": "core", "url": "https://example/repo" } ] }
JSON
if run_bootstrap --config-dir "$CFG3"; then
    ok "add bootstrap derives name from site.json (no --name)"
else
    bad "add bootstrap should derive name from site.json"
fi
[[ -f "${CFG3}/environments/acme.json" ]] && ok "derived default env acme.json from site.json.defaultEnvironment" || bad "expected acme.json derived from site.json"
[[ "$(jq -r 'has("network")' "${CFG3}/environments/acme.json" 2>/dev/null)" == "false" ]] \
    && ok "derived acme.json names no zone" || bad "derived acme.json zone"

# 6c. idempotent re-run with --name does not clobber
acme_before="$(cat "$DD" 2>/dev/null || true)"
run_bootstrap --name acme --config-dir "$CFG2" || bad "add bootstrap --name re-run should succeed"
acme_after="$(cat "$DD" 2>/dev/null || true)"
[[ "$acme_before" == "$acme_after" ]] && ok "add bootstrap --name re-run did not clobber acme.json" || bad "re-run changed acme.json"

# ---------------------------------------------------------------------------
# 7. Idempotency: re-running the bootstrap does not error and does not clobber
# ---------------------------------------------------------------------------
mgmt_before="$(cat "$M" 2>/dev/null || true)"
run_bootstrap --name acme --config-dir "$CFG2" || bad "add bootstrap re-run should succeed"
mgmt_after="$(cat "$M" 2>/dev/null || true)"
[[ "$mgmt_before" == "$mgmt_after" ]] && ok "add bootstrap re-run did not clobber mgmt.json" || bad "re-run changed mgmt.json"

# ---------------------------------------------------------------------------
# 8. P3 example shapes validate (foo/bar/default/mgmt from the ADR)
# ---------------------------------------------------------------------------
EX="${WORK}/examples"
mkdir -p "${EX}/identities/organizations"
cp "${FIX}/zones.json" "${EX}/zones.json"
# add the orgs the examples reference + the example zones (foo, bar)
for o in test2 foo-company bar-company myOrg; do
    cat > "${EX}/identities/organizations/${o}.json" <<JSON
{ "name": "${o}", "type": "company", "displayName": "${o}", "owner": "lars" }
JSON
done
jq '. + {"foo":{"type":"Service","vlantag":201,"bridge":"lan","environment":"foo"},"bar":{"type":"Service","vlantag":202,"bridge":"lan"}}' \
    "${EX}/zones.json" > "${EX}/zones.json.tmp" && mv "${EX}/zones.json.tmp" "${EX}/zones.json"
mkdir -p "${EX}/environments"
cat > "${EX}/environments/mgmt.json" <<'JSON'
{ "name": "mgmt", "displayName": "Management", "ownerOrg": "myOrg" }
JSON
cat > "${EX}/environments/foo.json" <<'JSON'
{ "name": "foo", "displayName": "Foo Company", "ownerOrg": "foo-company",
  "domains": { "primary": "foo-company.nl", "aliases": ["foocompany.com"], "aliasMode": "redirect" },
  "dataResidency": "eu-only",
  "backup": { "retention": "7y" }, "legal": { "processor": "myOrg BV" } }
JSON
if run_validate "$EX"; then
    ok "ADR P3 example environments (mgmt+foo) validate"
else
    bad "ADR P3 example environments should validate"
fi

# ---------------------------------------------------------------------------
# DEEP: read-only validate the LIVE config/environments if present
# ---------------------------------------------------------------------------
echo ""
echo "== environment-manager DEEP tests =="
if [[ "${TAPPAAS_TEST_DEEP:-0}" != "1" ]]; then
    echo "  SKIP: deep tier (set TAPPAAS_TEST_DEEP=1 to read-only-validate live config/environments)"
else
    LIVE="${TAPPAAS_CONFIG:-/home/tappaas/config}"
    if [[ -d "${LIVE}/environments" ]] && compgen -G "${LIVE}/environments/*.json" >/dev/null; then
        if run_validate "$LIVE"; then
            ok "live config/environments validate (read-only)"
        else
            bad "live config/environments did not validate"
        fi
    else
        echo "  SKIP: no live config/environments yet (migration not run on this host)"
    fi
fi

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]] || exit 1
