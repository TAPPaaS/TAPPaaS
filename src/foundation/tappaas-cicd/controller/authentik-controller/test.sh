#!/usr/bin/env bash
# authentik-controller/test.sh — build the package, then run the co-located
# Python unit tests against the freshly-built nix environment (which provides
# httpx). Exit non-zero on any failure.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "== building authentik-controller =="
# The package is a nix build: without nix there is nothing to test here.
command -v nix-build >/dev/null 2>&1 || { echo "nix-build not found — authentik-controller is a nix package; cannot run here."; exit 77; }
# --no-out-link: no result symlink left in the source tree.
out="$(cd "${here}" && nix-build --no-out-link -A default default.nix)"

py="${out}/bin/python"
if [ ! -x "${py}" ]; then
    echo "[Error] python not found in build result: ${py}" >&2
    exit 1
fi

echo "== unit tests (python -m unittest) =="
PYTHONPATH="${here}/src" "${py}" -m unittest discover -s "${here}/src/test" -v
