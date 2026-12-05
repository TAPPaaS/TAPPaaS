#!/usr/bin/env bash
#
# test-forgejo-fields.sh — the forgejo module's forge-wide fields reach app.ini.
#
# forgejo/fields.json declares three app.ini fields (and one only the
# credential hook reads); forgejo.nix turns each of the three into app.ini keys. Claims, checked without a VM:
#
#   1. Every field has the same default in fields.json and in forgejo.nix.
#   2. At their defaults (absent, or set to the default) the fields write
#      nothing: app.ini is exactly what it was before the fields existed.
#   3. Set, each writes its keys — and the site-wide [service]
#      REQUIRE_SIGNIN_VIEW, which would refuse anonymous clones of public
#      repositories, is never written.
#   4. A value Forgejo would not take fails the build instead of being ignored.
#
# Claim 1 needs only jq. Claims 2-4 evaluate forgejo.nix with nix; without it
# the suite exits 77 ("cannot run here") after claim 1, as the tabletop sweep
# expects. What Forgejo does with the keys is checked live by forgejo's test.sh.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FORGEJO="$(cd "${HERE}/../../../../devops/forgejo" 2>/dev/null && pwd)"
[[ -n "${FORGEJO}" && -f "${FORGEJO}/forgejo.nix" && -f "${FORGEJO}/fields.json" ]] || {
    echo "forgejo.nix / fields.json not found from this suite — cannot run here."; exit 77; }
command -v jq >/dev/null 2>&1 || { echo "jq not found — cannot run here."; exit 77; }

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

# ── 0. the token inventory never prints a token's secret parts ───────────────
echo "token inventory"
SEL="$(grep -o "'SELECT [^']*'" "${FORGEJO}/forgejo.nix")"
ck "the inventory names its columns: account, name, scope, made, used, all repositories" \
    "u.lower_name AS account, t.name AS name, t.scope AS scope, t.created_unix AS created, t.updated_unix AS used, t.resource_all_repos AS allRepositories" \
    "$(sed -E "s/^'SELECT (.*) FROM .*/\1/" <<<"${SEL}")"
ck "…never token_hash, token_salt or token_last_eight, never *" "0" "$(grep -cE 'token_hash|token_salt|token_last_eight|\*' <<<"${SEL}")"
ck "the forced command and the sudo rule name the same command" "2" \
    "$(( $(grep -c 'command = "/run/current-system/sw/bin/forgejo-token-inventory"' "${FORGEJO}/forgejo.nix") + $(grep -c 'command="sudo -n /run/current-system/sw/bin/forgejo-token-inventory"' "${FORGEJO}/stack-credential.sh") ))"

# ── 1. one default, in both places ──────────────────────────────────────────
echo "defaults agree"
F="${FORGEJO}/fields.json"; NIX="${FORGEJO}/forgejo.nix"
# The fields forgejo.nix writes into app.ini are the ones its service uses; a
# field only a hook reads (stackWriteOrganisations, stack-credential.sh) is not one,
# nor forgejoPublicGroup and forgejoPublicTeam, which set the login source's
# restricted group, its group-team map and a timer.
ck "three app.ini fields declared" "forgejoDefaultUserVisibility forgejoExploreRequireSignin forgejoPasswordSignin" \
    "$(jq -r '[.fields | to_entries[] | select((.value.usedBy // []) | index("general")) | .key | select(. != "forgejoPublicGroup" and . != "forgejoPublicTeam")] | sort | join(" ")' "${F}")"
ck "forgejoPublicGroup is read by forgejo.nix, never as an app.ini key" "true" \
    "$( [ "$(grep -c forgejoPublicGroup "${NIX}")" -ge 1 ] && echo true || echo false)"
ck "forgejoPublicTeam is read by forgejo.nix, never as an app.ini key" "true" \
    "$( [ "$(grep -c forgejoPublicTeam "${NIX}")" -ge 1 ] && echo true || echo false)"
ck "stackWriteOrganisations is the credential hook's, not read by forgejo.nix" "0" "$(grep -c stackWriteOrganisations "${NIX}")"
ck "stackWriteRepositories is the credential hook's, not read by forgejo.nix" "0" "$(grep -c stackWriteRepositories "${NIX}")"
for b in forgejoExploreRequireSignin forgejoPasswordSignin; do
    d="$(jq -r --arg f "${b}" '.fields[$f].default' "${F}")"
    ck "${b}: nix default is ${d}" "1" "$(grep -c "boolField \"${b}\" ${d};" "${NIX}")"
done
d="$(jq -r '.fields.forgejoDefaultUserVisibility.default' "${F}")"
ck "forgejoDefaultUserVisibility: nix default is ${d}" "1" \
    "$(grep -c "forgejoDefaultUserVisibility or \"${d}\"" "${NIX}")"
ck "visibility values match the nix check" "limited private public" \
    "$(jq -r '.fields.forgejoDefaultUserVisibility.values | keys | join(" ")' "${F}")"
ck "the nix check names the same three" "1" \
    "$(grep -c '\[ "public" "limited" "private" \]' "${NIX}")"

if ! command -v nix-instantiate >/dev/null 2>&1; then
    echo; echo "passed ${PASS}, failed ${FAIL}"
    [[ ${FAIL} -eq 0 ]] || exit 1
    echo "nix-instantiate not found — forgejo.nix cannot be evaluated here."
    exit 77
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/forgejo-fields.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT INT TERM

# One copy of the module per config, as update-os.sh deploys it.
variant() {  # <name> <jq filter over forgejo.json>
    cp -r "${FORGEJO}" "${TMP}/$1"
    jq "$2" "${FORGEJO}/forgejo.json" > "${TMP}/$1/forgejo.json"
}
variant base     '.'
variant explicit '. + {forgejoExploreRequireSignin: false, forgejoDefaultUserVisibility: "public", forgejoPasswordSignin: true}'
variant explore  '. + {forgejoExploreRequireSignin: true}'
variant limited  '. + {forgejoDefaultUserVisibility: "limited"}'
variant private  '. + {forgejoDefaultUserVisibility: "private"}'
variant nopass   '. + {forgejoPasswordSignin: false}'
variant all      '. + {forgejoExploreRequireSignin: true, forgejoDefaultUserVisibility: "limited", forgejoPasswordSignin: false}'
variant badvis   '. + {forgejoDefaultUserVisibility: "secret"}'
variant badbool  '. + {forgejoPasswordSignin: "no"}'

# app.ini as the NixOS module renders it: the settings, with lib.mkDefault's
# wrapper taken off each value, through the same INI generator.
cat > "${TMP}/ev.nix" <<'EOF'
let pkgs = import <nixpkgs> {};
    lib  = pkgs.lib;
    load = dir: import (dir + "/forgejo.nix")
                 { config = {}; inherit lib pkgs; modulesPath = ""; system = "x86_64-linux"; };
    plain = v: if builtins.isAttrs v && (v._type or "") == "override" then v.content else v;
    settings = dir: lib.mapAttrs (_: lib.mapAttrs (_: plain)) (load dir).services.forgejo.settings;
    ini = dir: lib.generators.toINI {} (settings dir);
    svc = dir: (settings dir).service;
    explore = dir: (settings dir)."service.explore" or {};
    fails = dir: !(builtins.tryEval (builtins.deepSeq (settings dir) true)).success;
in {
  base_ini      = ini ./base;
  explicit_same = ini ./explicit == ini ./base;
  base_keys     = builtins.attrNames (svc ./base);
  base_explore  = (settings ./base) ? "service.explore";
  explore_req   = (explore ./explore).REQUIRE_SIGNIN_VIEW or null;
  explore_site  = (svc ./explore) ? REQUIRE_SIGNIN_VIEW;
  explore_ini   = ini ./explore;
  limited_vis   = (svc ./limited).DEFAULT_USER_VISIBILITY or null;
  private_vis   = (svc ./private).DEFAULT_USER_VISIBILITY or null;
  limited_ini   = ini ./limited;
  nopass_form   = (svc ./nopass).ENABLE_INTERNAL_SIGNIN or null;
  nopass_basic  = (svc ./nopass).ENABLE_BASIC_AUTHENTICATION or null;
  nopass_ini    = ini ./nopass;
  all_site      = (svc ./all) ? REQUIRE_SIGNIN_VIEW;
  all_rest_same = removeAttrs (svc ./all) [ "DEFAULT_USER_VISIBILITY" "ENABLE_INTERNAL_SIGNIN" "ENABLE_BASIC_AUTHENTICATION" ] == svc ./base;
  badvis_fails  = fails ./badvis;
  badbool_fails = fails ./badbool;
}
EOF
EV="$(cd "${TMP}" && nix-instantiate --eval --strict --json ev.nix 2>"${TMP}/ev.err")"
if [[ -z "${EV}" ]]; then
    echo "  FAIL: forgejo.nix did not evaluate"; sed 's/^/    /' "${TMP}/ev.err" | tail -5; exit 1
fi
j() { jq -r "$1" <<< "${EV}"; }
has() { if grep -qxF "$2" <<< "$3"; then ck "$1" yes yes; else ck "$1" yes no; fi; }

# ── 2. defaults write nothing ───────────────────────────────────────────────
echo "defaults keep app.ini as it was"
ck "the fields set to their defaults render the same app.ini" "true" "$(j .explicit_same)"
ck "[service] keys at the defaults" \
    "ALLOW_ONLY_EXTERNAL_REGISTRATION DEFAULT_ORG_VISIBILITY DISABLE_REGISTRATION SHOW_REGISTRATION_BUTTON" \
    "$(j '.base_keys | sort | join(" ")')"
ck "no [service.explore] section" "false" "$(j .base_explore)"
for k in REQUIRE_SIGNIN_VIEW DEFAULT_USER_VISIBILITY ENABLE_INTERNAL_SIGNIN ENABLE_BASIC_AUTHENTICATION; do
    ck "app.ini has no ${k}" "0" "$(j .base_ini | grep -c "^${k}=")"
done

# ── 3. set, each reaches app.ini ────────────────────────────────────────────
echo "set, each reaches app.ini"
ck "forgejoExploreRequireSignin → [service.explore] REQUIRE_SIGNIN_VIEW" "true" "$(j .explore_req)"
has "…rendered under [service.explore]" "[service.explore]" "$(j .explore_ini)"
ck "…and never the site-wide [service] REQUIRE_SIGNIN_VIEW" "false" "$(j .explore_site)"
ck "forgejoDefaultUserVisibility=limited → DEFAULT_USER_VISIBILITY" "limited" "$(j .limited_vis)"
ck "forgejoDefaultUserVisibility=private → DEFAULT_USER_VISIBILITY" "private" "$(j .private_vis)"
has "…rendered in app.ini" "DEFAULT_USER_VISIBILITY=limited" "$(j .limited_ini)"
ck "forgejoPasswordSignin=false → ENABLE_INTERNAL_SIGNIN" "false" "$(j .nopass_form)"
ck "…and ENABLE_BASIC_AUTHENTICATION" "false" "$(j .nopass_basic)"
has "…rendered in app.ini" "ENABLE_INTERNAL_SIGNIN=false" "$(j .nopass_ini)"
has "…rendered in app.ini" "ENABLE_BASIC_AUTHENTICATION=false" "$(j .nopass_ini)"
ck "all three on: still no site-wide REQUIRE_SIGNIN_VIEW" "false" "$(j .all_site)"
ck "all three on: the rest of [service] unchanged" "true" "$(j .all_rest_same)"

# ── 4. a value Forgejo would not take fails the build ───────────────────────
echo "bad values fail the build"
ck "forgejoDefaultUserVisibility=secret" "true" "$(j .badvis_fails)"
ck "forgejoPasswordSignin=\"no\" (a string)" "true" "$(j .badbool_fails)"

echo; echo "passed ${PASS}, failed ${FAIL}"
[[ ${FAIL} -eq 0 ]]
