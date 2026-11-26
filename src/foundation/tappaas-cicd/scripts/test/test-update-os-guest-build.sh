#!/usr/bin/env bash
#
# test-update-os-guest-build.sh — guest systems are built on the mothership (#774).
#
# The helpers are lifted out of update-os.sh and run against stubs: the pin is
# fetched by narHash (never a GitHub URL that tarball-ttl refetches), the guest
# activates exactly the system it was sent, the GC roots rotate only on success,
# and a release move is read from the built system. The build itself — the mount
# namespace over /etc/nixos — needs root and a guest, and is proven live.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${HERE}/../../manager/health-manager/update-os.sh"

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

[[ -f "${SRC}" ]] || { echo "update-os.sh not found — cannot run here."; exit 77; }
command -v jq >/dev/null || { echo "jq not found — cannot run here."; exit 77; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/guest-build.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT INT TERM

for fn in pinned_nixpkgs_source guest_build_promote guest_activate_cmd release_move_to binary_cache_reachable \
          guest_build_inputs guest_build_unchanged; do
    awk -v f="${fn}() {" '$0 == f {p=1} p {print} p && /^}$/ {exit}' "${SRC}" >> "${TMP}/fns.sh"
done
ck "the seven helpers extract" "7" "$(grep -c '^[a-z_]*() {$' "${TMP}/fns.sh")"

# ── pinned_nixpkgs_source ────────────────────────────────────────────────────
cat > "${TMP}/github.lock" <<'EOF'
{ "nodes": { "nixpkgs": { "locked": { "type": "github", "owner": "NixOS", "repo": "nixpkgs",
  "rev": "c508844df6c28fa6dabc1b6af70f3ccbd65c5201", "narHash": "sha256-AAAA" } } } }
EOF
cat > "${TMP}/path.lock" <<'EOF'
{ "nodes": { "nixpkgs": { "locked": { "type": "path", "path": "/x", "narHash": "sha256-AAAA" } } } }
EOF
pin() {
    bash -c 'source "$1"; nix() { printf "%s" "${@: -1}"; }; pinned_nixpkgs_source "$2"' _ "${TMP}/fns.sh" "$1"
}
EXPR="$(pin "${TMP}/github.lock")"
ck "the pin is fetched by its narHash" "yes" "$([[ "${EXPR}" == *'narHash = "sha256-AAAA"'* ]] && echo yes || echo no)"
ck "…at the locked revision" "yes" "$([[ "${EXPR}" == *'rev = "c508844df6c28fa6dabc1b6af70f3ccbd65c5201"'* ]] && echo yes || echo no)"
ck "…through fetchTree, not a tarball URL" "yes" "$([[ "${EXPR}" == '(builtins.fetchTree {'*').outPath' ]] && echo yes || echo no)"
ck "a lock that pins no GitHub revision gives nothing" "" "$(pin "${TMP}/path.lock")"

# ── guest_activate_cmd ───────────────────────────────────────────────────────
SYS=/nix/store/aaaa-nixos-system-vw-26.05
CMD="$(bash -c 'source "$1"; guest_activate_cmd "$2" switch' _ "${TMP}/fns.sh" "${SYS}")"
ck "the system profile is set to the system sent" "yes" \
   "$([[ "${CMD}" == "sudo nix-env -p /nix/var/nix/profiles/system --set ${SYS} && "* ]] && echo yes || echo no)"
ck "activation runs under systemd-run and waits" "yes" \
   "$([[ "${CMD}" == *"systemd-run "*"--wait ${SYS}/bin/switch-to-configuration switch" ]] && echo yes || echo no)"
ck "a release move is staged with boot" "yes" \
   "$(bash -c 'source "$1"; guest_activate_cmd "$2" boot' _ "${TMP}/fns.sh" "${SYS}" | grep -c 'switch-to-configuration boot$' >/dev/null && echo yes || echo no)"
ck "nothing is evaluated on the guest" "" \
   "$(grep -oE 'nixos-rebuild|nix-build|nix-instantiate' <<< "${CMD}")"

# ── guest_build_promote ──────────────────────────────────────────────────────
R="${TMP}/roots"; mkdir -p "${R}"
I="${TMP}/inputs"; mkdir -p "${I}"
promote() { GUEST_BUILD_GCROOTS="${R}" GUEST_BUILD_INPUTS="${I}" bash -c 'source "$1"; sudo() { [[ "$1" == -n ]] && shift; "$@"; }; guest_build_promote "$2" "$3"' _ "${TMP}/fns.sh" "$1" "$2"; }
state() { local f out=""; for f in current new previous; do out+="${f}=$(readlink "${R}/vw.${f}" 2>/dev/null || echo -),"; done; echo "${out%,}"; }
ln -s /nix/store/g1 "${R}/vw.new"; promote vw 1
ck "the first switch roots the build as current" "current=/nix/store/g1,new=-,previous=-" "$(state)"
ln -s /nix/store/g2 "${R}/vw.new"; promote vw 1
ck "the next one keeps the old current as previous" "current=/nix/store/g2,new=-,previous=/nix/store/g1" "$(state)"
ln -s /nix/store/g3 "${R}/vw.new"; promote vw 0
ck "a failed switch drops the build and keeps both roots" "current=/nix/store/g2,new=-,previous=/nix/store/g1" "$(state)"
ln -s /nix/store/g2 "${R}/vw.new"; promote vw 1
ck "rebuilding the same system does not lose previous" "current=/nix/store/g2,new=-,previous=/nix/store/g1" "$(state)"
rec() { echo "$(cat "${I}/vw" 2>/dev/null || echo -)/$(cat "${I}/vw.new" 2>/dev/null || echo -)"; }
echo h1 > "${I}/vw.new"; ln -s /nix/store/g4 "${R}/vw.new"; promote vw 1
ck "a switched system records the inputs it was built from" "h1/-" "$(rec)"
echo h2 > "${I}/vw.new"; ln -s /nix/store/g5 "${R}/vw.new"; promote vw 0
ck "a failed switch keeps the last good record and drops the new one" "h1/-" "$(rec)"
ln -s /nix/store/g6 "${R}/vw.new"; promote vw 1
ck "a switch without an inputs hash leaves no record: the next update builds" "-/-" "$(rec)"

# ── guest_build_inputs: what goes into the system, and nothing else ─────────
ST="${TMP}/stage"; mkdir -p "${ST}"
printf '{ ... }: { }\n' > "${ST}/vw.nix"; printf '{"a":1}\n' > "${ST}/vw.json"; chmod 0644 "${ST}"/*
hash() { bash -c 'source "$1"; sudo() { [[ "$1" == -n ]] && shift; "$@"; }; nix() { echo "nix (Nix) 2.31.2"; }
    guest_build_inputs "$2" "$3" "$4"' _ "${TMP}/fns.sh" "${ST}" "${1:-/nix/store/p1-source}" "${2:-vw.nix}"; }
H0="$(hash)"
ck "the hash is a sha256" "yes" "$([[ "${H0}" =~ ^[0-9a-f]{64}$ ]] && echo yes || echo no)"
touch -d '2001-01-01' "${ST}/vw.nix"
ck "a file written again with the same content: same hash" "${H0}" "$(hash)"
ck "another nixpkgs pin: another hash" "yes" "$([[ "$(hash /nix/store/p2-source)" != "${H0}" ]] && echo yes || echo no)"
ck "another config file name: another hash" "yes" "$([[ "$(hash /nix/store/p1-source other.nix)" != "${H0}" ]] && echo yes || echo no)"
printf '{"a":2}\n' > "${ST}/vw.json"
ck "a changed rendered config: another hash" "yes" "$([[ "$(hash)" != "${H0}" ]] && echo yes || echo no)"
printf '{"a":1}\n' > "${ST}/vw.json"
ck "…and back: the same hash again" "${H0}" "$(hash)"
printf 'x\n' > "${ST}/tappaas-build-facts.env"
ck "a new file in /etc/nixos: another hash" "yes" "$([[ "$(hash)" != "${H0}" ]] && echo yes || echo no)"
rm "${ST}/tappaas-build-facts.env"; chmod 0600 "${ST}/vw.nix"
ck "a changed file mode: another hash" "yes" "$([[ "$(hash)" != "${H0}" ]] && echo yes || echo no)"
chmod 0644 "${ST}/vw.nix"
ck "a stage that cannot be read: no hash" "1" "$(bash -c 'source "$1"; sudo() { return 1; }; guest_build_inputs /nonexistent p c >/dev/null; echo $?' _ "${TMP}/fns.sh")"

# ── guest_build_unchanged: same inputs, and the guest runs and boots that system
UR="${TMP}/uroots"; UI="${TMP}/uinputs"; mkdir -p "${UR}" "${UI}"
SYSC=/nix/store/cccc-nixos-system-vw-26.05; ln -s "${SYSC}" "${UR}/vw.current"; echo hA > "${UI}/vw"
# uc <running system> <boot system> <inputs hash>
uc() { RUN="$1" BOOT="$2" GUEST_BUILD_GCROOTS="${UR}" GUEST_BUILD_INPUTS="${UI}" bash -c 'source "$1"
    sudo() { [[ "$1" == -n ]] && shift; "$@"; }; info() { echo "INFO $*" >&2; }
    ssh() { echo "${RUN} ${BOOT}"; }
    out="$(guest_build_unchanged vw 10.2.0.9 "$2")" && echo "skip ${out}" || echo build' _ "${TMP}/fns.sh" "$3" 2>"${TMP}/uerr"; }
ck "same inputs, guest runs and boots it: skipped, its system printed" "skip ${SYSC}" "$(uc "${SYSC}" "${SYSC}" hA)"
ck "changed inputs: built" "build" "$(uc "${SYSC}" "${SYSC}" hB)"
ck "no inputs hash: built" "build" "$(uc "${SYSC}" "${SYSC}" "")"
ck "the guest runs another system (rollback, drift): built" "build" "$(uc /nix/store/dddd-nixos-system-vw "${SYSC}" hA)"
ck "  …and it says so" "yes" "$(grep -q "does not run the system built from them" "${TMP}/uerr" && echo yes || echo no)"
ck "the guest boots another system next (a staged move): built" "build" "$(uc "${SYSC}" /nix/store/eeee-nixos-system-vw hA)"
ck "the guest cannot be asked: built" "build" "$(uc "" "" hA)"
rm "${UI}/vw"
ck "no record (never switched here): built" "build" "$(uc "${SYSC}" "${SYSC}" hA)"
echo hA > "${UI}/vw"; rm "${UR}/vw.current"
ck "no current root: built" "build" "$(uc "${SYSC}" "${SYSC}" hA)"

# ── release_move_to ──────────────────────────────────────────────────────────
mkdir -p "${TMP}/sys"; printf '26.05.20260924.c508844\n' > "${TMP}/sys/nixos-version"
move() { RUNNING="$1" bash -c 'source "$1"; ssh() { echo "${RUNNING}"; }; release_move_to 10.2.0.9 "$2"' _ "${TMP}/fns.sh" "${TMP}/sys"; }
ck "a guest on 25.11 receiving 26.05 is a release move" "25.11 26.05" "$(move 25.11)"
ck "the same release is not a move" "" "$(move 26.05)"

# ── guest_build_on_cicd returns its path on stdout, so it may print nothing else
# there: a warning once landed in the path and broke the activation command.
awk '$0 == "guest_build_on_cicd() {" {p=1} p {print} p && /^}$/ {exit}' "${SRC}" > "${TMP}/gboc.sh"
ck "guest_build_on_cicd extracts" "yes" "$(grep -q 'nix copy' "${TMP}/gboc.sh" && echo yes || echo no)"
ck "…and every message in it goes to stderr" "" \
   "$(grep -nE '^[[:space:]]*(info|warn|error|debug|echo) ' "${TMP}/gboc.sh" | grep -v '>&2' || true)"

# ── update_nixos: an unchanged guest stops before anything runs on it ───────
awk '$0 == "update_nixos() {" {p=1} p {print} p && /^}$/ {exit}' "${SRC}" > "${TMP}/un.sh"
SKIP_AT="$(grep -n '"${_brc}" -eq 4 ]]; then' "${TMP}/un.sh" | tail -1 | cut -d: -f1)"
ACT_AT="$(grep -n 'switching ${vmname} to its new system' "${TMP}/un.sh" | head -1 | cut -d: -f1)"
ck "the unchanged branch comes before the switch" "yes" "$([[ -n "${SKIP_AT}" && -n "${ACT_AT}" && "${SKIP_AT}" -lt "${ACT_AT}" ]] && echo yes || echo no)"
ck "…and returns from it" "yes" "$(sed -n "${SKIP_AT},$((SKIP_AT+5))p" "${TMP}/un.sh" | grep -c 'return 0' >/dev/null && echo yes || echo no)"
ck "…saying so on a line a module update still shows" "yes" "$(sed -n "${SKIP_AT},$((SKIP_AT+5))p" "${TMP}/un.sh" | grep -c '^ *outcome ' >/dev/null && echo yes || echo no)"
ck "outcome() is not demoted with info() inside a module update" "" \
   "$(awk '/TAPPAAS_OS_AS_DEBUG:-0}" == "1" ]]; then/{f=1} f&&/^fi$/{exit} f' "${SRC}" | grep -o 'outcome()' || true)"
ck "the mothership's updateTime stamp is not copied to the guest" "yes" \
   "$(grep -q "jq 'del(.updateTime)'" "${SRC}" && echo yes || echo no)"
ck "--rebuild-os is the forced path" "yes" "$(grep -q -- '--rebuild-os) export TAPPAAS_REBUILD_OS=1' "${SRC}" && echo yes || echo no)"

# ── binary_cache_reachable ──────────────────────────────────────────────────
# UP lists the caches that answer; nix lists the configured ones.
reach() { SUBS="$1" UP="$2" bash -c 'source "$1"
    nix() { echo "${SUBS}"; }
    curl() { local u="${*: -1}"; [[ " ${UP} " == *" ${u%/nix-cache-info} "* ]]; }
    binary_cache_reachable && echo yes || echo no' _ "${TMP}/fns.sh"; }
ck "a cache that answers: substitute as usual" "yes" "$(reach "https://cache.nixos.org/" "https://cache.nixos.org")"
ck "the second of two caches answering is enough" "yes" "$(reach "https://a.example/ https://b.example" "https://b.example")"
ck "WAN down, no cache answers: build from the store" "no" "$(reach "https://cache.nixos.org/" "")"
ck "no cache configured at all: build from the store" "no" "$(reach "" "")"

# ── delete-module drops the guest's build (drop_guest_build) ────────────────
DEL="${HERE}/../../manager/module-manager/delete-module.sh"
awk '$0 == "drop_guest_build() {" {p=1} p {print} p && /^}$/ {exit}' "${DEL}" > "${TMP}/drop.sh"
ck "drop_guest_build extracts from delete-module.sh" "1" "$(grep -c '^drop_guest_build() {$' "${TMP}/drop.sh")"
R2="${TMP}/roots2"; ST2="${TMP}/stage2"; mkdir -p "${R2}" "${ST2}/vw" "${ST2}/vwx" "${ST2}/.inputs"
echo h > "${ST2}/.inputs/vw"; echo h > "${ST2}/.inputs/vw.new"; echo h > "${ST2}/.inputs/vwx"
ln -s /nix/store/g1 "${R2}/vw.current"; ln -s /nix/store/g0 "${R2}/vw.previous"; ln -s /nix/store/x1 "${R2}/vwx.current"
drop() { GUEST_BUILD_GCROOTS="${R2}" GUEST_BUILD_STAGE="${ST2}" bash -c '
    source "$1"; info() { :; }; warn() { echo WARN; }; GN=; CL=
    sudo() { [[ "$1" == -n ]] && shift; "$@"; }; drop_guest_build "$2"' _ "${TMP}/drop.sh" "$1"; }
drop vw
ck "the deleted guest's roots and staging are gone" "-" "$(ls "${R2}"/vw.* "${ST2}/vw" 2>/dev/null | head -1 || true)-"
ck "another guest whose name starts the same keeps its own" "vwx.current,vwx" "$(ls "${R2}" | paste -sd, -),$(ls "${ST2}")"
ck "the deleted guest's inputs record is gone, the other's stays" "vwx" "$(ls "${ST2}/.inputs" | paste -sd, -)"
ck "a guest that was never built here is a no-op" "" "$(drop nothere)"

echo
echo "── ${PASS} passed, ${FAIL} failed ──"
[[ "${FAIL}" -eq 0 ]]
