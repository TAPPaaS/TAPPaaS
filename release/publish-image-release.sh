#!/usr/bin/env bash
#
# release/publish-image-release.sh — publish a built VM image release to its two
# places: the site's artifact repository (where installs download first) and a
# GitHub release (the backup, the fallback location).
#
# <dir> is what a build script wrote: the image(s), SHA256SUMS and, optionally,
# release-notes.md. Every file SHA256SUMS lists is checked first; then each, and
# SHA256SUMS, goes to <AK_REPO>/<tag>/ and to the GitHub release <tag>; then
# both are read back (the artifact repository anonymously, as an install does)
# and checked again. The release counts as published only when both match.
# A release manager signs SHA256SUMS afterwards (sign-image-release.sh).
#
# Usage: publish-image-release.sh <tag> <dir> [--draft]
#        publish-image-release.sh --remove <tag>
#
#   --draft    a GitHub draft release (no tag, not public): the end-to-end test
#   --remove   take a TEST release away again: its files in the artifact
#              repository and its GitHub draft. Refused unless AK_REPO ends in
#              -test, and for a published GitHub release.
#
# Environment: see release/image-hosts.sh (AK_URL, AK_REPO, AK_TOKEN[_FILE],
# GITHUB_REPO, GITHUB_TOKEN[_FILE]). Uploads go through the artifact
# repository's API, which answers inside the site only.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"
# shellcheck source=image-hosts.sh
. "${SCRIPT_DIR}/image-hosts.sh"

usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//; $d'; }
REMOVE=0; DRAFT=false; TAG=""; DIR=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --remove)  REMOVE=1; shift ;;
        --draft)   DRAFT=true; shift ;;
        -*)        die "unknown option: $1 (see --help)" ;;
        *)         if [[ -z "${TAG}" ]]; then TAG="$1"; elif [[ -z "${DIR}" ]]; then DIR="$1"; else die "too many arguments"; fi; shift ;;
    esac
done
[[ "${TAG}" =~ ^(nixos-template|opnsense-firewall)-v[0-9][0-9A-Za-z.+-]*$ ]] || die "not an image tag: ${TAG:-none}"
require_cmd curl
require_cmd jq
H_WORK="$(mktemp -d)"; trap 'rm -rf "${H_WORK}"' EXIT

title() { case "${TAG}" in nixos-template-v*) echo "NixOS template ${TAG#nixos-template-v}" ;; *) echo "OPNsense firewall ${TAG#opnsense-firewall-v}" ;; esac; }

# ── --remove: a test release goes away ──
if [[ "${REMOVE}" -eq 1 ]]; then
    [[ "${AK_REPO}" == *-test ]] || die "--remove is for test releases: AK_REPO is ${AK_REPO}, not a *-test repository"
    code="$(gh_call GET "${GITHUB_API}/repos/${GITHUB_REPO}/releases?per_page=100")"
    [[ "${code}" == 200 ]] || die "GitHub answered HTTP ${code} listing the releases of ${GITHUB_REPO}"
    rid="$(jq -r --arg t "${TAG}" '[.[] | select(.tag_name == $t)][0].id // empty' "${H_WORK}/gh.json")"
    names=(SHA256SUMS SHA256SUMS.sig)
    if [[ -n "${rid}" ]]; then
        mapfile -t -O 2 names < <(jq -r --arg t "${TAG}" '[.[] | select(.tag_name == $t)][0].assets[].name' "${H_WORK}/gh.json")
        gh_delete_draft "${rid}" || exit 1
        info "GitHub draft ${TAG} removed"
    fi
    for n in $(printf '%s\n' "${names[@]}" | sort -u); do ak_delete "${TAG}" "${n}" || exit 1; done
    info "${AK_REPO}/${TAG}/ removed"
    exit 0
fi

# ── publish ──
[[ -n "${DIR}" && -f "${DIR}/SHA256SUMS" ]] || die "no SHA256SUMS in ${DIR:-?}"
mapfile -t ENTRIES < <(sums_entries "${DIR}/SHA256SUMS")
[[ ${#ENTRIES[@]} -gt 0 ]] || die "SHA256SUMS lists no file"
for e in "${ENTRIES[@]}"; do
    f="${e#* }"
    [[ "${f}" != */* ]] || die "SHA256SUMS names a path, not a file: ${f}"
    [[ -f "${DIR}/${f}" ]] || die "${f} is listed in SHA256SUMS but not in ${DIR}"
    [[ "$(h_sha "${DIR}/${f}")" == "${e%% *}" ]] || die "${f} does not match SHA256SUMS: not published"
done
NOTES="${DIR}/release-notes.md"; [[ -f "${NOTES}" ]] || { NOTES="${H_WORK}/notes"; title > "${NOTES}"; }
files=(); for e in "${ENTRIES[@]}"; do files+=("${e#* }"); done
files+=(SHA256SUMS)
[[ -f "${DIR}/SHA256SUMS.sig" ]] && files+=(SHA256SUMS.sig)

step "${TAG} → ${AK_URL}/general/${AK_REPO}/${TAG}/"
for f in "${files[@]}"; do ak_put "${DIR}/${f}" "${TAG}" "${f}" || exit 1; info "uploaded ${f}"; done

step "${TAG} → GitHub ${GITHUB_REPO}$([[ "${DRAFT}" == true ]] && echo " (draft)")"
rid="$(gh_release "${TAG}" "$(title)" "${NOTES}" "${DRAFT}")" || exit 1
for f in "${files[@]}"; do gh_upload "${rid}" "${DIR}/${f}" "${f}" || exit 1; info "uploaded ${f}"; done

step "Reading both back"
for f in "${files[@]}"; do
    ak_get "${TAG}" "${f}" "${H_WORK}/ak" || exit 1
    gh_get "${rid}" "${TAG}" "${f}" "${H_WORK}/gh" || exit 1
    want="$(h_sha "${DIR}/${f}")"
    [[ "$(h_sha "${H_WORK}/ak")" == "${want}" ]] || die "${f} read back from ${AK_URL} with another hash"
    [[ "$(h_sha "${H_WORK}/gh")" == "${want}" ]] || die "${f} read back from GitHub with another hash"
    info "${GN}✓${CL} ${f}  ${want}"
    rm -f "${H_WORK}/ak" "${H_WORK}/gh"
done
info "Published ${TAG}:"
info "  ${AK_URL}/general/${AK_REPO}/${TAG}/"
if [[ "${DRAFT}" == true ]]; then
    info "  GitHub draft release ${rid} in ${GITHUB_REPO}"
else
    info "  ${GITHUB_DOWNLOAD}/${GITHUB_REPO}/releases/download/${TAG}/"
    info "Next: release/sign-image-release.sh ${TAG}, then release/bump-version.sh --${TAG%%-*} ${TAG##*-v}"
fi
