#!/usr/bin/env bash
#
# build-image.sh — build the preconfigured OPNsense firewall image.
#
# A base installed OPNsense qcow2 (maurice-w/opnsense-vm-images) gets the TAPPaaS
# management config (firewall-config.xml.template) as /conf/config.xml, so the
# firewall boots configured (LAN 10.0.0.1, DNS, DHCP, hostname, API) with no
# installer or GUI step. Linux cannot write UFS2, so the write happens inside a
# FreeBSD VM under KVM: a pinned FreeBSD cloud image boots with the OPNsense disk
# attached and runs the inject script from a NoCloud seed, writes its result to a
# small marker disk and powers off.
#
# SECRETS MODEL — bootstrap-then-rotate: the image bakes a KNOWN bootstrap API key
# and default root password (public, below). On first deploy config-firewall.sh
# uses the bootstrap key to set a unique API key and root password and deletes
# the bootstrap key; the bootstrap credentials only ever work on the isolated
# bootstrap LAN during install.
#
# INTEGRITY: both downloads are checked against pinned SHA-256s before anything
# is built from them; the base image's pin is also compared with the digest its
# GitHub release states. Output: <outdir>/tappaas-firewall.qcow2.zst, SHA256SUMS,
# release-notes.md. A release manager signs SHA256SUMS afterwards.
#
# Needs: qemu-system-x86_64 with /dev/kvm, qemu-img, genisoimage, zstd, xz, bzip2,
# curl, jq, openssl, sha256sum. Runs as an ordinary user.
#
# Usage: build-image.sh <version> <outdir>
#   BUILD_CACHE   where verified downloads are kept between builds
#                 (default ~/.cache/tappaas-image-build)
#   INJECT_TIMEOUT  seconds the FreeBSD VM may take (default 900)

set -euo pipefail

# Pinned base image (installed OPNsense on UFS, EFI console). Bump to upgrade
# OPNsense; keep in sync with the firewall's OPNsense major version. The SHA-256
# is the asset digest its GitHub release states:
#   gh api repos/maurice-w/opnsense-vm-images/releases/tags/<ver> --jq '.assets[] | [.name, .digest] | @tsv'
OPNSENSE_BASE_URL="https://github.com/maurice-w/opnsense-vm-images/releases/download/26.1.2/OPNsense-26.1.2-ufs-efi-vm-amd64.qcow2.bz2"
OPNSENSE_BASE_SHA256="5be8658c1c3e4c2c300db848b29f9ef37d73ee3551328ee4d36a0452206234c9"
# The FreeBSD VM that writes UFS2. SHA-256 from the release's CHECKSUM.SHA256.
FREEBSD_URL="https://download.freebsd.org/releases/VM-IMAGES/15.1-RELEASE/amd64/Latest/FreeBSD-15.1-RELEASE-amd64-BASIC-CLOUDINIT-ufs.qcow2.xz"
FREEBSD_SHA256="e4ca4db889f8559c9b9dfcacc70405c038476f4b6d41649b152d3809a2ed9e1f"
# Bootstrap credentials baked into the PUBLIC image — intentionally well-known.
BOOTSTRAP_API_KEY="tappaas-bootstrap"
BOOTSTRAP_API_SECRET="tappaas-bootstrap-rotate-me"
BOOTSTRAP_ROOT_PW="opnsense"
ASSET="tappaas-firewall.qcow2.zst"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="${HERE}/firewall-config.xml.template"

say() { printf '[Info] %s\n' "$*"; }
die() { printf '[Error] %s\n' "$*" >&2; exit 1; }

VERSION="${1:-}"; OUT="${2:-}"
[[ -n "${VERSION}" && -n "${OUT}" ]] || die "usage: build-image.sh <version> <outdir>"
[[ "${VERSION}" =~ ^[0-9][0-9A-Za-z.+-]*$ ]] || die "not a version: ${VERSION}"
[[ -f "${TEMPLATE}" ]] || die "firewall-config.xml.template not found beside this script"
for c in qemu-system-x86_64 qemu-img genisoimage zstd xz bunzip2 curl jq openssl sha256sum; do
    command -v "${c}" >/dev/null 2>&1 || die "${c} not found"
done
KVM_DEV="${BUILD_KVM_DEV:-/dev/kvm}"   # a test points it elsewhere
[[ -r "${KVM_DEV}" && -w "${KVM_DEV}" ]] || die "no usable ${KVM_DEV}: the FreeBSD VM needs KVM"

mkdir -p "${OUT}"; OUT="$(cd "${OUT}" && pwd)"
CACHE="${BUILD_CACHE:-${HOME}/.cache/tappaas-image-build}"; mkdir -p "${CACHE}"
W="$(mktemp -d "${TMPDIR:-/tmp}/opnsense-build.XXXXXX")"
QPID=""
cleanup() { [[ -n "${QPID}" ]] && kill "${QPID}" 2>/dev/null; rm -rf "${W}"; }
trap cleanup EXIT

# fetch <url> <sha256> — a verified copy in the cache; prints its path.
fetch() {
    local url="$1" want="$2" f="${CACHE}/${2}-${1##*/}"
    if [[ ! -f "${f}" ]] || [[ "$(sha256sum "${f}" | awk '{print $1}')" != "${want}" ]]; then
        say "Downloading ${url}" >&2
        curl -fsSL "${url}" -o "${f}.part" || die "could not download ${url}"
        [[ "$(sha256sum "${f}.part" | awk '{print $1}')" == "${want}" ]] \
            || { rm -f "${f}.part"; die "${url##*/} does not match its pinned SHA-256 ${want}"; }
        mv "${f}.part" "${f}"
    fi
    say "SHA-256 verified: ${url##*/}" >&2
    printf '%s' "${f}"
}

# 1. The base image's pin is still what upstream states (re-uploaded asset, typo).
tag="$(awk -F/ '{print $(NF-1)}' <<<"${OPNSENSE_BASE_URL}")"; name="${OPNSENSE_BASE_URL##*/}"
published="$(curl -fsSL ${GITHUB_TOKEN:+-H "Authorization: Bearer ${GITHUB_TOKEN}"} \
    "${GITHUB_API:-https://api.github.com}/repos/maurice-w/opnsense-vm-images/releases/tags/${tag}" \
    | jq -r --arg n "${name}" '.assets[] | select(.name == $n) | .digest')" || published=""
[[ "${published}" == "sha256:${OPNSENSE_BASE_SHA256}" ]] \
    || die "the base image's published digest (${published:-none}) does not match the pin sha256:${OPNSENSE_BASE_SHA256}"
say "The base image's pin matches its release's digest"

BASE="$(fetch "${OPNSENSE_BASE_URL}" "${OPNSENSE_BASE_SHA256}")"
FBSD="$(fetch "${FREEBSD_URL}" "${FREEBSD_SHA256}")"

# 2. The baked config.xml: the template with the bootstrap credentials, and SSH
#    on in the bootstrap image only, so config-firewall.sh can push the
#    per-deploy config (the deployed firewall gets the plain template, SSH off).
APIKEYS_VALUE="${BOOTSTRAP_API_KEY}|$(openssl passwd -6 "${BOOTSTRAP_API_SECRET}")"
ROOT_PW_HASH="$(openssl passwd -6 "${BOOTSTRAP_ROOT_PW}")"
export APIKEYS_VALUE ROOT_PW_HASH
awk '{ gsub(/@APIKEYS@/, ENVIRON["APIKEYS_VALUE"]); gsub(/@ROOT_PW_HASH@/, ENVIRON["ROOT_PW_HASH"]); print }' \
    "${TEMPLATE}" > "${W}/config.xml"
sed -i 's#<ssh>#<ssh><enabled>enabled</enabled><permitrootlogin>1</permitrootlogin><passwordauth>1</passwordauth>#' "${W}/config.xml"
grep -q '<ssh><enabled>enabled' "${W}/config.xml" || die "the rendered config.xml lacks the bootstrap SSH setting"
HOSTNAME_BAKED="$(sed -n 's#.*<hostname>\([^<]*\)</hostname>.*#\1#p' "${W}/config.xml" | head -1)"
! grep -q '@APIKEYS@\|@ROOT_PW_HASH@' "${W}/config.xml" || die "placeholders left in config.xml"
say "Rendered config.xml ($(wc -c <"${W}/config.xml") bytes)"

# 3. The OPNsense disk as raw, extended to 16G (a full disk on first boot otherwise).
say "Preparing the OPNsense disk"
bunzip2 -c "${BASE}" > "${W}/base.qcow2"
qemu-img convert -O raw "${W}/base.qcow2" "${W}/opnsense.raw"; rm -f "${W}/base.qcow2"
truncate -s 16G "${W}/opnsense.raw"
xz -dc "${FBSD}" > "${W}/freebsd.qcow2"
truncate -s 1M "${W}/result.raw"

# 4. The NoCloud seed: the inject script carries config.xml itself (FreeBSD runs
#    a "#!" user-data at rc.local time, after the seed is unmounted).
#    vtbd0 = FreeBSD, vtbd1 = the OPNsense disk, vtbd2 = the result marker.
mkdir -p "${W}/seed"
printf 'instance-id: tappaas-opnsense-inject\nlocal-hostname: tappaas-inject\n' > "${W}/seed/meta-data"
{
    cat <<'HEAD'
#!/bin/sh
# Writes /conf/config.xml into the OPNsense disk (vtbd1), reports on vtbd2, powers off.
result() { printf '%s\n' "$1" | dd of=/dev/vtbd2 conv=sync bs=512 count=1 2>/dev/null; sync; }
fail() { result "TAPPAAS-INJECT-FAIL $*"; shutdown -p now; exit 1; }
cat > /tmp/config.xml <<'TAPPAAS_CONFIG_XML_EOF'
HEAD
    cat "${W}/config.xml"
    cat <<'TAIL'
TAPPAAS_CONFIG_XML_EOF
d=vtbd1
# The OPNsense disk may carry the same GPT labels as FreeBSD's own (gpt/rootfs):
# FreeBSD must be running from vtbd0, or nothing is written.
rootdev="$(mount -p | awk '$2 == "/" {print $1; exit}')"
case "$rootdev" in
  /dev/gpt/*) rootdev="$(glabel status -s | awk -v l="${rootdev#/dev/}" '$1 == l {print $3; exit}')" ;;
esac
case "$rootdev" in vtbd0*|/dev/vtbd0*) ;; *) fail "FreeBSD runs from ${rootdev:-?}, not vtbd0" ;; esac
gpart show "$d" >/dev/null 2>&1 || fail "no OPNsense disk on $d"
# The rootfs is GPT partition 3 (EFISYS, bootfs, rootfs): recover the secondary
# GPT after the file was extended, grow partition 3 and its UFS offline.
gpart recover "$d" >/dev/null 2>&1 || true
gpart resize -i 3 "$d" || fail "gpart resize"
growfs -y "/dev/${d}p3" || fail "growfs"
mount -t ufs "/dev/${d}p3" /mnt || fail "mount"
[ -d /mnt/conf ] || { umount /mnt; fail "no /conf on ${d}p3"; }
cp /tmp/config.xml /mnt/conf/config.xml || { umount /mnt; fail "copy"; }
sync; umount /mnt || fail "umount"
result "TAPPAAS-INJECT-OK $(sha256 -q /tmp/config.xml)"
shutdown -p now
TAIL
} > "${W}/seed/user-data"
chmod 0755 "${W}/seed/user-data"
genisoimage -quiet -output "${W}/seed.iso" -volid cidata -joliet -rock "${W}/seed" || die "could not make the seed ISO"

# 5. The FreeBSD VM: the root image as a throwaway overlay, no network.
say "Writing /conf/config.xml in a FreeBSD VM (KVM)"
qemu-system-x86_64 -enable-kvm -cpu host -m 2048 -smp 2 -display none -no-reboot \
    -nic none -serial "file:${W}/console.log" -monitor none \
    -drive "file=${W}/freebsd.qcow2,if=virtio,format=qcow2,snapshot=on" \
    -drive "file=${W}/opnsense.raw,if=virtio,format=raw" \
    -drive "file=${W}/result.raw,if=virtio,format=raw" \
    -cdrom "${W}/seed.iso" </dev/null >/dev/null 2>&1 &
QPID=$!
waited=0
while kill -0 "${QPID}" 2>/dev/null; do
    sleep 5; waited=$((waited + 5))
    (( waited % 60 == 0 )) && say "… ${waited}s"
    if (( waited >= ${INJECT_TIMEOUT:-900} )); then
        kill "${QPID}" 2>/dev/null; tail -40 "${W}/console.log" >&2 || true
        die "the FreeBSD VM did not finish within ${INJECT_TIMEOUT:-900}s"
    fi
done
QPID=""
marker="$(head -c 200 "${W}/result.raw" | tr -d '\0' | head -1)"
want="TAPPAAS-INJECT-OK $(sha256sum "${W}/config.xml" | awk '{print $1}')"
if [[ "${marker}" != "${want}" ]]; then
    tail -40 "${W}/console.log" >&2 || true
    die "the inject did not report success: ${marker:-no result}"
fi
say "config.xml written into the image (${marker#TAPPAAS-INJECT-OK })"

# 6. Repack and compress; checksums and notes.
qemu-img convert -O qcow2 "${W}/opnsense.raw" "${W}/out.qcow2"; rm -f "${W}/opnsense.raw"
zstd -q -T0 -19 --long=27 "${W}/out.qcow2" -o "${OUT}/${ASSET}" -f
( cd "${OUT}" && sha256sum "${ASSET}" > SHA256SUMS )
{
    echo "## tappaas-firewall ${VERSION}"
    echo ""
    echo "Preconfigured OPNsense firewall image (EFI qcow2, zstd-compressed)."
    echo "Boots fully configured (LAN 10.0.0.1, DNS/DHCP, hostname \`${HOSTNAME_BAKED:-?}\`)."
    echo "Ships bootstrap API key \`${BOOTSTRAP_API_KEY}\` + default root password;"
    echo "config-firewall.sh rotates both to unique values on first deploy and"
    echo "deletes the bootstrap key. Do not expose a firewall left on bootstrap creds."
    echo ""
    echo "Built from \`${OPNSENSE_BASE_URL##*/}\` (SHA-256 \`${OPNSENSE_BASE_SHA256}\`)."
    echo ""
    echo "Verify the download (\`SHA256SUMS.sig\` is added by a release manager):"
    echo '```'
    echo "ssh-keygen -Y verify -f allowed_signers -I <signer> -n tappaas-image -s SHA256SUMS.sig < SHA256SUMS"
    echo "sha256sum -c SHA256SUMS"
    echo '```'
} > "${OUT}/release-notes.md"
say "Built ${OUT}/${ASSET}: $(cut -d' ' -f1 "${OUT}/SHA256SUMS")"
