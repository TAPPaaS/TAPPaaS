#!/usr/bin/env bash
#
# test-image-build-scripts.sh — the image build scripts the builder runs:
# templates/build-image.sh (the NixOS template) and network/build-image.sh (the
# OPNsense firewall image).
#
#   - each writes the asset, SHA256SUMS that matches it, and release notes;
#   - the OPNsense build checks the base image's pin against its release's
#     digest and both downloads against their pins, keeps verified downloads in
#     its cache, renders config.xml (bootstrap credentials, SSH on, no
#     placeholder left), embeds it in the FreeBSD inject script, and accepts the
#     VM's work only when the marker names that config.xml's hash;
#   - a failure anywhere (a pin, a download, the VM, a timeout, no KVM, the nix
#     build) stops the build with no asset.
#
# Tabletop: nix, qemu, qemu-img, genisoimage, zstd and curl are stubs; the
# qemu stub plays the FreeBSD VM. The pins are replaced in a copy of the script.
set -uo pipefail
# A run leaves nothing in /tmp: the suite runs once more inside a TMPDIR of
# its own, which this outer run removes when it ends (whatever traps the
# inner run sets, and however it ends). The temp files its tests make go there.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/test-test-image-build-scripts.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../../../../.." && pwd)"
NET="${ROOT}/src/foundation/network/build-image.sh"
NIXB="${ROOT}/src/foundation/templates/build-image.sh"
[[ -f "${NET}" && -f "${NIXB}" ]] || { echo "build scripts not found — cannot run here."; exit 77; }
for c in jq xz bzip2 bunzip2 openssl awk sha256sum tar; do command -v "${c}" >/dev/null 2>&1 || { echo "${c} not found — cannot run here."; exit 77; }; done

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
ck()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/imgbuild.XXXXXX")"
trap 'rm -rf "${T}"' EXIT
sha() { sha256sum "$1" | awk '{print $1}'; }
mkdir -p "${T}/bin" "${T}/fix"

# ── fixtures and stubs ──
printf 'an installed OPNsense disk\n' > "${T}/fix/base.qcow2"; bzip2 -k "${T}/fix/base.qcow2"
printf 'a FreeBSD disk\n' > "${T}/fix/freebsd.qcow2"; xz -k "${T}/fix/freebsd.qcow2"
BASE_SHA="$(sha "${T}/fix/base.qcow2.bz2")"; FBSD_SHA="$(sha "${T}/fix/freebsd.qcow2.xz")"
: > "${T}/kvm"

cat > "${T}/bin/curl" <<'STUB'
#!/usr/bin/env bash
out=""; url=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; -H) shift 2 ;; -*) shift ;; *) url="$1"; shift ;; esac; done
echo "$url" >> "$STUBDIR/curl.log"
[ "${STUB_CURL:-}" = down ] && exit 22
case "$url" in
  */releases/tags/*) printf '{"assets":[{"name":"OPNsense-26.1.2-ufs-efi-vm-amd64.qcow2.bz2","digest":"sha256:%s"}]}\n' "${STUB_DIGEST}" ;;
  *opnsense-vm-images*) cp "$STUBDIR/fix/${STUB_BASE:-base.qcow2.bz2}" "$out" ;;
  *FreeBSD*) cp "$STUBDIR/fix/freebsd.qcow2.xz" "$out" ;;
  *) exit 22 ;;
esac
STUB
cat > "${T}/bin/qemu-img" <<'STUB'
#!/usr/bin/env bash
# convert -O <fmt> <in> <out>
[ "$1" = convert ] && cp "${@: -2:1}" "${@: -1}"
STUB
cat > "${T}/bin/genisoimage" <<'STUB'
#!/usr/bin/env bash
out=""; dir=""
while [ $# -gt 0 ]; do case "$1" in -output) out="$2"; shift 2 ;; -volid) echo "$2" > "$STUBDIR/volid"; shift 2 ;; -*) shift ;; *) dir="$1"; shift ;; esac; done
tar -C "$dir" -cf "$out" .
STUB
cat > "${T}/bin/zstd" <<'STUB'
#!/usr/bin/env bash
in=""; out=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; -*) shift ;; *) in="$1"; shift ;; esac; done
cp "$in" "$out"
STUB
# The FreeBSD VM: runs nothing, but checks the user-data as /bin/sh would parse
# it, takes config.xml out of its heredoc and reports on the third disk.
cat > "${T}/bin/qemu-system-x86_64" <<'STUB'
#!/usr/bin/env bash
drives=(); iso=""
while [ $# -gt 0 ]; do case "$1" in -drive) f="${2#file=}"; drives+=("${f%%,*}"); shift 2 ;; -cdrom) iso="$2"; shift 2 ;; *) shift ;; esac; done
printf '%s\n' "${drives[@]}" > "$STUBDIR/drives"
d="$(mktemp -d)"; tar -C "$d" -xf "$iso"; cp "$d/user-data" "$STUBDIR/user-data"; cp "$d/meta-data" "$STUBDIR/meta-data"
sh -n "$d/user-data" || exit 1
sed -n "/^cat > \/tmp\/config.xml <<'TAPPAAS_CONFIG_XML_EOF'$/,/^TAPPAAS_CONFIG_XML_EOF$/p" "$d/user-data" | sed '1d;$d' > "$STUBDIR/embedded.xml"
case "${STUB_QEMU:-ok}" in
  ok)    printf 'TAPPAAS-INJECT-OK %s\n' "$(sha256sum "$STUBDIR/embedded.xml" | awk '{print $1}')" | dd of="${drives[2]}" conv=notrunc 2>/dev/null ;;
  wrong) printf 'TAPPAAS-INJECT-OK %064d\n' 0 | dd of="${drives[2]}" conv=notrunc 2>/dev/null ;;
  fail)  printf 'TAPPAAS-INJECT-FAIL growfs\n' | dd of="${drives[2]}" conv=notrunc 2>/dev/null ;;
  hang)  sleep 60 ;;
esac
exit 0
STUB
cat > "${T}/bin/nix" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STUBDIR/nix.log"
out=""; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; *) shift ;; esac; done
[ "${STUB_NIX:-ok}" = fail ] && exit 1
d="$STUBDIR/store-$RANDOM"; mkdir -p "$d"
[ "${STUB_NIX:-ok}" = noimage ] || printf 'a nixos disk\n' > "$d/nixos.qcow2"
ln -sfn "$d" "$out"
STUB
chmod +x "${T}/bin/"*
export PATH="${T}/bin:${PATH}" STUBDIR="${T}" STUB_DIGEST="${BASE_SHA}"

# A copy of the OPNsense script with the fixtures' pins; the template beside it.
mkdir -p "${T}/net"
sed -e "s/^OPNSENSE_BASE_SHA256=.*/OPNSENSE_BASE_SHA256=\"${BASE_SHA}\"/" \
    -e "s/^FREEBSD_SHA256=.*/FREEBSD_SHA256=\"${FBSD_SHA}\"/" "${NET}" > "${T}/net/build-image.sh"
cp "${ROOT}/src/foundation/network/firewall-config.xml.template" "${T}/net/"
net() { ( BUILD_KVM_DEV="${T}/kvm" BUILD_CACHE="${T}/cache" INJECT_TIMEOUT="${TO:-60}" bash "${T}/net/build-image.sh" "$@" ) 2>&1; }

echo "── network/build-image.sh: the OPNsense firewall image ──"
out="$(net 1.2 "${T}/o1")"; rc=$?
ck "a build succeeds" "0" "${rc}"
[[ -f "${T}/o1/tappaas-firewall.qcow2.zst" ]] && ok "the asset is written" || bad "no asset: ${out}"
( cd "${T}/o1" && sha256sum -c --status SHA256SUMS ) && ok "SHA256SUMS matches the asset" || bad "SHA256SUMS does not match"
grep -q '^## tappaas-firewall 1.2$' "${T}/o1/release-notes.md" && ok "the release notes name the version" || bad "release notes"
ck "the seed ISO is labelled cidata (FreeBSD's NoCloud)" "cidata" "$(cat "${T}/volid")"
grep -q '^instance-id: ' "${T}/meta-data" && ok "the seed has meta-data (FreeBSD requires it)" || bad "no meta-data"
[[ "$(head -1 "${T}/user-data")" == '#!/bin/sh'* ]] && ok "the user-data is a script (run at rc.local time)" || bad "user-data does not start with #!"
grep -q '<ssh><enabled>enabled</enabled><permitrootlogin>1</permitrootlogin><passwordauth>1</passwordauth>' "${T}/embedded.xml" \
    && ok "the embedded config.xml has the bootstrap SSH setting" || bad "embedded config.xml lacks SSH"
grep -q 'tappaas-bootstrap|\$6\$' "${T}/embedded.xml" && ok "… and the bootstrap API key, hashed" || bad "no bootstrap API key"
! grep -q '@APIKEYS@\|@ROOT_PW_HASH@' "${T}/embedded.xml" && ok "… and no placeholder" || bad "placeholder left"
ck "the inject script writes vtbd1, after checking FreeBSD runs from vtbd0" "yes" \
   "$(grep -q '^d=vtbd1$' "${T}/user-data" && grep -q 'not vtbd0' "${T}/user-data" && echo yes)"
ck "disks in order: FreeBSD, the OPNsense disk, the marker" "freebsd.qcow2 opnsense.raw result.raw" \
   "$(xargs -n1 basename < "${T}/drives" | paste -sd' ' -)"
ck "the first run downloads both images" "2" "$(grep -vc 'releases/tags' "${T}/curl.log")"

: > "${T}/curl.log"
out="$(net 1.2 "${T}/o1c")"; rc=$?
ck "a second build succeeds" "0" "${rc}"
ck "… from the verified cache, downloading nothing" "0" "$(grep -vc 'releases/tags' "${T}/curl.log")"
out="$(STUB_CURL=down net 1.2 "${T}/o1b")"; rc=$?
ck "with the network down the pin check stops the build" "1" "${rc}"

echo "── … refusals ──"
out="$(STUB_DIGEST="$(printf '%064d' 1)" net 1.2 "${T}/o2")"; rc=$?
ck "a pin that no longer matches the release's digest stops the build" "1" "${rc}"
[[ "${out}" == *"does not match the pin"* ]] && ok "… saying so" || bad "output: ${out}"
rm -rf "${T}/cache"
printf 'tampered\n' | bzip2 > "${T}/fix/evil.bz2"
out="$(STUB_BASE=evil.bz2 net 1.2 "${T}/o3")"; rc=$?
ck "a download that does not match its pin stops the build" "1" "${rc}"
[[ -z "$(ls "${T}/cache" 2>/dev/null | grep -v freebsd)" ]] && ok "… and is not kept in the cache" || bad "cache: $(ls "${T}/cache")"
out="$(STUB_QEMU=wrong net 1.2 "${T}/o4")"; rc=$?
ck "a marker for another config.xml stops the build" "1" "${rc}"
[[ ! -e "${T}/o4/tappaas-firewall.qcow2.zst" ]] && ok "… with no asset" || bad "an asset was written"
out="$(STUB_QEMU=fail net 1.2 "${T}/o5")"; rc=$?
ck "a failed inject stops the build" "1" "${rc}"
[[ "${out}" == *"TAPPAAS-INJECT-FAIL growfs"* ]] && ok "… quoting the VM's reason" || bad "output: ${out}"
out="$(STUB_QEMU=hang TO=5 net 1.2 "${T}/o6")"; rc=$?
ck "a VM that does not finish in time stops the build" "1" "${rc}"
out="$( (BUILD_KVM_DEV="${T}/nokvm" BUILD_CACHE="${T}/cache" bash "${T}/net/build-image.sh" 1.2 "${T}/o7") 2>&1)"; rc=$?
ck "no KVM: refused before anything is downloaded" "1" "${rc}"
out="$(net 'v1;rm' "${T}/o8")"; rc=$?
ck "a version that is not one is refused" "1" "${rc}"

echo "── templates/build-image.sh: the NixOS template ──"
nixb() { ( bash "${NIXB}" "$@" ) 2>&1; }
out="$(nixb 1.5 "${T}/n1")"; rc=$?
ck "a build succeeds" "0" "${rc}"
( cd "${T}/n1" && sha256sum -c --status SHA256SUMS ) && ok "SHA256SUMS matches tappaas-nixos.qcow2.zst" || bad "SHA256SUMS: $(ls "${T}/n1")"
grep -q -- '--no-write-lock-file' "${T}/nix.log" && grep -q "path:${ROOT}/src/foundation/templates#packages.x86_64-linux.image" "${T}/nix.log" \
    && ok "it builds the pinned flake without re-locking" || bad "nix call: $(tail -1 "${T}/nix.log")"
grep -q -- '--long=27' "${T}/n1/release-notes.md" && ok "the notes' import line decompresses with --long=27" || bad "release notes"
out="$(STUB_NIX=fail nixb 1.5 "${T}/n2")"; rc=$?
ck "a failed nix build stops it" "1" "${rc}"
out="$(STUB_NIX=noimage nixb 1.5 "${T}/n3")"; rc=$?
ck "a build with no .qcow2 stops it" "1" "${rc}"
[[ ! -e "${T}/n3/tappaas-nixos.qcow2.zst" ]] && ok "… with no asset" || bad "an asset was written"

echo ""
echo "image build scripts: ${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
