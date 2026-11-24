#!/usr/bin/env bash
# test-roadmap-generate.sh — release/roadmap-seed.py and roadmap-generate.py round trip (ADR-053 D11).
#
# Runs release/test-roadmap-roundtrip.py: a fake Vikunja in-process, seeded from ROADMAP.md, the
# file generated back and compared, the relay's rewrite, rows without a task, and --cut checked
# against roadmap-cut.py on the same file. Stdlib Python only, no network.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../../../../.." && pwd)"
command -v python3 >/dev/null 2>&1 || { echo "python3 not found — cannot run here."; exit 77; }
# Once the roadmap lives in Vikunja (ADR-053 D11) ROADMAP.md is a pointer with no waves; the round
# trip then runs on the file frozen at the cut-over, release/ROADMAP.frozen.md.
SRC="${ROOT}/ROADMAP.md"
if ! grep -q '^## Wave ' "${SRC}" 2>/dev/null; then
    SRC="${ROOT}/release/ROADMAP.frozen.md"
    [[ -f "${SRC}" ]] || { echo "FAIL ROADMAP.md is a pointer and release/ROADMAP.frozen.md is not committed"; exit 1; }
fi
exec python3 -I "${ROOT}/release/test-roadmap-roundtrip.py" --file "${SRC}"
