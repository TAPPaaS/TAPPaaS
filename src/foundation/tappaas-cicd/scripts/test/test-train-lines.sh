#!/usr/bin/env bash
#
# test-train-lines.sh — a release's two patch lines (ADR-048 D2–D4, D8).
#
# A rehearsal on throwaway repositories: two releases in service, marked and
# unmarked commits on main, patch-day onto both subscriber lines, the gates,
# sign-day, the 14-day port, an expedited fix, and the shapes the check must
# stop (a commit pushed straight onto a line, a port that changes rel's tree).
# Nothing here touches a site or a forge.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TRAIN="${HERE}/../tappaas-train.sh"
[[ -x "${TRAIN}" ]] || { echo "tappaas-train.sh not found beside this suite — cannot run here."; exit 77; }
command -v jq >/dev/null 2>&1 || { echo "jq not found — cannot run here."; exit 77; }

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/lines.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT INT TERM
export GIT_CONFIG_GLOBAL="${TMP}/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --file "${GIT_CONFIG_GLOBAL}" user.email t@t
git config --file "${GIT_CONFIG_GLOBAL}" user.name t
git config --file "${GIT_CONFIG_GLOBAL}" init.defaultBranch main
git config --file "${GIT_CONFIG_GLOBAL}" core.hooksPath /dev/null

O="${TMP}/origin"; W="${TMP}/w"; S="${TMP}/site"
mkdir -p "${TMP}/cfg"
export TAPPAAS_CONFIG_DIR="${TMP}/cfg" TAPPAAS_REPO_DIR="${S}" TAPPAAS_BIN_DIR="${TMP}/bin"
NOW="$(date -u +%s)"
train() { "${TRAIN}" "$@" 2>&1; }
at_day() { TAPPAAS_TRAIN_NOW=$(( NOW + $1 * 86400 )) "${TRAIN}" "${@:2}" 2>&1; }

commit() {   # <file> <content> <subject> [<body>]
    mkdir -p "$(dirname "${W}/$1")"; echo "$2" > "${W}/$1"; git -C "${W}" add -A
    if [[ -n "${4:-}" ]]; then git -C "${W}" commit -qm "$3" -m "$4"; else git -C "${W}" commit -qm "$3"; fi
    git -C "${W}" rev-parse HEAD
}
push_main() { git -C "${W}" push -q origin main; }

# ── the repository: 2.4 on stable, 2.5 on staging ───────────────────
git init -q --bare "${O}"
git clone -q "${O}" "${W}" 2>/dev/null
git -C "${W}" checkout -q -B main
commit README "r" "docs: start" >/dev/null
commit app/a "a1" "feat(app): a" >/dev/null
git -C "${W}" tag -a v2.4 -m "TAPPaaS 2.4"
git -C "${W}" branch -f stable HEAD
commit app/b "b1" "feat(app): b" >/dev/null
git -C "${W}" tag -a v2.5 -m "TAPPaaS 2.5"
git -C "${W}" branch -f staging HEAD
commit app/c "c1" "feat(app): c after the cut" >/dev/null
git -C "${W}" push -q origin main staging stable --tags
git clone -q "${O}" "${S}" 2>/dev/null

echo "== line open"
out="$(train line open 2.4)"; [[ $? == 0 ]] && ok "2.4 lines open" || bad "line open 2.4: ${out}"
out="$(train line open 2.5)"; [[ $? == 0 ]] && ok "2.5 lines open" || bad "line open 2.5: ${out}"
[[ "$(git -C "${O}" rev-parse rel/2.4)" == "$(git -C "${O}" rev-parse 'v2.4^{commit}')" ]] && ok "rel/2.4 starts at v2.4" || bad "rel/2.4 not at v2.4"
git -C "${O}" log -1 --format=%B sub/2.4 | grep '^Patches-from: ' >/dev/null && ok "sub/2.4 starts with the marker" || bad "no marker on sub/2.4"
out="$(train line open 2.4)"; [[ $? != 0 ]] && ok "a line is opened once" || bad "line open 2.4 twice was accepted"
out="$(train embargo-check)"; [[ $? == 0 ]] && ok "fresh lines agree" || bad "fresh lines: ${out}"
out="$(train patch-day)"; grep -q "no new patch" <<<"${out}" && ok "nothing on main yet" || bad "patch-day on a quiet main: ${out}"

echo "== patch-scope (D2)"
F_DATA="$(commit app/a "a2" "fix(app): a loses data" "Patch: data")"
F_PLAIN="$(commit app/b "b2" "fix(app): wording")"
F_FEAT="$(commit app/d "d1" "feat(app): d")"
F_BOGUS="$(commit app/e "e1" "fix(app): e" "Patch: urgent")"
F_PIN="$(commit pins/img "1.2.4" "build(pin): img 1.2.3 → 1.2.4")"
F_MIG="$(commit app/migrations/001 "m" "fix(app): migrate" "Patch: service")"
F_VEX="$(commit app/vex.json '{"r":1}' "chore(vex): app records")"
F_MOD="$(commit src/apps/newmod/newmod.json '{}' "fix(newmod): add" "Patch: operation")"
F_FEATP="$(commit app/f "f1" "feat(app): f" "Patch: security")"
push_main; git -C "${S}" fetch -q origin
sc() { (cd "${S}" && "${TRAIN}" patch-scope "$1" >/dev/null 2>&1); echo $?; }
[[ "$(sc "${F_DATA}")" == 0 ]] && ok "fix + Patch: data qualifies" || bad "fix + Patch: data"
[[ "$(sc "${F_PIN}")" == 0 ]]  && ok "build(pin) qualifies" || bad "build(pin)"
[[ "$(sc "${F_VEX}")" == 0 ]]  && ok "chore(vex) qualifies" || bad "chore(vex)"
[[ "$(sc "${F_PLAIN}")" == 3 ]] && ok "an unmarked fix waits for the release" || bad "unmarked fix: $(sc "${F_PLAIN}")"
[[ "$(sc "${F_FEAT}")" == 3 ]] && ok "a feat waits for the release" || bad "feat: $(sc "${F_FEAT}")"
[[ "$(sc "${F_BOGUS}")" == 1 ]] && ok "an unknown Patch: value is refused" || bad "Patch: urgent"
[[ "$(sc "${F_MIG}")" == 1 ]] && ok "a migration is refused" || bad "migration"
[[ "$(sc "${F_MOD}")" == 1 ]] && ok "a new module is refused" || bad "new module"
[[ "$(sc "${F_FEATP}")" == 1 ]] && ok "Patch: on a feat is refused" || bad "Patch: on feat"

echo "== patch-day onto both lines (D4)"
out="$(train patch-day)"
grep -q "2.4: 3 patch" <<<"${out}" && grep -q "2.5: 3 patch" <<<"${out}" && ok "three patches for each line" || bad "patch-day: ${out}"
grep -q "refused" <<<"${out}" && ok "marked-but-refused commits are reported" || bad "no refusal reported"
grep -q "\[pin\] build(pin)" <<<"${out}" && ok "a pin move without a trailer is routine" || bad "pin kind: ${out}"
n="$(git -C "${O}" rev-list --count --no-merges rel/2.4..sub/2.4)"; [[ "${n}" == 4 ]] && ok "sub/2.4 = marker + 3" || bad "sub/2.4 has ${n} commits past rel"
git -C "${O}" log --format=%B sub/2.4 | grep "cherry picked from commit ${F_DATA}" >/dev/null && ok "provenance recorded with -x" || bad "no -x trailer"
out="$(train patch-day)"; grep -q "no new patch" <<<"${out}" && ok "a second patch-day takes nothing twice" || bad "second patch-day: ${out}"
out="$(train embargo-check)"; [[ $? == 0 ]] && grep -q "3 under embargo" <<<"${out}" && ok "check: 3 under embargo" || bad "check after patch-day: ${out}"

echo "== publishable (D3 rule 7)"
(cd "${S}" && "${TRAIN}" embargo-check --publishable origin/main >/dev/null 2>&1) && bad "main (holding embargoed fixes) is publishable" || ok "main is held back"
(cd "${S}" && "${TRAIN}" embargo-check --publishable v2.5 >/dev/null 2>&1) && ok "v2.5 is publishable" || bad "v2.5 held back"

echo "== sign-day: the gates"
out="$(train sign-day --yes)"; grep -q "waits for gate 1" <<<"${out}" && ok "no subscriber tag before gate 1" || bad "sign-day before gate 1: ${out}"
out="$(TAPPAAS_GATE1_CMD=true train gate auto)"
git -C "${O}" rev-parse -q --verify "refs/tags/gate1/$(git -C "${O}" rev-parse sub/2.4 | cut -c1-12)" >/dev/null \
    && git -C "${O}" rev-parse -q --verify "refs/tags/gate1/$(git -C "${O}" rev-parse sub/2.5 | cut -c1-12)" >/dev/null \
    && ok "gate auto runs gate 1 on both tips that wait" || bad "gate auto: ${out}"
out="$(TAPPAAS_GATE1_CMD=false train gate auto)"; [[ $? == 0 ]] && ! grep -q "Gate 1:" <<<"${out}" && ok "gate auto is quiet when nothing waits" || bad "gate auto rerun: ${out}"
out="$(train sign-day --yes)"
git -C "${O}" rev-parse -q --verify 'refs/tags/v2.5.0+s3' >/dev/null && ok "staging line signed: v2.5.0+s3" || bad "no v2.5.0+s3: ${out}"
[[ "$(git -C "${O}" rev-parse staging)" == "$(git -C "${O}" rev-parse sub/2.5)" ]] && ok "staging follows sub/2.5" || bad "staging did not follow"
grep -q "has not run on staging" <<<"${out}" && ok "production waits for gate 2" || bad "gate 2 not applied: ${out}"
git -C "${O}" cat-file tag 'v2.5.0+s3' | grep '^embargoed: ' >/dev/null && ok "the tag lists its embargoed patches" || bad "no embargoed: field"
grep -q "urgent" <<<"${out}" && ok "a tag with a data fix is shown as urgent" || bad "no urgency shown: ${out}"
out="$(at_day 20 port 2.5)"; grep -q "no patch has finished" <<<"${out}" \
    && ok "a staging tag does not start the embargo" || bad "embargo ran from the staging tag: ${out}"
git -C "${O}" rev-parse -q --verify refs/tags/production/2.4 >/dev/null && ok "the production release is marked with its day" || bad "no production/2.4"
out="$(at_day 3 sign-day --yes)"
git -C "${O}" rev-parse -q --verify 'refs/tags/v2.4.0+s3' >/dev/null && ok "after two days on staging: v2.4.0+s3" || bad "no v2.4.0+s3: ${out}"
v="$(cd "${S}" && git fetch -q --tags origin && git describe --tags --abbrev=0 --match 'v[0-9]*' --exclude '*+s*' origin/sub/2.4)"
[[ "${v}" == v2.4 ]] && ok "a subscriber tag is not a version of its own" || bad "describe on sub/2.4: ${v}"

echo "== port after 14 days (D3 rule 2)"
out="$(at_day 10 port 2.4)"; grep -q "no patch has finished" <<<"${out}" && ok "nothing ripe on day 10" || bad "day 10 port: ${out}"
out="$(at_day 18 port 2.5 --dry-run)"; grep -q "3 patch(es) leave the embargo" <<<"${out}" \
    && ok "the staging line's embargo counts from subscriber production" || bad "2.5 port by the production clock: ${out}"
out="$(at_day 18 port 2.4)"; [[ $? == 0 ]] && grep -q "3 patch(es) leave the embargo" <<<"${out}" && ok "three ripe on day 18" || bad "day 18 port: ${out}"
n="$(git -C "${O}" rev-list --count rel/2.4 ^v2.4)"; [[ "${n}" == 3 ]] && ok "rel/2.4 took 3" || bad "rel/2.4 took ${n}"
[[ "$(git -C "${O}" rev-parse 'rel/2.4^{tree}')" == "$(git -C "${O}" rev-parse 'sub/2.4^{tree}')" ]] && ok "trees equal, nothing embargoed" || bad "trees differ after the port"
git -C "${O}" merge-base --is-ancestor rel/2.4 sub/2.4 && ok "sub contains rel" || bad "sub lost rel"
out="$(at_day 18 sign-day --yes)"
git -C "${O}" rev-parse -q --verify refs/tags/v2.4.1 >/dev/null && ok "public v2.4.1" || bad "no v2.4.1: ${out}"
git -C "${O}" rev-parse -q --verify 'refs/tags/v2.4.1+s0' >/dev/null && ok "subscriber v2.4.1+s0" || bad "no v2.4.1+s0: ${out}"
[[ "$(git -C "${O}" rev-parse stable)" == "$(git -C "${O}" rev-parse rel/2.4)" ]] && ok "stable follows rel/2.4" || bad "stable did not follow"
git -C "${O}" cat-file tag v2.4.1 | grep "^patches: ${F_DATA:0:12} " >/dev/null && ok "the public tag lists its patches" || bad "patches: field"

echo "== an expedited fix (D4)"
F_KEV="$(commit app/k "k1" "fix(app): known exploited" "Patch: security")"; push_main
out="$(train patch-day --expedite "${F_KEV}" --why "nothing")"; [[ $? != 0 ]] && ok "--expedite needs a security: reason" || bad "expedite without reason accepted"
out="$(train patch-day --expedite "${F_KEV}" 2.4 --why "security: CVE-2026-0001 exploited")"
[[ $? == 0 ]] && ok "expedited onto 2.4" || bad "expedite: ${out}"
git -C "${O}" log --format=%B rel/2.4 | grep "cherry picked from commit ${F_KEV}" >/dev/null && ok "rel/2.4 has it the same day" || bad "rel/2.4 lacks it"
out="$(train embargo-check 2.4)"; [[ $? == 0 ]] && ok "lines agree after the expedite" || bad "check after expedite: ${out}"

echo "== the check stops drift (D3 rule 3)"
git -C "${W}" fetch -q origin
GOOD_SUB="$(git -C "${O}" rev-parse sub/2.5)"
git -C "${W}" checkout -q -B evil origin/sub/2.5; commit app/x "x" "fix(app): straight onto the line" "Patch: data" >/dev/null
git -C "${W}" push -q -f origin evil:sub/2.5
out="$(train embargo-check 2.5)"; [[ $? != 0 ]] && grep -q "not on main" <<<"${out}" && ok "a commit pushed onto sub is refused" || bad "drift on sub: ${out}"
out="$(train sign-day --yes)"; grep -q "2.5: the lines disagree" <<<"${out}" && ok "nothing is signed on a drifted line" || bad "sign-day on drift: ${out}"
git -C "${W}" push -q -f origin "${GOOD_SUB}:refs/heads/sub/2.5"
git -C "${W}" checkout -q -B evil2 origin/rel/2.5
BADREL="$(commit pins/img "tampered" "build(pin): img 1.2.3 → 1.2.4" "(cherry picked from commit ${F_PIN})")"
BADSUB="$(git -C "${W}" commit-tree "${GOOD_SUB}^{tree}" -p "${GOOD_SUB}" -p "${BADREL}" -m "chore(release): port")"
git -C "${W}" push -q -f origin "${BADREL}:refs/heads/rel/2.5" "${BADSUB}:refs/heads/sub/2.5"
out="$(train embargo-check 2.5)"; [[ $? != 0 ]] && grep -q "drifted\|does not apply" <<<"${out}" && ok "a wrong port is stopped" || bad "wrong port passed: ${out}"

echo "== line close"
out="$(train line close 2.4)"; [[ $? == 0 ]] || out2="${out}"
out="$(at_day 18 sign-day --yes >/dev/null; train gate pass 2.4 --rel >/dev/null; train gate pass 2.4 >/dev/null; at_day 18 sign-day --yes; train line close 2.4)"
git -C "${O}" rev-parse -q --verify refs/heads/sub/2.4 >/dev/null && bad "2.4 not closed: ${out}" || ok "2.4 closed once its tips are tagged"

echo
echo "${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
