#!/usr/bin/env bash
#
# test-artifact-keeper-caddy.sh — the artifact-keeper VM's Caddy, as a contract.
#
# Evaluates artifact-keeper.nix for three configurations, writes the Caddyfile
# the VM would run, and runs it with stub backends:
#
#   - from outside the site (the caller in X-Forwarded-For is not one of the
#     site's networks), only GET/HEAD of the paths proxyAccess opens to the
#     internet reach the backend; writes, the API, the UI, other package paths
#     answer 403;
#   - from the site, everything is served;
#   - HTTP Basic credentials for the built-in admin answer 403 from anywhere but
#     the VM itself; other Basic credentials pass to the backend;
#   - a forged X-Forwarded-For on the left of a real one does not count;
#   - without internet paths, nothing is served to outside callers; without a
#     published name (the site is "every network"), only the admin rule applies.
#
# Needs nix-instantiate (and caddy, or nix-build to fetch it) and curl; exits 77
# ("cannot run here") without them, as the tabletop sweep expects.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AK="$(cd "${HERE}/../../../../devops/artifact-keeper" 2>/dev/null && pwd)"
[[ -n "${AK}" && -f "${AK}/artifact-keeper.nix" ]] || {
    echo "artifact-keeper.nix not found beside this suite — cannot run here."; exit 77; }
command -v nix-instantiate >/dev/null 2>&1 || {
    echo "nix-instantiate not found — this suite evaluates artifact-keeper.nix and cannot run here."; exit 77; }
for c in jq curl; do command -v "${c}" >/dev/null 2>&1 || { echo "${c} not found — cannot run here."; exit 77; }; done
CADDY="${CADDY:-$(command -v caddy || true)}"
if [[ -z "${CADDY}" ]]; then
    _out="$(nix-build '<nixpkgs>' -A caddy --no-out-link 2>/dev/null | tail -1)"
    [[ -x "${_out}/bin/caddy" ]] && CADDY="${_out}/bin/caddy"
fi
[[ -x "${CADDY}" ]] || { echo "caddy not found (nor buildable) — cannot run here."; exit 77; }

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/ak-caddy.XXXXXX")"
CPID=""
cleanup() { [[ -n "${CPID}" ]] && kill "${CPID}" 2>/dev/null; rm -rf "${TMP}"; }
trap cleanup EXIT INT TERM

# A non-loopback address of this machine: requests to it arrive from it, which
# is what the site's proxy looks like to the VM (a private, trusted hop). The
# admin rule exempts loopback only, so its checks need one.
LOCAL_IP="$( (ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p'; hostname -I 2>/dev/null | awk '{print $1}') | head -1)"
[[ -n "${LOCAL_IP}" ]] || LOCAL_IP="$(ifconfig 2>/dev/null | awk '/inet / && $2 != "127.0.0.1" {print $2; exit}')"

P_SITE=18480; P_BE=18481; P_UI=18482

# caddyfile <module-json> — the Caddyfile artifact-keeper.nix gives the VM, on
# test ports, with stub backends that echo what reached them.
caddyfile() {
    local d="${TMP}/m$RANDOM"
    mkdir -p "${d}"
    cp "${AK}/artifact-keeper.nix" "${d}/"
    printf '%s\n' "$1" > "${d}/artifact-keeper.json"
    cat > "${d}/ev.nix" <<EOF
let pkgs = import <nixpkgs> {};
    m = import ${d}/artifact-keeper.nix { config = {}; lib = pkgs.lib; inherit pkgs; modulesPath = ""; };
in { g = m.services.caddy.globalConfig; s = m.services.caddy.virtualHosts.":80".extraConfig;
     e = m.systemd.services.caddy.serviceConfig.EnvironmentFile; }
EOF
    local j
    j="$(nix-instantiate --eval --strict --json "${d}/ev.nix" 2>"${d}/err")" || { cat "${d}/err" >&2; return 1; }
    printf '{\n%s\n}\n\n:%s {\n%s\n}\n' "$(jq -r .g <<<"${j}")" "${P_SITE}" "$(jq -r .s <<<"${j}")" \
        | sed -e "s/127\.0\.0\.1:8080/127.0.0.1:${P_BE}/g" -e "s/127\.0\.0\.1:3000/127.0.0.1:${P_UI}/g"
    printf '\n:%s {\n\trespond "backend" 200\n}\n:%s {\n\trespond "ui" 200\n}\n' "${P_BE}" "${P_UI}"
    jq -r .e <<<"${j}" > "${TMP}/envfile"
}

# serve <caddyfile> <AK_SITE_NETWORKS> <AK_TRUSTED_PROXIES> — "-" for unset
serve() {
    [[ -n "${CPID}" ]] && { kill "${CPID}" 2>/dev/null; wait "${CPID}" 2>/dev/null; CPID=""; }
    printf '%s\n' "$1" > "${TMP}/Caddyfile"
    local -a e=(env -u AK_SITE_NETWORKS -u AK_TRUSTED_PROXIES HOME="${TMP}" XDG_DATA_HOME="${TMP}" XDG_CONFIG_HOME="${TMP}")
    [[ "$2" == "-" ]] || e+=(AK_SITE_NETWORKS="$2")
    [[ "${3:--}" == "-" ]] || e+=(AK_TRUSTED_PROXIES="$3")
    "${e[@]}" "${CADDY}" run --adapter caddyfile --config "${TMP}/Caddyfile" >"${TMP}/caddy.log" 2>&1 &
    CPID=$!
    local i
    for i in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${P_UI}/" && return 0; sleep 0.1; done
    echo "  caddy did not start:"; sed 's/^/    /' "${TMP}/caddy.log"; return 1
}

# req <host> <method> <path> [curl args...] — "<code> <body>"
req() {
    local host="$1" m="$2" p="$3"; shift 3
    local out code
    out="$(curl -s -X "${m}" -o "${TMP}/body" -w '%{http_code}' --max-time 5 "$@" "http://${host}:${P_SITE}${p}")"
    code="${out}"
    if [[ "${m}" == HEAD ]]; then printf '%s' "${code}"; return; fi
    printf '%s %s' "${code}" "$(head -c 40 "${TMP}/body" | awk '{print $1}')"
}
OUT=(-H 'X-Forwarded-For: 203.0.113.9')
SITE4=(-H 'X-Forwarded-For: 10.250.0.5')
SITE6=(-H 'X-Forwarded-For: 2a13:e747:a210:1::5')
ADMIN=(-H "Authorization: Basic $(printf 'admin:secret' | base64)")
# The site's ranges must not hold this machine's own address (the hop below):
# on a mothership that is 10.0.0.x, so the IPv4 site range is one no site uses.
NETS="10.250.0.0/24 10.3.10.0/24 2a13:e747:a210:1::/64"
# The proxy's hop: this machine's non-loopback address stands in for it.
HOP="${LOCAL_IP:+${LOCAL_IP}/32}"; HOP="${HOP:--}"
PUBLIC='{"vmname":"artifact-keeper","config":{"network:proxy":{"proxyDomain":"artifacts.example.org","proxyPort":80,
  "proxyAccess":[{"paths":["/general/tappaas-images/*","/general/tappaas-private/*"],"zones":["internet"],"description":"downloads"},
                 {"paths":["/metrics"],"zones":["mgmt"]}]}}}'

echo "── a site with public download paths"
CF="$(caddyfile "${PUBLIC}")" || { echo "  FAIL: artifact-keeper.nix does not evaluate"; exit 1; }
ck "caddy.env is the VM's optional environment file" "-/var/lib/artifact-keeper/caddy.env" "$(cat "${TMP}/envfile")"
grep -q '/metrics' <<<"${CF}" && ck "a rule for site zones is not an internet path" "absent" "present" \
                             || ck "a rule for site zones is not an internet path" "absent" "absent"
printf '%s\n' "${CF}" > "${TMP}/Caddyfile.check"
"${CADDY}" adapt --adapter caddyfile --config "${TMP}/Caddyfile.check" >/dev/null 2>"${TMP}/adapt.err"
ck "the Caddyfile adapts" "0" "$?"
serve "${CF}" "${NETS}" "${HOP}" || exit 1
H=127.0.0.1
ck "outside: GET of a public file reaches the backend"      "200 backend" "$(req ${H} GET  /general/tappaas-images/nixos-template-v1.4/i.zst "${OUT[@]}")"
ck "outside: HEAD of a public file reaches the backend"     "200"         "$(req ${H} HEAD /general/tappaas-images/x -I "${OUT[@]}")"
ck "outside: GET of a private file reaches the backend (it checks the token)" "200 backend" \
   "$(req ${H} GET /general/tappaas-private/x "${OUT[@]}" -H 'Authorization: Bearer t0k')"
ck "outside: PUT on a public path is refused"               "403 Only"    "$(req ${H} PUT  /general/tappaas-images/x "${OUT[@]}" --data x)"
ck "outside: DELETE on a public path is refused"            "403 Only"    "$(req ${H} DELETE /general/tappaas-images/x "${OUT[@]}")"
ck "outside: the API is refused"                            "403 Only"    "$(req ${H} GET  /api/v1/repositories "${OUT[@]}")"
ck "outside: the sign-in API is refused"                    "403 Only"    "$(req ${H} POST /api/v1/auth/login "${OUT[@]}" --data '{}')"
ck "outside: the UI is refused"                             "403 Only"    "$(req ${H} GET  / "${OUT[@]}")"
ck "outside: another generic repository is refused"         "403 Only"    "$(req ${H} GET  /general/other/x "${OUT[@]}")"
ck "outside: the OCI registry is refused"                   "403 Only"    "$(req ${H} GET  /v2/ "${OUT[@]}")"
ck "outside: the public prefix itself (no file) is refused" "403 Only"    "$(req ${H} GET  /general/tappaas-imagesX/x "${OUT[@]}")"
ck "outside over IPv6: the API is refused"                  "403 Only"    "$(req ${H} GET  /api/v1/repositories -H 'X-Forwarded-For: 2001:db8::9')"
ck "a private address that is not one of the site's (a guest zone) is refused" "403 Only" \
   "$(req ${H} GET /api/v1/repositories -H 'X-Forwarded-For: 10.4.0.5')"
ck "a forged site address left of the real one is refused"  "403 Only" \
   "$(req ${H} GET /api/v1/repositories -H 'X-Forwarded-For: 10.250.0.5, 203.0.113.9')"
ck "site (IPv4): an upload reaches the backend"             "200 backend" "$(req ${H} PUT  /general/tappaas-images/x "${SITE4[@]}" --data x)"
ck "site (IPv4): the UI is served"                          "200 ui"      "$(req ${H} GET  / "${SITE4[@]}")"
ck "site (IPv6): the API is served"                         "200 backend" "$(req ${H} GET  /api/v1/repositories "${SITE6[@]}")"
ck "the VM itself: the API is served"                       "200 backend" "$(req ${H} GET  /api/v1/repositories)"
ck "the VM itself: the admin's password passes (the module's update signs in so)" "200 backend" \
   "$(req ${H} GET /api/v1/users "${ADMIN[@]}")"
if [[ -n "${LOCAL_IP}" ]]; then
    L="${LOCAL_IP}"
    ck "outside: the admin's password on a public path is refused" "403 The"     "$(req "${L}" GET /general/tappaas-images/x "${OUT[@]}" "${ADMIN[@]}")"
    ck "site: the admin's password on a package path is refused"   "403 The"     "$(req "${L}" GET /general/tappaas-images/x "${SITE4[@]}" "${ADMIN[@]}")"
    ck "a lower-case scheme does not get round it"                 "403 The" \
       "$(req "${L}" GET /general/tappaas-images/x "${OUT[@]}" -H "Authorization: basic $(printf 'admin:x' | base64)")"
    ck "outside: another user's Basic credential reaches the backend" "200 backend" \
       "$(req "${L}" GET /general/tappaas-private/x "${OUT[@]}" -H "Authorization: Basic $(printf 'ci:t0k' | base64)")"
    ck "the hop with no X-Forwarded-For is its own address (outside)" "403 Only" "$(req "${L}" GET /)"
else
    echo "  - no non-loopback address here: the admin rule's checks skipped"
fi

echo "── caddy.env not written yet: only the VM itself is the site"
serve "${CF}" "-" "-" || exit 1
ck "site address: an upload is refused until the update writes the networks" "403 Only" \
   "$(req ${H} PUT /general/tappaas-images/x "${SITE4[@]}" --data x)"
ck "outside: a public file is still served"                 "200 backend" "$(req ${H} GET /general/tappaas-images/x "${OUT[@]}")"

echo "── no internet paths: nothing for outside callers"
CF="$(caddyfile '{"vmname":"artifact-keeper","config":{"network:proxy":{"proxyDomain":"a.example.org","proxyAccess":null}}}')" \
    || { echo "  FAIL: artifact-keeper.nix does not evaluate"; exit 1; }
serve "${CF}" "${NETS}" "${HOP}" || exit 1
ck "outside: a public-looking path is refused"              "403 Only"    "$(req ${H} GET /general/tappaas-images/x "${OUT[@]}")"
ck "site: served"                                           "200 backend" "$(req ${H} GET /general/tappaas-images/x "${SITE4[@]}")"

echo "── not published: the site is every network"
serve "${CF}" "0.0.0.0/0 ::/0" "${HOP}" || exit 1
ck "any caller: the API is served"                          "200 backend" "$(req ${H} GET /api/v1/repositories "${OUT[@]}")"
[[ -n "${LOCAL_IP}" ]] && ck "any caller: the admin's password is still refused" "403 The" \
   "$(req "${LOCAL_IP}" GET /general/x "${OUT[@]}" "${ADMIN[@]}")"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
