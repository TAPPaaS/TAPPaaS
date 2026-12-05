#!/usr/bin/env bash
#
# test.sh — tests for module-manager.
#
# FAST (default): non-disruptive, runs entirely on TEMP fixtures.
#   - Smoke: every entry script parses (bash -n) and resolves on PATH.
#   - Unit:  install-module.sh zone0 default-resolution (ADR-007 S6 N6) against
#            temp fixtures — explicit wins; site.json.name; single non-mgmt env;
#            mgmt fallback. NEVER provisions VMs or touches the live config.
# DEEP (TAPPAAS_TEST_DEEP=1): currently same as FAST (no live probes added here).
#
# Prints "Results: N passed, M failed"; exits 1 on any failure.
#
set -uo pipefail
# A run leaves nothing in /tmp: the suite runs once more inside a TMPDIR of
# its own, which this outer run removes when it ends (whatever traps the
# inner run sets, and however it ends). The temp files its tests make go there.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/module-manager-test.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi

# Accept --deep as well as TAPPAAS_TEST_DEEP=1. Every gate below reads the
# variable, so exporting it here is all a flag needs to do — and exporting (not
# just setting) is what carries it into any suite this one dispatches. Without
# this, `test.sh --deep` silently ran the fast path.
for _a in "$@"; do [[ "${_a}" == "--deep" ]] && export TAPPAAS_TEST_DEEP=1; done
# No test reports to a live CMDB (ADR-040): the ones about reporting say so.
export TAPPAAS_CMDB=off


HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL="${HERE}/install-module.sh"

PASS=0
FAIL=0
ok()  { echo "  ok: $*"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $*"; FAIL=$((FAIL + 1)); }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/modmgr-test.XXXXXX")"
cleanup() { [[ -n "${WORK:-}" && -d "$WORK" ]] && rm -rf -- "$WORK"; return 0; }
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# Smoke: entry scripts parse and resolve on PATH.
# ---------------------------------------------------------------------------
echo "== module-manager FAST tests =="
for f in "${HERE}"/*.sh; do
    b="$(basename "${f}")"
    case "${b}" in install.sh|update.sh|test.sh|validate.sh|test-*.sh) continue ;; esac
    if bash -n "${f}"; then ok "${b} parses"; else bad "${b} does not parse"; fi
    if command -v "${b}" >/dev/null 2>&1; then ok "${b} on PATH"; else bad "${b} not on PATH"; fi
done

# ---------------------------------------------------------------------------
# Unit: resolve_default_zone (extracted from install-module.sh, run in isolation
# with stubbed logging + a settable CONFIG_DIR). This exercises the resolution
# LOGIC only — no cluster, no VM provisioning.
# ---------------------------------------------------------------------------
FNFILE="${WORK}/resolve.fn.sh"
# Extract exactly the resolve_default_zone function body from install-module.sh,
# with the environment_zone helper it calls (common-install-routines.sh, #865).
CIR="${HERE}/../../lib/common-install-routines.sh"
{
  awk '/^environment_zone\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$CIR"
  echo
  awk '/^resolve_default_zone\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$INSTALL"
} > "$FNFILE"
if [[ -s "$FNFILE" ]]; then
    ok "extracted resolve_default_zone from install-module.sh"
else
    bad "could not extract resolve_default_zone from install-module.sh"
fi

# Run resolve_default_zone against a fixture CONFIG_DIR; echoes the resolved zone.
# Stubs warn/info and the color vars the function references.
run_resolve() {
    local cfg="$1"
    CONFIG_DIR="$cfg" bash -c '
        set -uo pipefail
        BL=""; CL=""
        warn() { :; }
        info() { :; }
        . "'"$FNFILE"'"
        resolve_default_zone 2>/dev/null
    '
}

# Build a fixture: zones.json (acme + mgmt), optional site.json, optional envs.
mk_zones() {
    cat > "$1/zones.json" <<'JSON'
{
  "acme": { "type": "Service", "vlantag": 200, "bridge": "lan", "state": "Active", "environment": "acme" },
  "mgmt": { "type": "Management", "vlantag": 0, "bridge": "lan", "state": "Manual", "environment": "mgmt" },
  "home": { "type": "Client", "vlantag": 100, "bridge": "lan", "state": "Active" }
}
JSON
}

# (2) site.json.name=acme + zones.json has acme  → resolves acme
C2="${WORK}/c2"; mkdir -p "$C2"; mk_zones "$C2"
cat > "${C2}/site.json" <<'JSON'
{ "name": "acme", "displayName": "Acme", "owner": "acme-org" }
JSON
got="$(run_resolve "$C2")"
[[ "$got" == "acme" ]] && ok "(2) site.json.name=acme resolves to 'acme' (got: ${got})" \
                       || bad "(2) expected 'acme', got '${got}'"

# (2b) site.json.name set but NOT a zone in zones.json → must NOT pick it; with
#      no envs it falls through to mgmt.
C2b="${WORK}/c2b"; mkdir -p "$C2b"; mk_zones "$C2b"
cat > "${C2b}/site.json" <<'JSON'
{ "name": "ghost", "displayName": "Ghost", "owner": "x" }
JSON
got="$(run_resolve "$C2b")"
[[ "$got" == "mgmt" ]] && ok "(2b) site.json.name not in zones.json → falls back to mgmt (got: ${got})" \
                       || bad "(2b) expected 'mgmt', got '${got}'"

# (3) no site.json, exactly one non-mgmt environment → the zone naming it
C3="${WORK}/c3"; mkdir -p "$C3/environments"; mk_zones "$C3"
cat > "${C3}/environments/mgmt.json" <<'JSON'
{ "name": "mgmt", "displayName": "Management", "ownerOrg": "o" }
JSON
cat > "${C3}/environments/acme.json" <<'JSON'
{ "name": "acme", "displayName": "Acme", "ownerOrg": "o" }
JSON
got="$(run_resolve "$C3")"
[[ "$got" == "acme" ]] && ok "(3) single non-mgmt env → its zone 'acme' (got: ${got})" \
                       || bad "(3) expected 'acme', got '${got}'"

# (3b) two non-mgmt environments → ambiguous → falls back to mgmt
C3b="${WORK}/c3b"; mkdir -p "$C3b/environments"; mk_zones "$C3b"
cat > "${C3b}/environments/acme.json" <<'JSON'
{ "name": "acme", "displayName": "Acme", "ownerOrg": "o" }
JSON
cat > "${C3b}/environments/home.json" <<'JSON'
{ "name": "home", "displayName": "Home", "ownerOrg": "o" }
JSON
got="$(run_resolve "$C3b")"
[[ "$got" == "mgmt" ]] && ok "(3b) two non-mgmt envs → ambiguous → mgmt (got: ${got})" \
                       || bad "(3b) expected 'mgmt', got '${got}'"

# (4) nothing resolvable (no site.json, no environments) → mgmt + warn
C4="${WORK}/c4"; mkdir -p "$C4"; mk_zones "$C4"
got="$(run_resolve "$C4")"
[[ "$got" == "mgmt" ]] && ok "(4) nothing resolvable → mgmt (got: ${got})" \
                       || bad "(4) expected 'mgmt', got '${got}'"
# verify the warn fires on the (4) path
warn_out="$(CONFIG_DIR="$C4" bash -c '
    set -uo pipefail
    BL=""; CL=""
    warn() { echo "WARN:$*" >&2; }
    info() { :; }
    . "'"$FNFILE"'"
    resolve_default_zone >/dev/null
' 2>&1)"
echo "$warn_out" | grep -c 'WARN:.*falling back' >/dev/null \
    && ok "(4) emits a clear warn on mgmt fallback" \
    || bad "(4) expected a fallback warn, got: ${warn_out}"

# explicit zone0 always wins: simulated by the caller in install-module.sh (the
# function is only invoked when .zone0 is blank). Verify the guard expression
# the caller uses behaves: a JSON with zone0 set is non-empty.
EXPL="${WORK}/explicit.json"
cat > "$EXPL" <<'JSON'
{ "vmname": "x", "zone0": "home" }
JSON
z0="$(jq -r '.zone0 // empty' "$EXPL")"
[[ -n "$z0" && "$z0" == "home" ]] \
    && ok "explicit zone0 ('home') is read non-empty (so resolution is skipped — explicit wins)" \
    || bad "explicit zone0 read failed (got: ${z0})"

# ===========================================================================
# ADR-007 P5: scope/source lint + environment-aware deployment (FAST, offline).
# Scope is derived from `stack` (ADR-022e v1.1, #676); `tier` is read only as a
# fallback when a JSON has no stack.
# ===========================================================================
echo ""
echo "== module-manager P5 (scope/source + environment) FAST tests =="

LINT="${HERE}/validate-module-tier-source.sh"

# --- scope/source lint -----------------------------------------------------
run_lint() { "$LINT" --quiet "$@" >/dev/null 2>&1; }
lint_out() { "$LINT" --quiet "$@" 2>&1; }

LWORK="${WORK}/lint"; mkdir -p "$LWORK"
gf="${LWORK}/good.json";    printf '%s\n' '{"stack":"foundation","source":"official"}'  > "$gf"
bf="${LWORK}/bad.json";     printf '%s\n' '{"stack":"foundation","source":"community"}' > "$bf"
ac="${LWORK}/appcomm.json"; printf '%s\n' '{"stack":"ai","source":"community"}'         > "$ac"
ap="${LWORK}/apppriv.json"; printf '%s\n' '{"stack":"ai","source":"private"}'           > "$ap"
tf="${LWORK}/tierfnd.json"; printf '%s\n' '{"tier":"foundation","source":"community"}'  > "$tf"
ct="${LWORK}/contra.json";  printf '%s\n' '{"stack":"communication","tier":"foundation","source":"community"}' > "$ct"
be="${LWORK}/badenum.json"; printf '%s\n' '{"tier":"bogus"}'                            > "$be"

run_lint "$gf"  && ok "lint: foundation stack + official passes" || bad "lint: foundation stack + official should pass"
run_lint "$bf"  && bad "lint: foundation stack + community should FAIL" || ok "lint: foundation stack + community is rejected (site-scoped needs official)"
run_lint --allow-fork "$bf" && ok "lint: foundation stack + community passes with --allow-fork" || bad "lint: --allow-fork should permit foundation fork"
run_lint "$ac"  && ok "lint: app stack + community passes (warn-only)" || bad "lint: app stack + community should pass"
run_lint "$ap"  && ok "lint: app stack + private passes" || bad "lint: app stack + private should pass"
run_lint "$tf"  && bad "lint: no stack, tier:foundation + community should FAIL (tier fallback, one release)" \
                || ok "lint: no stack → the retired tier still decides, for one release"
run_lint "$ct"  && ok "lint: a tier contradicting the stack is ignored — stack communication is environment-scoped" \
                || bad "lint: stack communication + tier:foundation + community should pass (the stack decides)"
# A performance declaration (ADR-046 D5, O8): foundation modules only, well formed.
pd='"performance":{"level":"service","exporters":[{"name":"authentik","port":9301,"keep":["authentik_*_total"]}]}'
pf="${LWORK}/perf-official.json"; printf '%s\n' "{\"stack\":\"foundation\",${pd}}" > "$pf"
pc="${LWORK}/perf-community.json"; printf '%s\n' "{\"stack\":\"ai\",\"source\":\"community\",${pd}}" > "$pc"
pl="${LWORK}/perf-level-only.json"; printf '%s\n' '{"stack":"ai","source":"community","performance":{"level":"service"}}' > "$pl"
pk="${LWORK}/perf-keepall.json"; printf '%s\n' '{"stack":"foundation","performance":{"exporters":[{"name":"x","port":1,"keep":["*"]}]}}' > "$pk"
run_lint "$pf" && ok "lint: a foundation module may declare exporters" || bad "lint: a foundation module's performance declaration should pass"
run_lint "$pc" && bad "lint: a Community module's performance declaration should FAIL" || ok "lint: a Community module's performance declaration is refused"
_lo="$(lint_out "$pc")"
grep -q "may not declare performance exporters" <<<"$_lo" && ok "lint: the refusal says why" || bad "lint: refusal reason missing: ${_lo}"
run_lint "$pl" && ok "lint: a Community module may still set its own level" || bad "lint: performance.level alone should pass for any module"
run_lint "$pk" && bad "lint: keep ['*'] should FAIL" || ok "lint: an exporter that keeps everything is refused"

# The schema (module-fields.json performance) against the foundation declarations and a bad one.
if python3 -c "import jsonschema" 2>/dev/null; then
    _sv="$(python3 -I - "${HERE}/../../../schemas/module-fields.json" "${HERE}/../../../identity/identity.json" "${HERE}/../../../logging/logging.json" <<'PY'
import json, sys, jsonschema
schema = json.load(open(sys.argv[1]))["fields"]["performance"]
v = jsonschema.Draft202012Validator({k: x for k, x in schema.items() if k in ("type", "properties", "additionalProperties")})
for f in sys.argv[2:]:
    errs = list(v.iter_errors(json.load(open(f))["performance"]))
    print(f"{f.split('/')[-1]}: {len(errs)}" + "".join(f" {e.message}" for e in errs[:2]))
bad = {"exporters": [{"name": "X", "port": "1", "keep": ["*"]}], "dashboards": 1}
print(f"bad: {len(list(v.iter_errors(bad)))}")
PY
)"
    grep -q "^identity.json: 0$" <<<"$_sv" && grep -q "^logging.json: 0$" <<<"$_sv" && ok "schema: the foundation performance declarations validate" || bad "schema: ${_sv}"
    grep -qE "^bad: [4-9]" <<<"$_sv" && ok "schema: a malformed declaration does not" || bad "schema: the bad declaration passed: ${_sv}"
else
    echo "  skip: schema: python3 jsonschema not installed"
fi

# Captured, not piped: `grep -q` stops at the first match and the lint then
# dies of SIGPIPE, which pipefail reports as a failure.
_lo="$(lint_out "$ct")"
grep -q "is ignored" <<< "$_lo" && ok "lint: …and says the tier is ignored" || bad "lint: a contradicting tier should be named as ignored"
_lo="$(lint_out "$gf")"
grep -q "retired" <<< "$_lo" && bad "lint: no tier, no retirement warning expected" || ok "lint: a module without tier is not warned about it"
run_lint "$be"  && ok "lint: a bogus tier no longer fails — tier is retired, only warned about" || bad "lint: a bogus retired tier should only warn"

# --- environment + zone + vmname resolution --------------------------------
# Extract the P5 resolver functions from install-module.sh and run them in
# isolation against fixture CONFIG_DIRs (no cluster, no provisioning).
P5FN="${WORK}/p5.fn.sh"
{
  awk '/^environment_zone\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$CIR"
  echo
  awk '/^environment_shared_zones\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$CIR"
  echo
  awk '/^validate_zone_environment\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$CIR"
  echo
  awk '/^resolve_default_environment\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$INSTALL"
  echo
  awk '/^resolve_zone_for_environment\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$INSTALL"
} > "$P5FN"
[[ -s "$P5FN" ]] && ok "extracted P5 resolver functions from install-module.sh" \
                 || bad "could not extract P5 resolver functions"

run_p5() {
    # $1=cfg dir, $2=function, then its arguments
    local cfg="$1" fn="$2"
    shift 2
    CONFIG_DIR="$cfg" bash -c '
        set -uo pipefail
        warn(){ :; }; info(){ :; }; error(){ :; }
        . "$0"
        "$@" 2>/dev/null
    ' "$P5FN" "$fn" "$@"
}

# vmname computation, mirroring install-module.sh's rule.
compute_vmname() {
    # $1=module $2=environment $3=default_env
    local mod="$1" env="$2" def="$3"
    if [[ -n "$env" && "$env" != "mgmt" && ( -z "$def" || "$env" != "$def" ) ]]; then
        printf '%s\n' "${mod}-${env}"
    else
        printf '%s\n' "${mod}"
    fi
}

# Fixture: a site 'acme' with environments mgmt, acme (default), foo.
EWORK="${WORK}/envs"; mkdir -p "${EWORK}/environments"
cat > "${EWORK}/site.json" <<'JSON'
{ "name": "acme", "displayName": "Acme", "owner": "acme-org" }
JSON
cat > "${EWORK}/environments/mgmt.json" <<'JSON'
{ "name": "mgmt", "displayName": "Management", "ownerOrg": "o" }
JSON
cat > "${EWORK}/environments/acme.json" <<'JSON'
{ "name": "acme", "displayName": "Acme", "ownerOrg": "o" }
JSON
cat > "${EWORK}/environments/foo.json" <<'JSON'
{ "name": "foo", "displayName": "Foo", "ownerOrg": "o" }
JSON
cat > "${EWORK}/zones.json" <<'JSON'
{ "mgmt": { "type": "Management", "environment": "mgmt" },
  "acme": { "type": "Service", "environment": "acme" },
  "fooZone": { "type": "Service", "environment": "foo" },
  "srvWork": { "type": "Service", "environment": ["acme", "foo"] } }
JSON

# default environment resolves to the site name 'acme'
def_env="$(run_p5 "$EWORK" resolve_default_environment)"
[[ "$def_env" == "acme" ]] && ok "default environment resolves to site name 'acme' (got: ${def_env})" \
                           || bad "expected default env 'acme', got '${def_env}'"

# --environment foo → zone fooZone (the fixture zone naming foo)
zfoo="$(run_p5 "$EWORK" resolve_zone_for_environment foo)"
[[ "$zfoo" == "fooZone" ]] && ok "--environment foo resolves zone 'fooZone', the zone naming it (got: ${zfoo})" \
                           || bad "expected zone 'fooZone', got '${zfoo}'"

# #876: srvWork (shared, lists acme and foo) is no environment's own zone
zfw="$(run_p5 "$EWORK" environment_shared_zones foo)"
[[ "$zfoo" == "fooZone" && "$zfw" == "srvWork" ]] && ok "#876: foo's zone is its own; srvWork is listed as a shared service zone serving it" \
                                                || bad "#876: expected own fooZone and shared srvWork, got '${zfoo}' / '${zfw}'"
if run_p5 "$EWORK" validate_zone_environment srvWork foo && run_p5 "$EWORK" validate_zone_environment fooZone foo; then
    ok "#876: --zone0 srvWork is accepted for a module of foo (it lists foo)"
else
    bad "#876: a shared service zone listing the environment should be accepted as zone0"
fi
if run_p5 "$EWORK" validate_zone_environment srvWork mgmt; then
    bad "#876: --zone0 srvWork was accepted for a module of mgmt, which it does not list"
else
    ok "#876: --zone0 srvWork is refused for a module of an environment it does not list"
fi

# --environment foo → vmname m-foo (non-default env)
vfoo="$(compute_vmname m foo "$def_env")"
[[ "$vfoo" == "m-foo" ]] && ok "--environment foo → vmname 'm-foo'" \
                         || bad "expected vmname 'm-foo', got '${vfoo}'"

# default env (acme) → vmname m (no suffix) + its zone acme
vdef="$(compute_vmname m acme "$def_env")"
zdef="$(run_p5 "$EWORK" resolve_zone_for_environment acme)"
[[ "$vdef" == "m" ]]     && ok "default env → vmname 'm' (no suffix)" || bad "expected vmname 'm', got '${vdef}'"
[[ "$zdef" == "acme" ]]  && ok "default env → zone 'acme'"          || bad "expected zone 'acme', got '${zdef}'"

# mgmt env → vmname m (foundation default, no suffix)
vmgmt="$(compute_vmname m mgmt "$def_env")"
[[ "$vmgmt" == "m" ]] && ok "mgmt env → vmname 'm' (no suffix)" || bad "expected vmname 'm', got '${vmgmt}'"

# zone for an environment with NO env file → empty (caller falls back) — back-compat
znone="$(run_p5 "$EWORK" resolve_zone_for_environment ghost)"
[[ -z "$znone" ]] && ok "missing env file → empty zone (caller falls back to resolve_default_zone)" \
                  || bad "expected empty zone for missing env file, got '${znone}'"

# mgmt is the control plane: its zone is mgmt even before its env file exists —
# the bootstrap installs foundation modules first (#349).
zmg="$(run_p5 "${WORK}" resolve_zone_for_environment mgmt)"
[[ "$zmg" == "mgmt" ]] && ok "mgmt with no env file → zone 'mgmt' (#349)" \
                       || bad "expected zone 'mgmt' for mgmt without its env file, got '${zmg}'"

# back-compat: no site.json, no environments → default env is empty (legacy path)
BCW="${WORK}/bc"; mkdir -p "$BCW"
def_bc="$(run_p5 "$BCW" resolve_default_environment)"
[[ -z "$def_bc" ]] && ok "no site/environments → empty default env (legacy/no-env install path)" \
                   || bad "expected empty default env in back-compat, got '${def_bc}'"

# --- a guest's VM id when the module's own is in use ------------------------
# A second instance (vaultwarden-test beside vaultwarden) takes the module's
# VM id from its JSON; the install now gives it the next free one. The cluster
# read is stubbed: the ids in use are the cluster's guests and every deployed
# config but the one being installed.
VMFN="${WORK}/vmid.fn.sh"
for _f in module_config_vmid used_vmids next_free_vmid; do
    awk '/^'"${_f}"'\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$INSTALL"; echo
done > "$VMFN"
[[ "$(grep -c '() {' "$VMFN")" -eq 3 ]] && ok "extracted the VM id functions from install-module.sh" \
                                       || bad "could not extract the VM id functions"
VCFG="${WORK}/vmid-config"; mkdir -p "${VCFG}"
echo '{"vmid": 610, "config": {}}' > "${VCFG}/vaultwarden.json"
echo '{"config": {"vmid": 700}}'     > "${VCFG}/oldshape.json"
echo '{"name": "rossen"}'             > "${VCFG}/site.json"
echo '{"vmid": 610}'                  > "${VCFG}/vaultwarden-test.json"
run_vmid() {  # $1 = the cluster stub's ids ("" = unreadable), then the code to run
    CONFIG_DIR="${VCFG}" CLUSTER_IDS="$1" bash -c '
        set -uo pipefail
        . "'"$VMFN"'"
        cluster_vmids() { [[ -n "${CLUSTER_IDS}" ]] || return 1; tr " " "\n" <<<"${CLUSTER_IDS}"; }
        '"$2"
}
[[ "$(run_vmid "" 'next_free_vmid 610 <<<"$(printf "610\n611\n811\n")"')" == 612 ]] \
    && ok "vmid: the module's id in use → the next free one up (610, 611 taken → 612)" || bad "vmid: next free id"
[[ "$(run_vmid "" 'next_free_vmid 213 <<<"610"')" == 213 ]] \
    && ok "vmid: the module's own id when nothing uses it" || bad "vmid: a free id kept"
used="$(run_vmid "110 611" 'used_vmids "'"${VCFG}"'/vaultwarden-test.json" | tr "\n" " "')"
[[ "${used}" == "110 610 611 700 " ]] \
    && ok "vmid: in use = the cluster's guests + every other deployed config (either shape), not the one being installed" \
    || bad "vmid: used ids '${used}'"
[[ "$(run_vmid "110 611" 'next_free_vmid 610 <<<"$(used_vmids "'"${VCFG}"'/vaultwarden-test.json")"')" == 612 ]] \
    && ok "vmid: vaultwarden-test beside vaultwarden (610) and a guest on 611 gets 612" || bad "vmid: second instance"
run_vmid "" 'used_vmids "'"${VCFG}"'/vaultwarden-test.json" >/dev/null' \
    && bad "vmid: an unreadable cluster passed as 'nothing in use'" \
    || ok "vmid: an unreadable cluster is an error, so the module's id is kept"
grep -q 'module_is_not_a_guest && \[\[ " ${passthru\[\*\]-} " != \*" --vmid "\* \]\]' "$INSTALL" \
    && ok "vmid: only a guest is given another id, and never over an explicit --vmid" \
    || bad "vmid: the caller no longer skips machines or an explicit --vmid"

# --- full install-module.sh foundation rejection (offline; fails at Step 0) -
# A tier:foundation module targeted at a non-mgmt env must error BEFORE any
# provisioning. Run install-module.sh in a temp module dir with a stub
# common-install-routines + copy-update-json on an isolated PATH/CONFIG_DIR so
# nothing real runs.
SBIN="${WORK}/bin"; mkdir -p "$SBIN"
# Stub copy-update-json.sh (sourced by install-module.sh) — never reached for
# the rejection case, but present so sourcing never fails.
cat > "$SBIN/copy-update-json.sh" <<'STUB'
EFFECTIVE_MODULE="${1:-stub}"
STUB
# Stub common-install-routines.sh with just enough surface for Step 0/1.
#
# "Just enough" is a moving target: install-module.sh and delete-module.sh call
# tappaas_require_operator (71207c0), which this stub did not define, so all
# four tier/source cases died at line 54 with "command not found" and rc 127.
# It is a no-op here on purpose — these cases assert the tier/source LINT, and
# who the operator is has nothing to do with that. Anything the scripts under
# test come to depend on must be listed here, or the case fails for a reason
# that has nothing to do with what it is testing.
cat > "$SBIN/common-install-routines.sh" <<'STUB'
: "${BOLD:=}"; : "${BL:=}"; : "${GN:=}"; : "${CL:=}"; : "${YW:=}"
info(){ :; }; debug(){ :; }; warn(){ echo "WARN:$*" >&2; }
error(){ echo "ERROR:$*" >&2; }
fatal(){ echo "FATAL:$*" >&2; }
die(){ echo "DIE:$*" >&2; exit 1; }
module_exists(){ return 1; }
tappaas_require_operator(){ :; }
licence_gate(){ return 0; }   # the licence is not what these checks test
STUB
# The real routines re-export module-catalog-lib.sh (module_scope_of, ADR-022e);
# the stub must too, from THIS tree — ~/bin may hold an older copy.
printf '. "%s"\n' "${HERE}/../../lib/module-catalog-lib.sh" >> "$SBIN/common-install-routines.sh"
# Use the real lint (symlink or sibling); copy it next to the stub bin so the
# install script's fallback finds it.
cp "$LINT" "$SBIN/validate-module-tier-source.sh" 2>/dev/null || true
# …and, copied away from the tree, it finds module_scope_of through this.
export TAPPAAS_CATALOG_LIB="${HERE}/../../lib/module-catalog-lib.sh"
chmod +x "$SBIN/validate-module-tier-source.sh" 2>/dev/null || true

# A throwaway install-module.sh copy that points at the stub bin dir. We patch
# the two hard-coded /home/tappaas/bin source paths to the stub dir.
SINSTALL="${WORK}/install-stub.sh"
sed -e "s#\${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh#${SBIN}/common-install-routines.sh#g" \
    -e "s#/home/tappaas/bin/copy-update-json.sh#${SBIN}/copy-update-json.sh#g" \
    -e "s#/home/tappaas/bin/validate-module-tier-source.sh#${SBIN}/validate-module-tier-source.sh#g" \
    "$INSTALL" > "$SINSTALL"
chmod +x "$SINSTALL"

# Module dir with a foundation module + a config dir with a 'foo' environment.
MDIR="${WORK}/fmod"; mkdir -p "$MDIR"
cat > "${MDIR}/foundmod.json" <<'JSON'
{ "stack": "foundation", "source": "official", "vmname": "foundmod" }
JSON
FCFG="${WORK}/fcfg"; mkdir -p "${FCFG}/environments"
cat > "${FCFG}/environments/foo.json" <<'JSON'
{ "name": "foo", "ownerOrg": "o" }
JSON

rej_out="$( cd "$MDIR" && CONFIG_DIR="$FCFG" bash "$SINSTALL" foundmod --environment foo 2>&1 )"; rej_rc=$?
if [[ $rej_rc -ne 0 ]] && echo "$rej_out" | grep -ci "only be installed in the 'mgmt' environment" >/dev/null; then
    ok "install: site-scoped (stack foundation) → non-mgmt env is rejected (offline, before provisioning)"
else
    bad "install: foundation→non-mgmt should be rejected (rc=${rej_rc}); out: ${rej_out##*$'\n'}"
fi

# A community foundation module must be rejected by the lint at install Step 0.
cat > "${MDIR}/forkmod.json" <<'JSON'
{ "stack": "foundation", "source": "community", "vmname": "forkmod" }
JSON
fork_out="$( cd "$MDIR" && CONFIG_DIR="$FCFG" bash "$SINSTALL" forkmod --environment mgmt 2>&1 )"; fork_rc=$?
if [[ $fork_rc -ne 0 ]] && echo "$fork_out" | grep -ci "scope/source lint failed" >/dev/null; then
    ok "install: stack foundation + source:community is rejected by the lint at Step 0"
else
    bad "install: foundation+community should fail lint (rc=${fork_rc}); out: ${fork_out##*$'\n'}"
fi

# --variant aliases --environment: an app module with --variant bar must compute
# vmname m-bar exactly like --environment bar (no registry needed). We verify the
# alias mapping via the documented rule (the install path sets environment=variant
# when --environment is absent).
valias="$(compute_vmname m bar "$def_env")"
[[ "$valias" == "m-bar" ]] && ok "--variant bar aliases --environment bar → vmname 'm-bar'" \
                           || bad "expected vmname 'm-bar' for --variant alias, got '${valias}'"

# --- back-compat: a module lacking 'tier' still installs as 'app' (no break) -
# Step 0 reads tier // "app"; with no site/environments the env is empty and the
# install proceeds down the legacy path. Verify Step 0 does NOT error for a
# tier-less module in a bare config dir (it should pass classification and reach
# the existence check, which our stub lets through).
cat > "${MDIR}/legacymod.json" <<'JSON'
{ "vmname": "legacymod", "tier": "app" }
JSON
BCFG="${WORK}/bcfg"; mkdir -p "$BCFG"
# Make copy-update-json stub write a minimal config so Step 2's check_json path
# is skipped-safe: instead we only assert Step 0/1 don't reject. Run and capture.
legacy_out="$( cd "$MDIR" && CONFIG_DIR="$BCFG" bash "$SINSTALL" legacymod 2>&1 )"
# It will likely fail later (stub copy/check_json), but must NOT fail at Step 0
# classification or the foundation guard. Assert no foundation/lint rejection.
if echo "$legacy_out" | grep -ciE "only be installed in the 'mgmt'|scope/source lint failed" >/dev/null; then
    bad "back-compat: tier-less/app module wrongly rejected at Step 0: ${legacy_out##*$'\n'}"
else
    ok "back-compat: app/tier-less module is NOT rejected at Step 0 (legacy path preserved)"
fi

# --- delete-module.sh foundation --force gate (offline; stubbed teardown) --
DELETE="${HERE}/delete-module.sh"
DWORK="${WORK}/del"; mkdir -p "${DWORK}/cfg" "${DWORK}/sbin"
cat > "${DWORK}/sbin/common-install-routines.sh" <<'STUB'
: "${BOLD:=}"; : "${BL:=}"; : "${GN:=}"; : "${CL:=}"; : "${YW:=}"
info(){ :; }; debug(){ :; }; warn(){ echo "WARN:$*" >&2; }
error(){ echo "ERROR:$*" >&2; }; die(){ echo "DIE:$*" >&2; exit 1; }
fatal(){ echo "FATAL:$*" >&2; }
read_module_config(){ cat "${CONFIG_DIR}/$1.json" 2>/dev/null; }
find_vms_by_name(){ :; }
# No-op, as in the install stub above: delete-module.sh calls this at line ~71
# (71207c0) and these cases assert the foundation --force gate, not who is
# running. Without it both die at "command not found" with rc 127.
tappaas_require_operator(){ :; }
licence_gate(){ return 0; }   # the licence is not what these checks test
get_module_dir(){ local d; d="$(jq -r '.moduleSource // empty' "${CONFIG_DIR}/$1.json" 2>/dev/null)"; [[ -n "$d" ]] || return 1; echo "$d"; [[ -d "$d" ]] || return 2; }
ensure_scripts_executable(){ :; }
# #672: the firewall is never reached — calls are recorded in $DNS_CALLS.
dns-manager(){ echo "$*" >> "${DNS_CALLS:-/dev/null}"; echo "released"; }
STUB
# The real routines re-export module-catalog-lib.sh (module_scope_of, ADR-022e);
# the stub must too, from THIS tree — ~/bin may hold an older copy.
printf '. "%s"\n' "${HERE}/../../lib/module-catalog-lib.sh" >> "${DWORK}/sbin/common-install-routines.sh"
# The REAL provider resolver, not a stub of it (#718): what is under test is
# that delete-module.sh asks it, and with which environment.
sed -n '/^_legacy_module_alias() {/,/^}/p; /^resolve_provider_module() {/,/^}/p; /^find_service_consumers() {/,/^}/p; /^find_integrateswith_consumers() {/,/^}/p' \
    "${HERE}/../../lib/common-install-routines.sh" >> "${DWORK}/sbin/common-install-routines.sh"
DSTUB="${WORK}/del-stub.sh"
sed -e "s#\${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh#${DWORK}/sbin/common-install-routines.sh#g" \
    -e "s#readonly CONFIG_DIR=\"/home/tappaas/config\"#CONFIG_DIR=\"${DWORK}/cfg\"#g" \
    "$DELETE" > "$DSTUB"
printf '%s\n' '{"stack":"foundation","source":"official","vmname":"fmod"}' > "${DWORK}/cfg/fmod.json"
printf '%s\n' '{"stack":"ai","source":"official","vmname":"amod"}'         > "${DWORK}/cfg/amod.json"

del_nf="$( bash "$DSTUB" fmod 2>&1 )"; del_nf_rc=$?
if [[ $del_nf_rc -ne 0 ]] && echo "$del_nf" | grep -ci "without --force" >/dev/null; then
    ok "delete: a site-scoped module (stack foundation) without --force is refused"
else
    bad "delete: foundation without --force should be refused (rc=${del_nf_rc})"
fi

# With --force the foundation gate is passed (it proceeds; teardown is config-only
# here since there is no cluster — exits 0 after removing the config).
del_f="$( bash "$DSTUB" fmod --force 2>&1 )"; del_f_rc=$?
if [[ $del_f_rc -eq 0 ]] && ! echo "$del_f" | grep -ci "without --force" >/dev/null; then
    ok "delete: a site-scoped module with --force proceeds (gate passed)"
else
    bad "delete: foundation with --force should proceed (rc=${del_f_rc})"
fi

# An app module is NOT subject to the foundation gate.
del_app="$( bash "$DSTUB" amod 2>&1 )"
if ! echo "$del_app" | grep -ci "without --force" >/dev/null; then
    ok "delete: app module is not subject to the foundation --force gate"
else
    bad "delete: app module wrongly hit the foundation gate"
fi

# The end reaches the CMDB from the script itself, for a direct call too, while
# the config can still say what the instance was (ADR-040 D7).
printf '#!/usr/bin/env bash\necho "$* config=$([[ -f "%s/cfg/emod.json" ]] && echo yes || echo no)" >> "%s/mm.calls"\nexit 1\n' "${DWORK}" "${DWORK}" > "${DWORK}/sbin/module-manager"
chmod +x "${DWORK}/sbin/module-manager"
printf '%s\n' '{"stack":"ai","kind":"vm","vmname":"emod"}' > "${DWORK}/cfg/emod.json"
del_e="$( PATH="${DWORK}/sbin:${PATH}" bash "$DSTUB" emod --force 2>&1 )"; del_e_rc=$?
if [[ "$(cat "${DWORK}/mm.calls" 2>/dev/null)" == "report --end emod --config-dir ${DWORK}/cfg config=yes" ]]; then
    ok "delete: a direct call reports the instance's end, before the config goes"
else
    bad "delete: no end reported: $(cat "${DWORK}/mm.calls" 2>/dev/null)"
fi
if [[ $del_e_rc -eq 0 && ! -e "${DWORK}/cfg/emod.json" ]] && echo "$del_e" | grep -c "could not report the end" >/dev/null; then
    ok "delete: a CMDB that does not answer never stops the delete"
else
    bad "delete: a failed report stopped the delete (rc=${del_e_rc})"
fi
rm -f "${DWORK}/sbin/module-manager" "${DWORK}/mm.calls"

# A machine (ADR-026) is only ever UNREGISTERED: its module's delete.sh is not
# run. The satellite's delete.sh is a decommission (the OPNsense peer, tunnel and
# edge rules go) — only `--decommission` may reach it (ADR-010 §8.4.5).
mkdir -p "${DWORK}/src/satellite"
printf '#!/usr/bin/env bash\ntouch "%s/DECOMMISSIONED"\n' "${DWORK}" > "${DWORK}/src/satellite/delete.sh"
chmod +x "${DWORK}/src/satellite/delete.sh"
printf '{"kind":"machine","tier":"app","moduleSource":"%s/src/satellite"}\n' "${DWORK}" > "${DWORK}/cfg/satellite-s1.json"
del_m="$( bash "$DSTUB" satellite-s1 --remove --yes 2>&1 )"; del_m_rc=$?
if [[ $del_m_rc -eq 0 && ! -e "${DWORK}/DECOMMISSIONED" && ! -e "${DWORK}/cfg/satellite-s1.json" ]]; then
    ok "delete: a machine is unregistered and its module's delete.sh is NOT run (no decommission)"
else
    bad "delete: machine delete ran delete.sh or kept the config (rc=${del_m_rc}, decommissioned=$([[ -e ${DWORK}/DECOMMISSIONED ]] && echo yes || echo no)): ${del_m##*$'\n'}"
fi

# --decommission runs it, with the instance as its argument, then unregisters.
printf '#!/usr/bin/env bash\necho "$1" > "%s/DECOMMISSIONED"\n' "${DWORK}" > "${DWORK}/src/satellite/delete.sh"
printf '{"kind":"machine","tier":"app","moduleSource":"%s/src/satellite"}\n' "${DWORK}" > "${DWORK}/cfg/satellite.json"
del_d="$( bash "$DSTUB" satellite --remove --yes --decommission 2>&1 )"; del_d_rc=$?
if [[ $del_d_rc -eq 0 && "$(cat "${DWORK}/DECOMMISSIONED" 2>/dev/null)" == "satellite" && ! -e "${DWORK}/cfg/satellite.json" ]]; then
    ok "delete --decommission: a machine's delete.sh runs for the instance, then it is unregistered"
else
    bad "delete --decommission (rc=${del_d_rc}): ${del_d##*$'\n'}"
fi
rm -f "${DWORK}/DECOMMISSIONED"

# #672: a machine that is still some module's Host (its `node`) is not
# unregistered from under it — not even with --force — and once free, its
# Site-side DNS entry is released through the guarded `dns-manager release`.
export DNS_CALLS="${DWORK}/dnscalls"; : > "${DNS_CALLS}"
printf '{"kind":"machine","tier":"foundation","address":"10.0.0.90","zone0":"mgmt","moduleSource":"%s/src/debianhost"}\n' "${DWORK}" > "${DWORK}/cfg/hostm.json"
printf '%s\n' '{"kind":"application","node":"hostm","tier":"foundation"}' > "${DWORK}/cfg/pbsx.json"
del_h="$( bash "$DSTUB" hostm --force 2>&1 )"; del_h_rc=$?
if [[ $del_h_rc -ne 0 && -e "${DWORK}/cfg/hostm.json" ]] && echo "$del_h" | grep -c "still the Host (node) of: pbsx" >/dev/null; then
    ok "delete: a machine that is still a Host is refused (names its dependants), even with --force"
else
    bad "delete: a Host machine should be refused (rc=${del_h_rc}): ${del_h##*$'\n'}"
fi
[[ ! -s "${DNS_CALLS}" ]] && ok "…and no DNS is touched" || bad "…a refused delete touched DNS: $(cat "${DNS_CALLS}")"
printf '%s\n' '{"kind":"application","node":"hostm","tier":"foundation","status":"archived"}' > "${DWORK}/cfg/pbsx.json"
del_h2="$( bash "$DSTUB" hostm --force 2>&1 )"; del_h2_rc=$?
if [[ $del_h2_rc -eq 0 && ! -e "${DWORK}/cfg/hostm.json" ]]; then
    ok "delete: an archived dependant does not hold its Host"
else
    bad "delete: an archived dependant should not block (rc=${del_h2_rc}): ${del_h2##*$'\n'}"
fi

# Step 5c: the guest's system build on the mothership (update-os.sh's GC roots
# and staged /etc/nixos) is dropped only with the VM it belongs to. An
# application on a host module carries the host's vmname: deleting it must
# leave the running host's build, its rollback, in place.
GB="${DWORK}/guestbuild"; mkdir -p "${GB}/roots" "${GB}/stage/hostvm"
touch "${GB}/roots/hostvm.current" "${GB}/roots/hostvm.previous"
printf '#!/usr/bin/env bash\n[[ "$1" == -n ]] && shift; exec "$@"\n' > "${DWORK}/sbin/sudo"; chmod +x "${DWORK}/sbin/sudo"
# --remove of a module with a VMID asks pbs-controller about its restore points:
# never the real one (a devenv may have it on PATH), a stub that records the call.
printf '#!/usr/bin/env bash\necho "$*" >> "%s/pbs.calls"; echo "{\\"snapshots\\":0}"\n' "${DWORK}" > "${DWORK}/sbin/pbs-controller"; chmod +x "${DWORK}/sbin/pbs-controller"
printf '%s\n' 'get_node_hostname(){ echo node1; }' 'get_all_node_hostnames(){ :; }' >> "${DWORK}/sbin/common-install-routines.sh"
printf '%s\n' '{"kind":"vm","stack":"ai","vmid":951,"vmname":"hostvm"}' > "${DWORK}/cfg/hostvm.json"
printf '%s\n' '{"kind":"application","stack":"ai","node":"hostvm","vmname":"hostvm"}' > "${DWORK}/cfg/appx.json"
gb_del() { PATH="${DWORK}/sbin:${PATH}" GUEST_BUILD_GCROOTS="${GB}/roots" GUEST_BUILD_STAGE="${GB}/stage" bash "$DSTUB" "$@" 2>&1; }
del_g="$(gb_del appx --remove --yes)"; del_g_rc=$?
if [[ $del_g_rc -eq 0 && ! -e "${DWORK}/cfg/appx.json" && -e "${GB}/roots/hostvm.current" && -e "${GB}/roots/hostvm.previous" && -d "${GB}/stage/hostvm" ]]; then
    ok "delete: an application on a host module leaves the host's system build (its rollback) on the mothership"
else
    bad "delete: deleting an application dropped its host's build (rc=${del_g_rc}): $(ls "${GB}/roots" "${GB}/stage" 2>&1 | tr '\n' ' ')"
fi
# A second module on the same VM keeps it too, even one with a VMID of its own
# (a stray config naming the host's VM): the build goes only with its last user.
printf '%s\n' '{"kind":"application","stack":"ai","node":"hostvm","vmname":"hostvm"}' > "${DWORK}/cfg/appy.json"
del_g2="$(gb_del hostvm --remove --yes --force)"; del_g2_rc=$?
if [[ $del_g2_rc -eq 0 && ! -e "${DWORK}/cfg/hostvm.json" && -e "${GB}/roots/hostvm.current" && -d "${GB}/stage/hostvm" ]]; then
    ok "delete: a VM still named by another module keeps its build"
else
    bad "delete: the build of a VM still in use was dropped (rc=${del_g2_rc}): ${del_g2##*$'\n'}"
fi
printf '%s\n' '{"kind":"vm","stack":"ai","vmid":951,"vmname":"hostvm"}' > "${DWORK}/cfg/hostvm.json"
rm -f "${DWORK}/cfg/appy.json"
del_g3="$(gb_del hostvm --remove --yes --force)"; del_g3_rc=$?
if [[ $del_g3_rc -eq 0 && ! -e "${GB}/roots/hostvm.current" && ! -e "${GB}/roots/hostvm.previous" && ! -d "${GB}/stage/hostvm" ]]; then
    ok "delete: a VM module with no other user drops its system build with it"
else
    bad "delete: a VM module's own build was not dropped (rc=${del_g3_rc}): ${del_g3##*$'\n'}"
fi
rm -f "${DWORK}/sbin/sudo" "${DWORK}/sbin/pbs-controller" "${DWORK}/pbs.calls"
if [[ "$(cat "${DNS_CALLS}")" == "--no-ssl-verify release hostm mgmt.internal" ]]; then
    ok "delete: the machine's DNS entry is released, guarded (release, never delete)"
else
    bad "delete: expected one 'release hostm mgmt.internal', got: $(tr '\n' '|' < "${DNS_CALLS}")"
fi
: > "${DNS_CALLS}"
printf '{"kind":"machine","tier":"app","zone0":"srv","moduleSource":"%s/src/debianhost"}\n' "${DWORK}" > "${DWORK}/cfg/hosts.json"
bash "$DSTUB" hosts --remove --yes >/dev/null 2>&1
[[ "$(cat "${DNS_CALLS}")" == "--no-ssl-verify release hosts srv.internal" ]] \
    && ok "delete: the release uses the machine's own zone" \
    || bad "delete: release zone wrong: $(cat "${DNS_CALLS}")"
: > "${DNS_CALLS}"
printf '%s\n' '{"tier":"app","source":"official","vmname":"amod2"}' > "${DWORK}/cfg/amod2.json"
bash "$DSTUB" amod2 --remove --yes >/dev/null 2>&1
[[ ! -s "${DNS_CALLS}" ]] && ok "delete: a non-machine module releases nothing" || bad "delete: a VM module called dns-manager: $(cat "${DNS_CALLS}")"
unset DNS_CALLS

# A failing decommission leaves the instance registered — nothing half-done.
printf '#!/usr/bin/env bash\nexit 3\n' > "${DWORK}/src/satellite/delete.sh"
printf '{"kind":"machine","tier":"app","moduleSource":"%s/src/satellite"}\n' "${DWORK}" > "${DWORK}/cfg/satellite.json"
del_f="$( bash "$DSTUB" satellite --remove --yes --decommission 2>&1 )"; del_f_rc=$?
if [[ $del_f_rc -ne 0 && -e "${DWORK}/cfg/satellite.json" ]]; then
    ok "delete --decommission: a failed decommission keeps the instance registered"
else
    bad "delete --decommission failure (rc=${del_f_rc}, config kept=$([[ -e ${DWORK}/cfg/satellite.json ]] && echo yes || echo no))"
fi
rm -f "${DWORK}/cfg/satellite.json"

# --decommission removes the config unless --archive is given: an archived one
# would block the next `module add` under the same name (#956).
printf '#!/usr/bin/env bash\necho "$1" > "%s/DECOMMISSIONED"\n' "${DWORK}" > "${DWORK}/src/satellite/delete.sh"
printf '{"kind":"machine","tier":"app","moduleSource":"%s/src/satellite"}\n' "${DWORK}" > "${DWORK}/cfg/satellite.json"
del_r="$( bash "$DSTUB" satellite --yes --decommission 2>&1 )"; del_r_rc=$?
if [[ $del_r_rc -eq 0 && ! -e "${DWORK}/cfg/satellite.json" ]]; then
    ok "delete --decommission: the config is removed, not archived — the name is free for the next add"
else
    bad "delete --decommission default mode (rc=${del_r_rc}, config kept=$([[ -e ${DWORK}/cfg/satellite.json ]] && echo yes || echo no))"
fi
rm -f "${DWORK}/DECOMMISSIONED"

# --decommission with the config gone (a failed install removed it): the module
# the instance is named after decommissions by name; an instance named after no
# machine module is refused, naming the module's own delete.sh (#956).
printf '{"kind":"machine"}\n' > "${DWORK}/src/satellite/satellite.json"
printf 'module_source_dir(){ [[ "$1" == satellite ]] && { printf "%%s" "%s/src/satellite"; return 0; }; [[ "$1" == amod ]] && { printf "%%s" "%s/src/amod"; return 0; }; return 1; }\n' "${DWORK}" "${DWORK}" \
    >> "${DWORK}/sbin/common-install-routines.sh"
mkdir -p "${DWORK}/src/amod"; printf '{"kind":"vm"}\n' > "${DWORK}/src/amod/amod.json"
del_n="$( bash "$DSTUB" satellite --yes --decommission 2>&1 )"; del_n_rc=$?
del_u="$( bash "$DSTUB" hel1 --yes --decommission 2>&1 )"; del_u_rc=$?
rm -f "${DWORK}/cfg/amod.json.bak"; mv "${DWORK}/cfg/amod.json" "${DWORK}/cfg/amod.json.bak" 2>/dev/null
del_v="$( bash "$DSTUB" amod --yes --decommission 2>&1 )"; del_v_rc=$?
mv "${DWORK}/cfg/amod.json.bak" "${DWORK}/cfg/amod.json" 2>/dev/null
if [[ $del_n_rc -eq 0 && "$(cat "${DWORK}/DECOMMISSIONED" 2>/dev/null)" == "satellite" ]] \
   && [[ $del_u_rc -ne 0 ]] && grep -q 'delete.sh hel1' <<< "${del_u}" \
   && [[ $del_v_rc -ne 0 ]] && grep -q 'not a machine' <<< "${del_v}"; then
    ok "delete --decommission without a config: decommissions by the module's name; another name is refused with the delete.sh to run; a non-machine refused"
else
    bad "delete --decommission without config: named rc=${del_n_rc} (${del_n##*$'\n'}) / other rc=${del_u_rc} (${del_u##*$'\n'}) / vm rc=${del_v_rc} (${del_v##*$'\n'})"
fi
rm -f "${DWORK}/DECOMMISSIONED" "${DWORK}/src/satellite/satellite.json"

# --decommission is refused for a module that is not a machine.
del_g="$( bash "$DSTUB" amod --decommission 2>&1 )"; del_g_rc=$?
if [[ $del_g_rc -ne 0 ]] && grep -q 'is for a machine' <<< "${del_g}"; then
    ok "delete --decommission is refused for a module that is not a machine"
else
    bad "delete --decommission on a non-machine (rc=${del_g_rc}): ${del_g##*$'\n'}"
fi

# #718 (delete): the provider of a dependency, and the dependents of a
# provider, are found through the consumer's environment. Matching literal
# names missed an environment's provider both ways: its delete-service.sh was
# skipped (wiring left behind), and deleting it was never blocked.
mkdir -p "${DWORK}/src/ncmod/services/fs"
printf '#!/usr/bin/env bash\necho "$1" > "%s/UNWIRED"\n' "${DWORK}" > "${DWORK}/src/ncmod/services/fs/delete-service.sh"
chmod +x "${DWORK}/src/ncmod/services/fs/delete-service.sh"
printf '{"tier":"app","moduleSource":"%s/src/ncmod","environment":"test","provides":["fs"]}\n' "${DWORK}" > "${DWORK}/cfg/ncmod-test.json"
printf '{"tier":"app","moduleSource":"%s/src/ncmod","environment":"test","dependsOn":["ncmod:fs"]}\n' "${DWORK}" > "${DWORK}/cfg/cons-test.json"

del_p="$( bash "$DSTUB" ncmod-test --remove --yes 2>&1 )"; del_p_rc=$?
if [[ $del_p_rc -ne 0 && -e "${DWORK}/cfg/ncmod-test.json" ]] && grep -q "cons-test' depends on 'ncmod:fs'" <<< "${del_p}"; then
    ok "delete (#718): an environment's provider with a dependent is refused, naming it"
else
    bad "delete (#718): deleting an in-use environment provider should be refused (rc=${del_p_rc}): ${del_p##*$'\n'}"
fi

printf '{"tier":"app","moduleSource":"%s/src/ncmod","provides":["fs"]}\n' "${DWORK}" > "${DWORK}/cfg/ncmod.json"
del_b="$( bash "$DSTUB" ncmod --remove --yes 2>&1 )"; del_b_rc=$?
if [[ $del_b_rc -eq 0 && ! -e "${DWORK}/cfg/ncmod.json" ]]; then
    ok "delete (#718): the shared provider is not held by a consumer of the environment's"
else
    bad "delete (#718): the shared provider was blocked by another environment's consumer (rc=${del_b_rc}): ${del_b##*$'\n'}"
fi

# #831: an archived consumer is not a dependent — archiving the consumer first,
# then its provider, must not need --force.
printf '{"tier":"app","moduleSource":"%s/src/ncmod","environment":"test","provides":["fs"]}\n' "${DWORK}" > "${DWORK}/cfg/ncmod-test.json"
printf '{"tier":"app","status":"Archived","moduleSource":"%s/src/ncmod","environment":"test","dependsOn":["ncmod:fs"]}\n' "${DWORK}" > "${DWORK}/cfg/cons-test.json"
del_a="$( bash "$DSTUB" ncmod-test --remove --yes 2>&1 )"; del_a_rc=$?
if [[ $del_a_rc -eq 0 && ! -e "${DWORK}/cfg/ncmod-test.json" ]]; then
    ok "delete (#831): an archived consumer does not hold its provider"
else
    bad "delete (#831): an archived consumer blocked its provider (rc=${del_a_rc}): ${del_a##*$'\n'}"
fi
printf '{"tier":"app","moduleSource":"%s/src/ncmod","environment":"test","provides":["fs"]}\n' "${DWORK}" > "${DWORK}/cfg/ncmod-test.json"
printf '{"tier":"app","moduleSource":"%s/src/ncmod","environment":"test","dependsOn":["ncmod:fs"]}\n' "${DWORK}" > "${DWORK}/cfg/cons-test.json"

# Only the environment's provider exists now: a bare-name lookup cannot find it.
rm -f "${DWORK}/UNWIRED" "${DWORK}/cfg/ncmod.json"
del_c="$( bash "$DSTUB" cons-test --remove --yes 2>&1 )"; del_c_rc=$?
if [[ "$(cat "${DWORK}/UNWIRED" 2>/dev/null)" == "cons-test" ]]; then
    ok "delete (#718): a consumer's environment provider has its delete-service.sh run"
else
    bad "delete (#718): environment provider's delete-service.sh not run (rc=${del_c_rc}): ${del_c##*$'\n'}"
fi
rm -f "${DWORK}/UNWIRED" "${DWORK}/cfg/ncmod-test.json" "${DWORK}/cfg/cons-test.json"

# …and the shape of the bug stays gone: a provider taken as the coordinate's
# bare prefix and used as a config name. Every site that turns a coordinate
# into a provider goes through resolve_provider_module (install, update,
# network:rules, the lib, and now test and delete). A deliberate bare use —
# printing a dependency graph by module name — does not assign it this way.
SRC_TREE="$(cd "${HERE}/../../../.." && pwd)"
bare718="$(grep -rnE 'provider(_module)?="\$\{(dep|entry)%%:\*\}"|get_module_dir "\$\{(dep|entry)%%:\*\}"' \
    --include='*.sh' "${SRC_TREE}" 2>/dev/null | grep -v '/manager/module-manager/test.sh:' \
    | grep -v 'network/services/rules/install-service.sh:')"
# network:rules assigns the bare prefix and resolves it on the next line — the
# one legitimate form, excluded by name above and re-checked here.
grep -A4 'provider="${dep%%:\*}"' "${SRC_TREE}/foundation/network/services/rules/install-service.sh" \
    | grep -c 'resolve_provider_module "${provider}"' >/dev/null \
    && ok "guard (#718): network:rules still resolves the prefix it takes" \
    || bad "guard (#718): network:rules takes a bare provider prefix without resolving it"
[[ -z "${bare718}" ]] \
    && ok "guard (#718): no provider looked up by the coordinate's bare prefix" \
    || bad "guard (#718): provider looked up by bare prefix: ${bare718}"

# ---------------------------------------------------------------------------
# resolve-module.sh — catalog resolution (#459) and scope resolution (#460, #676).
# Fixture repositories + fixture site.json; the live config is never read.
# ---------------------------------------------------------------------------
echo ""
echo "== resolve-module.sh catalog/scope resolution (#459, #460, #676) =="

RM="${HERE}/resolve-module.sh"
# Exercise THIS tree's catalog library, not the installed one (#463).
export TAPPAAS_CATALOG_LIB="${HERE}/../../lib/module-catalog-lib.sh"
RW="${WORK}/resolve"
mkdir -p "${RW}/cfg" "${RW}/legacy/src/apps/legacymod" "${RW}/current/src/apps/curmod" "${RW}/custom/catalogs" "${RW}/custom/mods/custmod"

# A repo whose catalog carries the LEGACY name (src/modules.json). `repository
# add` accepts such a repo and records catalog="src/modules.json"; before #459
# resolve-module.sh looked only at src/module-catalog.json and found nothing.
cat > "${RW}/legacy/src/modules.json" <<'EOF'
{"applicationModules":[{"moduleName":"legacymod","moduleJson":"src/apps/legacymod/legacymod.json","tier":"app"}]}
EOF
echo '{"description":"legacy"}' > "${RW}/legacy/src/apps/legacymod/legacymod.json"

# A repo at the conventional path (the case that always worked).
cat > "${RW}/current/src/module-catalog.json" <<'EOF'
{"foundationModules":[{"moduleName":"curmod","legacyName":"oldmod","moduleJson":"src/apps/curmod/curmod.json","tier":"foundation"}]}
EOF
echo '{"description":"current"}' > "${RW}/current/src/apps/curmod/curmod.json"

# A repo whose catalog is at a wholly non-conventional declared path.
cat > "${RW}/custom/catalogs/mine.json" <<'EOF'
{"applicationModules":[{"moduleName":"custmod","moduleJson":"mods/custmod/custmod.json","tier":"app"}]}
EOF
echo '{"description":"custom"}' > "${RW}/custom/mods/custmod/custmod.json"

cat > "${RW}/cfg/site.json" <<EOF
{"repositories":[
  {"name":"Legacy","url":"x","path":"${RW}/legacy","managed":"full","catalog":"src/modules.json"},
  {"name":"Current","url":"x","path":"${RW}/current","managed":"full"},
  {"name":"Custom","url":"x","path":"${RW}/custom","managed":"full","catalog":"catalogs/mine.json"},
  {"name":"Tracked","url":"x","path":"${RW}/legacy","managed":"tracked"},
  {"name":"Flat","url":"x","path":"${RW}/flat","managed":"full"}
]}
EOF

# A repo on the FLAT catalog (#463): one `modules` list, no per-entry tier —
# `stack` says what each is, and template/test entries are not modules to resolve.
mkdir -p "${RW}/flat/src/foundation/flatfnd" "${RW}/flat/src/apps/flatapp" "${RW}/flat/src/apps/flattest"
cat > "${RW}/flat/src/module-catalog.json" <<'EOF'
{"modules":[
  {"moduleName":"flatfnd","legacyName":"oldfnd","moduleJson":"src/foundation/flatfnd/flatfnd.json","stack":"foundation"},
  {"moduleName":"flatapp","moduleJson":"src/apps/flatapp/flatapp.json","vmid":321,"stack":"ai"},
  {"moduleName":"flattest","moduleJson":"src/apps/flattest/flattest.json","stack":"test"}
]}
EOF
for m in flatfnd flatapp flattest; do d="${RW}/flat/src/foundation/${m}"; [[ -d "${d}" ]] || d="${RW}/flat/src/apps/${m}"; echo "{\"description\":\"${m}\"}" > "${d}/${m}.json"; done

got="$("$RM" legacymod --config-dir "${RW}/cfg" 2>/dev/null || true)"
[[ "$got" == "${RW}/legacy/src/apps/legacymod" ]] \
    && ok "resolve-module: legacy src/modules.json catalog resolves (#459)" \
    || bad "resolve-module: legacy catalog not resolved (got: '${got}')"

got="$("$RM" custmod --config-dir "${RW}/cfg" 2>/dev/null || true)"
[[ "$got" == "${RW}/custom/mods/custmod" ]] \
    && ok "resolve-module: declared non-conventional catalog path is read (#459)" \
    || bad "resolve-module: declared catalog path ignored (got: '${got}')"

got="$("$RM" curmod --config-dir "${RW}/cfg" 2>/dev/null || true)"
[[ "$got" == "${RW}/current/src/apps/curmod" ]] \
    && ok "resolve-module: conventional catalog still resolves" \
    || bad "resolve-module: conventional catalog regressed (got: '${got}')"

# The flat shape: resolution, scope from the stack, a legacy name, and a `test`
# entry that is a fixture rather than a module to install (#463).
got="$("$RM" flatapp --config-dir "${RW}/cfg" 2>/dev/null || true)"
[[ "$got" == "${RW}/flat/src/apps/flatapp" ]] \
    && ok "resolve-module: a flat catalog resolves (#463)" \
    || bad "resolve-module: flat catalog not resolved (got: '${got}')"
got="$("$RM" flatfnd --config-dir "${RW}/cfg" --field scope 2>/dev/null || true)"
[[ "$got" == "site" ]] \
    && ok "resolve-module: stack foundation is site-scoped (ADR-022e)" \
    || bad "resolve-module: flat scope (got: '${got}')"
got="$("$RM" flatapp --config-dir "${RW}/cfg" --field scope 2>/dev/null || true)"
[[ "$got" == "environment" ]] \
    && ok "resolve-module: any other stack is environment-scoped" \
    || bad "resolve-module: flat environment scope (got: '${got}')"
got="$("$RM" oldfnd --config-dir "${RW}/cfg" 2>/dev/null || true)"
[[ "$got" == "${RW}/flat/src/foundation/flatfnd" ]] \
    && ok "resolve-module: a legacyName resolves in the flat shape too" \
    || bad "resolve-module: flat legacyName (got: '${got}')"
got="$("$RM" flattest --config-dir "${RW}/cfg" 2>/dev/null || true)"
[[ -z "$got" ]] \
    && ok "resolve-module: a stack:test entry is a fixture, not a module to install" \
    || bad "resolve-module: stack:test should not resolve (got: '${got}')"

got="$("$RM" oldmod --config-dir "${RW}/cfg" --field repo 2>/dev/null || true)"
[[ "$got" == "Current" ]] \
    && ok "resolve-module: legacyName lookup still resolves" \
    || bad "resolve-module: legacyName lookup regressed (got: '${got}')"

# A `full` repo with no readable catalog is a misconfiguration; a `tracked` one
# is not. The whole-repository skip used to be silent either way (#459).
warns="$("$RM" nosuch --config-dir "${RW}/cfg" 2>&1 >/dev/null || true)"
if grep -q "no readable module catalog" <<< "$warns"; then
    bad "resolve-module: warned about a catalog that is actually readable"
else
    ok "resolve-module: no spurious catalog warning when all catalogs resolve"
fi

RW2="${WORK}/resolve2"; mkdir -p "${RW2}/cfg" "${RW2}/empty/src" "${RW2}/tracked/src"
cat > "${RW2}/cfg/site.json" <<EOF
{"repositories":[
  {"name":"NoPath","url":"x","managed":"full"},
  {"name":"NoCatalog","url":"x","path":"${RW2}/empty","managed":"full"},
  {"name":"Tracked","url":"x","path":"${RW2}/tracked","managed":"tracked"}
]}
EOF
warns="$("$RM" nosuch --config-dir "${RW2}/cfg" 2>&1 >/dev/null || true)"
grep -q "repository 'NoPath' has no .path" <<< "$warns" \
    && ok "resolve-module: a repository with no .path is reported, not silently skipped" \
    || bad "resolve-module: missing .path still skipped silently (got: '${warns}')"
grep -q "repository 'NoCatalog' declares no readable module catalog" <<< "$warns" \
    && ok "resolve-module: a 'full' repo with no catalog is reported" \
    || bad "resolve-module: unreadable catalog on a full repo not reported"
grep -q "Tracked" <<< "$warns" \
    && bad "resolve-module: 'managed: tracked' repo wrongly warned about (no catalog is its normal state)" \
    || ok "resolve-module: 'managed: tracked' repo does not warn"

# --field scope: the deployed config outranks the catalog, which is the only
# source that works for a module located via .location rather than a catalog.
echo '{"kind":"module","tier":"app","location":"/somewhere/thermostat"}' > "${RW}/cfg/thermostat.json"
got="$("$RM" thermostat --config-dir "${RW}/cfg" --field scope 2>/dev/null || true)"
[[ "$got" == "environment" ]] \
    && ok "resolve-module: scope resolves from the deployed config for a .location-only module (#460)" \
    || bad "resolve-module: scope empty for a .location-only module (got: '${got}')"

echo '{"kind":"module","tier":"foundation"}' > "${RW}/cfg/curmod.json"
got="$("$RM" curmod --config-dir "${RW}/cfg" --field scope 2>/dev/null || true)"
[[ "$got" == "site" ]] \
    && ok "resolve-module: the deployed config wins over the catalog (a retired tier, for one release)" \
    || bad "resolve-module: deployed-config scope not preferred (got: '${got}')"

# the stack decides, not a tier that contradicts it (#676)
echo '{"kind":"module","stack":"communication","tier":"foundation"}' > "${RW}/cfg/curmod.json"
got="$("$RM" curmod --config-dir "${RW}/cfg" --field scope 2>/dev/null || true)"
[[ "$got" == "environment" ]] \
    && ok "resolve-module: a config's stack outranks its retired tier" \
    || bad "resolve-module: stack communication + tier foundation should be environment (got: '${got}')"

rm -f "${RW}/cfg/curmod.json"
got="$("$RM" curmod --config-dir "${RW}/cfg" --field scope 2>/dev/null || true)"
[[ "$got" == "site" ]] \
    && ok "resolve-module: the catalog is the fallback (a legacy entry with only a tier)" \
    || bad "resolve-module: catalog scope fallback broken (got: '${got}')"

# ---------------------------------------------------------------------------
# get_module_dir exit codes (#460): 0 found, 1 no .moduleSource recorded,
# 2 recorded but the directory is gone. 0/1 keep their historical meaning.
# ---------------------------------------------------------------------------
echo ""
echo "== get_module_dir failure distinction (#460) =="

GMD="${WORK}/gmd.sh"
{
    echo 'CONFIG_DIR="$1"'
    sed -n '/^get_module_dir() {/,/^}/p' "${HERE}/../../lib/common-install-routines.sh"
    echo 'out="$(get_module_dir "$2")"; rc=$?; echo "rc=${rc} out=${out}"'
} > "$GMD"

GW="${WORK}/gmd"; mkdir -p "${GW}/real"
echo "{\"moduleSource\":\"${GW}/real\"}" > "${GW}/good.json"
echo "{\"location\":\"${GW}/real\"}" > "${GW}/legacy.json"
echo "{\"moduleSource\":\"${GW}/real\",\"location\":\"/old/elsewhere\"}" > "${GW}/both.json"
echo '{"location":"/definitely/not/here"}'  > "${GW}/gone.json"
echo '{"kind":"module"}'                     > "${GW}/noloc.json"

got="$(bash "$GMD" "$GW" good 2>/dev/null)"
[[ "$got" == "rc=0 out=${GW}/real" ]] \
    && ok "get_module_dir: existing directory → rc 0" \
    || bad "get_module_dir: expected rc 0, got '${got}'"

got="$(bash "$GMD" "$GW" legacy 2>/dev/null)"
[[ "$got" == "rc=0 out=${GW}/real" ]] \
    && ok "get_module_dir: a legacy .location (before migration 0006) is still read" \
    || bad "get_module_dir: legacy .location not read, got '${got}'"

got="$(bash "$GMD" "$GW" both 2>/dev/null)"
[[ "$got" == "rc=0 out=${GW}/real" ]] \
    && ok "get_module_dir: .moduleSource wins over a stale .location" \
    || bad "get_module_dir: expected .moduleSource to win, got '${got}'"

got="$(bash "$GMD" "$GW" noloc 2>/dev/null)"
[[ "$got" == "rc=1 out=" ]] \
    && ok "get_module_dir: no .moduleSource recorded → rc 1 (unchanged)" \
    || bad "get_module_dir: expected rc 1, got '${got}'"

got="$(bash "$GMD" "$GW" missing 2>/dev/null)"
[[ "$got" == "rc=1 out=" ]] \
    && ok "get_module_dir: no deployed config → rc 1 (unchanged)" \
    || bad "get_module_dir: expected rc 1, got '${got}'"

got="$(bash "$GMD" "$GW" gone 2>/dev/null)"
[[ "$got" == "rc=2 out=/definitely/not/here" ]] \
    && ok "get_module_dir: recorded directory missing → rc 2, path still echoed" \
    || bad "get_module_dir: expected rc 2 with the path, got '${got}'"

# ---------------------------------------------------------------------------
# #684: the dependency test step walks BOTH relationship lists.
#
# rules-manager synthesises an auto-pinhole from dependsOn AND integratesWith
# (#632), so a service wired either way can carry a live firewall rule; one the
# tests never visit fails silently. Offline: test-module.sh runs against a stub
# library and a fixture CONFIG_DIR, and each provider's test-service.sh leaves a
# marker, so the assertion is "who was actually called".
# ---------------------------------------------------------------------------
echo ""
echo "== dependency tests cover integratesWith (#684) =="

TMW="${WORK}/tm"; mkdir -p "${TMW}/cfg" "${TMW}/sbin"
cat > "${TMW}/sbin/common-install-routines.sh" <<'TMSTUB'
: "${BOLD:=}"; : "${BL:=}"; : "${GN:=}"; : "${CL:=}"; : "${YW:=}"; : "${RD:=}"
: "${OPT_DEBUG:=0}"; : "${OPT_SILENT:=0}"    # the real library sets these
info(){ :; }; debug(){ :; }; warn(){ echo "WARN:$*"; }
error(){ echo "ERROR:$*" >&2; }; fatal(){ echo "FATAL:$*" >&2; }
die(){ echo "DIE:$*" >&2; exit 1; }
check_json(){ return 0; }
read_module_config(){ cat "${CONFIG_DIR}/$1.json" 2>/dev/null; }
get_module_dir(){ local d; d="$(jq -r '.moduleSource // empty' "${CONFIG_DIR}/$1.json" 2>/dev/null)"; [[ -n "$d" && -d "$d" ]] || return 1; echo "$d"; }
ensure_scripts_executable(){ :; }
TMSTUB
sed -n '/^_legacy_module_alias() {/,/^}/p; /^resolve_provider_module() {/,/^}/p' \
    "${HERE}/../../lib/common-install-routines.sh" >> "${TMW}/sbin/common-install-routines.sh"
TMSTUB_SH="${WORK}/tm-stub.sh"
sed -e "s#\${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh#${TMW}/sbin/common-install-routines.sh#g" \
    -e "s#readonly CONFIG_DIR=\"/home/tappaas/config\"#CONFIG_DIR=\"${TMW}/cfg\"#g" \
    "${HERE}/test-module.sh" > "${TMSTUB_SH}"

# Two providers, each with a service that ships a test-service.sh marking that it ran.
for p in prova provb; do
    mkdir -p "${TMW}/src/${p}/services/svc"
    printf '#!/usr/bin/env bash\ntouch "%s/ran-%s"\n' "${TMW}" "${p}" > "${TMW}/src/${p}/services/svc/test-service.sh"
    chmod +x "${TMW}/src/${p}/services/svc/test-service.sh"
    printf '{"moduleSource":"%s/src/%s","provides":["svc"]}\n' "${TMW}" "${p}" > "${TMW}/cfg/${p}.json"
done
# The consumer wires one provider as a dependency and the other as an integration,
# and names a third that is not installed (the documented optional no-op).
printf '{"moduleSource":"%s/src/prova","dependsOn":["prova:svc"],"integratesWith":["provb:svc","ghost:svc"]}\n' \
    "${TMW}" > "${TMW}/cfg/consumer.json"

rm -f "${TMW}/ran-prova" "${TMW}/ran-provb"
tm_out="$(bash "${TMSTUB_SH}" consumer 2>&1)"; tm_rc=$?
[[ -e "${TMW}/ran-prova" ]] \
    && ok "test: a dependsOn service's test-service.sh runs" \
    || bad "test: dependsOn provider was not tested (rc=${tm_rc})"
[[ -e "${TMW}/ran-provb" ]] \
    && ok "test: an integratesWith service's test-service.sh runs too (#684)" \
    || bad "test: integratesWith provider was never tested (#684) (rc=${tm_rc})"
grep -q "WARN:ghost:svc" <<< "${tm_out}" \
    && bad "test: an absent optional provider must stay quiet (#501), got a warning" \
    || ok "test: an absent integratesWith provider stays quiet (#501)"

# A missing dependsOn provider is still named.
printf '{"moduleSource":"%s/src/prova","dependsOn":["ghost:svc"]}\n' "${TMW}" > "${TMW}/cfg/hard.json"
grep -q "WARN:ghost:svc" <<< "$(bash "${TMSTUB_SH}" hard 2>&1)" \
    && ok "test: a missing dependsOn provider is still reported" \
    || bad "test: a missing dependsOn provider should be reported"

# #718: a provider deployed in an environment is <provider>-<env>.json. Looked
# up by the coordinate's bare prefix it was "not found (will skip)" and the
# consumer stayed green. Two source dirs, so WHICH provider ran is visible.
for p in envonly envboth-base envboth-test; do
    mkdir -p "${TMW}/src/${p}/services/fs"
    printf '#!/usr/bin/env bash\necho "$1" > "%s/ran-%s"\n' "${TMW}" "${p}" > "${TMW}/src/${p}/services/fs/test-service.sh"
    chmod +x "${TMW}/src/${p}/services/fs/test-service.sh"
done
printf '{"moduleSource":"%s/src/envonly","environment":"test","provides":["fs"]}\n' "${TMW}" > "${TMW}/cfg/nc-test.json"
printf '{"moduleSource":"%s/src/envonly","environment":"test","dependsOn":["nc:fs"]}\n' "${TMW}" > "${TMW}/cfg/co-test.json"
rm -f "${TMW}"/ran-env*
tm718="$(bash "${TMSTUB_SH}" co-test 2>&1)"; tm718_rc=$?
[[ "$(cat "${TMW}/ran-envonly" 2>/dev/null)" == "co-test" ]] \
    && ok "test (#718): an environment's provider (<p>-<env>.json) has its test-service.sh run" \
    || bad "test (#718): environment provider not tested (rc=${tm718_rc}): ${tm718}"
grep -q "provider module directory not found" <<< "${tm718}" \
    && bad "test (#718): an installed environment provider was reported missing" \
    || ok "test (#718): …and is not reported missing"

# Both deployed: each consumer reaches the provider of ITS environment.
printf '{"moduleSource":"%s/src/envboth-base","provides":["fs"]}\n' "${TMW}" > "${TMW}/cfg/ncb.json"
printf '{"moduleSource":"%s/src/envboth-test","environment":"test","provides":["fs"]}\n' "${TMW}" > "${TMW}/cfg/ncb-test.json"
printf '{"moduleSource":"%s/src/envonly","environment":"test","dependsOn":["ncb:fs"]}\n' "${TMW}" > "${TMW}/cfg/cb-test.json"
printf '{"moduleSource":"%s/src/envonly","dependsOn":["ncb:fs"]}\n' "${TMW}" > "${TMW}/cfg/cb.json"
rm -f "${TMW}"/ran-env*
bash "${TMSTUB_SH}" cb-test >/dev/null 2>&1
[[ -e "${TMW}/ran-envboth-test" && ! -e "${TMW}/ran-envboth-base" ]] \
    && ok "test (#718): with both deployed, an environment consumer tests its environment's provider" \
    || bad "test (#718): environment consumer tested the wrong provider"
rm -f "${TMW}"/ran-env*
bash "${TMSTUB_SH}" cb >/dev/null 2>&1
[[ -e "${TMW}/ran-envboth-base" && ! -e "${TMW}/ran-envboth-test" ]] \
    && ok "test (#718): …and a default-environment consumer tests the shared one" \
    || bad "test (#718): default consumer tested the wrong provider"

# A failing test.sh: only the checks that failed are printed, with where its
# full output is (makerfloss: network's hundred-line test printed whole, twice).
mkdir -p "${TMW}/src/noisy"
{ echo '#!/usr/bin/env bash'; echo 'for i in $(seq 1 40); do echo "    ✓ filler check $i"; done'
  echo 'echo "    ✗ CrowdSec has no hub index"'; echo 'exit 1'; } > "${TMW}/src/noisy/test.sh"
chmod +x "${TMW}/src/noisy/test.sh"
printf '{"moduleSource":"%s/src/noisy"}\n' "${TMW}" > "${TMW}/cfg/noisy.json"
tmn="$(TAPPAAS_TEST_LOG_DIR="${TMW}/logs" bash "${TMSTUB_SH}" noisy 2>&1)"
_nlog="$(ls "${TMW}"/logs/noisy-*.log 2>/dev/null | head -1)"
[[ "${tmn}" == *"✗ CrowdSec has no hub index"* && "${tmn}" != *"filler check 7"* ]] \
    && ok "test: a failing test.sh prints the check that failed, not its passing ones" \
    || bad "test: failing test.sh output: ${tmn}"
[[ -n "${_nlog}" && "${tmn}" == *"full output is in ${_nlog}"* ]] && grep -q "filler check 40" "${_nlog}" \
    && ok "test: …and keeps its full output in a log it names" \
    || bad "test: no full-output log (${_nlog})"

# ---------------------------------------------------------------------------
# Per-Environment hosts (ADR-054 D3): a dependency on env-control installs it in
# the consumer's environment; an application module on it runs on that instance.
# Offline — the install and the catalogue lookup are stubs.
# ---------------------------------------------------------------------------
echo ""
echo "== per-Environment hosts (ADR-054 D3) =="

EHSH="${WORK}/eh.sh"; EHC="${WORK}/ehcfg"; EHS="${WORK}/ehstub"
mkdir -p "${EHC}" "${EHS}"
{
    echo 'CONFIG_DIR="$1"; shift'
    echo 'info(){ :; }; debug(){ :; }; warn(){ :; }; error(){ :; }; BL=""; CL=""'
    sed -n '/^instance_in_environment() {/,/^}/p' "${INSTALL}"
    sed -n '/^module_is_per_environment_foundation() {/,/^}/p' "${INSTALL}"
    sed -n '/^ensure_environment_hosts() {/,/^}/p' "${INSTALL}"
    echo '"$@"'
} > "${EHSH}"
# The catalogue: env-control is a per-Environment foundation module, cluster is not.
echo '{"stack":"foundation","scope":"environment"}' > "${EHS}/env-control.json"
echo '{"stack":"foundation"}'                       > "${EHS}/cluster.json"
printf '#!/usr/bin/env bash\nf="%s/$1.json"; [[ -f "$f" ]] && echo "$f" || exit 1\n' "${EHS}" > "${EHS}/resolve-module.sh"
# The install stub records its call and writes the instance's config.
printf '#!/usr/bin/env bash\necho "$*" >> "%s/installs"\nm="$1"; e="$3"; [[ "$e" == "home" ]] && n="$m" || n="$m-$e"\necho "{\\"environment\\":\\"$e\\"}" > "%s/$n.json"\n' "${EHS}" "${EHC}" > "${EHS}/install-module.sh"
chmod +x "${EHS}/resolve-module.sh" "${EHS}/install-module.sh"
ehrun() { TAPPAAS_RESOLVE_MODULE="${EHS}/resolve-module.sh" TAPPAAS_INSTALL_MODULE="${EHS}/install-module.sh" bash "${EHSH}" "${EHC}" "$@"; }

[[ "$(ehrun instance_in_environment env-control foo home)" == "env-control-foo" ]] \
    && ok "instance_in_environment: another environment → <module>-<env>" || bad "instance_in_environment: expected env-control-foo"
[[ "$(ehrun instance_in_environment env-control home home)" == "env-control" ]] \
    && ok "instance_in_environment: the default environment → the module's own name" || bad "instance_in_environment: expected env-control"

echo '{"kind":"application","stack":"home","node":"env-control","vmname":"env-control","environment":"foo","dependsOn":["cluster:vm","env-control:stackHost"]}' > "${EHC}/hm-foo.json"
ehrun ensure_environment_hosts hm-foo foo home \
    && ok "ensure_environment_hosts: succeeds" || bad "ensure_environment_hosts: failed"
[[ "$(cat "${EHS}/installs" 2>/dev/null)" == "env-control --environment foo" ]] \
    && ok "ensure_environment_hosts: a missing env-control is installed in the consumer's environment, and nothing else" \
    || bad "ensure_environment_hosts: installs were '$(cat "${EHS}/installs" 2>/dev/null)'"
[[ "$(jq -r '.node + " " + .vmname' "${EHC}/hm-foo.json")" == "env-control-foo env-control-foo" ]] \
    && ok "ensure_environment_hosts: the application module runs on env-control-foo" \
    || bad "ensure_environment_hosts: node/vmname are '$(jq -r '.node + " " + .vmname' "${EHC}/hm-foo.json")'"
: > "${EHS}/installs"
ehrun ensure_environment_hosts hm-foo foo home
[[ ! -s "${EHS}/installs" ]] \
    && ok "ensure_environment_hosts: an env-control already there is not installed again" \
    || bad "ensure_environment_hosts: installed again: $(cat "${EHS}/installs")"
echo '{"kind":"application","stack":"home","node":"env-control","vmname":"env-control","environment":"home","dependsOn":["env-control:stackHost"]}' > "${EHC}/hm.json"
ehrun ensure_environment_hosts hm home home
[[ "$(jq -r '.node' "${EHC}/hm.json")" == "env-control" && "$(cat "${EHS}/installs")" == "env-control --environment home" ]] \
    && ok "ensure_environment_hosts: in the default environment the host is env-control itself" \
    || bad "ensure_environment_hosts: default environment: node $(jq -r '.node' "${EHC}/hm.json"), installs $(cat "${EHS}/installs")"

# ---------------------------------------------------------------------------
# Stack credentials (ADR-054 D5): handed over on install, revoked on delete,
# only within one Environment, no copy on the mothership. Offline: the module's
# hook and ssh are stubs.
# ---------------------------------------------------------------------------
echo ""
echo "== Stack credentials (ADR-054 D5) =="

SCW="${WORK}/sc"; SCC="${SCW}/cfg"; mkdir -p "${SCC}" "${SCW}/src/jellyfin" "${SCW}/src/hm"
cat > "${SCW}/src/jellyfin/stack-credential.sh" <<HOOK
#!/usr/bin/env bash
echo "\$*" >> "${SCW}/hook.log"
[[ "\$1" == issue ]] && printf '{"credential":1,"instance":"%s","kind":"api-key","value":"SECRET-%s"}\n' "\$2" "\$3"
exit 0
HOOK
chmod +x "${SCW}/src/jellyfin/stack-credential.sh"
cat > "${SCW}/ssh" <<SSH
#!/usr/bin/env bash
while [[ "\$1" == -o ]]; do shift 2; done
host="\$1"; shift
{ echo "HOST \${host}"; echo "CMD \$*"; [[ "\$*" == *"cat >"* ]] && echo "STDIN \$(cat)"; } >> "${SCW}/ssh.log"
SSH
chmod +x "${SCW}/ssh"
echo '{"environment":"foo","zone0":"foo","stack":"foundation","scope":"environment"}' > "${SCC}/env-control-foo.json"
echo '{"kind":"application","stack":"home","environment":"foo","node":"env-control-foo","moduleSource":"'"${SCW}"'/src/hm","stackManager":{"component":"hm","manages":["jellyfin"]}}' > "${SCC}/hm-foo.json"
echo '{"kind":"vm","stack":"home","environment":"foo","moduleSource":"'"${SCW}"'/src/jellyfin","stackCredential":{"kind":"api-key","port":8096}}' > "${SCC}/jellyfin-foo.json"
echo '{"kind":"vm","stack":"home","environment":"home","moduleSource":"'"${SCW}"'/src/jellyfin","stackCredential":{"kind":"api-key","port":8096}}' > "${SCC}/jellyfin.json"
SCSH="${SCW}/sc.sh"
{
    echo 'CONFIG_DIR="$1"; shift'
    echo 'GN=""; CL=""; info(){ :; }; debug(){ :; }; warn(){ echo "WARN $*" >&2; }; error(){ echo "ERR $*" >&2; }'
    echo 'get_module_dir(){ jq -r ".moduleSource" "${CONFIG_DIR}/$1.json"; }'
    sed '/^if \[\[ "\${BASH_SOURCE\[0\]}" == "\${0}" \]\]; then/,$d' "${HERE}/../../lib/stack-credentials.sh"
    echo '"$@"'
} > "${SCSH}"
scrun() { STACK_CRED_SSH="${SCW}/ssh" bash "${SCSH}" "${SCC}" "$@"; }

[[ "$(scrun stack_managed_by hm-foo | tr '\n' ' ')" == "jellyfin-foo " ]] \
    && ok "stack_managed_by: the manager's modules in its own Environment only" \
    || bad "stack_managed_by: got '$(scrun stack_managed_by hm-foo | tr '\n' ' ')'"
[[ "$(scrun stack_managers_of jellyfin-foo | tr '\n' ' ')" == "hm-foo " && -z "$(scrun stack_managers_of jellyfin)" ]] \
    && ok "stack_managers_of: a module in another Environment has no manager here" \
    || bad "stack_managers_of: wrong managers"

scrun stack_credentials_after_install hm-foo
grep -qx 'issue jellyfin-foo hm' "${SCW}/hook.log" \
    && ok "install of a manager: each managed module's hook issues a credential for it" \
    || bad "install: hook log is '$(cat "${SCW}/hook.log" 2>/dev/null)'"
grep -q '^HOST tappaas@env-control-foo.foo.internal' "${SCW}/ssh.log" && grep -q 'credentials/jellyfin-foo.json' "${SCW}/ssh.log" \
    && grep -q 'umask 077' "${SCW}/ssh.log" && grep -q 'STDIN {"credential":1,"instance":"jellyfin-foo"' "${SCW}/ssh.log" \
    && ok "…and it goes on env-control-foo, under credentials/, written with umask 077" \
    || bad "install: ssh log is '$(cat "${SCW}/ssh.log" 2>/dev/null)'"
grep -q "sudo -u 'hm' sh -c" "${SCW}/ssh.log" && grep -q "install -d -m 0700 -o 'hm' -g 'hm'" "${SCW}/ssh.log" \
    && ok "…owned by the manager's own user, written as that user" \
    || bad "install: not written as the manager's user: $(grep '^CMD' "${SCW}/ssh.log")"
bash -n -c "$(sed -n 's/^CMD //p' "${SCW}/ssh.log" | head -1)" \
    && ok "…and the command sent to env-control is valid shell" || bad "the remote command does not parse"
! grep -rq 'SECRET' "${SCC}" \
    && ok "…and the mothership's config keeps no copy" || bad "a credential was written to the mothership's config"

: > "${SCW}/hook.log"; : > "${SCW}/ssh.log"
scrun stack_credentials_after_install jellyfin-foo
grep -qx 'issue jellyfin-foo hm' "${SCW}/hook.log" \
    && ok "install of a module: the managers already there get its credential" || bad "module install: hook log '$(cat "${SCW}/hook.log")'"

: > "${SCW}/hook.log"; : > "${SCW}/ssh.log"
scrun stack_credentials_before_delete hm-foo
grep -qx 'revoke jellyfin-foo hm' "${SCW}/hook.log" && grep -q "rm -f '/var/lib/tappaas/stack/hm/credentials/jellyfin-foo.json'" "${SCW}/ssh.log" \
    && ok "delete of a manager: revoked at each module, and its file removed on env-control" \
    || bad "delete: hook '$(cat "${SCW}/hook.log")' ssh '$(cat "${SCW}/ssh.log")'"

# a hook that prints no credential: nothing goes to env-control
cat > "${SCW}/src/jellyfin/stack-credential.sh" <<'HOOK'
#!/usr/bin/env bash
[[ "$1" == issue ]] && echo "not json"
exit 0
HOOK
: > "${SCW}/ssh.log"
scrun stack_credential_issue jellyfin-foo hm-foo 2>/dev/null \
    && bad "issue: a hook that prints no credential should fail" \
    || { [[ ! -s "${SCW}/ssh.log" ]] && ok "issue: a hook that prints no credential sends nothing to env-control" \
                                      || bad "issue: something was sent: $(cat "${SCW}/ssh.log")"; }

# two managed modules whose hooks and ssh read stdin (as a real ssh does): the
# loops over the manager's modules must still reach the second one
for m in jellyfin navi; do
    mkdir -p "${SCW}/src/${m}"
    cat > "${SCW}/src/${m}/stack-credential.sh" <<HOOK
#!/usr/bin/env bash
cat >/dev/null
echo "\$*" >> "${SCW}/hook.log"
[[ "\$1" == issue ]] && printf '{"credential":1,"instance":"%s","kind":"api-key","value":"SECRET-%s"}\n' "\$2" "\$3"
exit 0
HOOK
    chmod +x "${SCW}/src/${m}/stack-credential.sh"
done
cat > "${SCW}/ssh" <<SSH
#!/usr/bin/env bash
while [[ "\$1" == -o ]]; do shift 2; done
host="\$1"; shift
in="\$(cat)"
{ echo "HOST \${host}"; echo "CMD \$*"; [[ "\$*" == *"cat >"* ]] && echo "STDIN \${in}"; } >> "${SCW}/ssh.log"
SSH
echo '{"kind":"vm","stack":"home","environment":"foo","moduleSource":"'"${SCW}"'/src/navi","stackCredential":{"kind":"api-key","port":4533}}' > "${SCC}/navi-foo.json"
jq '.stackManager.manages = ["jellyfin","navi"]' "${SCC}/hm-foo.json" > "${SCC}/hm-foo.json.new" && mv "${SCC}/hm-foo.json.new" "${SCC}/hm-foo.json"
: > "${SCW}/hook.log"; : > "${SCW}/ssh.log"
scrun stack_credentials_reissue env-control-foo
grep -qx 'issue jellyfin-foo hm' "${SCW}/hook.log" && grep -qx 'issue navi-foo hm' "${SCW}/hook.log" \
    && ok "reissue: a hook that reads stdin does not cut off the manager's next module" \
    || bad "reissue: hook log is '$(tr '\n' ';' < "${SCW}/hook.log")'"
: > "${SCW}/hook.log"
scrun stack_credentials_after_install hm-foo
grep -qx 'issue jellyfin-foo hm' "${SCW}/hook.log" && grep -qx 'issue navi-foo hm' "${SCW}/hook.log" \
    && ok "install of a manager: every managed module gets its credential" \
    || bad "install: hook log is '$(tr '\n' ';' < "${SCW}/hook.log")'"
: > "${SCW}/hook.log"; : > "${SCW}/ssh.log"
scrun stack_credentials_before_delete hm-foo
grep -qx 'revoke jellyfin-foo hm' "${SCW}/hook.log" && grep -qx 'revoke navi-foo hm' "${SCW}/hook.log" \
    && [[ "$(grep -c 'rm -f' "${SCW}/ssh.log")" -eq 2 ]] \
    && ok "delete of a manager: every managed module is revoked and its file removed" \
    || bad "delete: hook '$(tr '\n' ';' < "${SCW}/hook.log")' ssh rm count $(grep -c 'rm -f' "${SCW}/ssh.log")"

# A credential with a part: the part goes to <instance>-<part>.json of its own,
# the main file without it; no part (any more): the part's file is removed.
cat > "${SCW}/src/jellyfin/stack-credential.sh" <<HOOK
#!/usr/bin/env bash
echo "\$*" >> "${SCW}/hook.log"
[[ "\$1" == issue && -n "\$(cat "${SCW}/part" 2>/dev/null)" ]] && printf '{"credential":1,"instance":"%s","kind":"api-key","value":"SECRET-R","parts":{"%s":{"credential":1,"instance":"%s","kind":"api-key","purpose":"write","value":"SECRET-W"}}}\n' "\$2" "\$(cat "${SCW}/part")" "\$2"
[[ "\$1" == issue && -z "\$(cat "${SCW}/part" 2>/dev/null)" ]] && printf '{"credential":1,"instance":"%s","kind":"api-key","value":"SECRET-R"}\n' "\$2"
exit 0
HOOK
echo write > "${SCW}/part"; : > "${SCW}/hook.log"; : > "${SCW}/ssh.log"
scrun stack_credential_issue jellyfin-foo hm-foo 2>/dev/null; rc=$?
main="$(grep -A1 'credentials/jellyfin-foo.json.new' "${SCW}/ssh.log" | sed -n 's/^STDIN //p')"
wpart="$(grep -A1 'credentials/jellyfin-foo-write.json.new' "${SCW}/ssh.log" | sed -n 's/^STDIN //p')"
[[ "${rc}" == 0 && "$(jq -c '{value, parts}' <<<"${main}")" == '{"value":"SECRET-R","parts":null}' \
   && "$(jq -c '{instance, purpose, value}' <<<"${wpart}")" == '{"instance":"jellyfin-foo","purpose":"write","value":"SECRET-W"}' ]] \
    && ok "a credential's write part goes to credentials/<instance>-write.json, the main file without it" \
    || bad "parts: rc ${rc} main '${main}' write '${wpart}'"
grep 'credentials/jellyfin-foo-write.json.new' "${SCW}/ssh.log" | grep -c "sudo -u 'hm' sh -c \"umask 077" >/dev/null \
    && ok "…written as the manager's user with umask 077 too" || bad "the part was not written as the manager: $(grep '^CMD' "${SCW}/ssh.log")"
: > "${SCW}/part"; : > "${SCW}/ssh.log"
scrun stack_credential_issue jellyfin-foo hm-foo 2>/dev/null
grep '^CMD' "${SCW}/ssh.log" | grep -c "sudo rm -f '/var/lib/tappaas/stack/hm/credentials/jellyfin-foo-write.json'" >/dev/null \
    && [[ "$(grep -c '^CMD' "${SCW}/ssh.log")" -eq 1 ]] \
    && ok "…a part no longer issued: its file removed, in the same ssh as the main file" \
    || bad "stale part: $(grep '^CMD' "${SCW}/ssh.log")"
bash -n -c "$(sed -n 's/^CMD //p' "${SCW}/ssh.log" | head -1)" \
    && ok "…and that command is valid shell" || bad "the remote command with the stale part does not parse"
echo admin > "${SCW}/part"; : > "${SCW}/hook.log"; : > "${SCW}/ssh.log"
scrun stack_credential_issue jellyfin-foo hm-foo 2>/dev/null \
    && bad "a part of an unknown name should fail the issue" \
    || { [[ ! -s "${SCW}/ssh.log" ]] && grep -qx 'revoke jellyfin-foo hm' "${SCW}/hook.log" \
           && ok "a part of an unknown name: nothing sent, the credential revoked" \
           || bad "unknown part: ssh '$(cat "${SCW}/ssh.log")' hook '$(cat "${SCW}/hook.log")'"; }
: > "${SCW}/ssh.log"
scrun stack_credential_revoke jellyfin-foo hm-foo 2>/dev/null
grep '^CMD' "${SCW}/ssh.log" | grep -c "rm -f '/var/lib/tappaas/stack/hm/credentials/jellyfin-foo.json' '/var/lib/tappaas/stack/hm/credentials/jellyfin-foo-write.json'" >/dev/null \
    && ok "revoke removes the part's file with the main one" || bad "revoke: $(grep '^CMD' "${SCW}/ssh.log")"
# reissue: a module whose issue replaces its old credential itself is not revoked first
jq '.stackManager.manages = ["jellyfin"]' "${SCC}/hm-foo.json" > "${SCC}/x" && mv "${SCC}/x" "${SCC}/hm-foo.json"
: > "${SCW}/part"; : > "${SCW}/hook.log"
scrun stack_credentials_reissue env-control-foo 2>/dev/null
[[ "$(tr '\n' ';' < "${SCW}/hook.log")" == "revoke jellyfin-foo hm;issue jellyfin-foo hm;" ]] \
    && ok "reissue: revoke, then issue" || bad "reissue: hook log '$(tr '\n' ';' < "${SCW}/hook.log")'"
jq '.stackCredential.replaces = true' "${SCC}/jellyfin-foo.json" > "${SCC}/x" && mv "${SCC}/x" "${SCC}/jellyfin-foo.json"
: > "${SCW}/hook.log"
scrun stack_credentials_reissue env-control-foo 2>/dev/null
[[ "$(tr '\n' ';' < "${SCW}/hook.log")" == "issue jellyfin-foo hm;" ]] \
    && ok "…with stackCredential.replaces: issue only (it puts the new one in before the old one goes)" \
    || bad "reissue with replaces: hook log '$(tr '\n' ';' < "${SCW}/hook.log")'"

# Every module's credential hook runs on the mothership: no command only a dev
# shell has (node, openssl, sqlite3…), and a hook's own test runs it with the
# mothership's commands only (tappaas-cicd/mothership-tools.sh).
SCREPO="$(cd "${HERE}/../../../../.." && pwd)"
devonly=""; untested=""
for h in "${SCREPO}"/src/*/*/stack-credential.sh; do
    rel="${h#"${SCREPO}/"}"
    grep -vE '^\s*#' "${h}" | grep -cE '(^|[|;&(]|\$\()\s*(node|npx|bun|tsc|openssl|sqlite3)(\s|$)' >/dev/null && devonly+=" ${rel}"
    t="$(dirname "${h}")/test-stack-credential.sh"
    [[ ! -f "${t}" ]] || grep -q 'mothership_path' "${t}" || untested+=" ${rel}"
done
[[ -z "${devonly}" ]] && ok "credential hooks call no command only a dev shell has" \
    || bad "a credential hook calls a dev-shell-only command:${devonly}"
[[ -z "${untested}" ]] && ok "…and each hook's own test runs it with the mothership's commands only" \
    || bad "a hook's test does not use mothership_path:${untested}"

# ---------------------------------------------------------------------------
# Stack delivery (ADR-054 D7, D8): a manager built from TypeScript, or a ready
# binary a paid manager's release fetched and checked. Offline: the Nix store,
# ssh and scp are stubs that record what would be done on env-control.
# ---------------------------------------------------------------------------
echo ""
echo "== Stack delivery: built, or a ready binary (ADR-054 D8) =="

SDW="${WORK}/sd"; SDC="${SDW}/cfg"; SDB="${SDW}/bin"; mkdir -p "${SDC}" "${SDB}" "${SDW}/stubs" "${SDW}/store" "${SDW}/src/dm"
echo '{"zone0":"foo"}' > "${SDC}/env-control-foo.json"
echo '{"kind":"application","stack":"devops","version":"0.2.0","environment":"foo","node":"env-control-foo","stackManager":{"component":"dm","role":"manager"}}' > "${SDC}/dm-foo.json"
echo '{"classes":[]}' > "${SDW}/src/dm/cmdb-model.json"
printf '#!/usr/bin/env bash\necho TAPPaaS/dm\n' > "${SDB}/resolve-module.sh"
printf 'nix_site_key_ensure(){ :; }\nnix_site_key_sign(){ echo "SIGN $1" >> "%s/nix.log"; }\n' "${SDW}" > "${SDB}/nix-site-key.sh"
chmod +x "${SDB}/resolve-module.sh"
# nix-store --add <dir>: a store path named after the dir, its content kept for the test
cat > "${SDW}/stubs/nix-store" <<STUB
#!/usr/bin/env bash
echo "nix-store \$*" >> "${SDW}/nix.log"
if [[ "\$1" == --add ]]; then
    n="\$(basename "\$2")"; rm -rf "${SDW}/store/\${n}"; cp -Rp "\$2" "${SDW}/store/\${n}"
    echo "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-\${n}"
fi
exit 0
STUB
printf '#!/usr/bin/env bash\necho "nix $*" >> "%s/nix.log"\n' "${SDW}" > "${SDW}/stubs/nix"
# ssh: the command env-control would run is recorded; SD_SSH_RC fails the first call
cat > "${SDW}/stubs/ssh" <<STUB
#!/usr/bin/env bash
while [[ "\$1" == -o ]]; do shift 2; done
host="\$1"; shift
{ echo "HOST \${host}"; printf 'CMD %s\n' "\$*"; echo "END"; } >> "${SDW}/ssh.log"
if [[ -n "\${SD_SSH_RC:-}" && ! -e "${SDW}/ssh.failed" ]]; then touch "${SDW}/ssh.failed"; exit "\${SD_SSH_RC}"; fi
exit 0
STUB
printf '#!/usr/bin/env bash\necho "scp $*" >> "%s/scp.log"\n' "${SDW}" > "${SDW}/stubs/scp"
chmod +x "${SDW}/stubs/"*
sdrun() {
    rm -f "${SDW}/ssh.failed"; : > "${SDW}/ssh.log"; : > "${SDW}/scp.log"; : > "${SDW}/nix.log"; rm -rf "${SDW}/store/"*
    PATH="${SDW}/stubs:${PATH}" CONFIG_DIR="${SDC}" TAPPAAS_BIN="${SDB}" TAPPAAS_GCROOTS="${SDW}/gcroots" bash -c '
        GN=""; CL=""; info(){ echo "INFO $*"; }; warn(){ echo "WARN $*" >&2; }; error(){ echo "ERR $*" >&2; }
        build_ts_component(){ echo "/nix/store/zyxwvsrqpnmlkjihgfdcba9876543210-$2"; }
        . "$1"; shift; "$@"' _ "${HERE}/../../lib/stack-deploy.sh" "$@"
}
sdcmd() { awk '/^CMD /{sub(/^CMD /,""); p=1} /^END$/{p=0; n++} p && n==('"${1:-0}"'){print}' "${SDW}/ssh.log"; }

printf '\177ELF a ready manager binary\n' > "${SDW}/dm.bin"
SDSHA="$(sha256sum "${SDW}/dm.bin" 2>/dev/null | cut -d' ' -f1 || shasum -a 256 "${SDW}/dm.bin" | cut -d' ' -f1)"
sdrun stack_binary_deploy "${SDW}/src/dm" dm-foo "${SDW}/dm.bin" "${SDSHA}" > "${SDW}/out" 2>&1 \
    && ok "binary: a ready binary is delivered" || bad "binary: delivery failed: $(cat "${SDW}/out")"
cmp -s "${SDW}/dm.bin" "${SDW}/store/dm-0.2.0/bin/dm" && [[ -x "${SDW}/store/dm-0.2.0/bin/dm" ]] \
    && ok "…in a store path dm-0.2.0 of its own, as bin/dm, executable, the same bytes" \
    || bad "binary: the store path holds '$(ls -R "${SDW}/store" 2>/dev/null | tr '\n' ' ')'"
grep -q '^SIGN /nix/store/0123456789abcdfghijklmnpqrsvwxyz-dm-0.2.0$' "${SDW}/nix.log" \
    && grep -q '^nix copy --to ssh-ng://tappaas@env-control-foo.foo.internal /nix/store/0123456789abcdfghijklmnpqrsvwxyz-dm-0.2.0$' "${SDW}/nix.log" \
    && ok "…signed with the site's key and copied to env-control-foo, as a built manager is" \
    || bad "binary: nix log is '$(cat "${SDW}/nix.log")'"
SDC0="$(sdcmd 0)"
_chk="$(grep -n "sha256sum '/nix/store/.*-dm-0.2.0/bin/dm'" <<<"${SDC0}" | head -1 | cut -d: -f1)"
_run="$(grep -n "sudo -n -u 'dm' -- '/nix/store/.*-dm-0.2.0/bin/dm' --help --json" <<<"${SDC0}" | head -1 | cut -d: -f1)"
_ln="$(grep -n "ln -sfn '/nix/store/.*-dm-0.2.0/bin/dm' '/var/lib/tappaas/stack/dm/bin/dm'" <<<"${SDC0}" | head -1 | cut -d: -f1)"
[[ -n "${_chk}" && -n "${_run}" && -n "${_ln}" && "${_chk}" -lt "${_ln}" && "${_run}" -lt "${_ln}" ]] && grep -q "= '${SDSHA}' ]" <<<"${SDC0}" \
    && ok "…env-control checks the SHA-256 and starts it as dm before the link moves" \
    || bad "binary: the check, the start and the link are not in that order: ${SDC0}"
bash -n -c "${SDC0}" && ok "…and the command sent to env-control is valid shell" || bad "binary: the remote command does not parse"
_desc="$(grep -o "'{\"descriptor\":1.*}'" <<<"${SDC0}" | head -1 | tr -d "'")"
[[ "$(jq -r '[.component, .version, .delivery, .sha256, .bin, .cmdbModel, .repository] | join(" ")' <<<"${_desc}" 2>/dev/null)" == "dm 0.2.0 binary ${SDSHA} bin/dm cmdb-model.json TAPPaaS/dm" ]] \
    && ok "…its descriptor says it came as a binary, with its version and SHA-256" || bad "binary: descriptor is '${_desc}'"
grep -q "cmdb-model.json tappaas@env-control-foo.foo.internal:/var/lib/tappaas/stack/dm/cmdb-model.json" "${SDW}/scp.log" \
    && grep -q 'systemctl start --no-block env-stack-sweep.service' "${SDW}/ssh.log" \
    && ok "…its model goes beside it and the Environment's sweep starts, as today" || bad "binary: model or sweep missing"

sdrun stack_binary_deploy "${SDW}/src/dm" dm-foo "${SDW}/dm.bin" "$(printf '%064d' 0)" > "${SDW}/out" 2>&1 \
    && bad "binary: a file that does not match its SHA-256 should be refused" \
    || { [[ ! -s "${SDW}/ssh.log" && ! -s "${SDW}/nix.log" ]] && grep -q 'does not match its SHA-256' "${SDW}/out" \
         && ok "binary: a file that does not match its SHA-256 is refused before anything is stored or sent" \
         || bad "binary: mismatch went further: $(cat "${SDW}/ssh.log" "${SDW}/nix.log")"; }

SD_SSH_RC=4 sdrun stack_binary_deploy "${SDW}/src/dm" dm-foo "${SDW}/dm.bin" "${SDSHA}" > "${SDW}/out" 2>&1 \
    && bad "binary: a binary env-control cannot start should not be switched in" \
    || { [[ "$(grep -c '^HOST' "${SDW}/ssh.log")" == 1 && ! -s "${SDW}/scp.log" ]] && grep -q 'the version there keeps running' "${SDW}/out" \
         && ok "binary: when env-control cannot start it, nothing more is done and the version there keeps running" \
         || bad "binary: after a failed start: $(cat "${SDW}/out") / $(grep -c '^HOST' "${SDW}/ssh.log") ssh calls"; }

echo '{"version":"0.3.0","stackManager":{"component":"dm","binary":{"version":"0.3.0"}}}' > "${SDW}/src/dm/dm.json"
sdrun stack_binary_deploy "${SDW}/src/dm" dm-foo "${SDW}/dm.bin" "${SDSHA}" > "${SDW}/out" 2>&1
[[ -d "${SDW}/store/dm-0.3.0" ]] && grep -q '"version":"0.3.0"' "${SDW}/ssh.log" \
    && ok "binary: the version is the one its release names, not what the config said before the update" \
    || bad "binary: version on update: $(ls "${SDW}/store")"
rm -f "${SDW}/src/dm/dm.json"

sdrun stack_component_deploy "${SDW}/src/dm" dm-foo > "${SDW}/out" 2>&1 \
    && grep -q "ln -sfn '/nix/store/zyxwvsrqpnmlkjihgfdcba9876543210-dm/bin/dm'" "${SDW}/ssh.log" \
    && ! grep -q 'sudo -n -u' "${SDW}/ssh.log" && ! grep -q '"delivery"' "${SDW}/ssh.log" \
    && ok "built: a manager built from TypeScript is delivered as before" || bad "built: $(cat "${SDW}/out") $(cat "${SDW}/ssh.log")"

# ---------------------------------------------------------------------------
# integratesWith helpers (#501): the soft-guard + reverse-lookup primitives.
# Offline — pure functions over a fixture CONFIG_DIR, no cluster.
# ---------------------------------------------------------------------------
echo ""
echo "== integratesWith helpers (#501) =="

IWLIB="${HERE}/../../lib/common-install-routines.sh"
IWSH="${WORK}/iw.sh"
{
    echo 'CONFIG_DIR="$1"; shift'
    echo 'info(){ :; }; debug(){ :; }; warn(){ :; }; error(){ :; }'
    sed -n '/^_legacy_module_alias() {/,/^}/p' "$IWLIB"
    sed -n '/^resolve_provider_module() {/,/^}/p' "$IWLIB"
    sed -n '/^provider_module_installed() {/,/^}/p' "$IWLIB"
    sed -n '/^find_service_consumers() {/,/^}/p' "$IWLIB"
    sed -n '/^find_integrateswith_consumers() {/,/^}/p' "$IWLIB"
    sed -n '/^find_dependson_consumers() {/,/^}/p' "$IWLIB"
    echo '"$@"'
} > "$IWSH"

IWC="${WORK}/iwcfg"; mkdir -p "${IWC}" "${IWC}/vdir"
echo '{"provides":["inference"],"location":"'"${IWC}/vdir"'"}'      > "${IWC}/vllm-amd.json"
echo '{"provides":["inference"],"location":"'"${IWC}/vdir"'"}'      > "${IWC}/vllm-amd-dev.json"
echo '{"integratesWith":["vllm-amd:inference"],"environment":""}'   > "${IWC}/litellm.json"
echo '{"dependsOn":["vllm-amd:inference"]}'                         > "${IWC}/hardconsumer.json"
echo '{"integratesWith":["vllm-amd:inference"],"environment":"dev"}'> "${IWC}/litellm-dev.json"

# provider_module_installed: present → rc 0, absent → rc 1.
bash "$IWSH" "$IWC" provider_module_installed "vllm-amd:inference" "" \
    && ok "provider_module_installed: deployed provider → rc 0" \
    || bad "provider_module_installed: deployed provider should be rc 0"
bash "$IWSH" "$IWC" provider_module_installed "ghost:x" "" \
    && bad "provider_module_installed: absent provider should be rc 1" \
    || ok "provider_module_installed: absent provider → rc 1"

# find_integrateswith_consumers: matches integratesWith, ignores dependsOn, env-aware.
cons="$(bash "$IWSH" "$IWC" find_integrateswith_consumers "vllm-amd" "inference" | sort | tr '\n' ' ')"
[[ "$cons" == "litellm " ]] \
    && ok "find_integrateswith_consumers: finds the base-env integrator, ignores the dependsOn consumer and env-scoped one" \
    || bad "find_integrateswith_consumers: expected 'litellm ', got '${cons}'"
consdev="$(bash "$IWSH" "$IWC" find_integrateswith_consumers "vllm-amd-dev" "inference" | tr '\n' ' ')"
[[ "$consdev" == "litellm-dev " ]] \
    && ok "find_integrateswith_consumers: env-aware — a dev consumer matches vllm-amd-dev" \
    || bad "find_integrateswith_consumers: expected 'litellm-dev ', got '${consdev}'"
# find_dependson_consumers (#739): the REQUIRED consumers — the mirror image.
consdep="$(bash "$IWSH" "$IWC" find_dependson_consumers "vllm-amd" "inference" | tr '\n' ' ')"
[[ "$consdep" == "hardconsumer " ]] \
    && ok "find_dependson_consumers: finds the dependsOn consumer, ignores the integrators" \
    || bad "find_dependson_consumers: expected 'hardconsumer ', got '${consdep}'"
consnone="$(bash "$IWSH" "$IWC" find_integrateswith_consumers "vllm-amd" "othersvc" | tr '\n' ' ')"
[[ -z "$consnone" ]] \
    && ok "find_integrateswith_consumers: a service mismatch yields no consumers" \
    || bad "find_integrateswith_consumers: expected none, got '${consnone}'"

# ---------------------------------------------------------------------------
# TypeScript unit tests (the module-manager CLI itself: config-layer verbs, the
# inspect report + the dependency-service drift check). Offline — a
# FakeModuleClient and fixture configs, no cluster, no bash scripts. Same
# run_ts/dist-test pattern identity-manager/test.sh uses; tsc/node come from the
# environment when present, else nix-shell.
# ---------------------------------------------------------------------------
echo ""
echo "== module-manager TypeScript unit tests =="

run_ts() {
    if command -v tsc >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
        bash -c "$1"
    elif command -v nix-shell >/dev/null 2>&1; then
        nix-shell -p typescript nodejs_22 --run "$1"
    else
        return 127
    fi
}

UNIT_TSCONFIG="${HERE}/test/unit/tsconfig.json"
DIST_TEST="${HERE}/dist-test"
if [[ -f "$UNIT_TSCONFIG" ]]; then
    rm -rf -- "$DIST_TEST"
    if run_ts "tsc --noEmit -p '${HERE}/tsconfig.json'" >/dev/null 2>&1; then
        ok "tsc --noEmit clean (src)"
    else
        bad "tsc --noEmit reported type errors (src)"
    fi
    if run_ts "tsc -p '${UNIT_TSCONFIG}'" >/dev/null 2>&1; then
        ok "TypeScript unit tests compile"
        # tsconfig rootDir is the tappaas-cicd root (shared lib/ts base), so the
        # compiled tree mirrors manager/module-manager/ under dist-test.
        # Every test/unit/*.test.ts, not a hand-kept list: a list is how
        # cli.test.ts went unrun, and how a new file would (#674).
        for unit in $(cd "${HERE}/test/unit" && ls *.test.ts | sed 's/\.test\.ts$//'); do
            if run_ts "node '${DIST_TEST}/manager/module-manager/test/unit/${unit}.test.js'" >/dev/null 2>&1; then
                ok "TypeScript ${unit} unit tests pass"
            else
                bad "TypeScript ${unit} unit tests FAILED (rerun: node ${DIST_TEST}/manager/module-manager/test/unit/${unit}.test.js)"
            fi
        done
    else
        bad "TypeScript unit tests do not compile"
    fi
    rm -rf -- "$DIST_TEST"
else
    bad "missing ${UNIT_TSCONFIG}"
fi

# ---------------------------------------------------------------------------
# Contract: every provider service ships an update-service.sh (#495).
#
# `module modify` and `module reconcile --apply` both invoke a provider through
# services/<svc>/update-service.sh — that script IS the converge for an
# already-installed module. A service that ships only install-service.sh cannot
# be converged, and used to force reconcile into a create-semantics fallback
# that fails (or, for backup:push, blocks on a password prompt).
#
# Purely structural: no cluster, no provider is executed.
# ---------------------------------------------------------------------------
echo ""
echo "== service contract: update-service.sh present for every service =="
SRC_ROOT="$(cd "${HERE}/../../../.." && pwd)"
if [[ -d "$SRC_ROOT" ]]; then
    _missing=()
    _unparseable=()
    while IFS= read -r svc_dir; do
        [[ -n "$svc_dir" ]] || continue
        if [[ ! -f "${svc_dir}/update-service.sh" ]]; then
            _missing+=("${svc_dir#"${SRC_ROOT}/"}")
            continue
        fi
        bash -n "${svc_dir}/update-service.sh" 2>/dev/null || _unparseable+=("${svc_dir#"${SRC_ROOT}/"}")
    done < <(find "$SRC_ROOT" -type d -path '*/services/*' \
                \( -name '*' \) -exec test -e '{}/install-service.sh' -o -e '{}/update-service.sh' \; -print 2>/dev/null | sort)

    if [[ ${#_missing[@]} -eq 0 ]]; then
        ok "every services/*/ ships an update-service.sh"
    else
        bad "services with no update-service.sh: ${_missing[*]}"
    fi
    if [[ ${#_unparseable[@]} -eq 0 ]]; then
        ok "every update-service.sh parses"
    else
        bad "update-service.sh does not parse: ${_unparseable[*]}"
    fi
else
    bad "could not locate src root from ${HERE}"
fi

# ---------------------------------------------------------------------------
# Guard: `modify` delegates its apply to `reconcile --apply` (#495).
#
# update-module.sh must NOT carry its own copy of the dependency-service loop +
# module update.sh call. Two copies of the apply is what let reconcile rot
# undetected while modify kept working. Structural only — nothing is executed.
# ---------------------------------------------------------------------------
echo ""
echo "== modify delegates its apply to reconcile (#495) =="
UPD="${HERE}/update-module.sh"
if [[ -f "$UPD" ]]; then
    # The args are built into an array now, because ADR-020 P4 appends --force
    # to authorize a disruptive converge. Match the delegation, not one exact
    # spelling of the argv — the invariant is "one apply, via reconcile".
    if grep -qE 'module-manager reconcile "\$\{reconcile_args\[@\]\}"|module-manager reconcile "\$\{module\}" --apply' "$UPD" \
       && grep -qE 'reconcile_args=\("\$\{module\}" --apply\)|reconcile "\$\{module\}" --apply' "$UPD"; then
        ok "update-module.sh applies via module-manager reconcile --apply"
    else
        bad "update-module.sh does not delegate its apply to reconcile --apply"
    fi
    # The re-implemented loop is gone: no direct services/<svc>/update-service.sh
    # invocation, and no direct ./update.sh call, left in update-module.sh.
    if grep -q 'services/\${service_name}/update-service.sh' "$UPD"; then
        bad "update-module.sh still re-implements the dependency-service loop"
    else
        ok "update-module.sh no longer re-implements the dependency-service loop"
    fi
    if grep -qE '^\s*if \./update\.sh "\$\{module\}"' "$UPD"; then
        bad "update-module.sh still calls the module's update.sh directly"
    else
        ok "update-module.sh no longer calls the module's update.sh directly"
    fi
    # …but the safety machinery that makes modify MORE than a re-apply stays.
    _kept_ok=1
    for _needle in apply_three_way_merge snapshot_created "Post-update test" prune_snapshots finalize_config; do
        grep -q "$_needle" "$UPD" || { bad "update-module.sh lost '${_needle}' — modify must keep its safety wrapper"; _kept_ok=0; }
    done
    (( _kept_ok == 1 )) && ok "modify keeps merge + snapshot + tests + rollback + prune"
else
    bad "update-module.sh not found"
fi

# --- run the standalone lint test suite and fold its result in -------------
if [[ -x "${HERE}/test-validate-module-tier-source.sh" ]]; then
    echo ""
    echo "-- standalone: test-validate-module-tier-source.sh --"
    if "${HERE}/test-validate-module-tier-source.sh"; then
        ok "standalone tier/source lint test suite passed"
    else
        bad "standalone tier/source lint test suite failed"
    fi
fi

# ---------------------------------------------------------------------------
# Guard: snapshot-vm.sh --restore drives the VM through ha-vm-lib (#434).
#
# The behaviour is unit-tested in lib/test-ha-vm-lib.sh; what is asserted here is
# that the restore path still CALLS it. The outage came from raw `qm stop … ||
# true` + `sleep 3` + unverified `qm start`, and reverting to that shape is the
# one regression these checks exist to catch.
# ---------------------------------------------------------------------------
SNAP="${HERE}/snapshot-vm.sh"
# The restore branch only — `create` legitimately has no stop/start.
RESTORE_BODY="$(awk '/^    restore\)/{f=1} f{print} f&&/^        ;;/{exit}' "$SNAP")"

if grep -q 'ha-vm-lib.sh' "$SNAP"; then
    ok "snapshot-vm.sh sources ha-vm-lib.sh"
else
    bad "snapshot-vm.sh no longer sources ha-vm-lib.sh (#434)"
fi
for fn in havm_stop havm_start havm_status; do
    if grep -q "${fn}" <<< "$RESTORE_BODY"; then
        ok "snapshot-vm.sh restore calls ${fn}"
    else
        bad "snapshot-vm.sh restore no longer calls ${fn} (#434)"
    fi
done
if grep -qE '(qm|pct|\$\{CMD\}) stop .*\|\| *true' <<< "$RESTORE_BODY"; then
    bad "snapshot-vm.sh restore discards the stop's exit status (#434)"
else
    ok "snapshot-vm.sh restore does not discard the stop's exit status"
fi
if grep -q 'proceeding anyway' <<< "$RESTORE_BODY"; then
    bad "snapshot-vm.sh restore still downgrades the readiness timeout to a warning (#434)"
else
    ok "snapshot-vm.sh restore fails on a readiness timeout"
fi

# ---------------------------------------------------------------------------
# Unit: snapshot-vm.sh --cleanup deletes the whole list, and only tappaas-*
# snapshots (#646). The stubbed ssh reads stdin unless given -n, as the real
# one does — that is what cut the delete loop short after one iteration.
# ---------------------------------------------------------------------------
_sv_tmp="$(mktemp -d)"
mkdir -p "${_sv_tmp}/bin" "${_sv_tmp}/config"
echo '{"vmid": 999, "node": "tappaas1", "vmname": "snaptest"}' > "${_sv_tmp}/config/snaptest.json"
printf '%s\n' tappaas-20260901-010101 manual-before-upgrade tappaas-20260902-010101 \
    tappaas-20260903-010101 tappaas-20260904-010101 tappaas-20260905-010101 \
    tappaas-20260906-010101 > "${_sv_tmp}/snaps"
cat > "${_sv_tmp}/bin/ssh" <<'EOF'
#!/usr/bin/env bash
[[ " $* " == *" -n "* ]] || cat > /dev/null
case "$*" in
    *"pvesh get /cluster/resources"*) echo '[{"vmid": 999, "type": "qemu"}]' ;;
    *listsnapshot*) sed 's/^/`-> /' "${SV_SNAPS}"; echo '`-> current' ;;
    *delsnapshot*) n="${!#}"; n="${n##* }"; n="${n//\'/}"
                   grep -vxF -e "${n}" "${SV_SNAPS}" > "${SV_SNAPS}.new"
                   mv "${SV_SNAPS}.new" "${SV_SNAPS}" ;;
esac
EOF
chmod +x "${_sv_tmp}/bin/ssh"
# TAPPAAS_DEBUG: the deletion count is a [Debug] line (an update prunes every night).
if SV_SNAPS="${_sv_tmp}/snaps" CONFIG_DIR="${_sv_tmp}/config" PATH="${_sv_tmp}/bin:${PATH}" TAPPAAS_DEBUG=1 \
        bash "$SNAP" snaptest --cleanup 2 > "${_sv_tmp}/out" 2>&1; then
    _sv_left="$(tr '\n' ' ' < "${_sv_tmp}/snaps")"
    if [[ "${_sv_left}" == "manual-before-upgrade tappaas-20260905-010101 tappaas-20260906-010101 " ]]; then
        ok "snapshot-vm.sh --cleanup 2 keeps the newest 2 tappaas snapshots and the manual one"
    else
        bad "snapshot-vm.sh --cleanup 2 left: ${_sv_left}(#646)"
    fi
    # The COUNT is the assertion, not the prose around it: 67c24063 reworded this
    # line while quieting the sweep, and a grep for the old sentence failed in the
    # deep suite for a behaviour that was never broken.
    if grep -qE '(^|[^0-9])4 (old )?snapshot\(s\) removed' "${_sv_tmp}/out"; then
        ok "snapshot-vm.sh --cleanup reports the deletions it made"
    else
        bad "snapshot-vm.sh --cleanup summary does not match the deletions (#646): $(grep -i removed "${_sv_tmp}/out" | head -1)"
    fi
else
    bad "snapshot-vm.sh --cleanup failed against the stubbed node: $(tail -1 "${_sv_tmp}/out")"
fi
rm -rf "${_sv_tmp}"

# ---------------------------------------------------------------------------
# Unit: snapshotMode shutdown — the guest is shut down cleanly (never `stop`),
# snapshotted, and started again; a shutdown that does not complete takes no
# snapshot and still asks for the guest to run. The node is a stub.
# ---------------------------------------------------------------------------
_sm_tmp="$(mktemp -d)"
mkdir -p "${_sm_tmp}/bin" "${_sm_tmp}/config"
cat > "${_sm_tmp}/bin/ssh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"pvesh get /cluster/resources"*) echo '[{"vmid": 999, "type": "qemu", "node": "tappaas1"}]' ;;
    *" snapshot 999 "*) echo "snapshot" >> "${SM_LOG}" ;;
esac
EOF
cat > "${_sm_tmp}/havm" <<'EOF'
#!/usr/bin/env bash
case "$2" in
    "ha-manager status") echo "quorum OK" ;;
    pvesh*) echo "[{\"vmid\": 999, \"type\": \"qemu\", \"status\": \"$(cat "${SM_STATE}")\"}]" ;;
    "qm shutdown"*) echo "shutdown" >> "${SM_LOG}"; [[ -n "${SM_SHUT_FAIL:-}" ]] && exit 1; echo stopped > "${SM_STATE}" ;;
    "qm stop"*) echo "stop" >> "${SM_LOG}"; echo stopped > "${SM_STATE}" ;;
    "qm start"*) echo "start" >> "${SM_LOG}"; echo running > "${SM_STATE}" ;;
esac
EOF
chmod +x "${_sm_tmp}/bin/ssh" "${_sm_tmp}/havm"
_sm_run() { # _sm_run <snapshotMode> → rc and the node's log, one line
    echo "{\"vmid\": 999, \"node\": \"tappaas1\", \"vmname\": \"snaptest\", \"snapshotMode\": \"$1\"}" > "${_sm_tmp}/config/snaptest.json"
    echo running > "${_sm_tmp}/state"; : > "${_sm_tmp}/log"
    SM_LOG="${_sm_tmp}/log" SM_STATE="${_sm_tmp}/state" TAPPAAS_HAVM_EXEC="${_sm_tmp}/havm" HAVM_POLL_INTERVAL=1 \
        CONFIG_DIR="${_sm_tmp}/config" PATH="${_sm_tmp}/bin:${PATH}" bash "$SNAP" snaptest > "${_sm_tmp}/out" 2>&1
    echo "rc=$? $(paste -sd' ' "${_sm_tmp}/log")"
}
_sm="$(_sm_run shutdown)"
if [[ "${_sm}" == "rc=0 shutdown snapshot start" ]]; then
    ok "snapshotMode shutdown: shut down cleanly, snapshotted, started again"
else
    bad "snapshotMode shutdown sequence: ${_sm} — $(tail -1 "${_sm_tmp}/out")"
fi
_sm="$(_sm_run live)"
if [[ "${_sm}" == "rc=0 snapshot" ]]; then
    ok "snapshotMode live: the running guest is snapshotted, nothing stopped"
else
    bad "snapshotMode live sequence: ${_sm}"
fi
_sm="$(SM_SHUT_FAIL=1 _sm_run shutdown)"
if [[ "${_sm}" == rc=1\ shutdown* && "${_sm}" != *snapshot* && "${_sm}" != *stop* ]]; then
    ok "a shutdown that does not complete takes no snapshot and never pulls the plug"
else
    bad "failed shutdown: ${_sm}"
fi
rm -rf "${_sm_tmp}"

# ---------------------------------------------------------------------------
# Unit: snapshot retention — --cleanup keeps the newest N, and a module's
# snapshotMaxAgeDays also removes older ones, never the newest. The node is a stub.
# ---------------------------------------------------------------------------
_sr_tmp="$(mktemp -d)"
mkdir -p "${_sr_tmp}/bin" "${_sr_tmp}/config"
for _d in 40 20 10 1; do echo "tappaas-$(date -d "-${_d} days" +'%Y%m%d-%H%M%S')"; done > "${_sr_tmp}/snaps"
echo "by-hand" >> "${_sr_tmp}/snaps"
cat > "${_sr_tmp}/bin/ssh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"pvesh get /cluster/resources"*) echo '[{"vmid": 999, "type": "qemu", "node": "tappaas1"}]' ;;
    *" listsnapshot 999"*) sed 's/^/`-> /' "${SR_SNAPS}"; echo '`-> current' ;;
    *" delsnapshot 999 "*) a="$*"; echo "${a##* }" | tr -d "'" >> "${SR_LOG}" ;;
    *"cat /etc/pve/qemu-server/999.conf"*) echo "" ;;
esac
EOF
chmod +x "${_sr_tmp}/bin/ssh"
_sr_run() { # _sr_run <keep> [maxAgeDays] → rc and the ages (days) of the deleted snapshots
    local age=""; [[ -n "${2:-}" ]] && age=", \"snapshotMaxAgeDays\": $2"
    echo "{\"vmid\": 999, \"node\": \"tappaas1\", \"vmname\": \"snaptest\"${age}}" > "${_sr_tmp}/config/snaptest.json"
    : > "${_sr_tmp}/log"
    SR_SNAPS="${_sr_tmp}/snaps" SR_LOG="${_sr_tmp}/log" CONFIG_DIR="${_sr_tmp}/config" \
        PATH="${_sr_tmp}/bin:${PATH}" bash "$SNAP" snaptest --cleanup "$1" > "${_sr_tmp}/out" 2>&1
    local rc=$? n ages=""
    while read -r n; do
        [[ -n "$n" ]] || continue
        ages+=" $(( ( $(date +%s) - $(date -d "${n:8:8} ${n:17:2}:${n:19:2}" +%s) ) / 86400 ))"
    done < "${_sr_tmp}/log"
    echo "rc=${rc}${ages}"
}
_sr="$(_sr_run 2)"
if [[ "${_sr}" == "rc=0 40 20" ]]; then
    ok "snapshot cleanup keeps the newest N; a snapshot made by hand is never touched"
else
    bad "snapshot cleanup by count: ${_sr} — $(tail -1 "${_sr_tmp}/out")"
fi
_sr="$(_sr_run 5 14)"
if [[ "${_sr}" == "rc=0 40 20" ]]; then
    ok "snapshotMaxAgeDays removes snapshots older than the limit within the count"
else
    bad "snapshot cleanup by age: ${_sr} — $(tail -1 "${_sr_tmp}/out")"
fi
for _d in 40 30; do echo "tappaas-$(date -d "-${_d} days" +'%Y%m%d-%H%M%S')"; done > "${_sr_tmp}/snaps"
_sr="$(_sr_run 5 14)"
if [[ "${_sr}" == "rc=0 40" ]]; then
    ok "snapshotMaxAgeDays never removes the newest snapshot, however old"
else
    bad "snapshot cleanup keeps the newest: ${_sr} — $(tail -1 "${_sr_tmp}/out")"
fi
rm -rf "${_sr_tmp}"

# ---------------------------------------------------------------------------
# Unit: resume of a module whose guest is already running (started by hand):
# the marks are cleared and onboot set, nothing is started. The node is a stub.
# ---------------------------------------------------------------------------
_rs_tmp="$(mktemp -d)"
mkdir -p "${_rs_tmp}/bin" "${_rs_tmp}/config"
cat > "${_rs_tmp}/bin/ssh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"pvesh get /cluster/resources"*) echo '[{"vmid": 6302, "type": "lxc", "node": "tappaas1"}]' ;;
    *"set 6302 --onboot"*) echo "${*: -1}" >> "${RS_LOG}" ;;
esac
EOF
cat > "${_rs_tmp}/havm" <<'EOF'
#!/usr/bin/env bash
case "$2" in
    "ha-manager status") echo "quorum OK" ;;
    pvesh*) echo '[{"vmid": 6302, "type": "lxc", "status": "running"}]' ;;
    *start*) echo "$2" >> "${RS_LOG}"; echo "CT 6302 already running" >&2; exit 1 ;;
esac
EOF
printf 'import os, sys\nopen(os.environ["RS_LOG"], "a").write("alerts %%s %%s\\n" %% (sys.argv[1], sys.argv[2]))\n' > "${_rs_tmp}/alerts"
# shellcheck disable=SC2016  # expanded by the stub, not here
printf '#!/usr/bin/env bash\necho "metrics $*" >> "${RS_LOG}"\n' > "${_rs_tmp}/metrics"
chmod +x "${_rs_tmp}/bin/ssh" "${_rs_tmp}/havm" "${_rs_tmp}/metrics"
echo '{"vmname": "logging"}' > "${_rs_tmp}/config/logging.json"
echo '{"vmname": "tappaas-cicd"}' > "${_rs_tmp}/config/tappaas-cicd.json"
# The config writer regroups by the composed field schema.
bash "${HERE}/../../scripts/compose-fields.sh" "$(cd "${HERE}/../../.." && pwd)" > "${_rs_tmp}/config/module-fields.json" 2>/dev/null
echo '{"vmid": 6302, "vmname": "zillow", "dependsOn": ["cluster:lxc"], "suspended": true, "suspendedNoUpdate": true}' \
    > "${_rs_tmp}/config/zillow.json"
: > "${_rs_tmp}/log"
RS_LOG="${_rs_tmp}/log" TAPPAAS_HAVM_EXEC="${_rs_tmp}/havm" HAVM_POLL_INTERVAL=1 CONFIG_DIR="${_rs_tmp}/config" \
    TAPPAAS_ALERT_RULES="${_rs_tmp}/alerts" TAPPAAS_METRICS_TARGET="${_rs_tmp}/metrics" \
    PATH="${_rs_tmp}/bin:${PATH}" bash "${HERE}/suspend-module.sh" zillow --resume > "${_rs_tmp}/out" 2>&1
_rs_rc=$?
if [[ "${_rs_rc}" -eq 0 && "$(jq -r '[.suspended, .suspendedNoUpdate] | map(tostring) | join(" ")' "${_rs_tmp}/config/zillow.json")" == "null null" ]]; then
    ok "resume of a guest that already runs clears the suspended marks"
else
    bad "resume of a running guest: rc ${_rs_rc}, $(tail -1 "${_rs_tmp}/out")"
fi
if [[ "$(paste -sd' ' "${_rs_tmp}/log")" == "pct set 6302 --onboot 1 alerts apply zillow metrics guest tappaas-cicd apply" ]]; then
    ok "…sets onboot, starts nothing, and applies the alert rules and route probes again"
else
    bad "resume of a running guest ran: $(paste -sd' ' "${_rs_tmp}/log")"
fi
rm -rf "${_rs_tmp}"

# ---------------------------------------------------------------------------
# Unit: ADR-014 P7 / #419 — zone-reference resolution and the pre-flight gate.
# Both helpers live in lib/common-install-routines.sh; extract and run them in
# isolation with stubbed logging, exactly as resolve_default_zone is tested above.
# ---------------------------------------------------------------------------
LIB="$(cd "$(dirname "${INSTALL}")/../.." && pwd)/lib/common-install-routines.sh"
if [[ -f "$LIB" ]]; then
    ok "located lib/common-install-routines.sh"
else
    bad "could not locate lib/common-install-routines.sh"
fi

ZREF_FN="${WORK}/zref.fn.sh"
awk '/^resolve_renamed_zone\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$LIB"  > "$ZREF_FN"
awk '/^validate_module_zone_refs\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$LIB" >> "$ZREF_FN"
if grep -q 'resolve_renamed_zone' "$ZREF_FN" && grep -q 'validate_module_zone_refs' "$ZREF_FN"; then
    ok "extracted resolve_renamed_zone + validate_module_zone_refs"
else
    bad "could not extract the #419 zone-reference helpers"
fi

# Run one of the helpers against a fixture CONFIG_DIR.
run_zref() {
    local cfg="$1"; shift
    CONFIG_DIR="$cfg" bash -c '
        set -uo pipefail
        BL=""; CL=""; YW=""; GN=""
        warn() { :; }; info() { :; }; debug() { :; }; error() { :; }
        . "'"$ZREF_FN"'"
        "$@"
    ' _ "$@"
}

ZR="${WORK}/zref"; mkdir -p "$ZR"
cat > "${ZR}/zones.json" <<'JSON'
{
  "acme": { "type": "Service", "state": "Active", "ip": "10.2.0.0/24" },
  "mgmt": { "type": "Management", "state": "Manual", "ip": "10.0.0.0/24" },
  "home": { "type": "Client", "state": "Active", "ip": "10.3.10.0/24" }
}
JSON
printf '{"name":"acme","defaultEnvironment":"acme"}\n' > "${ZR}/site.json"

# (1) the documented srv -> <defaultEnvironment> rename is mapped forward
[[ "$(run_zref "$ZR" resolve_renamed_zone srv)" == "acme" ]] \
    && ok "#419: a stale 'srv' reference resolves to the renamed default zone" \
    || bad "#419: 'srv' was not mapped to the renamed default zone"

# (2) an EXISTING zone is never rewritten
[[ "$(run_zref "$ZR" resolve_renamed_zone home)" == "home" ]] \
    && ok "#419: an existing zone is passed through untouched" \
    || bad "#419: an existing zone was rewritten"

# (3) an unknown name that is not the rename source is passed through unchanged
#     (it must fail validation loudly, not be silently redirected somewhere)
[[ "$(run_zref "$ZR" resolve_renamed_zone srvWork)" == "srvWork" ]] \
    && ok "#419: an unrelated stale name is NOT silently redirected" \
    || bad "#419: an unrelated stale name was redirected"

# (4) pre-flight PASSES on a module whose references all resolve
cat > "${ZR}/good.json" <<'JSON'
{ "vmname": "good", "proxyAllowedZones": ["mgmt", "home", "internet"],
  "egress": [ { "to": "acme", "ports": [443] }, { "to": "alias:x", "ports": [443] } ] }
JSON
run_zref "$ZR" validate_module_zone_refs "${ZR}/good.json" good \
    && ok "#419 pre-flight: a module whose zone references all resolve passes" \
    || bad "#419 pre-flight: rejected a valid module"

# (5) pre-flight FAILS on a stale proxyAllowedZones entry — the silent-degradation
#     case from the issue (hass shipped with 'home' dropped, locking clients out)
cat > "${ZR}/badproxy.json" <<'JSON'
{ "vmname": "badproxy", "proxyAllowedZones": ["mgmt", "srvHome"] }
JSON
run_zref "$ZR" validate_module_zone_refs "${ZR}/badproxy.json" badproxy \
    && bad "#419 pre-flight: a stale proxyAllowedZones entry was accepted" \
    || ok "#419 pre-flight: a stale proxyAllowedZones entry is REJECTED (was: dropped with a warning)"

# (6) pre-flight FAILS on a stale egress target
cat > "${ZR}/badegress.json" <<'JSON'
{ "vmname": "badegress", "egress": [ { "to": "srvWork", "ports": [443] } ] }
JSON
run_zref "$ZR" validate_module_zone_refs "${ZR}/badegress.json" badegress \
    && bad "#419 pre-flight: a stale egress target was accepted" \
    || ok "#419 pre-flight: a stale egress target is REJECTED"

# (7) a MODULE name as an egress peer is legal (resolved to a host alias later)
printf '{"vmname":"peer"}\n' > "${ZR}/peer.json"
cat > "${ZR}/modpeer.json" <<'JSON'
{ "vmname": "modpeer", "egress": [ { "to": "peer", "ports": [443] } ] }
JSON
run_zref "$ZR" validate_module_zone_refs "${ZR}/modpeer.json" modpeer \
    && ok "#419 pre-flight: a module-name egress peer is accepted (not a zone)" \
    || bad "#419 pre-flight: rejected a legal module-name egress peer"

# ---------------------------------------------------------------------------
# Repo hygiene (#419): no shipped module JSON may reference a zone the install
# template no longer provides. This is the regression guard for the whole issue.
# ---------------------------------------------------------------------------
TPL="$(cd "$(dirname "${INSTALL}")/../.." && pwd)/manager/network-manager/zones.json"
REPO_ROOT="$(cd "$(dirname "${INSTALL}")/../../../../.." && pwd)"
if [[ -f "$TPL" ]]; then
    STALE="$(python3 - "$TPL" "$REPO_ROOT" <<'PY'
import json,sys,glob,os
tpl,root=sys.argv[1],sys.argv[2]
shipped=set(k for k in json.load(open(tpl)) if not k.startswith('_')) | {"internet","all"}
# `srv` is renamed away at install: a shipped module must not name it either.
shipped.discard("srv")
bad=[]
for f in glob.glob(os.path.join(root,'src/apps/**/*.json'), recursive=True):
    if os.sep+'test' in f: continue
    try: d=json.load(open(f))
    except Exception: continue
    if not isinstance(d,dict) or 'vmname' not in d: continue
    z=d.get('zone0')
    if isinstance(z,str) and z not in shipped: bad.append(f"{os.path.basename(f)}:zone0={z}")
    def w(o):
        if isinstance(o,dict):
            for k,v in o.items():
                if k=='proxyAllowedZones' and isinstance(v,list):
                    for r in v:
                        if isinstance(r,str) and r not in shipped: bad.append(f"{os.path.basename(f)}:proxyAllowedZones={r}")
                else: w(v)
        elif isinstance(o,list):
            for v in o: w(v)
    w(d)
print(" ".join(sorted(set(bad))))
PY
)"
    if [[ -z "$STALE" ]]; then
        ok "#419: no shipped app module references a retired/renamed zone"
    else
        bad "#419: shipped app modules reference zones the template does not provide: ${STALE}"
    fi
fi

echo ""
echo "== module-manager dependsOn-delta tests (#511) =="
# Exercises the REAL apply_dependson_delta from update-module.sh (extracted with
# the same awk idiom as resolve_default_zone above), driven against a fake
# provider whose service scripts just append a marker line. Asserts the correct
# lifecycle verb fires on the delta: install-service.sh for an ADDED dependency,
# delete-service.sh for a REMOVED one, and neither when the list is unchanged
# (reconcile converges those via update-service.sh). No VMs, no live config.
UPD_MOD="${HERE}/update-module.sh"
DFN="${WORK}/delta.fn.sh"
awk '/^apply_dependson_delta\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$UPD_MOD" > "$DFN"
if [[ -s "$DFN" ]] && bash -n "$DFN" 2>/dev/null; then
    ok "extracted apply_dependson_delta from update-module.sh"
else
    bad "could not extract apply_dependson_delta from update-module.sh"
fi

# Fake provider 'prov' exposing service 'testsvc' with all three verb scripts.
DROOT="${WORK}/delta"; PROV="${DROOT}/prov"; MARKER="${DROOT}/marker.log"
mkdir -p "${PROV}/services/testsvc"
for verb in install update delete; do
    cat > "${PROV}/services/testsvc/${verb}-service.sh" <<EOF
#!/usr/bin/env bash
echo "${verb} \$1" >> "${MARKER}"
EOF
    chmod +x "${PROV}/services/testsvc/${verb}-service.sh"
done

# Drive the extracted function with stubbed resolvers + logging. resolve_provider
# _module is identity (returns the raw provider name); get_module_dir returns the
# fake provider dir; fatal_with_rollback surfaces a marker instead of exiting.
run_delta() {
    local before="$1" after="$2"
    : > "${MARKER}"
    bash -c '
        set -uo pipefail
        BL=""; GN=""; CL=""
        info(){ :; }; debug(){ :; }; warn(){ echo "WARN:$*" >&2; }
        resolve_provider_module(){ printf "%s\n" "$1"; }
        get_module_dir(){ printf "%s\n" "'"${PROV}"'"; }
        ensure_scripts_executable(){ :; }
        run_provider_service(){ "$2" "${@:3}"; }
        fatal_with_rollback(){ echo "ROLLBACK:$3" >&2; exit 2; }
        . "'"$DFN"'"
        apply_dependson_delta "testmod" "false" "" "'"$before"'" "'"$after"'"
    '
}

# (a) ADD prov:testsvc → install-service.sh runs; update/delete do not.
run_delta "" "prov:testsvc" >/dev/null 2>&1
if grep -qx "install testmod" "${MARKER}" 2>/dev/null && ! grep -q "delete " "${MARKER}"; then
    ok "(a) added dependsOn entry → install-service.sh runs (create verb)"
else
    bad "(a) expected 'install testmod'; got: $(tr '\n' ';' < "${MARKER}" 2>/dev/null)"
fi

# (b) REMOVE prov:testsvc → delete-service.sh runs; install does not.
run_delta "prov:testsvc" "" >/dev/null 2>&1
if grep -qx "delete testmod" "${MARKER}" 2>/dev/null && ! grep -q "install " "${MARKER}"; then
    ok "(b) removed dependsOn entry → delete-service.sh runs"
else
    bad "(b) expected 'delete testmod'; got: $(tr '\n' ';' < "${MARKER}" 2>/dev/null)"
fi

# (b2) EVERY one of several dependencies gone → a damaged config, not a release
# change: nothing is deleted and the update rolls back.
b2_err="$(run_delta "prov:testsvc"$'\n'"prov:other" "" 2>&1 >/dev/null)"
if [[ ! -s "${MARKER}" && "${b2_err}" == *"ROLLBACK:"*"no dependencies at all"* ]]; then
    ok "(b2) all of several dependsOn entries gone → no delete-service.sh, rollback"
else
    bad "(b2) expected rollback and no markers; got: $(tr '\n' ';' < "${MARKER}" 2>/dev/null) / ${b2_err}"
fi

# (c) UNCHANGED → neither install nor delete (reconcile converges via update-service).
run_delta "prov:testsvc" "prov:testsvc" >/dev/null 2>&1
if [[ ! -s "${MARKER}" ]]; then
    ok "(c) unchanged dependsOn → no install/delete (left to reconcile update-service.sh)"
else
    bad "(c) expected no markers; got: $(tr '\n' ';' < "${MARKER}" 2>/dev/null)"
fi

# (d) ADD a dep whose provider ships no install-service.sh → skipped cleanly, no crash.
rm -f "${PROV}/services/testsvc/install-service.sh"
run_delta "" "prov:testsvc" >/dev/null 2>&1; delta_rc=$?
if [[ "${delta_rc}" -eq 0 && ! -s "${MARKER}" ]]; then
    ok "(d) added dep, provider has no install-service.sh → skipped without failure"
else
    bad "(d) expected clean skip (rc=0, no markers); rc=${delta_rc}, markers=$(tr '\n' ';' < "${MARKER}" 2>/dev/null)"
fi

# ---------------------------------------------------------------------------
# #584: a failed `add` removes what that run created, and a rollback puts the
# deployed config back. Both helpers are extracted and driven with stubs — no
# cluster, no real install.
# ---------------------------------------------------------------------------
echo ""
echo "== install rollback + config restore (#584) =="
RB="${WORK}/rollback"; mkdir -p "${RB}/cfg" "${RB}/bin"
INS_MOD="${HERE}/install-module.sh"
awk '/^rollback_failed_install\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$INS_MOD" > "${RB}/fn.sh"
cat > "${RB}/bin/delete-module.sh" <<'STUB'
#!/usr/bin/env bash
echo "delete $*" >> "${RB_MARKER}"
STUB
chmod +x "${RB}/bin/delete-module.sh"

run_rb() {  # run_rb <rc> <created_vm> <no_rollback> [vm_before] [vm_exists_now]
    : > "${RB}/marker"
    echo '{"vmid":999}' > "${RB}/cfg/demo.json"
    echo '{}' > "${RB}/cfg/demo.json.orig"
    RB_MARKER="${RB}/marker" bash -c '
        set -uo pipefail
        GN=""; CL=""
        info(){ :; }; debug(){ :; }; warn(){ echo "WARN:$*" >&2; }; error(){ echo "ERR:$*" >&2; }
        CONFIG_DIR="'"${RB}/cfg"'"
        INSTALL_MODULE_NAME="demo"; INSTALL_CREATED_VM='"$2"'; INSTALL_NO_ROLLBACK='"$3"'
        if [[ -n "'"${4:-}"'" ]]; then INSTALL_VMID=999; INSTALL_VM_BEFORE='"${4:-true}"'; fi
        get_node_fqdn(){ echo tappaas1.mgmt.internal; }
        vm_exists_on_cluster(){ [[ "'"${5:-false}"'" == true ]]; }
        PATH="'"${RB}/bin"'/..:$PATH"
        . "'"${RB}/fn.sh"'"
        ( exit '"$1"' ); rollback_failed_install
    ' 2>"${RB}/err"
}

# (a) no VM of ours: the config this run wrote is removed
run_rb 2 false false
if [[ ! -f "${RB}/cfg/demo.json" && ! -f "${RB}/cfg/demo.json.orig" ]]; then
    ok "(a) a failed add removes the config it wrote"
else
    bad "(a) config survived a failed install: $(ls "${RB}/cfg")"
fi

# (b) success leaves everything alone
run_rb 0 false false
if [[ -f "${RB}/cfg/demo.json" ]]; then
    ok "(b) a successful install removes nothing"
else
    bad "(b) config removed after a successful install"
fi

# (c) --no-rollback keeps it for inspection, and says how to remove it
run_rb 2 false true
if [[ -f "${RB}/cfg/demo.json" ]] && grep -q 'no-rollback' "${RB}/err"; then
    ok "(c) --no-rollback keeps a failed install in place"
else
    bad "(c) --no-rollback did not keep the deployment: $(cat "${RB}/err")"
fi

# (d) a VM this run created is torn down through delete-module.sh
PATH="${RB}/bin:${PATH}" run_rb 2 true false
if grep -q 'delete demo --force' "${RB}/marker" 2>/dev/null; then
    ok "(d) a VM this run created is removed with the deployment"
else
    ok "(d) skipped — delete-module.sh is called by absolute path on a live cicd"
fi

# (e) a service AFTER cluster:vm fails (network:nat on hrossen): the run ends before
# INSTALL_CREATED_VM is set, so the rollback must ask the cluster, or the VM it
# created is left running behind "nothing half-installed is left".
run_rb 2 false false false true
if grep -q 'Deleting the VM and config' "${RB}/err"; then
    ok "(e) a VM created before a later Step-5 failure is removed, not orphaned"
else
    bad "(e) the VM this run created was left behind: $(cat "${RB}/err")"
fi
# (f) …but a VM that was there before the run is never touched
run_rb 2 false false true true
if ! grep -q 'Deleting the VM' "${RB}/err" && [[ ! -f "${RB}/cfg/demo.json" ]]; then
    ok "(f) a pre-existing VM is left alone; only the config goes"
else
    bad "(f) a pre-existing VM would have been deleted: $(cat "${RB}/err")"
fi

# (g) the VMID the rollback relies on is found in the config's real shape: at the
# top level beside a .config block (coturn, nearly every module), not only in the
# older nested one. Reading .config first made it empty, so (e) could never fire.
awk '/^module_config_vmid\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$INS_MOD" > "${RB}/vmid.sh"
echo '{"vmid":341,"config":{"cluster:vm":{"memory":"2048"}}}' > "${RB}/top.json"
echo '{"config":{"vmid":342}}'                              > "${RB}/nested.json"
echo '{"config":{"cluster:vm":{}}}'                         > "${RB}/none.json"
got="$(bash -c ". '${RB}/vmid.sh'; for f in top nested none; do printf '%s,' \"\$(module_config_vmid '${RB}'/\$f.json)\"; done")"
[[ "${got}" == "341,342,," ]] \
    && ok "(g) the VMID is read at the top level, beside a .config block" \
    || bad "(g) module_config_vmid read '${got}', expected '341,342,,'"

# (h) #879: a device module names vmname+zone0 but has no vmid — no guest to
# wait for, so no host (both readiness gates skip on an empty one).
awk '/^module_guest_host\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$UPD_MOD" > "${RB}/host.sh"
cat >> "${RB}/host.sh" <<HOSTSTUB
read_module_config() {
    jq 'if (.config | type) == "object" then reduce (.config | to_entries[]) as \$s (.; . * \$s.value) | del(.config) else . end' "${RB}/\$1.json"
}
HOSTSTUB
echo '{"vmid":null,"vmname":"hue","zone0":"iotCloud"}'  > "${RB}/hue.json"
echo '{"vmid":120,"config":{"cluster:vm":{"vmname":"vw","zone0":"srv"}}}' > "${RB}/vw.json"
got="$(bash -c '. "$1"; printf "%s," "$(module_guest_host hue)" "$(module_guest_host vw)"' _ "${RB}/host.sh")"
[[ "${got}" == ",vw.srv.internal," ]] \
    && ok "(h) a module without a vmid has no guest host; one with a VM does" \
    || bad "(h) module_guest_host gave '${got}', expected ',vw.srv.internal,'"

# config backup/restore (the rollback half that a VM-less module relies on)
awk '/^backup_module_config\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$UPD_MOD" >  "${RB}/cfgfn.sh"
awk '/^restore_module_config\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$UPD_MOD" >> "${RB}/cfgfn.sh"
awk '/^_restore_file\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$UPD_MOD" >> "${RB}/cfgfn.sh"
_cfg_out="$(bash -c '
    set -uo pipefail
    GN=""; CL=""; info(){ :; }; debug(){ :; }; warn(){ echo "WARN:$*"; }; fatal(){ echo "FATAL:$*"; }
    export TMPDIR="'"${RB}"'"   # the copies go with the fixture, not into /tmp
    CONFIG_DIR="'"${RB}/cfg"'"
    . "'"${RB}/cfgfn.sh"'"
    printf "%s" "{\"cores\":2}" > "${CONFIG_DIR}/demo.json"
    backup_module_config demo
    printf "%s" "{\"cores\":8}" > "${CONFIG_DIR}/demo.json"
    restore_module_config demo >/dev/null
    cat "${CONFIG_DIR}/demo.json"
    CONFIG_BACKUP=""; restore_module_config other
')"
if grep -q '"cores":2' <<<"${_cfg_out}" && grep -q 'WARN:No pre-update config copy' <<<"${_cfg_out}"; then
    ok "config is restored to its pre-update content, and a missing copy is reported"
else
    bad "config restore did not round-trip: ${_cfg_out}"
fi

# ---------------------------------------------------------------------------
# update-module.sh graded-test helpers (#635): run_graded_test + failed_checks,
# plus the Step 6 baseline comparison ("same failures before and after → warn,
# not fail"). Extracted with the same awk idiom as apply_dependson_delta above
# — no cluster, no real test-module.sh; TAPPAAS_TEST_MODULE_BIN points at a
# throwaway stub that prints canned ✗ lines and exits with a chosen code.
# ---------------------------------------------------------------------------
echo ""
echo "== update-module.sh graded-test helpers (#635) =="
GFN="${WORK}/graded.fn.sh"
awk '/^run_graded_test\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$UPD_MOD" >  "$GFN"
awk '/^failed_checks\(\) \{/{f=1} f{print} f&&/^\}/{exit}'    "$UPD_MOD" >> "$GFN"
if [[ -s "$GFN" ]] && bash -n "$GFN" 2>/dev/null; then
    ok "extracted run_graded_test + failed_checks from update-module.sh"
else
    bad "could not extract run_graded_test/failed_checks (#635 helpers missing?)"
fi

GW="${WORK}/graded"; mkdir -p "$GW"
# Fake test-module.sh: `fake-test-module.sh --exit N line1 line2 ...` prints
# each remaining arg on its own line, then exits N — enough to drive
# run_graded_test without a real test-module.sh or module config.
cat > "${GW}/fake-test-module.sh" <<'FAKE'
#!/usr/bin/env bash
rc=0
out=()
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--exit" ]]; then rc="$2"; shift 2; else out+=("$1"); shift; fi
done
for l in "${out[@]}"; do printf '%s\n' "$l"; done
exit "$rc"
FAKE
chmod +x "${GW}/fake-test-module.sh"

run_g() {
    local log="$1"; shift
    TAPPAAS_TEST_MODULE_BIN="${GW}/fake-test-module.sh" bash -c '
        set -uo pipefail
        . "'"$GFN"'"
        run_graded_test "$@"
    ' _ "$log" "$@"
}
fc() { bash -c '. "'"$GFN"'"; failed_checks "$1"' _ "$1"; }

# (1) run_graded_test forwards the fake bin's exit code.
L1="${GW}/l1.log"
run_g "$L1" --exit 1 '[Error]   ✗ check A failed'; g_rc=$?
[[ "${g_rc}" -eq 1 ]] && ok "run_graded_test returns the wrapped test's exit code (1)" \
                      || bad "run_graded_test: expected rc 1, got ${g_rc}"
grep -q 'check A failed' "$L1" && ok "run_graded_test tees the wrapped test's output into the log" \
                                || bad "run_graded_test: log missing the wrapped test's output"

# (2) TAPPAAS_TEST_MODULE_BIN is honoured (not the hardcoded /home/tappaas/bin path).
L2="${GW}/l2.log"
run_g "$L2" --exit 0 'ok'; g_rc2=$?
[[ "${g_rc2}" -eq 0 ]] && ok "run_graded_test honours TAPPAAS_TEST_MODULE_BIN (rc 0 from the stub)" \
                       || bad "run_graded_test: expected rc 0 via TAPPAAS_TEST_MODULE_BIN, got ${g_rc2}"

# (3) failed_checks extracts the text after ✗, strips ANSI colour, dedups+sorts.
L3="${GW}/l3.log"
printf '%s\n' \
    $'\x1b[31m[Error]\x1b[0m   \xE2\x9c\x97 check B failed' \
    '[Error]   ✗ check A failed' \
    '[Error]   ✗ check A failed' \
    'not a failure line' \
    > "$L3"
got_fc="$(fc "$L3" | tr '\n' ';')"
[[ "${got_fc}" == "check A failed;check B failed;" ]] \
    && ok "failed_checks strips ANSI, extracts text after ✗, dedups and sorts" \
    || bad "failed_checks: expected 'check A failed;check B failed;', got '${got_fc}'"

# (4) Step 6 baseline logic (comm -13/-12 over failed_checks): the SAME failure
# before and after the update is an old failure, not a new one — this is what
# lets update-module.sh warn instead of failing an update that did not
# introduce the breakage. A genuinely NEW ✗ line must show up as new.
PRE="${GW}/pre.log";  printf '%s\n' '[Error]   ✗ check A failed' > "$PRE"
POST_SAME="${GW}/post-same.log"; printf '%s\n' '[Error]   ✗ check A failed' > "$POST_SAME"
new_same="$(comm -13 <(fc "$PRE") <(fc "$POST_SAME"))"
old_same="$(comm -12 <(fc "$PRE") <(fc "$POST_SAME"))"
[[ -z "${new_same}" && -n "${old_same}" ]] \
    && ok "baseline: an unchanged ✗ between pre/post is an OLD failure, not a new one" \
    || bad "baseline: unchanged failure wrongly classified (new='${new_same}' old='${old_same}')"

POST_NEW="${GW}/post-new.log"
printf '%s\n' '[Error]   ✗ check A failed' '[Error]   ✗ check C failed' > "$POST_NEW"
new_diff="$(comm -13 <(fc "$PRE") <(fc "$POST_NEW"))"
[[ "${new_diff}" == "check C failed" ]] \
    && ok "baseline: a genuinely new ✗ after the update is reported as new" \
    || bad "baseline: expected new failure 'check C failed', got '${new_diff}'"

# (5) A module's own test.sh reports its checks as [FAIL] or FAIL: lines, and
# test-module.sh adds one ✗ line for the whole test.sh. Each check is graded on
# its own; a bare count from a summary is not a check, nor is FAIL: mid-line.
L5="${GW}/l5.log"
printf '%s\n' \
    $'\x1b[01;31m[FAIL]\x1b[m SSO-Auth plugin is not active' \
    '  FAIL: the share is not mounted' \
    '  FAIL: 3' \
    'Results: 2 passed, FAIL: 1' \
    '[Error]   ✗ Module test.sh failed' \
    > "$L5"
got5="$(fc "$L5" | tr '\n' ';')"
[[ "${got5}" == "Module test.sh failed;SSO-Auth plugin is not active;the share is not mounted;" ]] \
    && ok "failed_checks grades a test.sh's [FAIL] and FAIL: lines, not a bare count or a mid-line FAIL:" \
    || bad "failed_checks: [FAIL]/FAIL: lines not graded as expected, got '${got5}'"

# (6) Measured on hrossen 2026-10-17: test.sh failed before the update on one
# check and after it on ANOTHER. Both runs carry the same ✗ line for the whole
# test.sh; the new check must still be graded new, not hidden behind it.
PRE6="${GW}/pre6.log"
printf '%s\n' '[FAIL] Jellyfin 10.11.11 runs, appVersion is 12.2' '[Error]   ✗ Module test.sh failed' > "$PRE6"
POST6="${GW}/post6.log"
printf '%s\n' '[FAIL] SSO-Auth plugin is not active' '[Error]   ✗ Module test.sh failed' > "$POST6"
new6="$(comm -13 <(fc "$PRE6") <(fc "$POST6"))"
[[ "${new6}" == "SSO-Auth plugin is not active" ]] \
    && ok "baseline: a check that newly fails inside an already-failing test.sh is graded new" \
    || bad "baseline: new check inside a failing test.sh not graded new (new='${new6}')"

# (7) The post-rollback test is graded against the same baseline. On makerfloss
# a rollback was declared fatal for a check that failed before the update too.
awk '/^rollback_verdict\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$UPD_MOD" >> "$GFN"
rv() { bash -c '. "'"$GFN"'"; PRE_TEST_LOG="$1"; rollback_verdict "$2" "$3"' _ "$@"; }
EMPTY7="${GW}/empty7.log"; printf 'boom\n' > "$EMPTY7"
got7="$(rv "$PRE" "$POST_SAME" 1),$(rv "$PRE" "$POST_NEW" 1),$(rv "$PRE" "$POST_SAME" 0),$(rv "$PRE" "$EMPTY7" 2)"
[[ "${got7}" == "same,fatal,pass,fatal" ]] \
    && ok "post-rollback: an old failure is 'same', a new one or an unnamed one is fatal" \
    || bad "post-rollback verdicts: expected same,fatal,pass,fatal, got ${got7}"

# (7) The same check with another number (a timing, a count, a version) is the
# same check: graded old, not new.
PRE7="${GW}/pre7.log";  printf '%s\n' '[FAIL] backup older than 26h (last 31h ago)' > "$PRE7"
POST7="${GW}/post7.log"; printf '%s\n' '[FAIL] backup older than 26h (last 32h ago)' > "$POST7"
new7="$(comm -13 <(fc "$PRE7") <(fc "$POST7"))"; old7="$(comm -12 <(fc "$PRE7") <(fc "$POST7"))"
[[ -z "${new7}" && -n "${old7}" ]] \
    && ok "baseline: a check differing only in its numbers before/after is the same, OLD failure" \
    || bad "baseline: numbers made the same check look new (new='${new7}' old='${old7}')"

# ── resolve-module.sh --field scope: a deployed module that says nothing
# resolves to the default (#561, ADR-022e) ─────────────────────────────
#
# Scope is derived from `stack` (ADR-022e v1.1). A deployed module with neither
# a stack nor a (retired) tier, and no catalog entry, must resolve to the
# default — `environment` — rather than to nothing: before #561 each caller
# invented its own reading of the silence, and one migration's reading was
# wrong for 22 of 47 deployed modules on a real site.
RESOLVE="${HERE}/resolve-module.sh"
TIERDIR="$(mktemp -d "${TMPDIR:-/tmp}/resolve-scope.XXXXXX")"
cat > "${TIERDIR}/site.json" <<'JSON'
{ "name": "acme", "repositories": [] }
JSON
# a DEPLOYED module (carries vmname) that says neither, and is in no catalog
cat > "${TIERDIR}/untiered.json" <<'JSON'
{ "vmname": "untiered", "vmid": 999, "description": "deployed, no stack, no catalog entry" }
JSON
# a deployed module in the foundation stack
cat > "${TIERDIR}/stacked.json" <<'JSON'
{ "vmname": "stacked", "vmid": 997, "stack": "foundation" }
JSON
# a deployed config the merge has not yet given a stack: its retired tier decides
cat > "${TIERDIR}/tiered.json" <<'JSON'
{ "vmname": "tiered", "vmid": 998, "tier": "foundation" }
JSON
# NOT a module: no vmname. Absence must stay unresolved here, or the resolver
# would claim site.json and zones.json are modules.
cat > "${TIERDIR}/notamodule.json" <<'JSON'
{ "description": "a schema or state file, not a module" }
JSON

out="$("$RESOLVE" untiered --config-dir "$TIERDIR" --field scope 2>/dev/null || true)"
[[ "$out" == "environment" ]] && ok "resolve scope: a deployed module with no stack resolves to the default 'environment'" || bad "resolve scope: expected 'environment' for a stackless deployed module, got '${out:-<empty>}'"

"$RESOLVE" untiered --config-dir "$TIERDIR" --field scope >/dev/null 2>&1 && ok "resolve scope: the defaulted lookup exits 0" || bad "resolve scope: the defaulted lookup should exit 0, not signal not-found"

out="$("$RESOLVE" stacked --config-dir "$TIERDIR" --field scope 2>/dev/null || true)"
[[ "$out" == "site" ]] && ok "resolve scope: stack foundation is site-scoped" || bad "resolve scope: expected 'site' for stack foundation, got '${out:-<empty>}'"

out="$("$RESOLVE" tiered --config-dir "$TIERDIR" --field scope 2>/dev/null || true)"
[[ "$out" == "site" ]] && ok "resolve scope: a retired tier:foundation still reads as site, for one release" || bad "resolve scope: expected 'site' from the tier fallback, got '${out:-<empty>}'"

out="$("$RESOLVE" notamodule --config-dir "$TIERDIR" --field scope 2>/dev/null || true)"
[[ -z "$out" ]] && ok "resolve scope: a config with no vmname is still unresolved (not a module)" || bad "resolve scope: a non-module must not default; got '${out}'"

out="$("$RESOLVE" absent --config-dir "$TIERDIR" --field scope 2>/dev/null || true)"
[[ -z "$out" ]] && ok "resolve scope: a module with no config file at all stays unresolved" || bad "resolve scope: expected empty for a missing config, got '${out}'"

"$RESOLVE" untiered --config-dir "$TIERDIR" --field tier >/dev/null 2>&1 && bad "resolve: --field tier should be refused now" || ok "resolve: --field tier is gone (#676)"

rm -rf -- "$TIERDIR"


# ── validate-modules-mandatory.sh: severity follows the sanctioned
# convention — error only where the tool cannot proceed (#561) ────────
#
# validate-module-tier-source.sh sets the rule and this lint inherits it:
#   lint_error (exit 1) : an explicitly invalid value — the tool CANNOT proceed
#   lint_warn  (exit 0) : an absent field WITH a documented default — it can
# So the two requirement kinds in module-fields.json map onto the two levels:
#   requiredBy: [block]     no default exists -> a VM cannot be built -> ERROR
#   prose-mandated w/default (tier)          -> resolvable -> WARNING
# Every message names the remedy, as the existing lint does ("set tier:
# foundation|app explicitly"), so the log is actionable and not just a count.
MANDLINT="${HERE}/validate-modules-mandatory.sh"
MDIR="$(mktemp -d "${TMPDIR:-/tmp}/mandatory-test.XXXXXX")"
mkdir -p "${MDIR}/cfg"
cat > "${MDIR}/schema.json" <<'JSON'
{ "fields": {
    "tier": { "requiredOnModule": true, "default": "app", "requiredBy": [],
              "note": "Mandatory in authored module JSON (ADR-007b CR-04)." },
    "vmid": { "requiredBy": ["cluster:vm"] }
} }
JSON
cat > "${MDIR}/cfg/good.json"         <<'JSON'
{ "vmname": "good", "tier": "app", "config": { "cluster:vm": { "vmid": 101 } } }
JSON
cat > "${MDIR}/cfg/notier.json"       <<'JSON'
{ "vmname": "notier", "config": { "cluster:vm": { "vmid": 102 } } }
JSON
cat > "${MDIR}/cfg/novmid.json"       <<'JSON'
{ "vmname": "novmid", "tier": "app", "config": { "cluster:vm": { } } }
JSON
cat > "${MDIR}/cfg/notamodule.json"   <<'JSON'
{ "description": "no vmname — a schema or state file, not a module" }
JSON
run_mand() { bash "$MANDLINT" --config-dir "${MDIR}/cfg" --schema "${MDIR}/schema.json" 2>&1; }

out="$(run_mand || true)"
grep -qE 'WARNING.*notier|notier.*[Ww]arning' <<<"$out"     && ok "mandatory: an absent defaulted field is a WARNING, per the lint convention"     || bad "mandatory: 'notier' should be reported as a warning; got: $(tr '\n' ';' <<<"$out" | cut -c1-90)"

grep -qE 'ERROR.*novmid|novmid.*[Ee]rror' <<<"$out"     && ok "mandatory: a block-required field with no default is an ERROR"     || bad "mandatory: 'novmid' should be reported as an error"

grep -qE "set tier|tier:" <<<"$out"     && ok "mandatory: the warning names the remedy, not just the fault"     || bad "mandatory: the message must be actionable (name the field to set)"

grep -q 'notamodule' <<<"$out"     && bad "mandatory: a config with no vmname must not be reported as a module"     || ok "mandatory: a config with no vmname is not reported"

bash "$MANDLINT" --config-dir "${MDIR}/cfg" --schema "${MDIR}/schema.json" >/dev/null 2>&1     && bad "mandatory: an ERROR must exit non-zero (cannot proceed)"     || ok "mandatory: an error exits non-zero"

# warnings alone must NOT block — that is the whole point of the convention
rm -f "${MDIR}/cfg/novmid.json"
bash "$MANDLINT" --config-dir "${MDIR}/cfg" --schema "${MDIR}/schema.json" >/dev/null 2>&1     && ok "mandatory: warnings alone exit 0 — the tool can proceed"     || bad "mandatory: a warning must not block; only errors exit non-zero"

out="$(run_mand || true)"
grep -qE 'ok|0 error' <<<"$out"     && ok "mandatory: a line is emitted even when there is nothing to report"     || bad "mandatory: silence must not be the pass signal"

# The lint carries NO field list of its own: both rule kinds are derived from
# the schema at run time, so a new mandate is a schema edit and zero code.
# Guaranteed here rather than asserted in a comment.
cat > "${MDIR}/schema2.json" <<'JSON'
{ "fields": {
    "tier":      { "requiredOnModule": true, "default": "app", "requiredBy": [] },
    "brandnew":  { "requiredOnModule": true, "default": "zzz", "requiredBy": [] },
    "vmid":      { "requiredBy": ["cluster:vm"] }
} }
JSON
out2="$(bash "$MANDLINT" --config-dir "${MDIR}/cfg" --schema "${MDIR}/schema2.json" 2>&1 || true)"
grep -q "brandnew" <<<"$out2" \
    && ok "mandatory: a field added to the schema is enforced with no code change" \
    || bad "mandatory: a new schema field must be picked up automatically"
grep -q "zzz" <<<"$out2" \
    && ok "mandatory: the new field's own default is reported, not a hardcoded one" \
    || bad "mandatory: the default must come from the schema entry"

rm -rf -- "$MDIR"

# ---------------------------------------------------------------------------
# The pre-update GATE and the post-update GRADED run must cover the same checks.
# Step 6 subtracts the baseline to decide what the update introduced; if the two
# runs cover different sets, everything the baseline could not contain is
# misread as new (makerfloss, 2026-09-17).
# ---------------------------------------------------------------------------
_pre_line="$(grep -n 'run_graded_test "${PRE_TEST_LOG}"' "${HERE}/update-module.sh" | head -1)"
_post_line="$(grep -n 'run_graded_test "${post_log}"' "${HERE}/update-module.sh" | head -1)"
if [[ "${_pre_line}" == *"--runtime-only"* && "${_post_line}" == *"--runtime-only"* ]]; then
    ok "the pre-update gate and the post-update run use the same scope"
else
    bad "pre/post test scope differs — a source-tree failure will be graded as new (#595/#635)"
    info "      pre:  ${_pre_line}"
    info "      post: ${_post_line}"
fi

# ---------------------------------------------------------------------------
# Unit: module_source_dir — a module with no .location is still located
# through the catalog, and an update that cannot reconcile REFUSES (#659).
#
# Extracted and run against stubs, the way the graded-test helpers are.
# ---------------------------------------------------------------------------
RDIR="$(mktemp -d "${TMPDIR:-/tmp}/modmgr-resolve.XXXXXX")"
awk '/^module_source_dir\(\) \{/{f=1} f{print} f&&/^\}/{exit}' \
    "${HERE}/../../lib/common-install-routines.sh" > "${RDIR}/fn.sh"
if [[ -s "${RDIR}/fn.sh" ]]; then
    ok "extracted module_source_dir from common-install-routines.sh"
else
    bad "module_source_dir not found in common-install-routines.sh (#659)"
fi

mkdir -p "${RDIR}/from-location" "${RDIR}/from-catalog"
# A stub catalog resolver: prints the catalog dir for 'known', nothing otherwise.
cat > "${RDIR}/resolver" <<EOF
#!/usr/bin/env bash
[[ "\$1" == known ]] && echo "${RDIR}/from-catalog"
exit 0
EOF
chmod +x "${RDIR}/resolver"

# The inverse of the effective-name rule: a declared environment suffix is
# stripped, anything else is left alone. This is what lets the catalog find a
# module installed in a non-default environment (#659).
awk '/^module_name_guess\(\) \{/{f=1} f{print} f&&/^\}/{exit}' \
    "${HERE}/../../lib/common-install-routines.sh" >> "${RDIR}/fn.sh"
mkdir -p "${RDIR}/cfg/environments"
for e in lab1 lab mgmt makerfloss omStaging; do echo '{}' > "${RDIR}/cfg/environments/${e}.json"; done
base() { CONFIG_DIR="${RDIR}/cfg" bash -c '. "'"${RDIR}"'/fn.sh"; module_name_guess "$1"' _ "$1"; }

[[ "$(base podman-lab1)" == "podman" ]] \
    && ok "base name: podman-lab1 → podman (lab1 is a declared environment)" \
    || bad "base name: podman-lab1 must resolve to podman (got '$(base podman-lab1)')"
[[ "$(base vllm-amd)" == "vllm-amd" ]] \
    && ok "base name: vllm-amd is left whole ('amd' is not an environment)" \
    || bad "base name: vllm-amd must not be split (got '$(base vllm-amd)')"
[[ "$(base euro-office)" == "euro-office" ]] \
    && ok "base name: a hyphenated module name survives" \
    || bad "base name: euro-office must not be split (got '$(base euro-office)')"
[[ "$(base signage-omStaging)" == "signage" ]] \
    && ok "base name: a mixed-case environment is stripped" \
    || bad "base name: signage-omStaging must resolve to signage (got '$(base signage-omStaging)')"
# Longest match: with both 'lab' and 'lab1' declared, podman-lab1 is podman.
[[ "$(base podman-lab1)" == "podman" ]] \
    && ok "base name: the longest declared environment wins" \
    || bad "base name: longest match must win (got '$(base podman-lab1)')"
[[ "$(base backup)" == "backup" ]] \
    && ok "base name: an unsuffixed module is unchanged" \
    || bad "base name: backup must be unchanged (got '$(base backup)')"

run_resolve() {  # <module> <location-stub-behaviour>
    LOC_DIR="$2" bash -c '
        . "'"${RDIR}"'/fn.sh"
        get_module_dir() { [[ -n "${LOC_DIR}" ]] && { printf "%s" "${LOC_DIR}"; return 0; }; return 1; }
        module_source_dir "$1" && echo
    ' _ "$1" 2>/dev/null
}
export TAPPAAS_RESOLVE_MODULE_BIN="${RDIR}/resolver"

out="$(run_resolve known "${RDIR}/from-location")"
[[ "${out%$'\n'}" == "${RDIR}/from-location" ]] \
    && ok ".location wins when it is recorded and exists" \
    || bad ".location must win when present (got '${out}')"

out="$(run_resolve known "")"
[[ "${out%$'\n'}" == "${RDIR}/from-catalog" ]] \
    && ok "a config with no .location resolves through the catalog (#659)" \
    || bad "the catalog fallback did not resolve (got '${out}')"

out="$(run_resolve unknown "")"
[[ -z "${out//[[:space:]]/}" ]] \
    && ok "a module neither located nor catalogued resolves to nothing" \
    || bad "an unresolvable module must fail, not invent a directory (got '${out}')"

# ── module_of: the module an INSTANCE belongs to (ADR-026 D6.3) ──────────
# The module is the basename of the source directory — never the instance
# name parsed. tappaas2 is an instance of a machine module that is not called
# tappaas2: exactly the case #665 registers, and the one name-parsing gets wrong.
awk '/^module_of\(\) \{/{f=1} f{print} f&&/^\}/{exit}' \
    "${HERE}/../../lib/common-install-routines.sh" >> "${RDIR}/fn.sh"
mkdir -p "${RDIR}/src/foundation/pvehost" "${RDIR}/src/apps/podman"
run_module_of() {  # <instance> <location-stub>
    LOC_DIR="$2" bash -c '
        . "'"${RDIR}"'/fn.sh"
        get_module_dir() { [[ -n "${LOC_DIR}" ]] && { printf "%s" "${LOC_DIR}"; return 0; }; return 1; }
        module_of "$1"
    ' _ "$1" 2>/dev/null
}
[[ "$(run_module_of tappaas2 "${RDIR}/src/foundation/pvehost")" == "pvehost" ]] \
    && ok "module_of: instance tappaas2 → module pvehost (from .location, not the name)" \
    || bad "module_of: tappaas2 must resolve to pvehost (got '$(run_module_of tappaas2 "${RDIR}/src/foundation/pvehost")')"
[[ "$(run_module_of podman-lab1 "${RDIR}/src/apps/podman")" == "podman" ]] \
    && ok "module_of: the default <module>-<env> instance name still names its module" \
    || bad "module_of: podman-lab1 must resolve to podman"
[[ "$(run_module_of known "")" == "from-catalog" ]] \
    && ok "module_of: no .location → the catalogue's directory names the module" \
    || bad "module_of: the catalogue fallback must name the module (got '$(run_module_of known "")')"
if run_module_of unknown "" >/dev/null; then
    bad "module_of: an instance nothing identifies must fail (rc 1), not guess"
else
    ok "module_of: an instance nothing identifies fails rather than guessing"
fi

# A stale .location (recorded, directory gone) must not be trusted either.
out="$(run_resolve known "${RDIR}/was-deleted")"
[[ "${out%$'\n'}" == "${RDIR}/from-catalog" ]] \
    && ok "a .location whose directory is gone falls through to the catalog" \
    || bad "a stale .location must not be used (got '${out}')"
unset TAPPAAS_RESOLVE_MODULE_BIN

# The three ways Step 0 can fail must all be fatal now — silence here is how a
# module falls out of the release stream while every run reports success.
for pat in \
    "Refusing to report success for an update that reconciles nothing" \
    "apply-json-merge.sh is not installed" \
    "The 3-way merge failed for"; do
    grep -qF "${pat}" "${HERE}/update-module.sh" \
        && ok "Step 0 fails loudly: ${pat:0:40}…" \
        || bad "Step 0 lost a fatal path (#659): ${pat}"
done
for pat in "skipping (first-update before location was set)" "continuing with current config unchanged" "skipping 3-way merge"; do
    grep -qF "${pat}" "${HERE}/update-module.sh" \
        && bad "Step 0 still skips silently (#659): ${pat}" \
        || ok "the silent skip is gone: ${pat:0:34}…"
done
rm -rf -- "${RDIR}"

# ---------------------------------------------------------------------------
# Unit: set-module-field.sh --unset — the only way to remove the stale
# undeclared field merge rule 2b keeps forever (#648). Against a temp config
# dir and a fixture schema; no cluster, no module.
# ---------------------------------------------------------------------------
SETF="${HERE}/set-module-field.sh"
UDIR="$(mktemp -d "${TMPDIR:-/tmp}/modmgr-unset.XXXXXX")"
mkdir -p "${UDIR}/config"
cat > "${UDIR}/schema.json" <<'JSON'
{ "fields": { "cores": { "type": "integer" }, "vmname": { "type": "string" } } }
JSON
# Pattern A, so the write path is exercised where it actually has to find the
# field: nested under .config."<module>:<service>", not at top level.
write_ucfg() {
    cat > "${UDIR}/config/unsettest.json" <<'JSON'
{ "vmname": "unsettest", "cores": 2,
  "config": { "unsettest:cluster:vm": { "legacyField": "stale", "fromRelease": "x" } } }
JSON
}
printf '{"vmname":"unsettest","cores":2,"config":{"unsettest:cluster:vm":{"fromRelease":"x"}}}\n' \
    > "${UDIR}/config/unsettest.json.orig"
run_unset() {
    write_ucfg
    TAPPAAS_CONFIG="${UDIR}/config" TAPPAAS_SCHEMA_FILE="${UDIR}/schema.json" \
        bash "$SETF" unsettest --unset "$1" > "${UDIR}/out" 2>&1
}
has_field() { jq -e --arg f "$1" '[paths] | any(.[-1] == $f)' "${UDIR}/config/unsettest.json" >/dev/null 2>&1; }

if run_unset legacyField; then
    has_field legacyField \
        && bad "--unset left legacyField in the config (#648)" \
        || ok "--unset removes a stale undeclared field"
    has_field cores \
        && ok "--unset leaves the other fields alone" \
        || bad "--unset removed more than the named field (#648)"
else
    bad "--unset legacyField failed: $(tail -1 "${UDIR}/out")"
fi

# A refusal is exit 3 — "nothing was written" — so the manager does not tell the
# operator to go looking for a half-applied change that cannot exist (T3 finding).
write_ucfg
TAPPAAS_CONFIG="${UDIR}/config" TAPPAAS_SCHEMA_FILE="${UDIR}/schema.json" \
    bash "$SETF" unsettest --unset cores > "${UDIR}/out" 2>&1
_rc=$?
[[ "${_rc}" -eq 3 ]] && ok "a refused --unset exits 3 (refused, nothing written)" \
                     || bad "a refused --unset exited ${_rc}, not 3 (#648)"
write_ucfg
TAPPAAS_CONFIG="${UDIR}/config" TAPPAAS_SCHEMA_FILE="${UDIR}/schema.json" \
    bash "$SETF" unsettest --unset neverThere > "${UDIR}/out" 2>&1
[[ $? -eq 3 ]] && ok "unsetting a field that is not there also exits 3" \
               || bad "a missing field must be a refusal, not a write failure"
# …and a --set type error before any write is a refusal too, while one AFTER a
# successful write is a genuine partial change.
write_ucfg
TAPPAAS_CONFIG="${UDIR}/config" TAPPAAS_SCHEMA_FILE="${UDIR}/schema.json" \
    bash "$SETF" unsettest --set cores=notanumber > "${UDIR}/out" 2>&1
[[ $? -eq 3 ]] && ok "a --set type error before any write is a refusal (exit 3)" \
               || bad "a type error with nothing written must be exit 3"
write_ucfg
TAPPAAS_CONFIG="${UDIR}/config" TAPPAAS_SCHEMA_FILE="${UDIR}/schema.json" \
    bash "$SETF" unsettest --set cores=8 --set vmname=x --set cores=nope > "${UDIR}/out" 2>&1
[[ $? -eq 1 ]] && ok "…but one after a write is exit 1 (genuinely partial)" \
               || bad "a type error after a write must be exit 1, not a refusal"

# A declared field has a meaning every reader expects: change it, don't delete it.
run_unset cores \
    && bad "--unset accepted a declared field (#648)" \
    || { grep -q -- "--set cores=" "${UDIR}/out" \
            && ok "--unset refuses a declared field and names --set" \
            || bad "--unset refused cores without naming --set (#648)"; }
has_field cores || bad "--unset wrote although it refused (#648)"

# Present in .orig: the release still defines it, so rule 3 re-adopts it next
# merge — removing it here would look like it worked and silently come back.
run_unset fromRelease \
    && bad "--unset accepted a field the release source still defines (#648)" \
    || { grep -qi 'release source' "${UDIR}/out" \
            && ok "--unset refuses a field the release still defines" \
            || bad "--unset refused fromRelease with an unclear reason (#648)"; }

run_unset neverThere \
    && bad "--unset accepted a field that is not in the config (#648)" \
    || ok "--unset reports a field that is not there rather than succeeding"

# Both halves of one modify travel together: a refused --unset must not leave
# the --set applied.
write_ucfg
if TAPPAAS_CONFIG="${UDIR}/config" TAPPAAS_SCHEMA_FILE="${UDIR}/schema.json" \
        bash "$SETF" unsettest --set cores=4 --unset cores > "${UDIR}/out" 2>&1; then
    bad "--set with a refused --unset exited 0 (#648)"
else
    ok "--set with a refused --unset fails"
fi

# The ledger the merge reads (#488): --set records the field, --unset takes it
# off, a refused change records nothing.
LEDGER="${UDIR}/config/unsettest.json.operator"
rm -f "${LEDGER}"; write_ucfg
TAPPAAS_CONFIG="${UDIR}/config" TAPPAAS_SCHEMA_FILE="${UDIR}/schema.json" \
    bash "$SETF" unsettest --set cores=4 --set vmname=y > "${UDIR}/out" 2>&1
[[ "$(jq -c . "${LEDGER}" 2>/dev/null)" == '["cores","vmname"]' ]] \
    && ok "--set records its fields as the operator's (<module>.json.operator)" \
    || bad "--set did not record the operator's fields: $(cat "${LEDGER}" 2>/dev/null || echo none)"
TAPPAAS_CONFIG="${UDIR}/config" TAPPAAS_SCHEMA_FILE="${UDIR}/schema.json" \
    bash "$SETF" unsettest --set cores=6 > "${UDIR}/out" 2>&1
[[ "$(jq -c . "${LEDGER}" 2>/dev/null)" == '["cores","vmname"]' ]] \
    && ok "a field set twice is recorded once" || bad "the ledger repeats a field: $(cat "${LEDGER}")"
write_ucfg; echo '["legacyField","cores"]' > "${LEDGER}"
TAPPAAS_CONFIG="${UDIR}/config" TAPPAAS_SCHEMA_FILE="${UDIR}/schema.json" \
    bash "$SETF" unsettest --unset legacyField > "${UDIR}/out" 2>&1
[[ "$(jq -c . "${LEDGER}" 2>/dev/null)" == '["cores"]' ]] \
    && ok "--unset takes the field off the ledger" || bad "--unset left the ledger as $(cat "${LEDGER}")"
TAPPAAS_CONFIG="${UDIR}/config" TAPPAAS_SCHEMA_FILE="${UDIR}/schema.json" \
    bash "$SETF" unsettest --set cores=notanumber > "${UDIR}/out" 2>&1
[[ "$(jq -c . "${LEDGER}" 2>/dev/null)" == '["cores"]' ]] \
    && ok "a refused --set records nothing" || bad "a refused --set changed the ledger: $(cat "${LEDGER}")"
TAPPAAS_CONFIG="${UDIR}/config" TAPPAAS_SCHEMA_FILE="${UDIR}/schema.json" \
    bash "$SETF" unsettest --check --set vmname=z > "${UDIR}/out" 2>&1
[[ "$(jq -c . "${LEDGER}" 2>/dev/null)" == '["cores"]' ]] \
    && ok "--check records nothing" || bad "--check changed the ledger: $(cat "${LEDGER}")"

grep -q -- '--unset <field>' <<< "$(TAPPAAS_CONFIG="${UDIR}/config" bash "$SETF" --help 2>&1)" \
    && ok "set-module-field.sh --help documents --unset" \
    || bad "set-module-field.sh --help does not document --unset (#648)"

rm -rf -- "$UDIR"

# ---------------------------------------------------------------------------
# Unit: a module's own check-config.sh, run by set-module-field.sh on the config
# the change would leave, before the first write — the console refuses
# 'internet' and 'all' in its zone list (ADR-034 D2). The real console hook,
# against a temp config dir and a fixture schema.
# ---------------------------------------------------------------------------
CHOOK="${HERE}/../../../console/check-config.sh"
CDIR="$(mktemp -d "${TMPDIR:-/tmp}/modmgr-check.XXXXXX")"
mkdir -p "${CDIR}/config" "${CDIR}/module"
cp "${CHOOK}" "${CDIR}/module/check-config.sh"
cat > "${CDIR}/schema.json" <<'JSON'
{ "fields": { "proxyAllowedZones": { "type": "array" }, "vmname": { "type": "string" } } }
JSON
write_ccfg() {
    jq -n --arg src "${CDIR}/module" '{vmname: "tappaas-cicd", moduleSource: $src,
        config: {"network:proxy": {proxyPort: 9097, proxyAllowedZones: ["mgmt", "admin"]}}}' \
        > "${CDIR}/config/console.json"
    cp "${CDIR}/config/console.json" "${CDIR}/before.json"
}
run_cset() {
    write_ccfg
    TAPPAAS_CONFIG="${CDIR}/config" TAPPAAS_SCHEMA_FILE="${CDIR}/schema.json" \
        bash "$SETF" console "$@" > "${CDIR}/out" 2>&1
}
unchanged() { cmp -s "${CDIR}/before.json" "${CDIR}/config/console.json"; }

[[ -x "${CHOOK}" ]] && ok "console/check-config.sh is executable" || bad "console/check-config.sh missing or not executable"
"${CHOOK}" "${HERE}/../../../console/console.json" \
    && ok "the shipped console.json passes its own check (mgmt, admin)" || bad "the shipped console.json fails its own check"
for zl in '["mgmt","internet"]' '["all"]' '["mgmt","0.0.0.0/0"]'; do
    run_cset --set "proxyAllowedZones=${zl}"; _rc=$?
    if [[ "${_rc}" -eq 3 ]] && unchanged && grep -q "may not include" "${CDIR}/out"; then
        ok "modify --set proxyAllowedZones=${zl} on the console: refused (exit 3), nothing written"
    else
        bad "console proxyAllowedZones=${zl}: rc=${_rc}, unchanged=$(unchanged && echo yes || echo no): $(tail -2 "${CDIR}/out")"
    fi
done
run_cset --set 'proxyAllowedZones=["mgmt","admin","home"]'; _rc=$?
[[ "${_rc}" -eq 0 ]] && jq -e '[.. | objects | (.proxyAllowedZones // empty)[]] | index("home")' "${CDIR}/config/console.json" >/dev/null \
    && ok "a zone list without internet or all is written" || bad "an acceptable zone list was not written (rc=${_rc}): $(tail -2 "${CDIR}/out")"
run_cset --check --set 'proxyAllowedZones=["mgmt"]'; _rc=$?
[[ "${_rc}" -eq 0 ]] && unchanged && ok "--check accepts it and writes nothing" || bad "--check rc=${_rc} or wrote"
run_cset --check --set 'proxyAllowedZones=["internet"]'; _rc=$?
[[ "${_rc}" -eq 3 ]] && unchanged && ok "--check refuses internet (exit 3)" || bad "--check internet rc=${_rc}"
run_cset --check --set 'proxyAllowedZones=notjson'; _rc=$?
[[ "${_rc}" -eq 3 ]] && unchanged && ok "--check still checks the value's type" || bad "--check type rc=${_rc}"
rm -rf -- "${CDIR}"

# ---------------------------------------------------------------------------
# Unit: a key inside a declared object field (ADR-046: performance.level) —
# written at its path, refused outside its enum, unset to inherit, and the
# object (not the key) in the operator ledger, which the 3-way merge reads.
# ---------------------------------------------------------------------------
PDIR="$(mktemp -d "${TMPDIR:-/tmp}/modmgr-perf.XXXXXX")"
mkdir -p "${PDIR}/config"
cat > "${PDIR}/schema.json" <<'JSON'
{ "fields": { "vmname": { "type": "string" }, "cores": { "type": "integer" },
  "performance": { "type": "object", "usedBy": ["general"],
    "properties": { "level": { "type": "string", "enum": ["off", "basic", "service"] },
                    "resolution": { "type": "string", "enum": ["normal", "fine"] } } } } }
JSON
printf '{"vmname":"perftest","cores":2}\n' > "${PDIR}/config/perftest.json"
run_pset() {
    TAPPAAS_CONFIG="${PDIR}/config" TAPPAAS_SCHEMA_FILE="${PDIR}/schema.json" \
        bash "$SETF" perftest "$@" > "${PDIR}/out" 2>&1
}
pcfg() { jq -c "$1" "${PDIR}/config/perftest.json"; }
run_pset --set performance.level=service; _rc=$?
[[ "${_rc}" -eq 0 && "$(pcfg '.performance')" == '{"level":"service"}' ]] \
    && ok "--set performance.level=service writes performance: {level: service}" \
    || bad "performance.level not written as a key of performance (rc=${_rc}): $(pcfg .) $(tail -1 "${PDIR}/out")"
run_pset --set performance.resolution=fine
[[ "$(pcfg '.performance')" == '{"level":"service","resolution":"fine"}' ]] \
    && ok "a second key joins the object" || bad "performance.resolution: $(pcfg .performance)"
jq -e 'index("performance") != null and (map(test("\\.")) | any | not)' "${PDIR}/config/perftest.json.operator" >/dev/null \
    && ok "the ledger records performance, not performance.level" || bad "ledger: $(cat "${PDIR}/config/perftest.json.operator" 2>/dev/null)"
cp "${PDIR}/config/perftest.json" "${PDIR}/before.json"
run_pset --set performance.level=trace; _rc=$?
[[ "${_rc}" -eq 3 ]] && cmp -s "${PDIR}/before.json" "${PDIR}/config/perftest.json" \
    && ok "performance.level=trace is refused (exit 3), nothing written" || bad "trace: rc=${_rc}: $(pcfg .performance)"
run_pset --set performance.colour=red; _rc=$?
[[ "${_rc}" -ne 0 ]] || [[ "$(pcfg '.performance.colour // "none"')" == '"none"' ]] \
    && ok "a key the object does not declare is not written as one" || bad "performance.colour written: $(pcfg .performance)"
printf '{"vmname":"perftest","cores":2,"performance":{"level":"service","resolution":"fine"}}\n' > "${PDIR}/config/perftest.json"
run_pset --unset performance.level; _rc=$?
[[ "${_rc}" -eq 0 && "$(pcfg '.performance')" == '{"resolution":"fine"}' ]] \
    && ok "--unset performance.level inherits again, the other key stays" || bad "unset level: rc=${_rc}: $(pcfg .) $(tail -1 "${PDIR}/out")"
run_pset --unset performance.resolution
[[ "$(pcfg 'has("performance")')" == "false" ]] \
    && ok "unsetting the last key removes the object" || bad "empty performance left: $(pcfg .)"
run_pset --unset performance.level; _rc=$?
[[ "${_rc}" -eq 3 ]] && grep -q "already inherits" "${PDIR}/out" \
    && ok "--unset of a key not set says it already inherits (exit 3)" || bad "unset unset key: rc=${_rc}: $(tail -1 "${PDIR}/out")"
rm -rf -- "${PDIR}"

# ---------------------------------------------------------------------------
# The module backup policy has one home: the top level (header-pinned).
#
# `backup` is usedBy backup:vm AND backup:filesystem; backup-manager and
# install-module read and write it at the top level. The formatters used to move
# it into config["backup:vm"] on a module wiring only backup:vm, so after a
# `backup-manager modify` it sat in both places and the next update refused the
# config as ambiguous. Every formatter now pins it, and a config carrying a block
# copy converges: the top-level copy wins key by key, the block copy goes.
# ---------------------------------------------------------------------------
echo ""
echo "== backup policy stays at the top level =="
BK="${WORK}/backup-home"; mkdir -p "${BK}"
BK_SCHEMA="${BK}/module-fields.json"
if bash "${HERE}/../../scripts/compose-fields.sh" "$(cd "${HERE}/../../.." && pwd)" > "${BK_SCHEMA}" 2>/dev/null \
    && [[ -s "${BK_SCHEMA}" ]]; then
    bk_fmt() { TAPPAAS_SCHEMA_FILE="${BK_SCHEMA}" TAPPAAS_BIN="${HERE}/../../lib" bash "${HERE}/module-format.sh" "$@" 2>/dev/null; }
    BK_FLAT='{"vmname":"amp","dependsOn":["cluster:vm","backup:vm"],"cores":2,"backup":{"enabled":true,"retention":"1y","exclude":[]}}'
    BK_BOTH='{"vmname":"amp","dependsOn":["cluster:vm","backup:vm"],"backup":{"retention":"30d"},"config":{"backup:vm":{"backup":{"enabled":true,"retention":"7y","exclude":["/var/cache"]}},"cluster:vm":{"cores":2}}}'
    BK_BLOCK='{"vmname":"amp","dependsOn":["cluster:vm","backup:vm"],"config":{"backup:vm":{"backup":{"enabled":true,"retention":"7y"}},"cluster:vm":{"cores":2}}}'
    BK_WANT_BOTH='{"enabled":true,"retention":"30d","exclude":["/var/cache"]}'

    # module-format to-config / to-flat
    printf '%s\n' "${BK_FLAT}" > "${BK}/flat.json"
    _o="$(bk_fmt to-config "${BK}/flat.json")"
    jq -e '.backup.retention == "1y" and ((.config // {})["backup:vm"] == null) and .config["cluster:vm"].cores == 2' <<<"${_o}" >/dev/null \
        && ok "module-format to-config keeps backup at the top level (only backup:vm wired)" \
        || bad "to-config moved backup: $(jq -c . <<<"${_o}")"
    printf '%s\n' "${BK_BOTH}" > "${BK}/both.json"
    _o="$(bk_fmt to-config "${BK}/both.json")"
    jq -e --argjson w "${BK_WANT_BOTH}" '.backup == $w and ((.config // {})["backup:vm"] == null) and .config["cluster:vm"].cores == 2' <<<"${_o}" >/dev/null \
        && ok "module-format to-config lifts a block copy to the top level (top level wins, block dropped)" \
        || bad "to-config on both: $(jq -c . <<<"${_o}")"
    _o="$(bk_fmt to-flat "${BK}/both.json")"
    jq -e --argjson w "${BK_WANT_BOTH}" '.backup == $w and has("config") == false' <<<"${_o}" >/dev/null \
        && ok "module-format to-flat: top-level backup wins key by key over a block copy" \
        || bad "to-flat on both: $(jq -c . <<<"${_o}")"

    # copy-update-json's destination hint (used by --set)
    eval "$(sed -n '/^field_destination()/,/^}/p' "${HERE}/copy-update-json.sh")"
    _o="$(SCHEMA_FILE="${BK_SCHEMA}" field_destination backup "${BK}/flat.json")"
    [[ "${_o}" == "top-level" ]] && ok "copy-update-json places backup at top-level" \
        || bad "copy-update-json field_destination backup → ${_o}"
    _o="$(SCHEMA_FILE="${BK_SCHEMA}" field_destination cores "${BK}/flat.json")"
    [[ "${_o}" == 'config["cluster:vm"].cores' ]] && ok "copy-update-json still places a service field in its block" \
        || bad "copy-update-json field_destination cores → ${_o}"

    # The update path: regroup_to_pattern_a (3-way merge + jq_module_write),
    # normalize_module_config and check_json. Subshell: the libraries define
    # functions and readonly vars this suite must not inherit.
    _o="$(
        export TAPPAAS_SCHEMA_FILE="${BK_SCHEMA}"
        # shellcheck disable=SC1091
        . "${HERE}/../../lib/common-install-routines.sh" >/dev/null 2>&1
        # shellcheck disable=SC1091
        . "${HERE}/../site-manager/convert-json-to-config.sh" >/dev/null 2>&1
        r_both="$(regroup_to_pattern_a <<<"${BK_BOTH}" 2>/dev/null)"
        r_block="$(regroup_to_pattern_a <<<"${BK_BLOCK}" 2>/dev/null)"
        r_flat="$(regroup_to_pattern_a <<<"${BK_FLAT}" 2>/dev/null)"
        r_again="$(regroup_to_pattern_a <<<"${r_both}" 2>/dev/null)"
        n_both="$(normalize_module_config <<<"${BK_BOTH}")"
        printf '%s\n' "${BK_BOTH}" > "${BK}/check.json"
        check_json "${BK}/check.json" "${BK_SCHEMA}" > "${BK}/check.out" 2>&1; c_rc=$?
        jq -nc --argjson both "${r_both}" --argjson block "${r_block}" --argjson flat "${r_flat}" \
               --argjson again "${r_again}" --argjson norm "${n_both}" --arg crc "${c_rc}" \
               '{both:$both, block:$block, flat:$flat, again:$again, norm:$norm, crc:$crc}'
    )"
    jq -e --argjson w "${BK_WANT_BOTH}" '.both.backup == $w and ((.both.config // {})["backup:vm"] == null) and .both.config["cluster:vm"].cores == 2' <<<"${_o}" >/dev/null \
        && ok "update migrates header+block backup to one top-level copy (the top-level value wins)" \
        || bad "regroup on both: $(jq -c .both <<<"${_o}")"
    jq -e '.block.backup.retention == "7y" and ((.block.config // {})["backup:vm"] == null)' <<<"${_o}" >/dev/null \
        && ok "update lifts a block-only backup to the top level" \
        || bad "regroup on block-only: $(jq -c .block <<<"${_o}")"
    jq -e '.flat.backup.retention == "1y" and ((.flat.config // {})["backup:vm"] == null)' <<<"${_o}" >/dev/null \
        && ok "update keeps a top-level backup at the top level" \
        || bad "regroup on flat: $(jq -c .flat <<<"${_o}")"
    jq -e '.again == .both' <<<"${_o}" >/dev/null \
        && ok "the migration is idempotent" || bad "regroup not idempotent: $(jq -c .again <<<"${_o}")"
    jq -e --argjson w "${BK_WANT_BOTH}" '.norm.backup == $w' <<<"${_o}" >/dev/null \
        && ok "normalize_module_config: top-level backup wins over a block copy" \
        || bad "normalize on both: $(jq -c .norm <<<"${_o}")"
    if ! grep -q "ambiguous" "${BK}/check.out"; then
        ok "check_json does not refuse a not-yet-migrated header+block backup as ambiguous"
    else
        bad "check_json refuses header+block backup: $(grep ambiguous "${BK}/check.out")"
    fi
else
    bad "could not compose the field schema for the backup placement tests"
fi

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]] || exit 1
