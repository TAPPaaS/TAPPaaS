#!/usr/bin/env bash
#
# test-train-status.sh — the release train's read-only half (ADR-028 D9).
#
# `status` and `init` answer one question — is the train promotable? — and the
# answer rests on a single assertion:
#
#     stable ⊆ staging ⊆ main
#
# Each channel ref an ancestor of the one above it. That is what proves every
# promotion is a fast-forward and that nothing was pushed sideways into a
# channel, so it is what these tests are mostly about.
#
# Driven against throwaway git repositories, so the shapes that must be refused
# (a channel that has diverged, a missing ref) can actually be built. Nothing
# here touches a site.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TRAIN="${HERE}/../tappaas-train.sh"
[[ -x "${TRAIN}" ]] || { echo "tappaas-train.sh not found beside this suite — cannot run here."; exit 77; }
command -v jq >/dev/null 2>&1 || { echo "jq not found — cannot run here."; exit 77; }

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/train.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT INT TERM

# A repository shaped like the real one: an "origin" with three channel refs,
# and a clone whose remote-tracking refs point at them.
make_train() {   # $1 = staging offset from main, $2 = stable offset from staging
    local ahead_staging="$1" ahead_stable="$2"
    rm -rf "${TMP}/origin" "${TMP}/site" "${TMP}/cfg"; mkdir -p "${TMP}/origin" "${TMP}/cfg"
    git -C "${TMP}/origin" init -q --bare
    rm -rf "${TMP}/w"; git clone -q "${TMP}/origin" "${TMP}/w"
    git -C "${TMP}/w" config user.email t@t; git -C "${TMP}/w" config user.name t
    # `git init` names the first branch from init.defaultBranch, which is
    # `master` on plenty of machines — then every `push origin main` below
    # silently matches nothing and the refs never exist.
    git -C "${TMP}/w" checkout -q -B main
    mkdir -p "${TMP}/w/src/foundation/templates"
    # A lock, because status reports the estate pin from it.
    cat > "${TMP}/w/src/foundation/templates/flake.lock" <<'EOF'
{"nodes":{"nixpkgs":{"locked":{"rev":"b77b3de8775677f84492abe84635f87b0e153f0f","lastModified":1747932386}}}}
EOF
    local i
    for i in $(seq 1 8); do
        echo "$i" > "${TMP}/w/f"; git -C "${TMP}/w" add -A
        git -C "${TMP}/w" commit -qm "c$i"
    done
    git -C "${TMP}/w" branch -f staging "HEAD~${ahead_staging}"
    git -C "${TMP}/w" branch -f stable "HEAD~$(( ahead_staging + ahead_stable ))"
    git -C "${TMP}/w" push -q origin main staging stable
    git -C "${TMP}/w" fetch -q origin
    printf '%s\n' '{"name":"testsite","channel":"unstable","repositories":[{"name":"TAPPaaS","branch":"main","path":"'"${TMP}/w"'"}]}' \
        > "${TMP}/cfg/site.json"
}

# The module blueprint (ADR-027, #674) is checked by module-manager, which a
# fixture site does not have: a stub answers with the report in FAKE_BLUEPRINT
# (default: every module whole), so each test says what the check found.
mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/module-manager" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_MM_LOG:-/dev/null}"
clean='{"modules":["a"],"findings":[],"errors":0,"warnings":0}'
printf '%s\n' "${FAKE_BLUEPRINT:-${clean}}"
STUB
chmod +x "${TMP}/bin/module-manager"

# The secret scan (#378) is gitleaks; the stub writes the JSON report it would
# write — FAKE_LEAKS (default: none found) — and logs how it was called.
cat > "${TMP}/bin/gitleaks" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_GL_LOG:-/dev/null}"
rp=""; while [[ $# -gt 0 ]]; do [[ "$1" == --report-path ]] && rp="$2"; shift; done
leaks="${FAKE_LEAKS:-[]}"; [[ "$*" == *" dir "* || -z "${FAKE_LEAKS_DIR:-}" ]] || leaks="${FAKE_LEAKS_DIR}"
printf '%s\n' "${leaks}" > "${rp}"
[[ "${leaks}" == "[]" ]]
STUB
chmod +x "${TMP}/bin/gitleaks"

run() {  # sets OUT/RC
    OUT="$(TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" TAPPAAS_BIN_DIR="${TMP}/bin" \
           TAPPAAS_TRAIN_NOW="${FAKE_NOW:-}" "${TRAIN}" "$@" --no-fetch 2>&1)"
    RC=$?
}

echo "── a sound train reports its shape ──"
make_train 3 2
run status
[[ "${RC}" -eq 0 ]] && ok "status exits 0" || bad "status exited ${RC}"
[[ "${OUT}" == *"stable ⊆ staging ⊆ main"* ]] && ok "the ancestry invariant is asserted by name" \
    || bad "no ancestry assertion in status"
[[ "${OUT}" == *"3 behind main"* ]] && ok "staging's distance from main is reported" \
    || bad "staging distance missing: ${OUT}"
[[ "${OUT}" == *"2 behind staging"* ]] && ok "production's distance from staging is reported" \
    || bad "stable distance missing"
[[ "${OUT}" == *"b77b3de87756"* ]] && ok "the estate pin is named" || bad "pin not reported"

echo "── status never changes anything ──"
# The whole point of a read-only half: it must be safe to run when the train is
# broken, which is exactly when someone will run it.
_before="$(git -C "${TMP}/w" rev-parse origin/stable)"
run status
[[ "$(git -C "${TMP}/w" rev-parse origin/stable)" == "${_before}" ]] \
    && ok "status moves no ref" || bad "status moved a ref"
[[ ! -f "${TMP}/cfg/release-train.json" ]] \
    && ok "status writes no state" || bad "status wrote the state file"

echo "── a diverged channel is refused, not reported as fine ──"
make_train 3 2
# stable gets a commit of its own: the shape that means someone pushed straight
# to a channel, and the one that makes a promotion not a fast-forward.
git -C "${TMP}/w" checkout -q stable
echo sideways > "${TMP}/w/oops"; git -C "${TMP}/w" add -A; git -C "${TMP}/w" commit -qm "pushed to stable directly"
git -C "${TMP}/w" push -q -f origin stable; git -C "${TMP}/w" fetch -q origin; git -C "${TMP}/w" checkout -q main
run status
[[ "${OUT}" == *"not an ancestor"* ]] && ok "status names the divergence" || bad "divergence not detected: ${OUT}"
run init
[[ "${RC}" -ne 0 ]] && ok "init refuses a diverged train" || bad "init accepted a diverged train"
[[ "${OUT}" == *"fast-forward only"* ]] && ok "…and says why" || bad "no reason given"

echo "── init verifies the refs, it does not create them ──"
# A command that creates a channel on demand is how a typo becomes a release.
make_train 3 2
git -C "${TMP}/w" push -q origin --delete stable; git -C "${TMP}/w" fetch -q --prune origin
run init
[[ "${RC}" -ne 0 ]] && ok "init refuses when a channel ref is missing" || bad "init accepted a missing ref"
[[ "${OUT}" == *"does not exist"* ]] && ok "…and names the missing one" || bad "missing ref not named"
git -C "${TMP}/w" rev-parse --verify --quiet origin/stable >/dev/null \
    && bad "init created the missing ref" || ok "init created nothing"

echo "── the soak clock ──"
make_train 3 2
FAKE_NOW=1790000000 run init
[[ "${RC}" -eq 0 ]] && ok "init starts the clock on a sound train" || bad "init failed: ${OUT}"
[[ "$(jq -r '.soakStarted' "${TMP}/cfg/release-train.json")" == "2026-09-21T14:13:20Z" ]] \
    && ok "the start is recorded, as a date a person can read" || bad "soakStarted not written: $(cat "${TMP}/cfg/release-train.json")"
[[ "$(jq -r '.nextBoundary' "${TMP}/cfg/release-train.json")" == "2026-10-05" ]] \
    && ok "…and so is when the boundary falls due" || bad "nextBoundary wrong"
FAKE_NOW=1790000000 run status
[[ "${OUT}" == *"0 of 14 days"* ]] && ok "a fresh soak is not due" || bad "soak progress wrong: ${OUT}"
FAKE_NOW=$(( 1790000000 + 14*86400 )) run status
[[ "${OUT}" == *"boundary is due"* ]] && ok "after the interval the boundary is due" || bad "soak never completes"
# Re-running init must not restart the clock — that would hide a missed soak.
FAKE_NOW=$(( 1790000000 + 14*86400 )) run init
[[ "$(jq -r '.soakStarted' "${TMP}/cfg/release-train.json")" == "2026-09-21T14:13:20Z" ]] \
    && ok "init is idempotent: it does not restart a running clock" || bad "init reset the soak clock"
# A file from before D13 (epoch seconds) is still read.
jq 'del(.soakStarted) | .soakStartedAt = 1790000000' "${TMP}/cfg/release-train.json" > "${TMP}/x" \
    && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
FAKE_NOW=$(( 1790000000 + 14*86400 )) run status
[[ "${OUT}" == *"boundary is due"* ]] && ok "the epoch shape before D13 is still read" || bad "old soakStartedAt ignored: ${OUT}"

echo "── a recorded fault blocks promotion (ADR-028 D9) ──"
jq '.fault = {what: "grafana lost its dashboards"}' "${TMP}/cfg/release-train.json" > "${TMP}/x" \
    && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
FAKE_NOW=$(( 1790000000 + 14*86400 )) run status
[[ "${OUT}" == *"blocks promotion"* && "${OUT}" == *"grafana lost its dashboards"* ]] \
    && ok "an unresolved staging fault blocks, and is quoted" || bad "fault not reported: ${OUT}"
[[ "${OUT}" == *"Not promotable"* ]] && ok "…and the verdict says so" || bad "verdict ignored the fault"

echo "── a release image a module downloads must be published (the 2.2 template) ──"
mkdir -p "${TMP}/w/src/foundation/templates"
printf '{"config":{"cluster:vm":{"imageType":"img","image":"t.qcow2.zst","imageLocation":"https://example.invalid/nixos-template-v9.9/"}}}\n' \
    > "${TMP}/w/src/foundation/templates/tappaas-nixos.json"
git -C "${TMP}/w" add -A && git -C "${TMP}/w" commit -qm "template image" && git -C "${TMP}/w" push -q origin main
OUT="$(PATH="${TMP}/bin:${PATH}" TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" TAPPAAS_TRAIN_NOW=$(( 1790000000 + 14*86400 )) \
    TAPPAAS_TRAIN_FETCH=false "${TRAIN}" status --no-fetch 2>&1)"
[[ "${OUT}" == *"release image not published: tappaas-nixos https://example.invalid/nixos-template-v9.9/t.qcow2.zst"* ]] \
    && ok "an unpublished release image is named, with its URL" || bad "missing image not reported: ${OUT}"
OUT="$(PATH="${TMP}/bin:${PATH}" TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" TAPPAAS_TRAIN_NOW=$(( 1790000000 + 14*86400 )) \
    TAPPAAS_TRAIN_FETCH=true "${TRAIN}" status --no-fetch 2>&1)"
[[ "${OUT}" == *"release images: 1 named, all published"* ]] && ok "…and a published one passes" || bad "published image: ${OUT}"
# Only a 404 says "not published". An unreachable host (github.com answered 504 to
# every page on 2026-11-08) is retried, then asked through the release API, and
# what is still unsettled is a forceable wait, never a refusal.
printf '#!/bin/sh\nexit 3\n' > "${TMP}/fetch-down"
printf '#!/bin/sh\necho %s\n' "'{\"assets\":[{\"name\":\"t.qcow2.zst\",\"state\":\"uploaded\"}]}'" > "${TMP}/api-has"
printf '#!/bin/sh\necho %s\n' "'{\"assets\":[{\"name\":\"other.zst\",\"state\":\"uploaded\"}]}'" > "${TMP}/api-lacks"
printf '#!/bin/sh\nexit 3\n' > "${TMP}/api-down"
chmod +x "${TMP}/fetch-down" "${TMP}/api-has" "${TMP}/api-lacks" "${TMP}/api-down"
img_status() {  # $1 = fetch cmd, $2 = api cmd
    OUT="$(PATH="${TMP}/bin:${PATH}" TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" TAPPAAS_TRAIN_NOW=$(( 1790000000 + 14*86400 )) \
        TAPPAAS_TRAIN_RETRY_SLEEP=0 TAPPAAS_TRAIN_FETCH="$1" TAPPAAS_TRAIN_API="${2:-false}" "${TRAIN}" status --no-fetch 2>&1)"
}
img_status "${TMP}/fetch-down"
[[ "${OUT}" == *"release image not verified, its host did not answer (HTTP no answer): tappaas-nixos https://example.invalid/"* \
   && "${OUT}" != *"release image not published"* ]] \
    && ok "an unreachable image host is 'not verified', not 'not published'" || bad "unreachable host: ${OUT}"
# The same image on a GitHub release: the API settles it either way.
sed -i.bak 's#https://example.invalid/nixos-template-v9.9/#https://github.com/o/r/releases/download/nixos-template-v9.9/#' \
    "${TMP}/w/src/foundation/templates/tappaas-nixos.json" && rm -f "${TMP}/w/src/foundation/templates/tappaas-nixos.json.bak"
git -C "${TMP}/w" commit -qam "github image" && git -C "${TMP}/w" push -q origin main
img_status "${TMP}/fetch-down" "${TMP}/api-has"
[[ "${OUT}" == *"release images: 1 named, all published"* ]] \
    && ok "a GitHub download that does not answer, but whose release holds the asset, is published" || bad "api-has: ${OUT}"
img_status "${TMP}/fetch-down" "${TMP}/api-lacks"
[[ "${OUT}" == *"release image not published: tappaas-nixos https://github.com/o/r/releases/download/nixos-template-v9.9/t.qcow2.zst"* ]] \
    && ok "…a release without the asset is not published" || bad "api-lacks: ${OUT}"
img_status "${TMP}/fetch-down" "false"
[[ "${OUT}" == *"release image not published: tappaas-nixos"* ]] \
    && ok "…a tag with no release is not published" || bad "api-404: ${OUT}"
img_status "${TMP}/fetch-down" "${TMP}/api-down"
[[ "${OUT}" == *"not verified, its host did not answer (HTTP no answer; the release API: HTTP no answer)"* ]] \
    && ok "…and with the API down too, it stays 'not verified'" || bad "api-down: ${OUT}"
OUT="$(TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" TAPPAAS_BIN_DIR="${TMP}/bin" TAPPAAS_TRAIN_NOW=$(( 1790000000 + 20*86400 )) \
    TAPPAAS_TRAIN_RETRY_SLEEP=0 TAPPAAS_TRAIN_FETCH="${TMP}/fetch-down" TAPPAAS_TRAIN_API="${TMP}/api-down" \
    "${TRAIN}" boundary --dry-run --no-fetch 2>&1)"
[[ "${OUT}" == *"⧗ release image not verified"*"retry later, or accept it with --force-boundary"* \
   && "${OUT}" != *"✗ release image"* ]] \
    && ok "a boundary waits on an unverified image (forceable), it does not refuse it" || bad "preflight unverified: ${OUT}"
# A pointer with a fallback: both locations must be published.
printf '{"config":{"cluster:vm":{"imageType":"img","image":"t.qcow2.zst","imageLocation":"https://artifacts.example.invalid/x/nixos-template-v9.9/","imageLocationFallback":"https://example.invalid/fb/nixos-template-v9.9/"}}}\n' \
    > "${TMP}/w/src/foundation/templates/tappaas-nixos.json"
git -C "${TMP}/w" commit -qam "image with a fallback" && git -C "${TMP}/w" push -q origin main
printf '#!/bin/sh\ncase "$1" in *"/fb/"*) exit 1 ;; esac\nexit 0\n' > "${TMP}/fetch-nofb"; chmod +x "${TMP}/fetch-nofb"
img_status "${TMP}/fetch-nofb"
[[ "${OUT}" == *"release image not published: tappaas-nixos https://example.invalid/fb/nixos-template-v9.9/t.qcow2.zst"* ]] \
    && ok "a missing fallback is named, with its URL" || bad "missing fallback: ${OUT}"
img_status true
[[ "${OUT}" == *"release images: 2 named, all published"* ]] && ok "…and with both published, both are counted" || bad "both published: ${OUT}"
git -C "${TMP}/w" rm -q "src/foundation/templates/tappaas-nixos.json" && git -C "${TMP}/w" commit -qm "drop" && git -C "${TMP}/w" push -q origin main
OUT="$(PATH="${TMP}/bin:${PATH}" TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" "${TRAIN}" fault --help 2>&1)"; RC=$?
[[ "${RC}" -ne 0 && "${OUT}" == *"is not a description"* ]] && ok "fault --help records no fault" || bad "fault --help: ${OUT}"

echo "── a boundary refuses what it cannot promote ──"
make_train 3 2
FAKE_NOW=1790000000 run init
# A FIXED clock: without it "now" is the wall clock and the soak's age depends
# on the day the suite runs, which is how a test starts passing by accident.
FAKE_NOW=1790000000 run boundary --dry-run
[[ "${RC}" -ne 0 ]] && ok "a fresh soak refuses a boundary" || bad "boundary ran during the soak"
[[ "${OUT}" == *"soak is 0 of 14 days"* ]] && ok "…and says it is a WAIT, not a fault" \
    || bad "the soak refusal is not distinguished: ${OUT}"
# WAIT is forceable; BROKEN is not. That distinction is the whole point.
FAKE_NOW=1790000000 run boundary --dry-run --force-boundary
[[ "${OUT}" == *"proceeding despite"* ]] && ok "--force-boundary lifts a WAIT, loudly" \
    || bad "--force-boundary did not lift the soak"

# Break the ancestry: BROKEN must survive --force-boundary.
git -C "${TMP}/w" checkout -q stable
echo x > "${TMP}/w/oops"; git -C "${TMP}/w" add -A; git -C "${TMP}/w" commit -qm sideways
git -C "${TMP}/w" push -q -f origin stable; git -C "${TMP}/w" fetch -q origin; git -C "${TMP}/w" checkout -q main
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --force-boundary
[[ "${RC}" -ne 0 && "${OUT}" == *"does not lift these"* ]] \
    && ok "a diverged channel is refused even with --force-boundary" \
    || bad "force lifted a BROKEN check: ${OUT}"

echo "── the module blueprint gates a boundary (ADR-027 D5, #674) ──"
make_train 3 2
FAKE_NOW=1790000000 run init
BAD='{"modules":["coturn"],"findings":[{"module":"coturn","severity":"error","path":"services/turn/README.md","message":"missing"},{"module":"coturn","severity":"warning","path":"test.sh","message":"missing"}],"errors":1,"warnings":1}'
FAKE_BLUEPRINT="${BAD}" FAKE_NOW=$(( 1790000000 + 20*86400 )) run status
[[ "${OUT}" == *"module blueprint NOT met"* && "${OUT}" == *"coturn: services/turn/README.md"* ]] \
    && ok "status names the module and the missing MUST" || bad "status did not report the blueprint: ${OUT}"
[[ "${OUT}" == *"Not promotable"* ]] && ok "…and a missing MUST makes the train not promotable" || bad "blueprint did not block status"
[[ "$(jq -r '.blueprint // "none"' "${TMP}/cfg/release-train.json")" == "none" ]] \
    && ok "status records nothing" || bad "status wrote the blueprint record"
FAKE_BLUEPRINT="${BAD}" FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --force-boundary
[[ "${RC}" -ne 0 && "${OUT}" == *"does not lift these"* && "${OUT}" == *"blueprint NOT met"* ]] \
    && ok "a missing MUST refuses the boundary, even with --force-boundary" || bad "the blueprint did not block: ${OUT}"
[[ "$(jq -r '.blueprint.ok, .blueprint.errors' "${TMP}/cfg/release-train.json" | tr '\n' ' ')" == "false 1 " ]] \
    && ok "the boundary records what it found, pass or fail" || bad "blueprint not recorded: $(jq -c .blueprint "${TMP}/cfg/release-train.json")"
FAKE_MM_LOG="${TMP}/mm.log" FAKE_NOW=$(( 1790000000 + 20*86400 )) run status
grep -q -- "validate --blueprint --repo ${TMP}/w --json" "${TMP}/mm.log" \
    && ok "the check runs on this repository only — TAPPaaS, not Community" || bad "module-manager called as: $(cat "${TMP}/mm.log")"
[[ "${OUT}" == *"module blueprint met"* ]] && ok "a clean report is shown as met" || bad "a clean report not shown as met"
rm -f "${TMP}/bin/module-manager.off"; mv "${TMP}/bin/module-manager" "${TMP}/bin/module-manager.off"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --dry-run --force-boundary
[[ "${RC}" -ne 0 && "${OUT}" == *"could not be checked"* ]] \
    && ok "a blueprint that cannot be checked is not a pass" || bad "a missing module-manager passed: ${OUT}"
mv "${TMP}/bin/module-manager.off" "${TMP}/bin/module-manager"

echo "── no secret in what is released (#378) ──"
make_train 3 2
FAKE_NOW=1790000000 run init
LEAK='[{"RuleID":"github-fine-grained-pat","File":"'"${TMP}/w"'/docs/x.md","StartLine":3,"Commit":"abcdef123456","Secret":"REDACTED"}]'
FAKE_LEAKS="${LEAK}" FAKE_NOW=$(( 1790000000 + 20*86400 )) run status
[[ "${OUT}" == *"SECRETS found"* && "${OUT}" == *"docs/x.md:3 [github-fine-grained-pat]"* ]] \
    && ok "status names the file, line and rule — never the value" || bad "status did not report the finding: ${OUT}"
[[ "${OUT}" == *"Not promotable"* ]] && ok "…and a finding makes the train not promotable" || bad "a finding did not block status"
FAKE_LEAKS="${LEAK}" FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --force-boundary
[[ "${RC}" -ne 0 && "${OUT}" == *"does not lift these"* && "${OUT}" == *"SECRETS found"* ]] \
    && ok "a finding refuses the boundary, even with --force-boundary" || bad "a finding did not block: ${OUT}"
[[ "$(jq -r '.secrets.ok, .secrets.findings, .secrets.range' "${TMP}/cfg/release-train.json" | tr '\n' ' ')" == "false 1 tree only (no release yet) " ]] \
    && ok "the boundary records what the scan found (no release yet: the tree)" || bad "secrets not recorded: $(jq -c .secrets "${TMP}/cfg/release-train.json")"
: > "${TMP}/gl.log"
FAKE_GL_LOG="${TMP}/gl.log" FAKE_NOW=$(( 1790000000 + 20*86400 )) run status
[[ "${OUT}" == *"no secret found"* ]] && ok "a clean scan is shown as such" || bad "a clean scan not shown: ${OUT}"
grep -q -- "dir ${TMP}/w " "${TMP}/gl.log" && grep -q -- "--redact" "${TMP}/gl.log" \
    && ok "the tree is scanned, redacted" || bad "gitleaks called as: $(cat "${TMP}/gl.log")"
rm -f "${TMP}/bin/gitleaks.off"; mv "${TMP}/bin/gitleaks" "${TMP}/bin/gitleaks.off"
TAPPAAS_GITLEAKS=/nonexistent/gitleaks FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --dry-run --force-boundary
[[ "${RC}" -ne 0 && "${OUT}" == *"secret scan could not run"* ]] \
    && ok "a scan that cannot run is not a pass" || bad "a missing gitleaks passed: ${OUT}"
mv "${TMP}/bin/gitleaks.off" "${TMP}/bin/gitleaks"

echo "── container image pins are reported, never a refusal (#750) ──"
make_train 3 2
FAKE_NOW=1790000000 run init
echo '{"pins":[]}' > "${TMP}/w/src/image-pins.json" 2>/dev/null || { mkdir -p "${TMP}/w/src"; echo '{"pins":[]}' > "${TMP}/w/src/image-pins.json"; }
cat > "${TMP}/bin/image-pins" <<'STUB'
#!/usr/bin/env python3
import json
print(json.dumps({"tripwireDays": 45, "stale": 1, "unlisted": [{"image": "acme/x", "file": "src/x.nix"}], "pins": [
  {"module": "identity", "image": "ghcr.io/goauthentik/server", "kind": "tag", "pinned": "2026.8.3", "ageDays": 0,
   "latest": "2026.8.3", "newer": 0, "status": "ok", "file": "f", "maintainer": "@TAPPaaS"},
  {"module": "litellm", "image": "litellm/litellm", "kind": "tag", "pinned": "v1.85.0", "ageDays": 235,
   "latest": "v1.102.1", "newer": 17, "status": "stale", "file": "f", "maintainer": "@ErikDaniel007"}]}))
STUB
chmod +x "${TMP}/bin/image-pins"
TAPPAAS_IMAGE_PINS="${TMP}/bin/image-pins" FAKE_NOW=$(( 1790000000 + 20*86400 )) run status
[[ "${OUT}" == *"image litellm: litellm/litellm:v1.85.0, 235d old — 17 newer, latest v1.102.1 — STALE"* ]] \
    && ok "status names a stale pin, its age, its distance and its maintainer" || bad "stale pin not reported: ${OUT}"
[[ "${OUT}" == *"image identity: ghcr.io/goauthentik/server:2026.8.3, 0d old — current"* ]] \
    && ok "…and a current one as current" || bad "current pin not reported"
[[ "${OUT}" == *"not yet in src/image-pins.json: acme/x"* ]] && ok "…and what is not yet listed" || bad "unlisted not reported"
[[ "${OUT}" != *"Not promotable"* ]] && ok "a stale pin never makes the train unpromotable" || bad "a stale pin blocked: ${OUT}"
TAPPAAS_IMAGE_PINS="${TMP}/bin/image-pins" FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --force-boundary
[[ "$(jq -r '.imagePins.stale, (.imagePins.pins | length)' "${TMP}/cfg/release-train.json" | tr '\n' ' ')" == "1 2 " ]] \
    && ok "the boundary records the pins" || bad "pins not recorded: $(jq -c .imagePins "${TMP}/cfg/release-train.json")"
rm -f "${TMP}/w/src/image-pins.json"

echo "── promotion is fast-forward only, and in order ──"
make_train 3 2
FAKE_NOW=1790000000 run init
# Phases 1-3 already done: the pin moved, the deep test passed, main landed.
# These fixtures exercise the promotions, which is what must not be done by hand.
jq '.boundary.phasesDone = ["branch","prove","main"]' "${TMP}/cfg/release-train.json" > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
_stable_before="$(git -C "${TMP}/w" rev-parse origin/stable)"
_staging_before="$(git -C "${TMP}/w" rev-parse origin/staging)"
_main_before="$(git -C "${TMP}/w" rev-parse origin/main)"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume
[[ "${RC}" -eq 0 ]] && ok "a due, proven boundary runs" || bad "boundary failed: ${OUT}"
[[ "$(git -C "${TMP}/w" rev-parse origin/stable)" == "${_staging_before}" ]] \
    && ok "stable became what staging WAS — the soaked revision, not the new one" \
    || bad "stable did not take staging's old position"
# Staging becomes main as it is after the release record (and ROADMAP.md cut) was
# committed to it: main itself, or main plus that one record commit.
_main_now="$(git -C "${TMP}/w" rev-parse origin/main)"
[[ "$(git -C "${TMP}/w" rev-parse origin/staging)" == "${_main_now}" ]] \
    && { [[ "${_main_now}" == "${_main_before}" ]] || [[ "$(git -C "${TMP}/w" rev-parse "${_main_now}~1")" == "${_main_before}" ]]; } \
    && ok "staging became main (with the release record on top)" || bad "staging did not advance to main"
[[ "$(git -C "${TMP}/w" rev-parse origin/stable)" != "${_stable_before}" ]] \
    && ok "production moved exactly one boundary" || bad "stable did not move"
[[ "$(jq -r '.soakStarted' "${TMP}/cfg/release-train.json")" == "2026-10-11T14:13:20Z" ]] \
    && ok "the soak clock restarts from the promotion" || bad "clock not restarted"

echo "── a boundary with patch lines (ADR-048 D3) ──"
make_train 3 2
syncw() { git -C "${TMP}/w" fetch -q --prune --tags origin '+refs/heads/*:refs/remotes/origin/*'; }
git -C "${TMP}/w" tag -a v1.0 -m "TAPPaaS 1.0" origin/stable; git -C "${TMP}/w" tag -a v1.1 -m "TAPPaaS 1.1" origin/staging
git -C "${TMP}/w" push -q origin --tags; syncw
run line open 1.0; syncw; run line open 1.1; syncw
[[ "$(git -C "${TMP}/w" rev-parse origin/sub/1.1 2>/dev/null)" != "" ]] && ok "lines open for both releases in service" || bad "line open: ${OUT}"
echo fixed > "${TMP}/w/fixfile"; git -C "${TMP}/w" add -A; git -C "${TMP}/w" commit -qm "fix(app): data loss" -m "Patch: data"
git -C "${TMP}/w" push -q origin main; syncw
run patch-day; syncw; run gate pass 1.1; syncw; run sign-day --yes; syncw
[[ "$(git -C "${TMP}/w" rev-parse origin/staging)" == "$(git -C "${TMP}/w" rev-parse origin/sub/1.1)" ]] \
    && ok "patched staging: staging sits on sub/1.1" || bad "staging not on sub/1.1: ${OUT}"
run status
[[ "${RC}" -eq 0 ]] && ok "status accepts a channel on its patch line" || bad "status on a patch line: ${OUT}"
FAKE_NOW=1790000000 run init
jq '.boundary.phasesDone = ["branch","prove","main"]' "${TMP}/cfg/release-train.json" > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
_rel11="$(git -C "${TMP}/w" rev-parse origin/rel/1.1)"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume; syncw
[[ "${RC}" -eq 0 ]] && ok "a boundary with patch lines runs" || bad "boundary with lines failed: ${OUT}"
[[ "$(git -C "${TMP}/w" rev-parse origin/stable)" == "${_rel11}" ]] \
    && ok "public production became rel/1.1, not the patched staging" || bad "stable is not rel/1.1"
git -C "${TMP}/w" merge-base --is-ancestor origin/staging origin/main \
    && ok "staging left its patch line for the new cut" || bad "staging still off main"
git -C "${TMP}/w" rev-parse -q --verify origin/sub/1.2 >/dev/null && ok "the new release got its lines" || bad "no 1.2 lines: ${OUT}"
git -C "${TMP}/w" rev-parse -q --verify origin/sub/1.0 >/dev/null && bad "1.0 lines not retired" || ok "the release that left production was retired"

echo "── the fault rule (ADR-028 D9) ──"
make_train 3 2
FAKE_NOW=1790000000 run init
run fault "grafana lost its dashboards on staging"
[[ "${RC}" -eq 0 && "$(jq -r '.fault.what' "${TMP}/cfg/release-train.json")" == "grafana lost its dashboards on staging" ]] \
    && ok "a staging fault is recorded" || bad "fault not recorded"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --dry-run --force-boundary
[[ "${RC}" -ne 0 ]] && ok "an unresolved fault blocks promotion, even forced" || bad "fault did not block"
# "Resolved" must mean the fix is ON MAIN — a staging-only hotfix returns next boundary.
git -C "${TMP}/w" checkout -q staging
echo fix > "${TMP}/w/fix"; git -C "${TMP}/w" add -A; git -C "${TMP}/w" commit -qm "hotfix on staging only"
_hotfix="$(git -C "${TMP}/w" rev-parse HEAD)"
git -C "${TMP}/w" push -q origin staging; git -C "${TMP}/w" fetch -q origin; git -C "${TMP}/w" checkout -q main
run fault --resolved "${_hotfix}"
[[ "${RC}" -ne 0 && "${OUT}" == *"not on main"* ]] \
    && ok "a fix that lives only on staging is not 'resolved'" || bad "accepted a staging-only fix"
run fault --resolved "$(git -C "${TMP}/w" rev-parse origin/main)"
[[ "${RC}" -eq 0 && "$(jq -r '.fault' "${TMP}/cfg/release-train.json")" == "null" ]] \
    && ok "a fix on main clears the fault" || bad "fault not cleared: ${OUT}"

echo "── --production-branch: rehearse a promotion without touching stable ──"
make_train 3 2
FAKE_NOW=1790000000 run init
jq '.boundary.phasesDone = ["branch","prove","main"]' "${TMP}/cfg/release-train.json" > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
_stable_untouched="$(git -C "${TMP}/w" rev-parse origin/stable)"
_staging_was="$(git -C "${TMP}/w" rev-parse origin/staging)"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume --production-branch rehearsal
[[ "${RC}" -eq 0 ]] && ok "a boundary onto an alternative branch runs" || bad "rehearsal failed: ${OUT}"
[[ "$(git -C "${TMP}/w" rev-parse origin/rehearsal 2>/dev/null)" == "${_staging_was}" ]] \
    && ok "the alternative branch is created at what staging was" || bad "rehearsal branch wrong"
[[ "$(git -C "${TMP}/w" rev-parse origin/stable)" == "${_stable_untouched}" ]] \
    && ok "…and stable was not touched" || bad "stable moved during a rehearsal"

echo "── stable is never created by a promotion ──"
# A production channel that appears because of a typo is the failure this
# whole train exists to prevent, so promotion may create a named rehearsal
# branch but never `stable` itself.
make_train 3 2
git -C "${TMP}/w" push -q origin --delete stable; git -C "${TMP}/w" fetch -q --prune origin
FAKE_NOW=1790000000 run init
[[ "${RC}" -ne 0 ]] && ok "init refuses when stable is missing" || bad "init accepted a missing stable"
git -C "${TMP}/w" rev-parse --verify --quiet origin/stable >/dev/null \
    && bad "stable was recreated" || ok "stable stayed absent"

echo "── --staging-host: phase 6 reaches the other site, or says it cannot ──"
make_train 3 2
FAKE_NOW=1790000000 run init
jq '.boundary.phasesDone = ["branch","prove","main"]' "${TMP}/cfg/release-train.json" > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
# A stub "ssh" that answers as a healthy staging site would.
cat > "${TMP}/fakessh" <<'STUB'
#!/usr/bin/env bash
shift                      # the host
case "$*" in
  *ActiveState*)            echo "inactive" ;;
  *'date +%s'*)             echo "1790000000" ;;
  *'.channel'*)             echo "staging" ;;
  *'.ok'*)                  echo "true" ;;
  *'site-manager update'*)  echo "update ok" ;;
  *)                        : ;;
esac
STUB
chmod +x "${TMP}/fakessh"
TAPPAAS_TRAIN_SSH="${TMP}/fakessh" FAKE_NOW=$(( 1790000000 + 20*86400 )) \
    run boundary --resume --staging-host staging.example
[[ "${OUT}" == *"verifying the staging site"* ]] && ok "phase 6 runs when a host is named" \
    || bad "phase 6 did not run: ${OUT}"
[[ "${OUT}" == *"updated cleanly"* ]] && ok "…and reports the staging site's verdict" \
    || bad "no verdict from the staging site"

echo "── phase 6 trusts only a result this run wrote ──"
# The follow can drop mid-run; the result file then still holds the nightly's.
make_train 3 2
FAKE_NOW=1790000000 run init
jq '.boundary.phasesDone = ["branch","prove","main"]' "${TMP}/cfg/release-train.json" > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
sed 's/\*\x27.ok\x27\*)                  echo "true"/*\x27.ok\x27*)                  echo "stale"/' "${TMP}/fakessh" > "${TMP}/stalessh"
chmod +x "${TMP}/stalessh"
TAPPAAS_TRAIN_SSH="${TMP}/stalessh" FAKE_NOW=$(( 1790000000 + 20*86400 )) \
    run boundary --resume --staging-host staging.example
[[ "${OUT}" == *"holds no result from this run"* && "${OUT}" != *"updated cleanly"* ]] \
    && ok "an old result is not read as this run's verdict" || bad "a stale result was trusted: ${OUT}"

echo "── without a host, phase 6 is skipped LOUDLY ──"
# Silence here would mean a boundary that moved code and learned nothing.
make_train 3 2
FAKE_NOW=1790000000 run init
jq '.boundary.phasesDone = ["branch","prove","main"]' "${TMP}/cfg/release-train.json" > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume
[[ "${OUT}" == *"Phase 6 SKIPPED"* ]] && ok "a boundary without a staging host says so" \
    || bad "phase 6 was skipped silently"

echo "── an unreachable staging host is BROKEN, not a warning ──"
make_train 3 2
FAKE_NOW=1790000000 run init
cat > "${TMP}/deadssh" <<'STUB'
#!/usr/bin/env bash
exit 255
STUB
chmod +x "${TMP}/deadssh"
TAPPAAS_TRAIN_SSH="${TMP}/deadssh" FAKE_NOW=$(( 1790000000 + 20*86400 )) \
    run boundary --dry-run --staging-host staging.example
[[ "${RC}" -ne 0 && "${OUT}" == *"cannot reach the staging site"* ]] \
    && ok "a named but unreachable staging site refuses the boundary" \
    || bad "an unreachable staging site did not refuse: ${OUT}"

echo "── staging-site: recorded once, every real boundary verifies it ──"
make_train 3 2
FAKE_NOW=1790000000 run init
TAPPAAS_TRAIN_SSH="${TMP}/deadssh" run staging-site staging.example
[[ "${RC}" -ne 0 && "$(jq -r '.stagingHost // empty' "${TMP}/cfg/release-train.json")" == "" ]] \
    && ok "an unreachable host is refused and nothing is recorded" || bad "unreachable host: rc=${RC} ${OUT}"
cat > "${TMP}/prodssh" <<'STUB'
#!/usr/bin/env bash
shift
case "$*" in *'.channel'*) echo "production" ;; *) : ;; esac
STUB
chmod +x "${TMP}/prodssh"
TAPPAAS_TRAIN_SSH="${TMP}/prodssh" run staging-site prod.example
[[ "${RC}" -ne 0 && "${OUT}" == *"not 'staging'"* && "$(jq -r '.stagingHost // empty' "${TMP}/cfg/release-train.json")" == "" ]] \
    && ok "a site on another channel is refused" || bad "non-staging site: rc=${RC} ${OUT}"
run staging-site 'bad host;rm'
[[ "${RC}" -ne 0 ]] && ok "a name that is not an ssh host is refused" || bad "bad host name accepted"
TAPPAAS_TRAIN_SSH="${TMP}/fakessh" run staging-site staging.example
[[ "${RC}" -eq 0 && "$(jq -r '.stagingHost' "${TMP}/cfg/release-train.json")" == "staging.example" ]] \
    && ok "a reachable staging site is recorded" || bad "not recorded: rc=${RC} ${OUT}"
[[ "$(jq -r '.soakStarted // empty' "${TMP}/cfg/release-train.json")" != "" ]] \
    && ok "…beside the train state it joins" || bad "recording it lost the train state"
run staging-site
[[ "${OUT}" == *"staging site: staging.example"* ]] && ok "staging-site shows it" || bad "show: ${OUT}"
TAPPAAS_TRAIN_SSH="${TMP}/fakessh" run status
[[ "$(sed 's/\x1b\[[0-9;]*m//g' <<<"${OUT}")" == *"staging site staging.example (recorded)"* ]] && ok "status names it as recorded" \
    || bad "status does not name the staging site: ${OUT}"
TAPPAAS_TRAIN_SSH="${TMP}/fakessh" FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --dry-run
[[ "$(sed 's/\x1b\[[0-9;]*m//g' <<<"${OUT}")" == *"run its update on staging.example"* ]] && ok "the plan says phase 6 runs there" \
    || bad "plan does not name the staging site: ${OUT}"
jq '.boundary.phasesDone = ["branch","prove","main"]' "${TMP}/cfg/release-train.json" > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
TAPPAAS_TRAIN_SSH="${TMP}/fakessh" FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume
[[ "${OUT}" == *"verifying the staging site (staging.example)"* && "${OUT}" == *"updated cleanly"* ]] \
    && ok "a boundary without --staging-host verifies the recorded site" || bad "recorded site not verified: ${OUT}"
[[ "$(jq -r '.stagingHost' "${TMP}/cfg/release-train.json")" == "staging.example" ]] \
    && ok "…and the record survives the boundary" || bad "the boundary dropped the staging site"

echo "── a rehearsal never takes the recorded staging site ──"
# Phase 6 runs a real update there; a promotion onto throwaway refs must not.
make_train 3 2
FAKE_NOW=1790000000 run init
TAPPAAS_TRAIN_SSH="${TMP}/fakessh" run staging-site staging.example
jq '.boundary.phasesDone = ["branch","prove","main"]' "${TMP}/cfg/release-train.json" > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
: > "${TMP}/ssh-calls"
cat > "${TMP}/countssh" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "${TMP}/ssh-calls"
exec "${TMP}/fakessh" "\$@"
STUB
chmod +x "${TMP}/countssh"
TAPPAAS_TRAIN_SSH="${TMP}/countssh" FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${OUT}" == *"Phase 6 SKIPPED"* && ! -s "${TMP}/ssh-calls" ]] \
    && ok "a rehearsal skips phase 6 and never contacts the staging site" \
    || bad "a rehearsal reached the staging site: $(cat "${TMP}/ssh-calls") ${OUT}"

echo "── init keeps the staging site; --clear forgets it ──"
make_train 3 2
TAPPAAS_TRAIN_SSH="${TMP}/fakessh" run staging-site staging.example
FAKE_NOW=1790000000 run init
[[ "$(jq -r '.stagingHost // empty' "${TMP}/cfg/release-train.json")" == "staging.example" ]] \
    && ok "init starts the soak clock and keeps the recorded staging site" || bad "init dropped it: $(cat "${TMP}/cfg/release-train.json")"
run staging-site --clear
[[ "${RC}" -eq 0 && "$(jq -r '.stagingHost // empty' "${TMP}/cfg/release-train.json")" == "" ]] \
    && ok "--clear forgets it" || bad "--clear: ${OUT}"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --dry-run
[[ "${OUT}" == *"SKIPPED: no staging site recorded"* ]] && ok "…and the plan says phase 6 would be skipped" \
    || bad "plan after --clear: ${OUT}"

echo "── canary: the guest that meets a new pin first, on purpose ──"
# Alphabetical order once made coturn the canary by accident — a module another
# guest depends on. The default must skip foundation, providers, SSO apps,
# shared storage and HA guests, and take the smallest disk.
make_train 3 2
FAKE_NOW=1790000000 run init
mod() { printf '%s\n' "$2" > "${TMP}/cfg/$1.json"; }
N='"templates:nixos"'
mod coturn        '{"stack":"collaboration","dependsOn":["cluster:vm",'"$N"'],"config":{"cluster:vm":{"diskSize":"8G"}}}'
mod nextcloud-hpb '{"stack":"collaboration","dependsOn":["coturn:turn",'"$N"'],"config":{"cluster:vm":{"diskSize":"16G"}}}'
mod identity      '{"stack":"foundation","dependsOn":['"$N"'],"config":{"cluster:vm":{"diskSize":"4G"}}}'
mod immich        '{"stack":"home","dependsOn":["identity:identity",'"$N"'],"config":{"cluster:vm":{"diskSize":"4G"}}}'
mod jellyfin      '{"stack":"home","dependsOn":["storage:nfs",'"$N"'],"config":{"cluster:vm":{"diskSize":"4G"}}}'
mod vaultwarden   '{"stack":"security","dependsOn":["cluster:ha",'"$N"'],"config":{"cluster:vm":{"diskSize":"4G"}}}'
mod debian-app    '{"stack":"misc","dependsOn":["templates:debian"],"config":{"cluster:vm":{"diskSize":"2G"}}}'
mod euro-office   '{"stack":"collaboration","dependsOn":['"$N"'],"config":{"cluster:vm":{"diskSize":"32G"}}}'
plain() { sed 's/\x1b\[[0-9;]*m//g' <<<"${OUT}"; }
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --dry-run
[[ "$(plain)" == *"2  prove it here: nextcloud-hpb first (default: an app guest nothing depends on"* ]] \
    && ok "the default skips providers, foundation, SSO, shared storage and HA, then the smallest disk" \
    || bad "default canary: $(plain)"
run status
[[ "$(plain)" == *"canary nextcloud-hpb (default:"* ]] && ok "status names the canary and why" || bad "status: $(plain)"
run canary debian-app
[[ "${RC}" -ne 0 && "$(jq -r '.canaryGuest // empty' "${TMP}/cfg/release-train.json")" == "" ]] \
    && ok "a guest that does not build from the pin is refused" || bad "debian canary: rc=${RC} ${OUT}"
run canary nosuch
[[ "${RC}" -ne 0 && "${OUT}" == *"not installed"* ]] && ok "an uninstalled module is refused" || bad "nosuch: ${OUT}"
run canary euro-office
[[ "${RC}" -eq 0 && "$(jq -r '.canaryGuest' "${TMP}/cfg/release-train.json")" == "euro-office" \
   && "$(jq -r '.soakStarted // empty' "${TMP}/cfg/release-train.json")" != "" ]] \
    && ok "a NixOS guest is recorded beside the train state" || bad "record: rc=${RC} ${OUT}"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --dry-run
[[ "$(plain)" == *"euro-office first (the site's canary)"* ]] && ok "the plan takes the site's canary" || bad "plan: $(plain)"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --dry-run --guest coturn
[[ "$(plain)" == *"coturn first (--guest)"* ]] && ok "--guest overrides it for one run" || bad "--guest: $(plain)"
jq 'del(.soakStarted)' "${TMP}/cfg/release-train.json" > "${TMP}/x" \
    && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
FAKE_NOW=1790000000 run init
[[ "$(jq -r '.canaryGuest // empty' "${TMP}/cfg/release-train.json")" == "euro-office" ]] \
    && ok "init keeps the recorded canary" || bad "init dropped it: $(cat "${TMP}/cfg/release-train.json")"
run canary identity
[[ "${RC}" -eq 0 && "${OUT}" == *"foundation module"* ]] && ok "a foundation canary is the operator's word, with a warning" \
    || bad "foundation canary: ${OUT}"
rm -f "${TMP}/cfg/identity.json"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --dry-run
[[ "$(plain)" == *"recorded canary identity is not an installed NixOS guest"* ]] \
    && ok "a recorded canary that is gone is reported, not silently replaced" || bad "gone canary: $(plain)"
run canary --clear
[[ "${RC}" -eq 0 && "$(jq -r '.canaryGuest // empty' "${TMP}/cfg/release-train.json")" == "" && "${OUT}" == *"default: nextcloud-hpb"* ]] \
    && ok "--clear returns to the default" || bad "--clear: ${OUT}"
# coturn stays a provider: nextcloud-hpb still depends on it.
rm -f "${TMP}/cfg/euro-office.json"
mod nextcloud-hpb '{"stack":"collaboration","dependsOn":["coturn:turn","identity:identity",'"$N"']}'
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --dry-run
[[ "$(plain)" == *"no low-risk NixOS guest to default to"* && "$(plain)" != *"coturn first"* ]] \
    && ok "with no safe default it says so instead of risking a provider" || bad "no default: $(plain)"
rm -f "${TMP}"/cfg/{coturn,nextcloud-hpb,immich,jellyfin,vaultwarden,debian-app}.json

echo "── both flags together isolate a WHOLE boundary ──"
# Redirecting only production would still advance the real staging channel,
# which the staging site tracks — that is a real boundary with the production
# step aimed sideways, not a rehearsal.
make_train 3 2
FAKE_NOW=1790000000 run init
jq '.boundary.phasesDone = ["branch","prove","main"]' "${TMP}/cfg/release-train.json" > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
_real_staging="$(git -C "${TMP}/w" rev-parse origin/staging)"
_real_stable="$(git -C "${TMP}/w" rev-parse origin/stable)"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -eq 0 ]] && ok "a fully isolated boundary runs" || bad "isolated boundary failed: ${OUT}"
[[ "$(git -C "${TMP}/w" rev-parse origin/staging)" == "${_real_staging}" ]] \
    && ok "the real staging channel did not move" || bad "staging moved during a rehearsal"
[[ "$(git -C "${TMP}/w" rev-parse origin/stable)" == "${_real_stable}" ]] \
    && ok "…and neither did stable" || bad "stable moved during a rehearsal"
[[ "$(git -C "${TMP}/w" rev-parse origin/rehearse-staging)" == "$(git -C "${TMP}/w" rev-parse origin/main)" ]] \
    && ok "the throwaway staging ref took main" || bad "rehearsal staging ref wrong"

echo "── a staging ref that does not exist yet skips the production push ──"
# Nothing has soaked on a ref that was just invented, so there is nothing to
# give production; only the staging promotion runs, creating it.
[[ "${OUT}" == *"nothing has soaked, so no production push"* ]] \
    && ok "the first rehearsal says why production was skipped" \
    || bad "no explanation for the skipped production push: ${OUT}"
git -C "${TMP}/w" rev-parse --verify --quiet origin/rehearse-prod >/dev/null \
    && bad "production ref was created from nothing" \
    || ok "…and created no production ref from nothing"

echo "── the second boundary on the same refs does promote ──"
# Now rehearse-staging exists and holds something, so production gets it.
jq '.boundary.phasesDone = ["branch","prove","main"]' "${TMP}/cfg/release-train.json" > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
FAKE_NOW=$(( 1790000000 + 40*86400 )) run boundary --resume \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "$(git -C "${TMP}/w" rev-parse origin/rehearse-prod 2>/dev/null)" == "${_real_staging:0:0}$(git -C "${TMP}/w" rev-parse origin/main)" ]] \
    && ok "production now takes what staging held" || bad "second boundary did not promote"

echo "── --to: a VERSION move rewrites the release branch, not just the lock ──"
# nixos-25.11 is frozen, so a plain refresh can never reach nextcloud34/35
# (#709). The operator names the new release; the script never picks one.
# A stub `nix` so phase 1 can run here: the real one would fetch a branch.
mkdir -p "${TMP}/bin"
cat > "${TMP}/bin/nix" <<'STUB'
#!/usr/bin/env bash
# `nix flake update` resolves whatever ref flake.nix names, and writes the rev
# it found into flake.lock. Here: a rev derived from the ref, so the test can
# tell "it re-read the file" from "it wrote a constant".
[[ "$1" == "flake" && "$2" == "update" ]] || exit 0
ref="$(sed -n 's|.*github:NixOS/nixpkgs/\([^"]*\)".*|\1|p' flake.nix | head -1)"
if [[ -z "${ref}" ]]; then
    # No ref of its own: this flake `follows` templates, so re-locking it just
    # copies whatever templates resolved. That is the mothership (ADR-028 D1).
    cp ../templates/flake.lock flake.lock 2>/dev/null
    exit 0
fi
[[ "${ref}" == "nixos-25.11" ]] && exit 0   # frozen: nothing new to resolve
printf '{"nodes":{"nixpkgs":{"locked":{"rev":"%s","lastModified":1790000000}}}}\n' \
    "$(printf '%s' "${ref}" | { sha1sum 2>/dev/null || shasum; } | cut -c1-40)" > flake.lock
STUB
chmod +x "${TMP}/bin/nix"

run_to() {  # phase 1 for real, everything else already done
    OUT="$(PATH="${TMP}/bin:${PATH}" TAPPAAS_BIN_DIR="${TMP}/bin" TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" \
           TAPPAAS_TRAIN_NOW="${FAKE_NOW:-}" "${TRAIN}" "$@" --no-fetch 2>&1)"
    RC=$?
}
setup_to() {
    make_train 3 2
    printf '{\n  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";\n}\n' \
        > "${TMP}/w/src/foundation/templates/flake.nix"
    mkdir -p "${TMP}/w/src/foundation/tappaas-cicd"
    printf '{\n  inputs.nixpkgs.follows = "templates/nixpkgs";\n}\n' \
        > "${TMP}/w/src/foundation/tappaas-cicd/flake.nix"
    cp "${TMP}/w/src/foundation/templates/flake.lock" "${TMP}/w/src/foundation/tappaas-cicd/flake.lock"
    git -C "${TMP}/w" add -A && git -C "${TMP}/w" commit -qm "flake"
    git -C "${TMP}/w" push -q origin main && git -C "${TMP}/w" fetch -q origin
    FAKE_NOW=1790000000 run init >/dev/null
    jq '.boundary.phasesDone = ["prove","main"]' "${TMP}/cfg/release-train.json" \
        > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
}

setup_to
FAKE_NOW=$(( 1790000000 + 20*86400 )) run_to boundary --resume --to nixos-26.05 \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -eq 0 ]] && ok "a boundary with --to runs" || bad "--to boundary failed: ${OUT}"
grep -q 'github:NixOS/nixpkgs/nixos-26.05' "${TMP}/w/src/foundation/templates/flake.nix" \
    && ok "templates/flake.nix now names the new release" || bad "the ref was not rewritten"
[[ "${OUT}" == *"nixos-25.11 → nixos-26.05"* ]] && ok "the move is reported both ways" \
    || bad "the move was not reported: ${OUT}"
# The rewrite is worthless if the lock still holds the frozen branch's rev.
grep -q 'b77b3de8' "${TMP}/w/src/foundation/templates/flake.lock" \
    && bad "the lock still holds the old rev" || ok "…and the lock was re-resolved against it"
# `follows` decides where the mothership LOOKS, not what its own lock holds:
# measured on hrossen, templates moved to 26.05 and the mothership still
# resolved the old revision. One pin (D1) has to mean both files.
[[ "$(jq -r .nodes.nixpkgs.locked.rev "${TMP}/w/src/foundation/tappaas-cicd/flake.lock")" \
   == "$(jq -r .nodes.nixpkgs.locked.rev "${TMP}/w/src/foundation/templates/flake.lock")" ]] \
    && ok "the mothership lock moved with the guests" \
    || bad "the mothership was left on the old pin"

echo "── the pin commit carries the flake, not only the lock ──"
# A lock whose rev came from a ref that was never committed is a pin nobody
# else can reproduce.
_files="$(git -C "${TMP}/w" show --stat --name-only --format= HEAD)"
[[ "${_files}" == *"templates/flake.nix"* ]] && ok "flake.nix is in the pin commit" \
    || bad "flake.nix was left uncommitted: ${_files}"
[[ "${_files}" == *"templates/flake.lock"* ]] && ok "…together with the lock it produced" \
    || bad "flake.lock missing from the pin commit"
[[ "$(git -C "${TMP}/w" log -1 --format=%s)" == *"moves to nixos-26.05"* ]] \
    && ok "the commit says which release it moved to" \
    || bad "the commit subject hides the version move: $(git -C "${TMP}/w" log -1 --format=%s)"

echo "── a frozen branch with no --to refuses rather than commit nothing ──"
setup_to
FAKE_NOW=$(( 1790000000 + 20*86400 )) run_to boundary --resume \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -ne 0 ]] && ok "a pin that cannot move stops the boundary" \
    || bad "an unmoved pin was accepted"
[[ "${OUT}" == *"--to <nixos-XX.YY>"* ]] && ok "…and says what to do about it" \
    || bad "no advice for a frozen branch: ${OUT}"
# A phase 1 that gives up half way must leave nothing behind: the next run's
# preflight refuses a dirty checkout, so the failure would become sticky.
[[ -z "$(git -C "${TMP}/w" status --porcelain)" ]] \
    && ok "a refused phase 1 leaves the checkout clean" \
    || bad "phase 1 left changes behind: $(git -C "${TMP}/w" status --porcelain)"
[[ "$(git -C "${TMP}/w" rev-parse --abbrev-ref HEAD)" == "main" ]] \
    && ok "…and back on main" || bad "left on $(git -C "${TMP}/w" rev-parse --abbrev-ref HEAD)"

echo "── --to the release already in the tree is a no-op, not a rewrite ──"
setup_to
FAKE_NOW=$(( 1790000000 + 20*86400 )) run_to boundary --resume --to nixos-25.11 \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${OUT}" == *"already tracking nixos-25.11"* ]] && ok "an unchanged ref is recognised" \
    || bad "no-op --to was not recognised: ${OUT}"
[[ "${RC}" -ne 0 ]] && ok "…and the frozen pin still refuses" || bad "a frozen no-op was accepted"

echo "── pin preview and ack: what a pin move brings is accepted before the deep test (#788) ──"
# The findings are stubbed: FAKE_GATE is the list of items the next pin brings.
export TAPPAAS_PIN_FINDINGS='printf "{\"gate\":%s,\"gateModules\":%s,\"digest\":\"d\",\"to\":\"abc\",\"majors\":[],\"cves\":{}}\n" "${FAKE_GATE:-[]}" "${FAKE_GM:-{\}}" > "$3"'
setup_to
FAKE_GATE='[]' run_to preview
[[ "${RC}" -eq 0 && "${OUT}" == *"nothing to acknowledge"* ]] && ok "a pin bringing nothing notable: no ack needed" || bad "empty preview: ${OUT}"
[[ -s "${TMP}/cfg/train-preview.json" ]] && ok "…and the preview is written to config" || bad "no train-preview.json"
FAKE_GATE='["major grafana 13->14"]' run_to preview
[[ "${OUT}" == *"stops before its deep test until 1 item(s) are accepted"* && "${OUT}" != *"    major grafana 13->14"* ]] \
    && ok "what needs an ack is one line, not a list" || bad "ack line: ${OUT}"
[[ "${OUT}" == *"preview --module <name>"* ]] && ok "…pointing at the per-module view" || bad "no --module hint: ${OUT}"
printf '{"baseLabel":"v2.1","from":"a","to":"b","modules":{"logging":{"module":"logging","approximate":false,"note":"","image":{},"packages":[],"cves":{"new":[{"id":"CVE-2","severity":"High","packages":[{"pkg":"grafana","version":"14.0.1","fixed":"","from":"nixos"}]}],"fixed":[],"same":[],"vex":[]}}}}' > "${TMP}/cfg/train-preview-details.json"
run_to preview --module logging
[[ "${RC}" -eq 0 && "${OUT}" == *"NEW"*"CVE-2"*"grafana"* ]] && ok "preview --module shows one module from the details" || bad "--module: ${OUT}"
# A module that runs several images: each one listed, each CVE with the image it is in.
jq '.modules.karakeep = {"module":"karakeep","approximate":false,"note":"","packages":[],
  "image":{"base":["ghcr.io/k/karakeep:0.9","ghcr.io/k/karakeep-chrome:1.0","getmeili/meilisearch:v1.0"],
           "now":["ghcr.io/k/karakeep:1.0","ghcr.io/k/karakeep-chrome:1.0","getmeili/meilisearch:v1.0"]},
  "cves":{"new":[],"fixed":[],"vex":[],"same":[{"id":"CVE-5","severity":"High","status":"open","packages":[
    {"pkg":"openssl","version":"3.0.1","fixed":"","from":"image","image":"ghcr.io/k/karakeep-chrome:1.0"},
    {"pkg":"openssl","version":"3.5.0","fixed":"","from":"image","image":"getmeili/meilisearch:v1.0"}]}]}}' \
    "${TMP}/cfg/train-preview-details.json" > "${TMP}/d.json" && mv "${TMP}/d.json" "${TMP}/cfg/train-preview-details.json"
run_to preview --module karakeep
[[ "${RC}" -eq 0 && "${OUT}" == *"image: ghcr.io/k/karakeep:1.0   (v2.1: ghcr.io/k/karakeep:0.9)"* \
   && "${OUT}" == *"image: ghcr.io/k/karakeep-chrome:1.0   (unchanged)"* && "${OUT}" == *"image: getmeili/meilisearch:v1.0   (unchanged)"* ]] \
    && ok "preview --module lists every image of a module that runs several" || bad "--module karakeep images: ${OUT}"
[[ "${OUT}" == *"openssl"*"3.0.1"*"image karakeep-chrome:1.0"*"openssl"*"3.5.0"*"image meilisearch:v1.0"* ]] \
    && ok "…each CVE package with the image it is in" || bad "--module karakeep packages: ${OUT}"
FAKE_GATE='["major grafana 13->14"]' FAKE_NOW=$(( 1790000000 + 20*86400 )) run_to boundary --resume --to nixos-26.05
[[ "${RC}" -ne 0 && "${OUT}" == *"stopped before the deep test"* && "${OUT}" == *"major grafana 13->14"* ]] \
    && ok "the boundary stops on an unaccepted major, before the deep test" || bad "boundary went on: ${OUT}"
[[ -z "$(git -C "${TMP}/w" status --porcelain)" && "$(git -C "${TMP}/w" rev-parse --abbrev-ref HEAD)" == "main" ]] \
    && ok "…leaving the checkout clean, on main" || bad "the gate left the checkout dirty"
FAKE_GATE='["major grafana 13->14"]' run_to boundary --dry-run --force-boundary
[[ "${OUT}" == *"the gate would STOP on 1 unacknowledged item"* ]] && ok "a dry run says the gate would stop" || bad "dry run silent: ${OUT}"
NOTE_OUT="$(PATH="${TMP}/bin:${PATH}" TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" TAPPAAS_TRAIN_NOW=$(( 1790000000 + 20*86400 )) "${TRAIN}" ack --note "read the Grafana 14 notes" --no-fetch 2>&1)"
[[ "${NOTE_OUT}" == *"acknowledged 1 item"* && "$(jq -r '.ack.note' "${TMP}/cfg/release-train.json")" == "read the Grafana 14 notes" ]] \
    && ok "ack records what was accepted, and why" || bad "ack: ${NOTE_OUT}"
FAKE_GATE='["major grafana 13->14"]' run_to boundary --dry-run --force-boundary
[[ "${OUT}" == *"all acknowledged — the gate would pass"* ]] && ok "…and a dry run then says the gate would pass" || bad "dry run after ack: ${OUT}"
FAKE_GATE='["cve CVE-2026-9 openssl","major grafana 13->14"]' FAKE_NOW=$(( 1790000000 + 20*86400 )) run_to boundary --resume --to nixos-26.05
[[ "${RC}" -ne 0 && "${OUT}" == *"cve CVE-2026-9 openssl"* && "${OUT}" != *"    major grafana"* ]] \
    && ok "something new beyond the ack stops it again, naming only the new item" || bad "a new item passed: ${OUT}"
FAKE_GATE='["major grafana 13->14"]' FAKE_NOW=$(( 1790000000 + 20*86400 )) run_to boundary --resume --to nixos-26.05
[[ "${RC}" -eq 0 && "${OUT}" == *"all acknowledged"* ]] && ok "what was accepted goes ahead" || bad "acked boundary failed: ${OUT}"
_rel="$(git -C "${TMP}/w" show origin/main:release/releases.json 2>/dev/null)"
[[ "$(jq -c '[.releases[] | .accepted // empty] | add' <<<"${_rel}")" == '["major grafana 13->14"]' ]] \
    && ok "…the release record names what was accepted" || bad "accepted not recorded: ${_rel}"
[[ "$(jq -r '.ack // "gone"' "${TMP}/cfg/release-train.json")" == "gone" ]] && ok "…and the ack is used up by the boundary" || bad "ack survived the boundary"
FAKE_GATE='[]' run_to preview
FAKE_GATE='[]' run_to ack
[[ "${RC}" -eq 0 && "${OUT}" == *"nothing to acknowledge"* ]] && ok "ack with nothing to accept says so" || bad "ack on empty: ${OUT}"
# One module at a time: acks add up, each with its note.
FAKE_GATE='["cve identity CVE-7","cve vllm-amd CVE-8","major grafana 13->14"]' \
FAKE_GM='{"cve identity CVE-7":["identity"],"cve vllm-amd CVE-8":["vllm-amd"],"major grafana 13->14":["logging"]}' run_to preview
NOTE_OUT="$(PATH="${TMP}/bin:${PATH}" TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" "${TRAIN}" ack --module identity --note "libxml2: no fix yet, low here" --no-fetch 2>&1)"
[[ "${NOTE_OUT}" == *"acknowledged 1 item(s) of identity"* && "${NOTE_OUT}" == *"still to acknowledge: 2 item(s)"* ]] \
    && ok "ack --module accepts one module's items and says what is left" || bad "ack --module: ${NOTE_OUT}"
PATH="${TMP}/bin:${PATH}" TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" "${TRAIN}" ack --module logging --note "Grafana 14 notes read" --no-fetch >/dev/null 2>&1
[[ "$(jq -c '.ack.gate' "${TMP}/cfg/release-train.json")" == '["cve identity CVE-7","major grafana 13->14"]' \
   && "$(jq -r '[.ack.notes[] | "\(.module): \(.note)"] | join("; ")' "${TMP}/cfg/release-train.json")" == *"identity: libxml2: no fix yet, low here; logging: Grafana 14 notes read"* ]] \
    && ok "…acks add up, each module's note kept" || bad "acks: $(jq -c .ack "${TMP}/cfg/release-train.json")"
[[ -z "$(git -C "${TMP}/w" status --porcelain)" ]] \
    && ok "…an ack leaves the site's checkout clean: the boundary writes the deferrals on the pin branch" \
    || bad "ack dirtied the checkout: $(git -C "${TMP}/w" status --porcelain | head -3)"
NOTE_OUT="$(PATH="${TMP}/bin:${PATH}" TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" "${TRAIN}" ack --module coturn --note x --no-fetch 2>&1)"
[[ "${NOTE_OUT}" == *"nothing to acknowledge for coturn"* ]] && ok "…a module with nothing to accept says so" || bad "ack coturn: ${NOTE_OUT}"
unset TAPPAAS_PIN_FINDINGS

echo "── ADR-045: acks pinned to what they covered, the cve phase, the record keeps the ack and the scores ──"
# A richer preview stub: the pin it read from the lock it was handed (so the
# boundary's gate preview is of the pin it took), fingerprints, VEX classes, scores.
cat > "${TMP}/pf.py" <<'PYEOF'
import json, os, sys
d, out = sys.argv[1], sys.argv[2]
to = os.environ.get("FAKE_TO") or json.load(open(os.path.join(d, "flake.lock")))["nodes"]["nixpkgs"]["locked"]["rev"]
e = lambda k, v: json.loads(os.environ.get(k) or v)
json.dump({"gate": e("FAKE_GATE", "[]"), "gateModules": e("FAKE_GM", "{}"), "gateItems": e("FAKE_ITEMS", "{}"),
           "digest": os.environ.get("FAKE_DIGEST", "d1"), "to": to, "majors": [], "errors": e("FAKE_ERRORS", "[]"),
           "vexStatements": e("FAKE_VEX", "[]"), "gateWhy": e("FAKE_WHY", "{}"), "passedAnalysed": e("FAKE_PASSED", "[]"),
           "modules": [{"module": "immich", "score": 20, "level": "high", "open": 1, "risk": 0, "carried": 1, "ack": 0, "now": 2, "fixed": 2, "new": 1,
                        "decided": 1, "vex": 3, "decidedIds": ["CVE-D1"]},
                       {"module": "coturn", "score": 0, "level": "ok", "open": 0, "risk": 0, "carried": 0, "ack": 0, "now": 0, "fixed": 0, "new": 0}],
           "release": {"score": 20, "level": "high", "setBy": {"module": "immich"}}, "scoreModel": {"weights": {"risk": {"critical": 25}}}},
          open(out, "w"))
PYEOF
export TAPPAAS_PIN_FINDINGS="python3 '${TMP}/pf.py' \"\$1\" \"\$3\""
ackit() { NOTE_OUT="$(PATH="${TMP}/bin:${PATH}" TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" TAPPAAS_TRAIN_NOW=$(( 1790000000 + 20*86400 )) "${TRAIN}" ack "$@" --no-fetch 2>&1)"; }
G='["cve immich CVE-B","major grafana 13->14"]'
IT='{"cve immich CVE-B":"Critical brotli@1.2.0","major grafana 13->14":"13.0.9->14.0.1"}'
setup_to
FAKE_GATE="${G}" FAKE_ITEMS="${IT}" FAKE_DIGEST=dPREV run_to preview
ackit --note "brotli: no fix upstream yet, tracked"
[[ "$(jq -r '.ack | "\(.digest) \(.to[0:12]) \(.items["cve immich CVE-B"])"' "${TMP}/cfg/release-train.json")" == "dPREV b77b3de87756 Critical brotli@1.2.0" ]] \
    && ok "an ack stores the preview's digest, its pin and each item's fingerprint" || bad "ack: $(jq -c .ack "${TMP}/cfg/release-train.json")"
[[ "$(jq -r '.ack.notes[0] | "\(.keys | length) \(.pin[0:12]) \(.digest)"' "${TMP}/cfg/release-train.json")" == "2 b77b3de87756 dPREV" ]] \
    && ok "…and each note what it accepted, against which pin and preview" || bad "note: $(jq -c .ack.notes "${TMP}/cfg/release-train.json")"
FAKE_GATE="${G}" FAKE_ITEMS='{"cve immich CVE-B":"Critical brotli@1.2.1","major grafana 13->14":"13.0.9->14.0.1"}' \
    FAKE_NOW=$(( 1790000000 + 20*86400 )) run_to boundary --resume --to nixos-26.05
[[ "${RC}" -ne 0 && "${OUT}" == *"cve immich CVE-B"* && "${OUT}" == *"changed since"*"acked Critical brotli@1.2.0, now Critical brotli@1.2.1"* ]] \
    && ok "an ack given against another pin does not cover an item that changed: the boundary stops, saying how" || bad "a changed item passed: ${OUT}"
[[ "${OUT}" != *"    major grafana 13->14"* ]] && ok "…while the unchanged item stays covered" || bad "the unchanged major was refused: ${OUT}"
FAKE_GATE='["cve immich CVE-O","cve immich CVE-R"]' FAKE_WHY='{"cve immich CVE-O":"open","cve immich CVE-R":"risk high"}' \
    FAKE_PASSED='["cve immich CVE-P"]' FAKE_NOW=$(( 1790000000 + 20*86400 )) run_to boundary --resume --to nixos-26.05
[[ "${RC}" -ne 0 && "${OUT}" == *"cve immich CVE-O   (open)"* && "${OUT}" == *"cve immich CVE-R   (risk high)"* ]] \
    && ok "the gate names why each item needs an ack: open, risk high" || bad "gate reasons: ${OUT}"
[[ "${OUT}" == *"1 new item(s) already analysed at risk low/medium pass without an ack"* ]] \
    && ok "…and says what passed without one, analysed at risk low/medium" || bad "passed line: ${OUT}"
FAKE_GATE='[]' FAKE_PASSED='["cve immich CVE-P"]' run_to preview
FAKE_GATE='[]' FAKE_PASSED='["cve immich CVE-P"]' run_to boundary --dry-run --force-boundary
[[ "${OUT}" == *"found nothing to acknowledge (1 new item(s) analysed at risk low/medium pass without one)"* ]] \
    && ok "only analysed low/medium items: the plan says the gate would pass, and why" || bad "passed-only plan: ${OUT}"
# Stale acks: an acknowledged item no longer in the gate is dropped by the next ack.
FAKE_GATE='["cve immich CVE-B","cve immich CVE-C"]' FAKE_ITEMS='{"cve immich CVE-B":"Critical brotli@1.2.0","cve immich CVE-C":"High x@1"}' \
    FAKE_GM='{"cve immich CVE-B":["immich"],"cve immich CVE-C":["immich"]}' run_to preview
ackit --module immich --note "CVE-C: low here"
[[ "${NOTE_OUT}" == *"dropped 1 stale ack(s)"*"major grafana 13->14"* ]] && ok "ack drops a stale ack — acknowledged, no longer in the gate — and says so" || bad "stale: ${NOTE_OUT}"
[[ "$(jq -c '[.ack.gate, (.ack.items | keys)]' "${TMP}/cfg/release-train.json")" == '[["cve immich CVE-B","cve immich CVE-C"],["cve immich CVE-B","cve immich CVE-C"]]' ]] \
    && ok "…from the items and their fingerprints both" || bad "ack after drop: $(jq -c .ack "${TMP}/cfg/release-train.json")"

# The cve phase: a boundary whose gate passes removes the GONE statements on the
# pin branch and keeps the CARRIED; the record archives the ack and the scores.
mkdir -p "${TMP}/w/src/home/immich"
cat > "${TMP}/w/src/home/immich/immich-vex.json" <<'JEOF'
{"bomFormat":"CycloneDX","specVersion":"1.5","vulnerabilities":[
 {"id":"CVE-L1","analysis":{"state":"not_affected","detail":"libssh"},"affects":[{"ref":"pkg:nix/libssh@0.12.2"}]},
 {"id":"CVE-T1","analysis":{"state":"not_affected","detail":"libtiff"},"affects":[{"ref":"pkg:nix/libtiff@4.7.2"}]},
 {"id":"CVE-G1","analysis":{"state":"not_affected","detail":"glibc"},"affects":[{"ref":"pkg:nix/glibc@2.42-100"}]}]}
JEOF
git -C "${TMP}/w" add -A && git -C "${TMP}/w" commit -qm "immich vex" && git -C "${TMP}/w" push -q origin main && git -C "${TMP}/w" fetch -q origin
VX='[{"file":"src/home/immich/immich-vex.json","module":"immich","id":"CVE-L1","refs":["pkg:nix/libssh@0.12.2"],"class":"gone","deadRefs":[]},
     {"file":"src/home/immich/immich-vex.json","module":"immich","id":"CVE-T1","refs":["pkg:nix/libtiff@4.7.2"],"class":"gone","deadRefs":[]},
     {"file":"src/home/immich/immich-vex.json","module":"immich","id":"CVE-G1","refs":["pkg:nix/glibc@2.42-100"],"class":"carried","deadRefs":[]}]'
FAKE_GATE='["cve immich CVE-B","cve immich CVE-C"]' FAKE_VEX="${VX}" run_to boundary --dry-run --force-boundary
[[ "${OUT}" == *"1b clean VEX on the pin branch"* ]] && ok "the plan names the VEX cleanup" || bad "no cleanup in the plan: ${OUT}"
FAKE_GATE='["cve immich CVE-B","cve immich CVE-C"]' FAKE_ITEMS='{"cve immich CVE-B":"Critical brotli@1.2.0","cve immich CVE-C":"High x@1"}' FAKE_VEX="${VX}" FAKE_PASSED='["cve immich CVE-P"]' \
    FAKE_NOW=$(( 1790000000 + 20*86400 )) run_to boundary --resume --to nixos-26.05
[[ "${RC}" -eq 0 && "${OUT}" == *"Phase 1b: VEX cleanup"*"removed     2 "*"immich 2"*"carried     1 "*"immich 1"* && "${OUT}" != *"CVE-L1"* ]] \
    && ok "the boundary's cve phase removes the gone statements and lists the carried" || bad "cve phase: ${OUT}"
_pb="$(git -C "${TMP}/w" ls-remote --heads origin 'pin/*' | awk '{print $2}' | sed 's#refs/heads/##' | head -1)"
[[ -n "${_pb}" && "$(git -C "${TMP}/w" log -1 --format=%s "origin/${_pb}")" == "chore(vex): remove 2 statement(s) no channel ships" ]] \
    && ok "…committed to the pin branch, on the forge before the site tracks it" || bad "no cleanup commit on ${_pb:-a pin branch}"
[[ "$(git -C "${TMP}/w" show "origin/${_pb}:src/home/immich/immich-vex.json" | jq -c '[.vulnerabilities[].id]')" == '["CVE-G1"]' ]] \
    && ok "…the carried statement stays" || bad "vex after: $(git -C "${TMP}/w" show "origin/${_pb}:src/home/immich/immich-vex.json")"
[[ "$(git -C "${TMP}/w" log -2 --format=%s "origin/${_pb}" | tail -1)" == "chore(pin):"* ]] \
    && ok "…on top of the pin commit" || bad "order: $(git -C "${TMP}/w" log -3 --format=%s "origin/${_pb}")"
_rel="$(git -C "${TMP}/w" show origin/main:release/releases.json 2>/dev/null)"
_e="$(jq -c '.releases[0]' <<<"${_rel}")"
[[ "$(jq -r '.ack | "\(.items | join(",")) \(.pin[0:12]) \(.digest) \(.notes | length) \(.fingerprints["cve immich CVE-C"])"' <<<"${_e}")" \
   == "cve immich CVE-B,cve immich CVE-C b77b3de87756 d1 2 High x@1" ]] \
    && ok "record archives the whole ack: items, fingerprints, notes, pin and digest" || bad "ack record: $(jq -c .ack <<<"${_e}")"
[[ "$(jq -r '.ack.notes | map(.note) | join("; ")' <<<"${_e}")" == "brotli: no fix upstream yet, tracked; CVE-C: low here" ]] \
    && ok "…the notes are kept, not lost at the boundary" || bad "notes: $(jq -c .ack.notes <<<"${_e}")"
[[ "$(jq -r '.security | "\(.release.score) \(.release.level) \(.modules.immich.score) \(.modules.immich.level) \(.modules.immich.carried) \(.modules.coturn.level)"' <<<"${_e}")" == "20 high 20 high 1 ok" ]] \
    && ok "record stores each module's release score and level, and the release's" || bad "security record: $(jq -c .security <<<"${_e}")"
[[ "$(jq -r '.security | "\(.vex.removed) \(.vex.carried) \(.model.weights.risk.critical)"' <<<"${_e}")" == "2 1 25" ]] \
    && ok "…with what the cleanup did and the values the score used" || bad "security vex/model: $(jq -c .security <<<"${_e}")"
[[ "$(jq -r '.ack // "gone"' "${TMP}/cfg/release-train.json")" == "gone" ]] && ok "…and the ack is reset after it is archived" || bad "ack survived"
[[ "$(jq -r '.security | "\(.modules.immich.decided) \(.modules.immich.decidedIds | join(",")) \(.modules.immich.fixed) \(.passed | join(","))"' <<<"${_e}")" == "1 CVE-D1 2 cve immich CVE-P" ]] \
    && ok "record keeps what was fixed, decided (by id) and passed analysed" || bad "security fixed/decided/passed: $(jq -c .security <<<"${_e}")"
[[ "${OUT}" == *"1 new item(s) already analysed at risk low/medium pass without an ack"* ]] \
    && ok "…the boundary said what passed analysed" || bad "boundary passed line: ${OUT}"
_rn="$(git -C "${TMP}/w" show origin/main:RELEASES.md 2>/dev/null)"
_v="$(jq -r '.version' <<<"${_e}")"
[[ "${_rn}" == *"## Security"*"### ${_v} — high, score 20 (set by immich)"*"| immich | 20 | high | — | 1 | 0 | 1 | 0 | 2 | 1 |"* ]] \
    && ok "RELEASES.md gets the release's security section: level, score, each module's row" || bad "release notes: ${_rn}"
[[ "${_rn}" == *"**Fixed:** 2 critical/high CVE(s) no longer shipped — immich 2."* \
   && "${_rn}" == *"**Decided** by a VEX statement"*"immich CVE-D1; cleanup: 2 statement(s) no channel ships removed"* \
   && "${_rn}" == *"**Passed without an ack**, already analysed at risk low or medium: immich CVE-P."* ]] \
    && ok "…what was fixed, decided and passed analysed" || bad "release notes fixed/decided: ${_rn}"
[[ "${_rn}" == *"**Accepted** (2 item(s)):"*"  - all: brotli: no fix upstream yet, tracked — 2 item(s): CVE-B, major grafana 13->14"*"  - immich: CVE-C: low here — 2 item(s): CVE-B, CVE-C"* ]] \
    && ok "…and what was accepted, each note with what it covered" || bad "release notes accepted: ${_rn}"
[[ "${_rn}" == *"1 other module(s) at 0, ok"* && "${_rn}" != *"| coturn |"* ]] \
    && ok "…a module at 0 with nothing fixed or decided is only counted" || bad "release notes quiet: ${_rn}"
# A gate preview that could not judge (a failed match) removes nothing.
setup_to
mkdir -p "${TMP}/w/src/home/immich"
git -C "${TMP}/w" show "origin/${_pb}~1:src/home/immich/immich-vex.json" > "${TMP}/w/src/home/immich/immich-vex.json" 2>/dev/null
git -C "${TMP}/w" add -A && git -C "${TMP}/w" commit -qm "immich vex" && git -C "${TMP}/w" push -q origin main && git -C "${TMP}/w" fetch -q origin
FAKE_ERRORS='["images: trivy failed"]' FAKE_GATE='["cve-match-failed"]' FAKE_ITEMS='{"cve-match-failed":"images: trivy failed"}' run_to preview
ackit --note "trivy down, deep test decides"
FAKE_ERRORS='["images: trivy failed"]' FAKE_GATE='["cve-match-failed"]' FAKE_ITEMS='{"cve-match-failed":"images: trivy failed"}' FAKE_VEX="${VX}" \
    FAKE_NOW=$(( 1790000000 + 20*86400 )) run_to boundary --resume --to nixos-26.05 --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -eq 0 && "${OUT}" == *"CVE match failed — no VEX statement is removed"* ]] \
    && ok "after a failed match the cve phase removes nothing, and says so" || bad "failed-match cleanup: ${OUT}"
unset TAPPAAS_PIN_FINDINGS

echo "── the release notes' security section, against the previous release ──"
rm -rf "${TMP}/rn"; mkdir -p "${TMP}/rn/release"
cat > "${TMP}/rn/release/releases.json" <<'JEOF'
{"releases":[
 {"version":"2.5","commit":"","staging":"2026-11-22","production":null,"kind":"minor","pin":"x",
  "security":{"release":{"score":16.5,"level":"high","setBy":{"module":"jellyfin"}},
   "modules":{"immich":{"score":8,"level":"medium","open":1,"risk":0,"carried":0,"ack":1,"fixed":3,"decided":1,"decidedIds":["CVE-B"]},
              "jellyfin":{"score":16.5,"level":"high","risk":2},"coturn":{"score":0,"level":"ok"},"baseline":{"score":0,"level":"ok","fixed":2}},
   "vex":{"removed":2,"pruned":1,"carried":1},"passed":["cve jellyfin CVE-J1"]},
  "ack":{"items":["cve immich CVE-C"],"notes":[{"module":"immich","note":"no fix upstream; tracked in the roadmap","items":1}]}},
 {"version":"2.4","commit":"abc","staging":"2026-11-09","production":"2026-11-22","kind":"minor",
  "security":{"release":{"score":20,"level":"high","setBy":{"module":"immich"}},
   "modules":{"immich":{"score":20,"level":"high","open":1},"coturn":{"score":0,"level":"ok"}}}},
 {"version":"2.3","commit":"","staging":"2026-10-25","production":null,"kind":"minor","accepted":["major x 1->2"]}
]}
JEOF
TAPPAAS_REPO_DIR="${TMP}/rn" TAPPAAS_CONFIG_DIR="${TMP}/rn" "${TRAIN}" releases --render >/dev/null 2>&1
_rn="$(cat "${TMP}/rn/RELEASES.md" 2>/dev/null)"
[[ "${_rn}" == *"| 2.3 | "*"## Security"*"### 2.5 — high, score 16.5 (set by jellyfin)"*"### 2.4 — high, score 20 (set by immich)"* ]] \
    && ok "releases --render: the table, then one security section per scored release, newest first" || bad "render: ${_rn}"
[[ "${_rn}" == *"Against 2.4: high, score 20."*"| Module | Score | Level | 2.4 |"*"| immich | 8 | medium | 20 high | 1 | 0 | 0 | 1 | 3 | 1 |"* ]] \
    && ok "…each module's score and level against the previous release" || bad "render prev: ${_rn}"
[[ "${_rn}" == *"| jellyfin | 16.5 | high | — |"* ]] && ok "…a module the previous release did not score shows —" || bad "render new module: ${_rn}"
[[ "${_rn}" == *"| NixOS baseline | 0 | ok | — | 0 | 0 | 0 | 0 | 2 | 0 |"*"**Fixed:** 5 critical/high CVE(s) no longer shipped — immich 3, NixOS baseline 2."* ]] \
    && ok "…the baseline is shown when it fixed something, and FIXED adds up" || bad "render baseline: ${_rn}"
[[ "${_rn}" == *"cleanup: 2 statement(s) no channel ships removed, 1 ref(s) pruned, 1 carried to confirm."* ]] \
    && ok "…the VEX cleanup is said with what was decided" || bad "render vex: ${_rn}"
[[ "${_rn}" == *"### 2.4"*"**Fixed:** nothing."*"**Decided** by a VEX statement"*": nothing."*"**Accepted:** nothing."* ]] \
    && ok "…a release with nothing fixed, decided or accepted says so" || bad "render empty: ${_rn}"
_s23="${_rn##*## Security}"
[[ "${_s23}" != *"### 2.3"* ]] && ok "…a release without a security record gets no section" || bad "2.3 got a section"
printf '{"releases":[{"version":"2.3","commit":"","staging":"2026-10-25","production":null,"kind":"minor"}]}\n' > "${TMP}/rn/release/releases.json"
TAPPAAS_REPO_DIR="${TMP}/rn" TAPPAAS_CONFIG_DIR="${TMP}/rn" "${TRAIN}" releases --render >/dev/null 2>&1
[[ "$(cat "${TMP}/rn/RELEASES.md")" != *"## Security"* && "$(tail -1 "${TMP}/rn/RELEASES.md")" == "| 2.3 |"* ]] \
    && ok "…and with no scored release the page is as before" || bad "render no security: $(cat "${TMP}/rn/RELEASES.md")"

echo "── a flake with no nixpkgs ref is refused, never rewritten blind ──"
setup_to
printf '{\n  inputs.nixpkgs.url = "git+https://example.invalid/np";\n}\n' \
    > "${TMP}/w/src/foundation/templates/flake.nix"
git -C "${TMP}/w" commit -qam "odd flake" && git -C "${TMP}/w" push -q origin main \
    && git -C "${TMP}/w" fetch -q origin
FAKE_NOW=$(( 1790000000 + 20*86400 )) run_to boundary --resume --to nixos-26.05 \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -ne 0 && "${OUT}" == *"no github:NixOS/nixpkgs/<ref> found"* ]] \
    && ok "an unrecognised flake refuses the move" || bad "a blind rewrite was attempted: ${OUT}"
grep -q 'example.invalid' "${TMP}/w/src/foundation/templates/flake.nix" \
    && ok "…and left the file alone" || bad "the odd flake was modified"

echo "── phase 2 makes the SITE track the pin branch, not just the checkout ──"
# The failure this exists for, seen on hrossen 2026-09-23: the checkout was
# parked on the pin branch, the sweep refreshed the control plane, repo-sync
# reconciled the tree back to the branch site.json declares — and every module
# after the first guest was rebuilt against the OLD revision while the run
# reported progress. Only a DECLARED branch survives a sweep.
setup_prove() {
    setup_to
    # A module the guest-first step can pick: the signal is dependsOn, since
    # most guests declare no `os` field at all.
    printf '%s\n' '{"name":"euro-office","dependsOn":["templates:nixos"]}' > "${TMP}/cfg/euro-office.json"
    mkdir -p "${TMP}/bin2"
    # update-module.sh: the guest-first step.
    printf '#!/usr/bin/env bash\nexit 0\n' > "${TMP}/bin2/update-module.sh"
    chmod +x "${TMP}/bin2/update-module.sh"
    cp "${TMP}/bin/module-manager" "${TMP}/bin2/module-manager"   # the blueprint stub (#674)
    # Every phase runs here: 1 moves the pin, 2 proves it, 3 lands it and puts
    # the site back on main. The declaration's round trip is the point.
    jq '.boundary.phasesDone = []' "${TMP}/cfg/release-train.json" > "${TMP}/x" \
        && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
    setup_sm_ok
}

# site-manager: `repository modify --branch` moves BOTH the declaration and the
# checkout, exactly as the real one does; `update` is repo-sync reconciling the
# tree to whatever site.json declares.
setup_sm_ok() {
    cat > "${TMP}/bin/site-manager" <<'STUB'
#!/usr/bin/env bash
W="${TAPPAAS_REPO_DIR}"
case "$1 $2" in
  "repository modify")
      br=""; for a in "$@"; do [[ "${_w:-}" == "1" ]] && { br="$a"; _w=0; }; [[ "$a" == "--branch" ]] && _w=1; done
      jq --arg b "${br}" '.repositories[0].branch = $b' "${TAPPAAS_CONFIG_DIR}/site.json" > "${TAPPAAS_CONFIG_DIR}/.s" \
        && mv "${TAPPAAS_CONFIG_DIR}/.s" "${TAPPAAS_CONFIG_DIR}/site.json"
      git -C "${W}" checkout -q "${br}" 2>/dev/null ;;
  "update"*)
      # repo-sync: reconcile the tree to whatever site.json DECLARES.
      d="$(jq -r '.repositories[0].branch' "${TAPPAAS_CONFIG_DIR}/site.json")"
      git -C "${W}" checkout -q "${d}" 2>/dev/null ;;
  *) : ;;
esac
exit 0
STUB
    chmod +x "${TMP}/bin/site-manager"
}
run_prove() {
    OUT="$(PATH="${TMP}/bin:${PATH}" TAPPAAS_BIN_DIR="${TMP}/bin2" \
           TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" \
           TAPPAAS_TRAIN_NOW="${FAKE_NOW:-}" "${TRAIN}" "$@" --no-fetch 2>&1)"
    RC=$?
}

setup_prove
FAKE_NOW=$(( 1790000000 + 20*86400 )) run_prove boundary --resume --to nixos-26.05 \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -eq 0 ]] && ok "a boundary that declares the branch survives its own sweep" \
    || bad "phase 2 failed: ${OUT}"
[[ "${OUT}" == *"the site now tracks pin/"* ]] && ok "phase 2 says it is moving the declaration" \
    || bad "the branch declaration is invisible: ${OUT}"
[[ "$(jq -r .repositories[0].branch "${TMP}/cfg/site.json")" == "main" ]] \
    && ok "…and phase 3 puts the site back on main" \
    || bad "the site was left tracking $(jq -r .repositories[0].branch "${TMP}/cfg/site.json")"
git -C "${TMP}/w" rev-parse --verify --quiet origin/main >/dev/null \
    && ok "main was published" || bad "main was not published"

echo "── a boundary killed mid-sweep still puts the site back on main ──"
# 2026-11-08: the operator's ssh session dropped during the deep test; the run
# died with it, nothing restored the declaration, and hrossen's next ordinary
# update ran pin/2026-w45. A HUP (or Ctrl-C) must restore main like a failure does.
setup_prove
cat > "${TMP}/bin/site-manager" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "repository modify")
      br=""; for a in "$@"; do [[ "${_w:-}" == "1" ]] && { br="$a"; _w=0; }; [[ "$a" == "--branch" ]] && _w=1; done
      jq --arg b "${br}" '.repositories[0].branch = $b' "${TAPPAAS_CONFIG_DIR}/site.json" > "${TAPPAAS_CONFIG_DIR}/.s" \
        && mv "${TAPPAAS_CONFIG_DIR}/.s" "${TAPPAAS_CONFIG_DIR}/site.json"
      git -C "${TAPPAAS_REPO_DIR}" checkout -q "${br}" 2>/dev/null ;;
  "update"*) kill -HUP "${PPID}"; sleep 1 ;;   # the session drops under the sweep
  *) : ;;
esac
exit 0
STUB
chmod +x "${TMP}/bin/site-manager"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run_prove boundary --resume --to nixos-26.05 \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -eq 129 ]] && ok "a hang-up stops the boundary" || bad "a hang-up did not stop it (rc ${RC}): ${OUT}"
[[ "$(jq -r .repositories[0].branch "${TMP}/cfg/site.json")" == "main" ]] \
    && ok "…and the site is back on main" \
    || bad "a killed boundary left the site tracking $(jq -r .repositories[0].branch "${TMP}/cfg/site.json")"
[[ "$(git -C "${TMP}/w" rev-parse --abbrev-ref HEAD)" == "main" ]] \
    && ok "…with the checkout on main too" || bad "the checkout stayed on $(git -C "${TMP}/w" rev-parse --abbrev-ref HEAD)"

echo "── a boundary retried in the same week republishes its pin branch ──"
# The situation this comes from: a boundary BLOCKED in phase 2 (#721) never
# reaches phase 3, so the pin branch it published is still on the forge. The
# retry cuts the same name from origin/main again, carrying a different commit
# — and a plain push is refused as non-fast-forward, killing phase 1.
setup_prove
# A sweep that fails, so phase 3 (which would delete the branch) never runs.
cat > "${TMP}/bin/site-manager" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "repository modify") exit 0 ;;
  "update"*) exit 1 ;;
  *) : ;;
esac
exit 0
STUB
chmod +x "${TMP}/bin/site-manager"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run_prove boundary --resume --to nixos-26.05 \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -ne 0 ]] && ok "a blocked boundary stops" || bad "the blocked boundary did not stop"
git -C "${TMP}/w" rev-parse --verify --quiet "origin/pin/$(date -u +%Y-w%V)" >/dev/null \
    && ok "…and its pin branch stays on the forge for the retry" \
    || bad "the blocked run left no pin branch to clash with"

# The retry: main has moved on (the fix landed), so the same branch name now
# carries a different commit.
echo fixed > "${TMP}/w/f"; git -C "${TMP}/w" checkout -q main
git -C "${TMP}/w" add -A; git -C "${TMP}/w" commit -qm "the fix"
git -C "${TMP}/w" push -q origin main; git -C "${TMP}/w" fetch -q origin
jq '.boundary.phasesDone = []' "${TMP}/cfg/release-train.json" > "${TMP}/x" \
    && mv "${TMP}/x" "${TMP}/cfg/release-train.json"
setup_sm_ok    # a sweep that works again
FAKE_NOW=$(( 1790000000 + 40*86400 )) run_prove boundary --resume --to nixos-26.05 \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${OUT}" != *"could not publish"* ]] && ok "the retry publishes over its own branch" \
    || bad "a same-week retry could not publish its pin branch"
[[ "${RC}" -eq 0 ]] && ok "…and the retried boundary completes" || bad "the retry failed: ${OUT}"

echo "── a sweep that resets the checkout is caught, not reported as proof ──"
setup_prove
# A site.json the train does not own — repo-sync then pulls the tree back to
# main during the sweep, which is precisely what happened on hrossen.
cat > "${TMP}/bin/site-manager" <<'STUB'
#!/usr/bin/env bash
W="${TAPPAAS_REPO_DIR}"
case "$1 $2" in
  "repository modify") exit 0 ;;                 # declaration ignored
  "update"*) git -C "${W}" checkout -q main 2>/dev/null ;;
  *) : ;;
esac
exit 0
STUB
chmod +x "${TMP}/bin/site-manager"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run_prove boundary --resume --to nixos-26.05 \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -ne 0 ]] && ok "a reverted checkout stops the boundary" \
    || bad "the boundary proceeded on the old revision"
[[ "${OUT}" == *"nothing after the guest was proved"* ]] \
    && ok "…and says exactly what was and was not proved" || bad "the reason is not reported: ${OUT}"
git -C "${TMP}/w" rev-parse --verify --quiet origin/rehearse-staging >/dev/null \
    && bad "a failed proof still promoted" || ok "and promoted nothing"

echo "── --allow-no-pin-change: prove what is already pinned ──"
# After a pin is landed by other means — or on a frozen branch — a boundary's
# value is the PROOF, not the move. Without this the run dies at phase 1 and
# the guest, the sweep and the deep test never happen.
setup_prove
FAKE_NOW=$(( 1790000000 + 20*86400 )) run_prove boundary --resume --allow-no-pin-change \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -eq 0 ]] && ok "a boundary runs with an unmoved pin when allowed" \
    || bad "--allow-no-pin-change did not run: ${OUT}"
[[ "${OUT}" == *"proving what is already pinned"* ]] && ok "…and says that is what it is doing" \
    || bad "the run does not say the pin was not moved"
[[ "${OUT}" == *"nothing to land"* ]] && ok "…and phase 3 lands nothing" \
    || bad "phase 3 tried to land a branch that was never made"
# The lie this must not tell: a pin commit for a move that did not happen.
[[ "$(git -C "${TMP}/w" log -1 --format=%s)" != chore\(pin\)* ]] \
    && ok "no pin commit is invented" || bad "an empty pin commit was made"
[[ "$(jq -r .boundary.noPinChange "${TMP}/cfg/release-train.json" 2>/dev/null)" != "true" ]] \
    && ok "…and the record is cleared when the boundary completes" \
    || bad "the boundary record was left behind"

echo "── without the flag an unmoved pin still stops the run ──"
setup_prove
FAKE_NOW=$(( 1790000000 + 20*86400 )) run_prove boundary --resume \
    --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -ne 0 ]] && ok "silence does not authorize a boundary that proves nothing new" \
    || bad "an unmoved pin was accepted without the flag"
[[ "${OUT}" == *"--allow-no-pin-change"* ]] && ok "…and the refusal names the flag that would allow it" \
    || bad "the refusal does not mention the flag"

echo "── --help explains the two words the whole train turns on ──"
# An operator meeting this command needs to know what is being moved and what
# is being waited for. Both were jargon until now.
H="$("${TRAIN}" --help 2>&1)"
[[ "${H}" == *"The PIN is"* ]] && ok "--help says what a pin is" || bad "--help does not define the pin"
[[ "${H}" == *"The SOAK is"* ]] && ok "--help says what a soak is" || bad "--help does not define the soak"
# usage() prints a fixed line RANGE of the header. Grow the header without
# growing the range and the help silently loses its last lines — so assert the
# range still reaches the end.
[[ "${H}" == *"fault --resolved"* ]] \
    && ok "…and the range still reaches the last usage line" \
    || bad "--help is truncated: the sed range no longer covers the header"

# ── versions (ADR-028 D13) ──────────────────────────────────────────
tags_on() { git -C "${TMP}/w" tag --points-at "$1" | tr '\n' ' '; }
releases_on_main() { git -C "${TMP}/w" show origin/main:release/releases.json 2>/dev/null; }
proven() { jq '.boundary.phasesDone = ["branch","prove","main"]' "${TMP}/cfg/release-train.json" > "${TMP}/x" && mv "${TMP}/x" "${TMP}/cfg/release-train.json"; }

echo "── a boundary cuts the next minor into staging, as a tag ──"
make_train 3 2
# Production on the 2.0 line (past its tag, as on the real train), staging
# already numbered 2.1 — the shape the retro-tag left.
git -C "${TMP}/w" tag -a v2.0 -m "TAPPaaS 2.0" "origin/stable~1"
git -C "${TMP}/w" tag -a v2.1 -m "TAPPaaS 2.1" origin/staging
git -C "${TMP}/w" push -q origin v2.0 v2.1
# A ROADMAP.md and the real release/roadmap-cut.py on main, so the boundary cuts the roadmap
# the way it will in the repository: one ✅ row to move, one open row to stay.
mkdir -p "${TMP}/w/release"
cp "${HERE}/../../../../../release/roadmap-cut.py" "${TMP}/w/release/roadmap-cut.py"
cat > "${TMP}/w/ROADMAP.md" <<'EOF'
# TAPPaaS Roadmap

## At a glance

old table

## Wave 1 — the test wave

What it is for.

### G1.1 A group — Ease L · Risk L · done for 2.2: 1 · open: 1

Intent.

| # | Issue | Ease | Risk | Note |
|---|-------|:-:|:-:|------|
| ✅ #1 | the done thing | L | L | done |
| #2 | the open thing | L | L | open |

## Next release

<!-- next-release summary -->
The test release: the done thing.
<!-- /next-release summary -->

## Release 2.1 — staging 2026-09-25 · production at the next boundary

Tag `v2.1`.

## Release 2.0 — production 2026-07-21

Before.
EOF
git -C "${TMP}/w" add -A; git -C "${TMP}/w" commit -qm "docs: a roadmap"
git -C "${TMP}/w" push -q origin main; git -C "${TMP}/w" fetch -q origin
FAKE_NOW=1790000000 run status
[[ "${OUT}" == *"2.0+1"* && "${OUT}" == *" 2.1 "* ]] \
    && ok "status shows each channel's version (production is 2.0 plus one commit)" || bad "versions not shown: ${OUT}"
FAKE_NOW=1790000000 run init; proven
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume --dry-run
[[ "${OUT}" == *"tag it"*"v2.2"* ]] && ok "the plan names the version it will cut" || bad "plan without a version: ${OUT}"
[[ "${OUT}" == *"ROADMAP.md: 2.2: 1 row move"* ]] && ok "the dry run says what the ROADMAP.md cut would move" || bad "no roadmap cut in the plan: ${OUT}"
[[ "$(git -C "${TMP}/w" show origin/main:ROADMAP.md)" != *"## Release 2.2"* ]] && ok "…and changes nothing" || bad "a dry run cut the roadmap"
_main_before="$(git -C "${TMP}/w" rev-parse origin/main)"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume
[[ "${RC}" -eq 0 ]] && ok "the boundary runs" || bad "boundary failed: ${OUT}"
[[ "$(tags_on origin/staging)" == *"v2.2"* ]] && ok "staging's new revision is tagged v2.2" || bad "no v2.2 on staging: $(tags_on origin/staging)"
git -C "${TMP}/w" ls-remote --tags "${TMP}/origin" | grep -c 'refs/tags/v2.2$' >/dev/null \
    && ok "…and the tag is published" || bad "v2.2 not pushed"
_msg="$(git -C "${TMP}/w" tag -l --format='%(contents)' v2.2)"
[[ "${_msg}" == *"TAPPaaS 2.2"* && "${_msg}" == *"Cut into staging 2026-10-11"* && "${_msg}" == *"Previous:   v2.1"* ]] \
    && ok "the tag says when it was cut and what came before" || bad "tag message: ${_msg}"
( . "${HERE}/../../lib/verify-repo.sh"
  [[ "$(verify_tag_field "${TMP}/w" v2.2 tree-sha256)" == "$(verify_tree_sha256 "${TMP}/w" 'v2.2^{commit}')" ]] ) \
    && ok "…and carries the tree's SHA-256 (ADR-033 D3)" || bad "no or wrong tree-sha256: ${_msg}"
[[ "$(git -C "${TMP}/w" cat-file tag v2.2)" != *"SIGNATURE"* ]] \
    && ok "…unsigned, as the repository lists no signers" || bad "v2.2 signed without signers"
[[ "$(git -C "${TMP}/w" rev-parse origin/stable)" == "$(git -C "${TMP}/w" rev-parse 'v2.1^{commit}')" ]] \
    && ok "production now runs 2.1" || bad "production is not 2.1"
_r="$(releases_on_main)"
[[ "$(jq -r '.releases[] | select(.version=="2.2") | .staging' <<<"${_r}")" == "2026-10-11" ]] \
    && ok "release/releases.json on main records 2.2 entering staging" || bad "2.2 not recorded: ${_r}"
[[ "$(jq -r '.releases[] | select(.version=="2.1") | .production' <<<"${_r}")" == "2026-10-11" ]] \
    && ok "…and 2.1 reaching production" || bad "2.1 production not recorded: ${_r}"
git -C "${TMP}/w" show origin/main:RELEASES.md | grep -c '^| 2.2 | ' >/dev/null \
    && ok "RELEASES.md is rendered from it" || bad "RELEASES.md missing the row"
[[ "$(git -C "${TMP}/w" log -1 --format=%s origin/main)" == "chore(release): 2.2 to staging, 2.1 to production" ]] \
    && ok "one commit on main says what moved" || bad "record commit: $(git -C "${TMP}/w" log -1 --format=%s origin/main)"
[[ "$(git -C "${TMP}/w" rev-parse origin/main~1)" == "${_main_before}" ]] \
    && ok "…and it is the only thing added to main" || bad "main moved by more than the record"
# Recorded BEFORE main reached staging: the v2.2 tag holds its own record and roadmap.
_rm="$(git -C "${TMP}/w" show v2.2:ROADMAP.md)"
[[ "$(git -C "${TMP}/w" show v2.2:release/releases.json | jq -r '.releases[] | select(.version=="2.2") | .staging')" == "2026-10-11" ]] \
    && ok "the v2.2 tag already holds its own release record" || bad "v2.2 lacks its record"
[[ "${_rm}" == *"## Release 2.2 — staging 2026-10-11 · production at the next boundary"* ]] \
    && ok "…and its ROADMAP.md has a Release 2.2 section" || bad "no 2.2 section in v2.2: ${_rm}"
[[ "${_rm}" == *"The test release: the done thing."* ]] && ok "…summarised from Next release" || bad "the Next release text was not used"
[[ "$(sed -n '/^## Wave 1/,/^## Next release/p' <<< "${_rm}")" != *"the done thing"* && "${_rm}" == *"| #2 | the open thing"* ]] \
    && ok "the done row left the wave, the open one stayed" || bad "rows not moved: ${_rm}"
[[ "${_rm}" == *"### G1.1 A group — Ease L · Risk L · released: 1 · open: 1"* ]] \
    && ok "the group heading counts it as released" || bad "heading not recounted"
[[ "${_rm}" == *"## Release 2.1 — staging 2026-09-25 · production 2026-10-11"* ]] \
    && ok "2.1's section records it reached production" || bad "2.1 production date not written"
git -C "${TMP}/w" show origin/main:RELEASES.md | grep -c '^| 2.2 | `v2.2` |' >/dev/null \
    && ok "RELEASES.md names the tag while the commit cannot name itself" || bad "RELEASES.md 2.2 row: $(git -C "${TMP}/w" show origin/main:RELEASES.md | grep '^| 2.2')"
_st="${TMP}/cfg/release-train.json"
[[ "$(jq -r '.channels.staging.version, .channels.production.version, .lastBoundary.cut, .nextBoundary' "${_st}" | tr '\n' ' ')" \
   == "2.2 2.1 2.2 2026-10-25 " ]] && ok "the state file reads as versions and dates" || bad "state: $(jq -c . "${_st}")"
FAKE_NOW=$(( 1790000000 + 21*86400 )) run status
[[ "${OUT}" == *"cuts 2.3, 2.2 reaches production"* ]] && ok "status says what the next boundary will do" || bad "no next-boundary line: ${OUT}"
run releases
[[ "${OUT}" == *"2.2"*"2026-10-11"* && "${OUT}" == *"now: staging 2.2, production 2.1"* ]] \
    && ok "releases lists the history from main" || bad "releases: ${OUT}"

echo "── a resumed boundary numbers nothing twice ──"
jq '.boundary = {phasesDone: ["branch","prove","main","production","staging"], cut: "2.2", kind: "minor"}' "${_st}" > "${TMP}/x" && mv "${TMP}/x" "${_st}"
_main_before="$(git -C "${TMP}/w" rev-parse origin/main)"
FAKE_NOW=$(( 1790000000 + 34*86400 )) run boundary --resume
[[ "${RC}" -eq 0 ]] && ok "a resume after the tag runs" || bad "resume failed: ${OUT}"
[[ "$(tags_on origin/staging)" != *"v2.3"* ]] && ok "it does not cut another version" || bad "a resume cut v2.3"
[[ "$(git -C "${TMP}/w" rev-parse origin/main)" == "${_main_before}" ]] \
    && ok "…nor record the release again" || bad "the record was committed twice"

echo "── --major cuts the next major ──"
proven; jq '.boundary.cut = null | .boundary.kind = null' "${_st}" > "${TMP}/x" && mv "${TMP}/x" "${_st}"
echo more > "${TMP}/w/g"; git -C "${TMP}/w" add -A; git -C "${TMP}/w" commit -qm "c9"
git -C "${TMP}/w" push -q origin main; git -C "${TMP}/w" fetch -q origin
FAKE_NOW=$(( 1790000000 + 60*86400 )) run boundary --resume --major
[[ "$(tags_on origin/staging)" == *"v3.0"* ]] && ok "staging is cut as v3.0" || bad "no v3.0: ${OUT}"
[[ "$(releases_on_main | jq -r '.releases[] | select(.version=="3.0") | .kind')" == "major" ]] \
    && ok "…and recorded as a major" || bad "3.0 not recorded as major"
[[ "$(releases_on_main | jq -r '.releases[] | select(.version=="2.2") | .commit')" == "$(git -C "${TMP}/w" rev-parse --short=12 'v2.2^{commit}')" ]] \
    && ok "2.2's commit is filled in when it reaches production" || bad "2.2 commit: $(releases_on_main | jq -c '.releases[] | select(.version=="2.2")')"

echo "── the roadmap cut from Vikunja (ADR-053 D11): recorded, rehearsed, a fallback ──"
make_train 3 2
git -C "${TMP}/w" tag -a v2.0 -m "TAPPaaS 2.0" "origin/stable~1"
git -C "${TMP}/w" tag -a v2.1 -m "TAPPaaS 2.1" origin/staging
git -C "${TMP}/w" push -q origin v2.0 v2.1
mkdir -p "${TMP}/w/release"
cp "${HERE}/../../../../../release/roadmap-cut.py" "${TMP}/w/release/roadmap-cut.py"
# A stand-in for release/roadmap-generate.py: logs its arguments, fails on demand, and
# writes the file for a real cut (its own behaviour is test-roadmap-generate.sh's).
cat > "${TMP}/w/release/roadmap-public-seed.py" <<'PY'
import os, sys
open(os.environ["FAKE_GEN_LOG"], "a").write("seed " + " ".join(sys.argv[1:]) + "\n")
print("roadmap-public-seed: 0 created, 0 changed")
PY
cat > "${TMP}/w/release/roadmap-generate.py" <<'PY'
import os, sys
a = sys.argv[1:]
open(os.environ["FAKE_GEN_LOG"], "a").write(" ".join(a) + "\n")
if os.environ.get("FAKE_GEN_FAIL"):
    print("roadmap-generate: GET /projects: HTTP 401", file=sys.stderr); sys.exit(1)
v = a[a.index("--cut") + 1] if "--cut" in a else None
if "--check" in a:
    print("roadmap-generate: {}: 1 row moves into the release (1 group)".format(v) if v else "roadmap-generate: unchanged")
    sys.exit(0)
if "--public" in a:
    open(a[a.index("--file") + 1], "w").write("# Public roadmap\n\n{}\n".format(os.environ.get("FAKE_PUBLIC", "first")))
    print("roadmap-generate: wrote the public copy"); sys.exit(0)
open(a[a.index("--file") + 1], "w").write("# TAPPaaS Roadmap\n\n## Release {} — from Vikunja\n".format(v))
print("roadmap-generate: wrote it")
PY
printf '# TAPPaaS Roadmap\n\nthe hand-written file\n' > "${TMP}/w/ROADMAP.md"
git -C "${TMP}/w" add -A; git -C "${TMP}/w" commit -qm "docs: a roadmap and the generator"
git -C "${TMP}/w" push -q origin main; git -C "${TMP}/w" fetch -q origin
export FAKE_GEN_LOG="${TMP}/gen.log"; : > "${FAKE_GEN_LOG}"
printf 'tk_test\n' > "${TMP}/vk.token"
run roadmap-source
[[ "${OUT}" == *"roadmap source: roadmap-cut"* ]] && ok "the default roadmap source is roadmap-cut.py" || bad "default source: ${OUT}"
run roadmap-source vikunja http://vikunja.srvWork.internal:3456 "${TMP}/no-such.token"
[[ "${RC}" -ne 0 && ! -f "${TMP}/cfg/release-train.json" ]] && ok "an unreadable token file is refused, nothing recorded" \
    || bad "a missing token file was recorded: ${OUT}"
run roadmap-source vikunja http://vikunja.srvWork.internal:3456 "${TMP}/vk.token"
[[ "${RC}" -eq 0 && "$(jq -r '.roadmap.source, .roadmap.url, .roadmap.file' "${TMP}/cfg/release-train.json" | tr '\n' ' ')" \
   == "vikunja http://vikunja.srvWork.internal:3456 ROADMAP.md " ]] \
    && ok "roadmap-source vikunja is recorded after the generator read Vikunja" || bad "not recorded: ${OUT}"
[[ "$(head -1 "${FAKE_GEN_LOG}")" == *"--check"* && "$(head -1 "${FAKE_GEN_LOG}")" != *"--cut"* ]] \
    && ok "…the check when recording cuts nothing" || bad "recording ran: $(cat "${FAKE_GEN_LOG}")"
FAKE_NOW=1790000000 run init; proven
[[ "$(jq -r '.roadmap.source' "${TMP}/cfg/release-train.json")" == "vikunja" ]] \
    && ok "init keeps the recorded roadmap source" || bad "init dropped it: $(cat "${TMP}/cfg/release-train.json")"
: > "${FAKE_GEN_LOG}"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run roadmap-source check
[[ "${RC}" -eq 0 && "${OUT}" == *"ROADMAP.md (Vikunja): 2.2: 1 row moves"* && "$(cat "${FAKE_GEN_LOG}")" == *"--cut 2.2 "*"--check"* ]] \
    && ok "roadmap-source check rehearses the next cut with --check" || bad "check: ${OUT} / $(cat "${FAKE_GEN_LOG}")"
[[ "$(cat "${FAKE_GEN_LOG}")" == *"--token-file ${TMP}/vk.token"* && "$(cat "${FAKE_GEN_LOG}")" == *"--url http://vikunja.srvWork.internal:3456"* ]] \
    && ok "…with the recorded URL and token file" || bad "args: $(cat "${FAKE_GEN_LOG}")"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume --dry-run
[[ "${OUT}" == *"ROADMAP.md (Vikunja): 2.2: 1 row moves"* ]] && ok "the dry run's plan shows the Vikunja cut" || bad "plan: ${OUT}"
[[ "$(git -C "${TMP}/w" show origin/main:ROADMAP.md)" == *"the hand-written file"* ]] && ok "…and changes nothing" || bad "a dry run changed the roadmap"
_main_before="$(git -C "${TMP}/w" rev-parse origin/main)"
export FAKE_GEN_FAIL=1
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume
unset FAKE_GEN_FAIL
[[ "${RC}" -ne 0 && "$(git -C "${TMP}/w" rev-parse origin/main)" == "${_main_before}" ]] \
    && ok "a Vikunja cut that fails stops the boundary before anything reaches main" || bad "failed cut went on: ${OUT}"
[[ "${OUT}" == *"roadmap-source roadmap-cut, then boundary --resume"* ]] && ok "…and names the fallback" || bad "no fallback named: ${OUT}"
[[ -z "$(git -C "${TMP}/w" status --porcelain)" ]] && ok "…and leaves the checkout clean for the resume" \
    || bad "the failed cut left changes: $(git -C "${TMP}/w" status --porcelain)"
: > "${FAKE_GEN_LOG}"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume
[[ "${RC}" -eq 0 ]] && ok "the resumed boundary runs with the Vikunja cut" || bad "boundary failed: ${OUT}"
[[ "$(cat "${FAKE_GEN_LOG}")" == *"--cut 2.2 --date 2026-10-11 --promoted 2.1"* ]] \
    && ok "…cutting 2.2 in Vikunja, 2.1 reaching production" || bad "cut args: $(cat "${FAKE_GEN_LOG}")"
[[ "$(git -C "${TMP}/w" show v2.2:ROADMAP.md)" == *"## Release 2.2 — from Vikunja"* ]] \
    && ok "…and v2.2 holds the generated ROADMAP.md" || bad "v2.2 roadmap: $(git -C "${TMP}/w" show v2.2:ROADMAP.md)"
[[ "${OUT}" == *"no public roadmap recorded: "*"roadmap-publish setup"* ]] \
    && ok "…and says the public roadmap is not recorded, without failing" || bad "no public-roadmap warning: ${OUT}"
git init -q --bare -b main "${TMP}/doc.git"
git clone -q "${TMP}/doc.git" "${TMP}/docw" 2>/dev/null
mkdir -p "${TMP}/docw/roadmap"; printf '# Public roadmap\n\nold\n' > "${TMP}/docw/roadmap/ROADMAP.public.md"
git -C "${TMP}/docw" add -A; git -C "${TMP}/docw" commit -qm "docs: the site"; git -C "${TMP}/docw" push -q origin HEAD:main
printf 'fj_test\n' > "${TMP}/fj.token"
run roadmap-publish setup "${TMP}/doc.git" https://forge.example "${TMP}/no-such.token" 1007
[[ "${RC}" -ne 0 && "$(jq -r '.roadmap.public // "none"' "${TMP}/cfg/release-train.json")" == "none" ]] \
    && ok "roadmap-publish setup refuses an unreadable token file" || bad "setup took a missing token: ${OUT}"
run roadmap-publish setup "${TMP}/doc.git" https://forge.example "${TMP}/fj.token" 1007
[[ "${RC}" -eq 0 && "$(jq -r '.roadmap.public.codebergLast, .roadmap.source' "${TMP}/cfg/release-train.json" | tr '\n' ' ')" == "1007 vikunja " ]] \
    && ok "roadmap-publish setup is recorded beside the vikunja source" || bad "setup: ${OUT}"
: > "${FAKE_GEN_LOG}"
run roadmap-publish --dry-run
[[ "${RC}" -eq 0 && "${OUT}" == *"would change"* && "$(git -C "${TMP}/doc.git" show main:roadmap/ROADMAP.public.md)" == *"old"* ]] \
    && ok "a dry run says the published roadmap would change and pushes nothing" || bad "dry run: ${OUT}"
[[ "$(cat "${FAKE_GEN_LOG}")" == *"seed "*"--forgejo-url https://forge.example"*"--codeberg-last 1007"*"--dry-run"* ]] \
    && ok "…seeding the public list with --dry-run" || bad "seed args: $(cat "${FAKE_GEN_LOG}")"
run roadmap-publish
[[ "${RC}" -eq 0 && "$(git -C "${TMP}/doc.git" show main:roadmap/ROADMAP.public.md)" == *"first"* ]] \
    && ok "roadmap-publish pushes the generated public roadmap" || bad "publish: ${OUT}"
[[ "$(git -C "${TMP}/doc.git" log -1 --format=%s main)" == "docs(roadmap): publish the 2.2 cut from Vikunja" ]] \
    && ok "…with the cut in its commit message" || bad "message: $(git -C "${TMP}/doc.git" log -1 --format=%s main)"
run roadmap-publish
[[ "${RC}" -eq 0 && "${OUT}" == *"already current"* ]] && ok "a second run finds it current" || bad "rerun: ${OUT}"
run roadmap-source vikunja http://vikunja.srvWork.internal:3456 "${TMP}/vk.token"
[[ "$(jq -r '.roadmap.public.repo' "${TMP}/cfg/release-train.json")" == "${TMP}/doc.git" ]] \
    && ok "recording the vikunja source again keeps the public roadmap" || bad "public lost: $(cat "${TMP}/cfg/release-train.json")"
run roadmap-publish --clear
[[ "$(jq -r '.roadmap.public // "none"' "${TMP}/cfg/release-train.json")" == "none" ]] && ok "roadmap-publish --clear forgets it" || bad "clear: ${OUT}"
run roadmap-source roadmap-cut
[[ "$(jq -r '.roadmap // "none"' "${TMP}/cfg/release-train.json")" == "none" ]] \
    && ok "roadmap-source roadmap-cut goes back to roadmap-cut.py" || bad "still recorded: $(cat "${TMP}/cfg/release-train.json")"
OUT="$(TAPPAAS_ROADMAP_SOURCE=vikunja TAPPAAS_ROADMAP_URL=http://x:3456 TAPPAAS_CONFIG_DIR="${TMP}/cfg" TAPPAAS_REPO_DIR="${TMP}/w" "${TRAIN}" roadmap-source 2>&1)"
[[ "${OUT}" == *"roadmap source: vikunja — http://x:3456"*"(from TAPPAAS_ROADMAP_SOURCE)"* ]] \
    && ok "TAPPAAS_ROADMAP_SOURCE overrides the recorded source" || bad "env override: ${OUT}"
H="$("${TRAIN}" --help 2>&1)"
[[ "${H}" == *"roadmap-source"* ]] && ok "--help lists roadmap-source" || bad "--help lacks roadmap-source"
unset FAKE_GEN_LOG

echo "── a rehearsal numbers nothing ──"
make_train 3 2
git -C "${TMP}/w" tag -a v2.1 -m "TAPPaaS 2.1" origin/staging; git -C "${TMP}/w" push -q origin v2.1
FAKE_NOW=1790000000 run init; proven
_main_before="$(git -C "${TMP}/w" rev-parse origin/main)"
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume --staging-branch rehearse-staging --production-branch rehearse-prod
[[ "${RC}" -eq 0 && -z "$(git -C "${TMP}/w" tag -l 'v2.2')" ]] && ok "no tag from a rehearsal" || bad "a rehearsal tagged: ${OUT}"
[[ "$(git -C "${TMP}/w" rev-parse origin/main)" == "${_main_before}" ]] && ok "…and no record on main" || bad "a rehearsal wrote the record"

echo "── patch: an urgent fix is numbered MAJOR.MINOR.N (ADR-028 D12) ──"
make_train 3 2
git -C "${TMP}/w" tag -a v2.0 -m "TAPPaaS 2.0" origin/stable
git -C "${TMP}/w" tag -a v2.1 -m "TAPPaaS 2.1" origin/staging; git -C "${TMP}/w" push -q origin v2.0 v2.1
FAKE_NOW=1790000000 run init
# D12: the fix is authored off staging's tip, then merged into main.
git -C "${TMP}/w" checkout -q -b fix origin/staging
echo fixed > "${TMP}/w/fix"; git -C "${TMP}/w" add -A; git -C "${TMP}/w" commit -qm "fix: grafana can read its secrets"
_fix="$(git -C "${TMP}/w" rev-parse HEAD)"
git -C "${TMP}/w" checkout -q main
run patch staging "${_fix}" --why "service down: grafana"
[[ "${RC}" -ne 0 && "${OUT}" == *"not on main"* ]] && ok "a fix not yet on main is refused" || bad "accepted a fix off main: ${OUT}"
git -C "${TMP}/w" merge -q --no-edit "${_fix}"; git -C "${TMP}/w" push -q origin main; git -C "${TMP}/w" fetch -q origin
run patch staging "${_fix}"
[[ "${RC}" -ne 0 && "${OUT}" == *"--why"* ]] && ok "a patch without a reason is refused" || bad "no --why accepted: ${OUT}"
run patch staging "${_fix}" --why "it is finished"
[[ "${RC}" -ne 0 && "${OUT}" == *"must start with the urgent-fix case"* ]] && ok "a reason that names no D12 case is refused (#746)" || bad "a reason without a clause accepted: ${OUT}"
run patch production "${_fix}" --why "disruption: a nightly check fails"
[[ "${RC}" -ne 0 && "${OUT}" == *"must start with the urgent-fix case"* ]] && ok "production refuses a disruption — staging's case only (D12)" || bad "production took disruption: ${OUT}"
run patch staging "${_fix}" --why "disruption: a nightly check fails" --dry-run
[[ "${RC}" -eq 0 ]] && ok "staging takes a disruption the boundary would carry on (D12)" || bad "staging refused disruption: ${OUT}"
run patch production "${_fix}" --why "service down: grafana"
[[ "${RC}" -ne 0 && "${OUT}" == *"ahead of staging"* ]] && ok "production may not get ahead of staging" || bad "production overtook staging: ${OUT}"
FAKE_NOW=$(( 1790000000 + 3*86400 )) run patch staging "${_fix}" --why "service down: grafana"
[[ "${RC}" -eq 0 ]] && ok "the staging patch runs" || bad "patch failed: ${OUT}"
[[ "$(git -C "${TMP}/w" rev-parse origin/staging)" == "${_fix}" ]] && ok "staging moved onto the fix, and only the fix" || bad "staging not at the fix"
[[ "$(tags_on "${_fix}")" == *"v2.1.1"* ]] && ok "the fix is v2.1.1" || bad "no v2.1.1: $(tags_on "${_fix}")"
[[ "$(releases_on_main | jq -r '.releases[] | select(.version=="2.1.1") | "\(.kind) \(.channel) \(.staging)"')" == "patch staging 2026-09-24" ]] \
    && ok "the record names it an urgent fix, with the date" || bad "patch not recorded: $(releases_on_main)"
[[ "$(jq -r '.expedited[0].why' "${TMP}/cfg/release-train.json")" == "service down: grafana" ]] \
    && ok "the site records that it carries an expedited fix (D12)" || bad "expedited not recorded"
FAKE_NOW=$(( 1790000000 + 3*86400 )) run status
[[ "${OUT}" == *"carrying an urgent fix: 2.1.1 on staging"* ]] && ok "status says so" || bad "status silent about the fix: ${OUT}"
run patch staging "${_fix}" --why "service down: again"
[[ "${RC}" -ne 0 && "${OUT}" == *"already at"* ]] && ok "the same patch twice is refused" || bad "re-patch accepted"
# A commit that does not build on the channel's tip would rewind or fork it.
run patch production "$(git -C "${TMP}/w" rev-parse origin/stable~1)" --why "security: x"
[[ "${RC}" -ne 0 && "${OUT}" == *"does not build on"* ]] && ok "a commit behind the channel is refused" || bad "accepted a commit behind stable: ${OUT}"
# D12: the site patched in place — a dirty checkout — is said by status (#746).
echo "patched in place" >> "${TMP}/w/fix"
FAKE_NOW=$(( 1790000000 + 3*86400 )) run status
[[ "${OUT}" == *"uncommitted changes in 1 file(s)"* ]] && ok "status reports a checkout patched in place" || bad "status silent about a dirty checkout: ${OUT}"
git -C "${TMP}/w" checkout -q -- fix
# The next boundary promotes the fix with everything else and says it supersedes it.
proven
FAKE_NOW=$(( 1790000000 + 20*86400 )) run boundary --resume
[[ "${OUT}" == *"supersedes the urgent fixes 2.1.1"* ]] && ok "the boundary says which urgent fixes it supersedes" || bad "boundary silent about 2.1.1: ${OUT}"
[[ "$(releases_on_main | jq -c '[.releases[] | select(.supersedes) | .supersedes[]]')" == '["2.1.1"]' ]] \
    && ok "…and its record names them" || bad "no supersedes in the record: $(releases_on_main)"
[[ "$(jq -c '.expedited // []' "${TMP}/cfg/release-train.json")" == "[]" ]] && ok "…and the site no longer carries them" || bad "expedited survived the boundary"

echo "── patch production: the documented route, staging first ──"
make_train 3 2
git -C "${TMP}/w" tag -a v2.0 -m "TAPPaaS 2.0" origin/stable
git -C "${TMP}/w" tag -a v2.1 -m "TAPPaaS 2.1" origin/staging; git -C "${TMP}/w" push -q origin v2.0 v2.1
FAKE_NOW=1790000000 run init
git -C "${TMP}/w" checkout -q -b hf origin/stable
echo cve > "${TMP}/w/cve"; git -C "${TMP}/w" add -A; git -C "${TMP}/w" commit -qm "fix: the CVE"
_F="$(git -C "${TMP}/w" rev-parse HEAD)"
git -C "${TMP}/w" checkout -q -b hf-staging origin/staging; git -C "${TMP}/w" merge -q --no-ff --no-edit hf
_M="$(git -C "${TMP}/w" rev-parse HEAD)"
git -C "${TMP}/w" checkout -q main; git -C "${TMP}/w" merge -q --no-ff --no-edit hf-staging
git -C "${TMP}/w" push -q origin main; git -C "${TMP}/w" fetch -q origin
FAKE_NOW=$(( 1790000000 + 2*86400 )) run patch staging "${_M}" --why "security: CVE-2026-0001"
[[ "${RC}" -eq 0 && "$(tags_on "${_M}")" == *"v2.1.1"* ]] && ok "staging takes the merge as v2.1.1" || bad "staging patch: ${OUT}"
FAKE_NOW=$(( 1790000000 + 2*86400 )) run patch production "${_F}" --why "security: CVE-2026-0001"
[[ "${RC}" -eq 0 && "$(tags_on "${_F}")" == *"v2.0.1"* ]] && ok "then production takes the fix alone as v2.0.1" || bad "production patch: ${OUT}"
[[ "$(git -C "${TMP}/w" rev-list --count "v2.0..origin/stable")" == "1" ]] && ok "production moved by exactly the fix" || bad "production moved by more"
git -C "${TMP}/w" merge-base --is-ancestor origin/stable origin/staging && git -C "${TMP}/w" merge-base --is-ancestor origin/staging origin/main \
    && ok "stable ⊆ staging ⊆ main still holds" || bad "the patch broke the ancestry"
[[ "$(releases_on_main | jq -r '.releases[] | select(.version=="2.0.1") | .production')" == "2026-09-23" ]] \
    && ok "the record dates production's fix" || bad "2.0.1 not recorded: $(releases_on_main)"

echo "── deployed drift: what runs against what the checkout declares (ADR-028 D12, #746) ──"
DD_LIB="${HERE}/../../lib/deployed-drift.sh"
if [[ ! -r "${DD_LIB}" ]]; then
    bad "deployed-drift.sh not found beside the suite"
else
    . "${DD_LIB}"
    D="${TMP}/dd"; mkdir -p "${D}/r/src/m" "${D}/bin"
    git -C "${D}/r" init -q; git -C "${D}/r" config user.email t@t; git -C "${D}/r" config user.name t
    echo 'echo v1' > "${D}/r/src/m/tool.sh"; git -C "${D}/r" add -A; git -C "${D}/r" commit -qm one
    cp "${D}/r/src/m/tool.sh" "${D}/bin/tool.sh"; ln -s "${D}/r/src/m/tool.sh" "${D}/bin/linked.sh"
    [[ -z "$(deployed_drift "${D}/r" "${D}/bin")" ]] && ok "a copy equal to its source and a link: nothing to say" || bad "clean state reported: $(deployed_drift "${D}/r" "${D}/bin")"
    echo 'echo hotfix' > "${D}/bin/tool.sh"
    [[ "$(deployed_drift "${D}/r" "${D}/bin")" == *"tool.sh differs from"* ]] && ok "a copy patched in ~/bin is reported" || bad "edited copy not reported"
    cp "${D}/r/src/m/tool.sh" "${D}/bin/tool.sh"; echo 'echo x' > "${D}/bin/orphan.sh"
    [[ "$(deployed_drift "${D}/r" "${D}/bin")" == *"orphan.sh is a plain file with no source"* ]] && ok "a plain file with no source is reported" || bad "orphan not reported"
    rm -f "${D}/bin/orphan.sh"; echo 'echo v2' > "${D}/r/src/m/tool.sh"
    [[ "$(deployed_drift "${D}/r" "${D}/bin")" == *"uncommitted changes in 1 file(s)"* ]] && ok "a checkout edited in place is reported" || bad "dirty checkout not reported"
    [[ "$(deployed_drift "${D}/r" "${D}/nobin"; echo "rc=$?")" == *"rc=0"* ]] && ok "it reports, never fails" || bad "deployed_drift failed"
fi

echo "── channels.json: a repository says which branch is which channel (D11) ──"
CL_LIB="${HERE}/../../lib/channels-lib.sh"
if [[ ! -r "${CL_LIB}" ]]; then
    bad "channels-lib.sh not found beside the suite"
else
    . "${CL_LIB}"
    mkdir -p "${TMP}/decl" "${TMP}/undecl"
    printf '%s\n' '{"_README":"x","production":["stable"],"staging":["staging"],"unstable":["main"]}' \
        > "${TMP}/decl/channels.json"

    [[ "$(channel_branches "${TMP}/decl" production)" == "stable" ]] \
        && ok "a channel resolves to its branch" || bad "channel_branches wrong"
    [[ "$(branch_channel "${TMP}/decl" stable)" == "production" ]] \
        && ok "a branch resolves to its channel" || bad "branch_channel wrong"
    # The rule that keeps this safe: anything unlisted is unstable, never
    # production. A pin branch must not read as a release channel.
    [[ "$(branch_channel "${TMP}/decl" pin/2026-w39)" == "unstable" ]] \
        && ok "an unlisted branch is unstable, not production" || bad "unlisted branch misclassified"
    # Keys beginning with _ are prose, not channels.
    [[ "$(branch_channel "${TMP}/decl" _README)" == "unstable" ]] \
        && ok "…and a _README key is not a channel" || bad "_README treated as a channel"

    channel_matches "${TMP}/decl" stable production \
        && ok "stable matches production" || bad "stable should match production"
    channel_matches "${TMP}/decl" main production \
        && bad "main must NOT match production" || ok "main does not match production"

    # Undeclared is distinguishable from unstable: "nobody said" is what the
    # warning is about, and a repository that promises nothing never matches.
    channels_declared "${TMP}/undecl" && bad "an empty dir read as declared" \
        || ok "a repository without channels.json reads as undeclared"
    [[ -z "$(branch_channel "${TMP}/undecl" main)" ]] \
        && ok "…and returns nothing, so callers can tell it from 'unstable'" \
        || bad "undeclared repo answered as if it had declared"
    channel_matches "${TMP}/undecl" stable production \
        && bad "an undeclared repo matched a channel" || ok "…and never matches a channel"

    # Malformed JSON must read as undeclared, not crash a status run.
    printf '%s\n' '{ this is not json' > "${TMP}/undecl/channels.json"
    [[ -z "$(branch_channel "${TMP}/undecl" main)" ]] \
        && ok "unreadable channels.json reads as undeclared" || bad "malformed json was trusted"
    rm -f "${TMP}/undecl/channels.json"

    # site_repos must yield every registered repository, not just TAPPaaS.
    printf '%s\n' '{"repositories":[{"name":"TAPPaaS","branch":"main","path":"/a"},{"name":"Community","branch":"main","path":"/b"}]}' \
        > "${TMP}/site-two.json"
    [[ "$(site_repos "${TMP}/site-two.json" | wc -l | tr -d ' ')" == "2" ]] \
        && ok "every registered repository is returned, not only TAPPaaS" \
        || bad "site_repos did not return both repositories"
fi

echo "── a repository with no branch for the channel is its own case ──"
# A site on `production` tracking a repo that only ever cut `main`. The
# operator cannot fix this by switching branches — there is nothing to switch
# to — so it must not be reported as "you are on the wrong branch".
printf '%s\n' '{"unstable":["main"]}' > "${TMP}/decl/only-unstable.json"
mkdir -p "${TMP}/nobranch" && cp "${TMP}/decl/only-unstable.json" "${TMP}/nobranch/channels.json"
channels_declared "${TMP}/nobranch" \
    && ok "it IS declared — this is not the undeclared case" || bad "should read as declared"
[[ -z "$(channel_branches "${TMP}/nobranch" production)" ]] \
    && ok "…and offers no branch for production" || bad "production resolved to something"
[[ "$(branch_channel "${TMP}/nobranch" main)" == "unstable" ]] \
    && ok "…while its main is honestly unstable" || bad "main misclassified"
channel_matches "${TMP}/nobranch" main production \
    && bad "main matched production" || ok "…so a production site cannot claim it"

echo "── this repository declares its own channels ──"
# The file the rest of this depends on: if it goes missing, every site tracking
# TAPPaaS silently reads as unstable.
_CJ="${HERE}/../../../../../channels.json"
if [[ -r "${_CJ}" ]]; then
    ok "channels.json exists at the repository root"
    [[ "$(jq -r '.production[0]' "${_CJ}")" == "stable" ]] \
        && ok "…and names stable as production" || bad "production is not stable"
    [[ "$(jq -r '.unstable[0]' "${_CJ}")" == "main" ]] \
        && ok "…and main as unstable" || bad "unstable is not main"
else
    bad "channels.json missing from the repository root (${_CJ})"
fi

echo "── signed release tags (ADR-033 D1) ──"
make_train 3 2
git -C "${TMP}/w" tag -a v2.0 -m "TAPPaaS 2.0" origin/stable
git -C "${TMP}/w" tag -a v2.1 -m "TAPPaaS 2.1" origin/staging; git -C "${TMP}/w" push -q origin v2.0 v2.1
FAKE_NOW=1790000000 run init
ssh-keygen -q -t ed25519 -N '' -C rm -f "${TMP}/rm" </dev/null
git -C "${TMP}/w" checkout -q -b fix2 origin/staging
mkdir -p "${TMP}/w/.tappaas"
printf 'rm@x namespaces="git" %s\n' "$(cut -d' ' -f1-2 "${TMP}/rm.pub")" > "${TMP}/w/.tappaas/allowed_signers"
echo fixed > "${TMP}/w/fix"; git -C "${TMP}/w" add -A; git -C "${TMP}/w" commit -qm "fix: x, and the signers"
_fix="$(git -C "${TMP}/w" rev-parse HEAD)"
git -C "${TMP}/w" checkout -q main; git -C "${TMP}/w" merge -q --no-edit "${_fix}"
git -C "${TMP}/w" push -q origin main; git -C "${TMP}/w" fetch -q origin
FAKE_NOW=$(( 1790000000 + 3*86400 )) run patch staging "${_fix}" --why "service down: x"
[[ "${RC}" -ne 0 && "${OUT}" == *"must be signed"* ]] && ok "a repository with signers refuses an unsigned tag" || bad "no refusal without a key: ${OUT}"
[[ -z "$(git -C "${TMP}/w" tag -l v2.1.1)" ]] && ok "…and cuts nothing" || bad "an unsigned v2.1.1 was cut"
[[ "$(git -C "${TMP}/w" rev-parse origin/staging)" != "${_fix}" ]] && ok "…before staging moves" || bad "staging moved without a tag"
ssh-keygen -q -t ed25519 -N '' -C other -f "${TMP}/other" </dev/null
git -C "${TMP}/w" config user.signingkey "${TMP}/other"
FAKE_NOW=$(( 1790000000 + 3*86400 )) run patch staging "${_fix}" --why "service down: x"
[[ "${RC}" -ne 0 && "${OUT}" == *"does not list it as valid today"* ]] && ok "a key the repository does not list (or lists as expired or revoked) is refused" || bad "unlisted key accepted: ${OUT}"
[[ "$(git -C "${TMP}/w" rev-parse origin/staging)" != "${_fix}" ]] && ok "…before staging moves" || bad "staging moved with an unusable key"
git -C "${TMP}/w" config user.signingkey "${TMP}/rm"
FAKE_NOW=$(( 1790000000 + 3*86400 )) run patch staging "${_fix}" --why "service down: x"
[[ "${RC}" -eq 0 ]] && ok "with a key configured the patch runs" || bad "signed patch failed: ${OUT}"
( . "${HERE}/../../lib/verify-repo.sh"
  verify_target "${TMP}/w" "${_fix}" "${_fix}" >/dev/null && [[ "${VERIFY_TAG}" == v2.1.1 ]] ) \
    && ok "v2.1.1 verifies: signed by a listed key, tree hash matches" || bad "v2.1.1 does not verify"
git -C "${TMP}/w" ls-remote --tags "${TMP}/origin" | grep -c 'refs/tags/v2.1.1$' >/dev/null && ok "…and is published" || bad "v2.1.1 not pushed"
git -C "${TMP}/w" config --unset user.signingkey

# The publish job moves published/* tags on the forge (forge-publish.sh): the
# status fetch must take the moved tag, not fail and fall back to stale refs.
make_train 2 2
git -C "${TMP}/w" tag published/public HEAD~4; git -C "${TMP}/w" push -q origin refs/tags/published/public
git -C "${TMP}/w" tag -f published/public HEAD~4 >/dev/null
git -C "${TMP}/w" push -q --force origin "$(git -C "${TMP}/w" rev-parse HEAD~2):refs/tags/published/public"
OUT="$(TAPPAAS_REPO_DIR="${TMP}/w" TAPPAAS_CONFIG_DIR="${TMP}/cfg" TAPPAAS_BIN_DIR="${TMP}/bin" "${TRAIN}" status 2>&1)"
[[ "${OUT}" != *"could not reach the forge"* ]] && ok "a published/* tag moved on the forge does not fail the status fetch" || bad "moved published tag failed the fetch: ${OUT}"
[[ "$(git -C "${TMP}/w" rev-parse 'published/public^{commit}')" == "$(git -C "${TMP}/w" rev-parse HEAD~2)" ]] && ok "…and the local marker follows the forge" || bad "local published/public not updated"

echo "── summary: ${PASS} pass, ${FAIL} fail ──"
[[ "${FAIL}" -eq 0 ]]
