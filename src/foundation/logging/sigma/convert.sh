#!/usr/bin/env bash
# convert.sh — regenerate ../logging-security-alerts.json from the SigmaHQ
# release sigma-rules.json pins (ADR-050 D3). Run on a machine with Nix (the
# mothership): it downloads the release, checks its sha256, and runs
# convert.py with pySigma and its Loki backend from nixpkgs. Commit the result.
#
# Usage: convert.sh [--check]   (--check: fail when the committed file is stale)
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REL="$(jq -r .release "${HERE}/sigma-rules.json")"
SUM="$(jq -r .sha256 "${HERE}/sigma-rules.json")"
[[ "${REL}" =~ ^r[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "sigma-rules.json: bad release '${REL}'" >&2; exit 2; }
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
curl -fsSL -o "${T}/sigma.tgz" "https://github.com/SigmaHQ/sigma/archive/refs/tags/${REL}.tar.gz"
got="$(sha256sum "${T}/sigma.tgz" | cut -d' ' -f1)"
if [[ "${got}" != "${SUM}" ]]; then
    echo "SigmaHQ ${REL}: sha256 ${got}, sigma-rules.json pins '${SUM}' — check the release, then pin it" >&2
    exit 1
fi
tar -xzf "${T}/sigma.tgz" -C "${T}"
nix-shell -p "python3.withPackages (ps: [ ps.pysigma ps.pysigma-backend-loki ])" \
    --run "python3 '${HERE}/convert.py' '${T}/sigma-${REL}' $*"
