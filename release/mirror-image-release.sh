#!/usr/bin/env bash
#
# release/mirror-image-release.sh — copy a VM image release into the site's
# artifact repository, where installs download it first.
#
# The images are built by GitHub Actions into a GitHub Release (a
# `nixos-template-v*` / `opnsense-firewall-v*` tag). This copies that release's
# files into the public repository `tappaas-images` of Artifact Keeper, under
# the tag: <repo-url>/<tag>/<file>. Every file listed in SHA256SUMS is
# downloaded, checked against SHA256SUMS, and uploaded; then SHA256SUMS itself
# and its signature (SHA256SUMS.sig) when there is one. Last, each file is read
# back through the public download path and checked again.
#
# Uploads go through Artifact Keeper's API, which answers inside the site only:
# run this from the site, with a token that may write to the repository.
#
# Usage: mirror-image-release.sh <tag>
#
# Environment:
#   AK_TOKEN        a token that may write to the repository (required; or
#   AK_TOKEN_FILE   a file holding it)
#   AK_URL          Artifact Keeper (default https://artifacts.tappaas.org)
#   AK_REPO         the repository (default tappaas-images)
#   TAPPAAS_IMAGE_RELEASE_BASE   where the release is (default the GitHub
#                   Releases of TAPPaaS/TAPPaaS)
#
# Then: release/bump-version.sh --nixos <ver> (or --opnsense) writes the
# repository as imageLocation and the GitHub Release as imageLocationFallback.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//; $d'; }
[[ "${1:-}" == -h || "${1:-}" == --help ]] && { usage; exit 0; }
TAG="${1:?usage: mirror-image-release.sh <tag> (see --help)}"
[[ "${TAG}" =~ ^(nixos-template|opnsense-firewall)-v[0-9][0-9.]*$ ]] || die "not an image tag: ${TAG}"

AK_URL="${AK_URL:-https://artifacts.tappaas.org}"; AK_URL="${AK_URL%/}"
AK_REPO="${AK_REPO:-tappaas-images}"
REL="${TAPPAAS_IMAGE_RELEASE_BASE:-https://github.com/TAPPaaS/TAPPaaS/releases/download}/${TAG}"
if [[ -z "${AK_TOKEN:-}" && -n "${AK_TOKEN_FILE:-}" ]]; then AK_TOKEN="$(<"${AK_TOKEN_FILE}")"; fi
[[ -n "${AK_TOKEN:-}" ]] || die "AK_TOKEN (or AK_TOKEN_FILE) is not set: a token that may write to ${AK_REPO}"
require_cmd curl
require_cmd awk

sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi; }

W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT

info "Release ${TAG}: ${REL}/"
curl -fsSL "${REL}/SHA256SUMS" -o "${W}/SHA256SUMS" || die "no SHA256SUMS in ${REL}/"
HAVE_SIG=0
curl -fsSL "${REL}/SHA256SUMS.sig" -o "${W}/SHA256SUMS.sig" 2>/dev/null && HAVE_SIG=1
[[ "${HAVE_SIG}" -eq 1 ]] || warn "${TAG} has no SHA256SUMS.sig: copied without one (sign-image-release.sh signs it)"

# <hash>  <file> lines; a leading * marks binary mode.
mapfile -t ENTRIES < <(awk 'NF >= 2 && $1 ~ /^[0-9a-fA-F]{64}$/ {n=$2; sub(/^\*/, "", n); print tolower($1) " " n}' "${W}/SHA256SUMS")
[[ ${#ENTRIES[@]} -gt 0 ]] || die "SHA256SUMS of ${TAG} lists no file"

upload() {  # upload <local file> <name>
    local code
    # -T streams the file (PUT); --data-binary would read a multi-GB image into memory.
    code="$(curl -s -o "${W}/resp" -w '%{http_code}' -T "$1" -H "Authorization: Bearer ${AK_TOKEN}" \
            "${AK_URL}/api/v1/repositories/${AK_REPO}/artifacts/${TAG}/$2")"
    [[ "${code}" == 2* ]] || die "upload of $2 answered HTTP ${code}: $(head -c 300 "${W}/resp")"
}

for e in "${ENTRIES[@]}"; do
    want="${e%% *}"; f="${e#* }"
    [[ "${f}" != */* ]] || die "SHA256SUMS names a path, not a file: ${f}"
    step "${f}"
    info "Downloading ${REL}/${f}"
    curl -fsSL "${REL}/${f}" -o "${W}/${f}" || die "could not download ${REL}/${f}"
    [[ "$(sha "${W}/${f}")" == "${want}" ]] || die "${f} does not match SHA256SUMS (expected ${want}): not uploaded"
    info "SHA-256 verified; uploading to ${AK_REPO}/${TAG}/${f}"
    upload "${W}/${f}" "${f}"
    rm -f "${W}/${f}"
done
upload "${W}/SHA256SUMS" SHA256SUMS
[[ "${HAVE_SIG}" -eq 1 ]] && upload "${W}/SHA256SUMS.sig" SHA256SUMS.sig

# Read back through the public download path, anonymously, as an install does.
step "Reading back ${AK_URL}/general/${AK_REPO}/${TAG}/"
for e in "${ENTRIES[@]}"; do
    want="${e%% *}"; f="${e#* }"
    curl -fsSL "${AK_URL}/general/${AK_REPO}/${TAG}/${f}" -o "${W}/back" \
        || die "${f} cannot be downloaded anonymously from ${AK_URL}/general/${AK_REPO}/${TAG}/ (is the repository public?)"
    [[ "$(sha "${W}/back")" == "${want}" ]] || die "${f} read back with another hash"
    info "${GN}✓${CL} ${f}"
    rm -f "${W}/back"
done
cmp -s <(curl -fsSL "${AK_URL}/general/${AK_REPO}/${TAG}/SHA256SUMS") "${W}/SHA256SUMS" \
    || die "SHA256SUMS read back differs"
info "${GN}✓${CL} SHA256SUMS"
info "Done. Next: release/bump-version.sh --${TAG%%-*} ${TAG##*-v}"
