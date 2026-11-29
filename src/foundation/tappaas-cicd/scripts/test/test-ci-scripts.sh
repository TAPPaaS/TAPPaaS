#!/usr/bin/env bash
#
# test-ci-scripts.sh — the CI scripts in ci/:
#
#   run-offline.sh   runs each suite with stdin closed, under a timeout, in a
#                    TMPDIR of its own; reports PASS / FAIL / SKIP (exit 77 and
#                    its reason) and leaks; keeps the serial suites apart; picks
#                    tiers from slow.txt and drops exclude.txt; exits 1 on a
#                    failure (and on a leak with --strict-leaks).
#   commit-msg-check.py  errors for a Claude attribution and a misplaced Patch
#                    trailer; warnings only for the session form.
#   commit-status.sh green / failed / pending / missing from Forgejo's combined
#                    status, against a stub forge.
#
# Tabletop: a fake checkout with throwaway suites, a stub HTTP forge.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../../../../.." && pwd)"
[[ -f "${ROOT}/ci/run-offline.sh" ]] || { echo "ci/run-offline.sh not found — cannot run here."; exit 77; }
for c in git python3 jq curl timeout; do command -v "${c}" >/dev/null 2>&1 || { echo "${c} not found — cannot run here."; exit 77; }; done

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
ck()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }
has() { if grep -qF -- "$2" <<<"$3"; then ok "$1"; else bad "$1 (no '$2' in: ${3:0:300})"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/ci-scripts.XXXXXX")"
SPID=""
trap '[[ -n "${SPID}" ]] && kill "${SPID}" 2>/dev/null; rm -rf "${T}"' EXIT

echo "── run-offline.sh, on a fake checkout ──"
F="${T}/repo"; S="${F}/src/foundation/tappaas-cicd/scripts/test"
mkdir -p "${F}/ci" "${S}" "${F}/src/foundation/tappaas-cicd/lib"
cp "${ROOT}/ci/run-offline.sh" "${ROOT}/ci/dev-bin.sh" "${F}/ci/"
: > "${F}/src/foundation/tappaas-cicd/lib/common-install-routines.sh"
mk() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "${S}/$1"; chmod +x "${S}/$1"; }
mk test-pass.sh   'echo fine; [[ -n "${TAPPAAS_BIN}" && -f "${TAPPAAS_BIN}/common-install-routines.sh" ]] || exit 1; [[ "${TZ}" == UTC ]]'
mk test-fail.sh   'echo "  FAIL: something broke"; exit 1'
mk test-skip.sh   'echo "jq missing — cannot run here."; exit 77'
mk test-leak.sh   'touch "${TMPDIR}/left-behind"; echo leaked'
mk test-stdin.sh  'read -r x; [[ -z "${x:-}" ]]'
mk test-hang.sh   'sleep 30'
mk test-slow.sh   'echo slow'
mk test-port.sh   'echo serial'
mk test-gone.sh   'exit 1'
P="src/foundation/tappaas-cicd/scripts/test"
printf '%s/test-slow.sh\n' "${P}" > "${F}/ci/slow.txt"
printf '%s/test-port.sh\n' "${P}" > "${F}/ci/serial.txt"
printf '%s/test-gone.sh  # deploys a VM\n' "${P}" > "${F}/ci/exclude.txt"

run() { ( cd "${T}" && CI_SUITE_TIMEOUT=3 bash "${F}/ci/run-offline.sh" --out "${T}/out" -j 4 "$@" ) 2>&1; }
out="$(run --list)"
ck "fast tier: everything but slow and excluded" "7" "$(grep -c '^fast ' <<<"${out}")"
has "the serial suite is marked" "fast ${P}/test-port.sh serial" "${out}"
if grep -q "test-gone" <<<"${out}"; then bad "an excluded suite is listed"; else ok "an excluded suite is not listed"; fi
ck "slow tier: the slow one" "slow ${P}/test-slow.sh" "$(run --tier slow --list)"
ck "all: both" "8" "$(run --tier all --list | wc -l | tr -d ' ')"

out="$(run)"; rc=$?
ck "a failure fails the run" "1" "${rc}"
has "PASS line" "PASS" "$(grep 'test-pass.sh' <<<"${out}")"
has "a failing suite is FAIL with its exit" "exit 1" "$(grep '^FAIL.*test-fail.sh' <<<"${out}")"
has "77 is a SKIP, with the reason" "jq missing — cannot run here." "$(grep '^SKIP.*test-skip.sh' <<<"${out}")"
has "stdin is closed: a reader gets EOF, not a hang" "PASS" "$(grep 'test-stdin.sh' <<<"${out}")"
has "a hang is cut by the timeout" "timed out after 3 s" "$(grep 'test-hang.sh' <<<"${out}")"
has "a leak is named" "left-behind" "$(grep -A20 'left files in their TMPDIR' <<<"${out}")"
has "the failing suite's tail is shown" "FAIL: something broke" "${out}"
has "the summary counts" "4 passed, 2 failed, 1 skipped, 1 leaked" "$(tail -1 <<<"${out}")"
[[ -s "${T}/out/summary.txt" && -s "${T}/out/logs/${P//\//_}_test-fail.sh.log" ]] && ok "summary and per-suite logs written" || bad "summary or logs missing: $(ls "${T}/out" "${T}/out/logs" 2>&1)"
last="$(grep -n 'test-port.sh' <<<"${out}" | head -1 | cut -d: -f1)"
others="$(grep -n -E '^(PASS|FAIL|SKIP)' <<<"${out}" | grep -v test-port | tail -1 | cut -d: -f1)"
[[ -n "${last}" && -n "${others}" && "${last}" -gt "${others}" ]] && ok "the serial suite runs after the parallel batch" || bad "serial order: port at ${last:-?}, last other at ${others:-?}"
rm "${S}/test-fail.sh" "${S}/test-hang.sh"
out="$(run)"; rc=$?
ck "no failure: exit 0 (a leak is reported, not failed)" "0" "${rc}"
out="$(run --strict-leaks)"; rc=$?
ck "--strict-leaks: a leak fails" "1" "${rc}"
out="$(run --only 'test-pa')"; ck "--only narrows" "1" "$(grep -c -E '^(PASS|FAIL|SKIP)' <<<"${out}")"

echo "── commit-msg-check.py ──"
cm() { printf '%s\n' "$1" > "${T}/msg"; python3 "${ROOT}/ci/commit-msg-check.py" --file "${T}/msg"; }
out="$(cm $'fix(x): a thing\n\nCo-Authored-By: Claude Opus <noreply@anthropic.com>')"; rc=$?
ck "a Claude attribution is an error" "1" "${rc}"
out="$(cm $'feat(x): a thing\n\nPatch: security')"; rc=$?
ck "a Patch trailer on a feat is an error" "1" "${rc}"
out="$(cm $'fix(x): a thing\n\nPatch: urgent')"; rc=$?
ck "a Patch value not in the list is an error" "1" "${rc}"
out="$(cm $'Update stuff and more stuff in a subject much longer than seventy-two characters\nbody right after\n1\n2\n3\n4')"; rc=$?
ck "the session form is advice: exit 0" "0" "${rc}"
ck "… with four warnings" "4" "$(grep -c '^warn' <<<"${out}")"
out="$(cm $'fix(x): a thing\n\nPatch: security\nclose #12')"; rc=$?
ck "a well-formed fix passes clean" "0 0" "${rc} $(grep -c -E '^(warn|ERROR)' <<<"${out}")"
out="$(cm $'Merge branch \'x\' into main')"; rc=$?
ck "a merge commit is left alone" "0 0" "${rc} $(grep -c '^warn' <<<"${out}")"
G="${T}/git"; git init -q "${G}" && git -C "${G}" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "feat(a): base"
base="$(git -C "${G}" rev-parse HEAD)"
git -C "${G}" -c user.email=t@t -c user.name=t commit -q --allow-empty -m $'fix(a): b\n\nGenerated with [Claude Code](https://x)'
git -C "${G}" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "docs(a): c"
out="$(cd "${G}" && python3 "${ROOT}/ci/commit-msg-check.py" "${base}" HEAD)"; rc=$?
ck "a range: the bad commit fails it" "1" "${rc}"
has "… two checked" "2 checked, 1 error(s)" "${out}"

echo "── commit-status.sh, against a stub forge ──"
cat > "${T}/forge.py" <<'PY'
import http.server, json, sys
states = json.load(open(sys.argv[1]))
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        ref = self.path.split("/commits/")[1].split("/")[0]
        if ref not in states:
            self.send_response(404); self.end_headers(); return
        b = json.dumps({"sha": "abcdef1234567890", "statuses": [
            {"context": c, "status": s, "target_url": "http://ci/1"} for c, s in states[ref].items()]}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
http.server.HTTPServer(("127.0.0.1", int(sys.argv[2])), H).serve_forever()
PY
cat > "${T}/states.json" <<'EOF'
{"green": {"ci/woodpecker/push/test-fast": "success", "ci/woodpecker/push/test-slow": "success"},
 "red": {"ci/woodpecker/push/test-fast": "failure"},
 "busy": {"ci/woodpecker/push/test-fast": "pending"},
 "other": {"ci/woodpecker/push/publish": "success"},
 "halfslow": {"ci/woodpecker/push/test-fast": "success", "ci/woodpecker/push/test-slow": "pending"}}
EOF
PORT=$(( 20000 + RANDOM % 20000 ))
python3 "${T}/forge.py" "${T}/states.json" "${PORT}" & SPID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${PORT}/x/commits/green/status" && break; sleep 0.1; done
cs() { FORGE_URL="http://127.0.0.1:${PORT}" FORGE_TOKEN="" bash "${ROOT}/ci/commit-status.sh" "$@" 2>&1; }
out="$(cs green)"; ck "green: exit 0" "0" "$?"
has "… listing each context" "ci/woodpecker/push/test-slow" "${out}"
cs red >/dev/null; ck "a failure: exit 1" "1" "$?"
cs busy >/dev/null; ck "pending, no --wait: exit 2" "2" "$?"
cs other >/dev/null; ck "no test-fast status: exit 3" "3" "$?"
cs halfslow >/dev/null; ck "test-fast alone is enough by default" "0" "$?"
cs halfslow --require ci/woodpecker/push/test-fast --require ci/woodpecker/push/test-slow >/dev/null; ck "… --require test-slow too: pending" "2" "$?"
cs nosuch >/dev/null; ck "the forge does not know the ref: exit 4" "4" "$?"

echo ""
echo "ci scripts: ${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
