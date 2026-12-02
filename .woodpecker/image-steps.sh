#!/usr/bin/env bash
# The image pipelines' steps (image-nixos.yml, image-opnsense.yml,
# image-builder-check.yml), run on the image builder (woodpecker-builder).
#
#   image-steps.sh check              KVM for qemu and for nix builds
#   image-steps.sh build   <image>    build into $CI_WORKSPACE/image-out
#   image-steps.sh publish <image>    to the artifact repository and GitHub
#   image-steps.sh remove  <image>    take a test run's release away again
#
# <image> is nixos or opnsense. A tag push (nixos-template-v1.5) builds and
# publishes that release, to the artifact repository and GitHub. A manual run is
# always a test: it needs IMAGE_VERSION (e.g. 0.0-e2e1), publishes only to the
# repository tappaas-images-test (with a token that may write nothing else, and
# no GitHub token), and its remove step takes it away again.
set -euo pipefail

die() { printf '[Error] %s\n' "$*" >&2; exit 1; }
say() { printf '[Info] %s\n' "$*"; }
step="${1:?which step?}"; image="${2:-}"
cd "${CI_WORKSPACE:-$(git rev-parse --show-toplevel)}"

if [[ "${step}" == check ]]; then
    [[ -r /dev/kvm && -w /dev/kvm ]] || die "no usable /dev/kvm on $(hostname)"
    echo quit | qemu-system-x86_64 -accel kvm -machine none -display none -monitor stdio -nodefaults >/dev/null \
        || die "qemu cannot use KVM"
    say "qemu runs with KVM"
    out="$(nix-build --no-out-link -E "derivation { name = \"tappaas-kvm-check-${CI_PIPELINE_NUMBER:-0}-$(date +%s)\"; system = \"x86_64-linux\"; builder = \"/bin/sh\"; args = [ \"-c\" \"test -c /dev/kvm && echo ok > \$out\" ]; requiredSystemFeatures = [ \"kvm\" ]; }")" \
        || die "a nix build that requires kvm failed"
    say "a nix build that requires kvm ran: ${out}"
    exit 0
fi

case "${image}" in
    nixos)    prefix=nixos-template;    script=src/foundation/templates/build-image.sh ;;
    opnsense) prefix=opnsense-firewall; script=src/foundation/network/build-image.sh ;;
    *)        die "image is nixos or opnsense, not '${image}'" ;;
esac
if [[ "${CI_PIPELINE_EVENT:-}" == tag ]]; then
    tag="${CI_COMMIT_TAG:?}"; test=0
    [[ "${tag}" == "${prefix}-v"* ]] || die "tag ${tag} is not a ${prefix} release"
else
    [[ -n "${IMAGE_VERSION:-}" ]] || die "a manual run names IMAGE_VERSION (it is always a test run)"
    tag="${prefix}-v${IMAGE_VERSION}"; test=1
fi
version="${tag#"${prefix}"-v}"
out="${CI_WORKSPACE:-$PWD}/image-out"

case "${step}" in
    build)
        rm -rf "${out}"
        say "Building ${tag}$([[ ${test} -eq 1 ]] && echo ' (test run)')"
        bash "${script}" "${version}" "${out}"
        ;;
    publish)
        if [[ ${test} -eq 1 ]]; then
            AK_REPO=tappaas-images-test bash release/publish-image-release.sh "${tag}" "${out}" --ak-only
        else
            bash release/publish-image-release.sh "${tag}" "${out}"
        fi
        ;;
    remove)
        [[ ${test} -eq 1 ]] || { say "a release, not a test run: nothing to remove"; exit 0; }
        AK_REPO=tappaas-images-test bash release/publish-image-release.sh --remove "${tag}" --ak-only
        ;;
    *) die "unknown step: ${step}" ;;
esac
