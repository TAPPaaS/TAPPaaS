#!/usr/bin/env bash
#
# ci/dev-bin.sh — a TAPPAAS_BIN for a checkout that is not a mothership.
#
# Suites that call other TAPPaaS scripts find them through TAPPAAS_BIN, which
# defaults to /home/tappaas/bin (the mothership's links into its checkout). This
# makes the same set of links into THIS checkout, fresh: the scripts and
# libraries of tappaas-cicd, and every manager's and controller's own scripts
# and binaries (not their install/update/test entry points).
#
# Usage: ci/dev-bin.sh <dir>     — fills <dir> (made, or emptied first); prints it

set -euo pipefail

top="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cicd="${top}/src/foundation/tappaas-cicd"
dest="${1:?usage: ci/dev-bin.sh <dir>}"
[[ -f "${cicd}/lib/common-install-routines.sh" ]] || { echo "dev-bin: ${top} is not a TAPPaaS checkout" >&2; exit 1; }

mkdir -p "${dest}"
find "${dest}" -mindepth 1 -maxdepth 1 -type l -delete
link() { ln -sfn "$1" "${dest}/$(basename "$1")"; }
for f in "${cicd}"/scripts/*.sh "${cicd}"/lib/*.sh; do
    [[ -f "${f}" ]] && link "${f}"
done
for d in "${cicd}"/manager/*/ "${cicd}"/controller/*/; do
    for f in "${d}"*; do
        [[ -f "${f}" ]] || continue
        b="$(basename "${f}")"
        case "${b}" in install.sh|update.sh|test.sh|validate.sh) continue ;; esac
        case "${b}" in *.sh) ;; *.*) continue ;; *) [[ -x "${f}" ]] || continue ;; esac
        link "${f}"
    done
done
printf '%s\n' "$(cd "${dest}" && pwd -P)"
