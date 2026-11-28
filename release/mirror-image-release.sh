#!/usr/bin/env bash
#
# release/mirror-image-release.sh — copy a VM image release from its GitHub
# release into the site's artifact repository: the repair tool when the
# repository lacks a release (or its signature) that GitHub has.
#
# New releases are published to both places at once by the image pipelines
# (publish-image-release.sh). This copies one way, GitHub → the repository: every
# file listed in SHA256SUMS is downloaded, checked against SHA256SUMS and
# uploaded; then SHA256SUMS itself and its signature (SHA256SUMS.sig) when there
# is one. Last, each file is read back through the public download path and
# checked again.
#
# Uploads go through Artifact Keeper's API, which answers inside the site only:
# run this from the site, with a token that may write to the repository.
#
# Usage: mirror-image-release.sh <tag> [--sig-only]
#   --sig-only   copy only SHA256SUMS.sig (after signing), once SHA256SUMS on
#                both sides is the same file
#
# Environment: see release/image-hosts.sh (AK_URL, AK_REPO, AK_TOKEN[_FILE]).
#   TAPPAAS_IMAGE_RELEASE_BASE   where the release is (default the GitHub
#                   releases of GITHUB_REPO, TAPPaaS/images; the releases built
#                   before the move are in TAPPaaS/TAPPaaS)
#
# Then: release/bump-version.sh --nixos <ver> (or --opnsense) writes the
# repository as imageLocation and the GitHub release as imageLocationFallback.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"
# shellcheck source=image-hosts.sh
. "${SCRIPT_DIR}/image-hosts.sh"

usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//; $d'; }
[[ "${1:-}" == -h || "${1:-}" == --help ]] && { usage; exit 0; }
TAG="${1:?usage: mirror-image-release.sh <tag> [--sig-only] (see --help)}"
SIG_ONLY=0; [[ "${2:-}" == --sig-only ]] && SIG_ONLY=1
[[ "${TAG}" =~ ^(nixos-template|opnsense-firewall)-v[0-9][0-9.]*$ ]] || die "not an image tag: ${TAG}"
[[ -n "$(token_from AK_TOKEN)" ]] || die "AK_TOKEN (or AK_TOKEN_FILE) is not set: a token that may write to ${AK_REPO}"
require_cmd curl
require_cmd awk

REL="${TAPPAAS_IMAGE_RELEASE_BASE:-${GITHUB_DOWNLOAD}/${GITHUB_REPO}/releases/download}/${TAG}"
H_WORK="$(mktemp -d)"; trap 'rm -rf "${H_WORK}"' EXIT
W="${H_WORK}"

info "Release ${TAG}: ${REL}/"
curl -fsSL "${REL}/SHA256SUMS" -o "${W}/SHA256SUMS" || die "no SHA256SUMS in ${REL}/"
HAVE_SIG=0
curl -fsSL "${REL}/SHA256SUMS.sig" -o "${W}/SHA256SUMS.sig" 2>/dev/null && HAVE_SIG=1

if [[ "${SIG_ONLY}" -eq 1 ]]; then
    [[ "${HAVE_SIG}" -eq 1 ]] || die "${TAG} has no SHA256SUMS.sig on GitHub yet"
    ak_get "${TAG}" SHA256SUMS "${W}/ak-sums" || exit 1
    cmp -s "${W}/ak-sums" "${W}/SHA256SUMS" || die "SHA256SUMS differs between GitHub and ${AK_URL}: the signature would not fit"
    ak_put "${W}/SHA256SUMS.sig" "${TAG}" SHA256SUMS.sig || exit 1
    ak_get "${TAG}" SHA256SUMS.sig "${W}/back" && cmp -s "${W}/back" "${W}/SHA256SUMS.sig" || die "SHA256SUMS.sig read back differs"
    info "${GN}✓${CL} SHA256SUMS.sig copied to ${AK_URL}/general/${AK_REPO}/${TAG}/"
    exit 0
fi
[[ "${HAVE_SIG}" -eq 1 ]] || warn "${TAG} has no SHA256SUMS.sig: copied without one (sign-image-release.sh signs it)"

mapfile -t ENTRIES < <(sums_entries "${W}/SHA256SUMS")
[[ ${#ENTRIES[@]} -gt 0 ]] || die "SHA256SUMS of ${TAG} lists no file"

for e in "${ENTRIES[@]}"; do
    want="${e%% *}"; f="${e#* }"
    [[ "${f}" != */* ]] || die "SHA256SUMS names a path, not a file: ${f}"
    step "${f}"
    info "Downloading ${REL}/${f}"
    curl -fsSL "${REL}/${f}" -o "${W}/${f}" || die "could not download ${REL}/${f}"
    [[ "$(h_sha "${W}/${f}")" == "${want}" ]] || die "${f} does not match SHA256SUMS (expected ${want}): not uploaded"
    info "SHA-256 verified; uploading to ${AK_REPO}/${TAG}/${f}"
    ak_put "${W}/${f}" "${TAG}" "${f}" || exit 1
    rm -f "${W}/${f}"
done
ak_put "${W}/SHA256SUMS" "${TAG}" SHA256SUMS || exit 1
[[ "${HAVE_SIG}" -eq 1 ]] && { ak_put "${W}/SHA256SUMS.sig" "${TAG}" SHA256SUMS.sig || exit 1; }

# Read back through the public download path, anonymously, as an install does.
step "Reading back ${AK_URL}/general/${AK_REPO}/${TAG}/"
for e in "${ENTRIES[@]}"; do
    want="${e%% *}"; f="${e#* }"
    ak_get "${TAG}" "${f}" "${W}/back" || exit 1
    [[ "$(h_sha "${W}/back")" == "${want}" ]] || die "${f} read back with another hash"
    info "${GN}✓${CL} ${f}"
    rm -f "${W}/back"
done
ak_get "${TAG}" SHA256SUMS "${W}/back" || exit 1
cmp -s "${W}/back" "${W}/SHA256SUMS" || die "SHA256SUMS read back differs"
info "${GN}✓${CL} SHA256SUMS"
info "Done. Next: release/bump-version.sh --${TAG%%-*} ${TAG##*-v}"
