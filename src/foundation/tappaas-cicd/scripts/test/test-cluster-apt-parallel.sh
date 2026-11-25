#!/usr/bin/env bash
# test-cluster-apt-parallel.sh — cluster update Step 1: `apt update` runs on all
# nodes at once, the upgrades stay one node at a time (quorum). Structural.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
U="${HERE}/../../../cluster/update.sh"
pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); echo "  ok: $1"; else fail=$((fail+1)); echo "  FAIL: $1 (want '$2', got '$3')"; fi; }

step1="$(sed -n '/^# Step 1: Run apt update/,/^# Step 2:/p' "${U}" | grep -v '^[[:space:]]*#')"
ck "Step 1 extracts" "yes" "$([[ -n "${step1}" ]] && echo yes || echo no)"
ck "apt update runs in a background job per node" "yes" \
   "$(grep -A3 '( _r=0' <<<"${step1}" | grep -q '"apt update"' && grep -q ') &$' <<<"${step1}" && echo yes || echo no)"
ck "…and is waited for before the upgrades" "yes" \
   "$(awk '/\) &$/{b=1} b && /^wait$/{w=1} w && /dist-upgrade --assume-yes/{print "yes"; exit}' <<<"${step1}")"
ck "the upgrade loop runs apt update no more" "0" \
   "$(awk '/^while read -r node; do$/{n++} n==2' <<<"${step1}" | grep -c '"apt update"')"
ck "dist-upgrade is never backgrounded" "0" \
   "$(grep 'dist-upgrade' <<<"${step1}" | grep -c '&[[:space:]]*$')"
ck "a failed apt update still skips that node" "yes" \
   "$(grep -A2 '_apt_update_ok "\$node"' <<<"${step1}" | grep -q 'continue' && echo yes || echo no)"

echo "── ${pass} passed, ${fail} failed ──"
(( fail == 0 ))
