#!/usr/bin/env bash
# test-train-preview-base-pin.sh — the preview names the release side by the
# release's own nixpkgs pin (its templates/flake.lock, the one it evaluates),
# not by this tree's pin. After a pin move between boundaries they differ, and
# the release was shown with this tree's pin. Structural: pin_findings needs nix.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${HERE}/../tappaas-train.sh"
pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"; else fail=$((fail+1)); echo "  FAIL: $1 (want '$2', got '$3')"; fi; }
body="$(awk '/^pin_findings\(\) \{$/{f=1} f{print} f&&/^}$/{exit}' "${SRC}")"
ck "pin_findings extracts" yes "$([[ -n "${body}" ]] && echo yes || echo no)"
ck "the release's pin is read from the release's own lock" yes \
   "$(grep -F 'base_rev="$(jq -r' <<<"${body}" | grep -cF '"${work}/release/src/foundation/templates/flake.lock"' >/dev/null && echo yes || echo no)"
ck "--from names the release by that pin" yes \
   "$(grep -cF -- '--from "${base_rev:-${from}}"' <<<"${body}" >/dev/null && echo yes || echo no)"
ck "…and no longer by this tree's pin alone" 0 "$(grep -cF -- '--from "${from}"' <<<"${body}")"
echo "── ${pass} passed, ${fail} failed ──"
(( fail == 0 ))
