#!/usr/bin/env bash
#
# build-image.sh — build the prebuilt TAPPaaS NixOS VM template image.
#
# The image is built from flake.nix beside this script (it bakes in
# tappaas-common.nix): an EFI qcow2 that Proxmox imports with `qm importdisk`
# and boots under OVMF. The build boots a VM, so it wants a nix daemon offering
# the kvm system feature.
#
# INTEGRITY: every build input is a flake input pinned by narHash in flake.lock,
# and --no-write-lock-file makes a mismatch fail the build instead of
# re-locking. Output: <outdir>/tappaas-nixos.qcow2.zst, SHA256SUMS,
# release-notes.md. A release manager signs SHA256SUMS afterwards.
#
# Usage: build-image.sh <version> <outdir>

set -euo pipefail

ASSET="tappaas-nixos.qcow2.zst"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

say() { printf '[Info] %s\n' "$*"; }
die() { printf '[Error] %s\n' "$*" >&2; exit 1; }

VERSION="${1:-}"; OUT="${2:-}"
[[ -n "${VERSION}" && -n "${OUT}" ]] || die "usage: build-image.sh <version> <outdir>"
[[ "${VERSION}" =~ ^[0-9][0-9A-Za-z.+-]*$ ]] || die "not a version: ${VERSION}"
[[ -f "${HERE}/flake.nix" && -f "${HERE}/flake.lock" ]] || die "flake.nix or flake.lock not found beside this script"
for c in nix zstd sha256sum; do command -v "${c}" >/dev/null 2>&1 || die "${c} not found"; done

mkdir -p "${OUT}"; OUT="$(cd "${OUT}" && pwd)"
W="$(mktemp -d "${TMPDIR:-/tmp}/nixos-build.XXXXXX")"
trap 'rm -rf "${W}"' EXIT

say "Building the EFI qcow2 image (version ${VERSION})"
nix build --print-build-logs --no-write-lock-file \
    "path:${HERE}#packages.x86_64-linux.image" -o "${W}/result" || die "the image build failed"
src="$(find -L "${W}/result" -maxdepth 1 -name '*.qcow2' | head -1)"
[[ -n "${src}" ]] || die "the build produced no .qcow2"

# The asset name is stable and unversioned; the release tag carries the version.
# --long=27 must match what Create-TAPPaaS-VM.sh decompresses with.
say "Compressing"
zstd -q -T0 -19 --long=27 "$(readlink -f "${src}")" -o "${OUT}/${ASSET}" -f
( cd "${OUT}" && sha256sum "${ASSET}" > SHA256SUMS )
{
    echo "## tappaas-nixos ${VERSION}"
    echo ""
    echo "Prebuilt, pre-configured NixOS VM template image (EFI qcow2, zstd-compressed)."
    echo ""
    echo "Import on a Proxmox node:"
    echo '```'
    echo "zstd -d --long=27 ${ASSET} -o tappaas-nixos.qcow2"
    echo "qm importdisk <vmid> tappaas-nixos.qcow2 <storage>"
    echo '```'
    echo ""
    echo "Or run \`install-platform.sh\` on the first node, which does this for you."
    echo ""
    echo "Verify the download (\`SHA256SUMS.sig\` is added by a release manager):"
    echo '```'
    echo "ssh-keygen -Y verify -f allowed_signers -I <signer> -n tappaas-image -s SHA256SUMS.sig < SHA256SUMS"
    echo "sha256sum -c SHA256SUMS"
    echo '```'
} > "${OUT}/release-notes.md"
say "Built ${OUT}/${ASSET}: $(cut -d' ' -f1 "${OUT}/SHA256SUMS")"
