#!/usr/bin/env bash
#
# test-forge-publish.sh — what leaves the forge (ADR-048 D6, D10), on throwaway
# repositories standing in for the forge, Codeberg and TAPPaaSBiz/production.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TRAIN="${HERE}/../tappaas-train.sh"; PUB="${HERE}/../forge-publish.sh"
command -v jq >/dev/null || { echo "jq not found — cannot run here."; exit 77; }
PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/fpub.XXXXXX")"; trap 'rm -rf "${TMP}"' EXIT
export GIT_CONFIG_GLOBAL="${TMP}/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --file "${GIT_CONFIG_GLOBAL}" user.email t@t; git config --file "${GIT_CONFIG_GLOBAL}" user.name t
git config --file "${GIT_CONFIG_GLOBAL}" init.defaultBranch main; git config --file "${GIT_CONFIG_GLOBAL}" core.hooksPath /dev/null
F="${TMP}/forge"; CB="${TMP}/codeberg"; PR="${TMP}/production"; W="${TMP}/w"; S="${TMP}/ci"
git init -q --bare "${F}"; git init -q --bare "${CB}"; git init -q --bare "${PR}"
mkdir -p "${TMP}/cfg"
export TAPPAAS_CONFIG_DIR="${TMP}/cfg" TAPPAAS_BIN_DIR="${TMP}/bin" PUBLIC_REMOTE="${CB}" SUBSCRIBER_REMOTE="${PR}"
c() { mkdir -p "$(dirname "${W}/$1")"; echo "$2" > "${W}/$1"; git -C "${W}" add -A; git -C "${W}" commit -qm "$3" ${4:+-m "$4"}; git -C "${W}" rev-parse HEAD; }
git clone -q "${F}" "${W}" 2>/dev/null; git -C "${W}" checkout -q -B main
c docs/ADR/ADR-001.md "one" "docs(adr): one" >/dev/null; c src/app "a" "feat(app): a" >/dev/null
git -C "${W}" tag -a v2.4 -m "TAPPaaS 2.4"; git -C "${W}" branch -f stable HEAD
c src/app "b" "feat(app): b" >/dev/null; git -C "${W}" tag -a v2.5 -m "TAPPaaS 2.5"; git -C "${W}" branch -f staging HEAD
git -C "${W}" push -q origin main staging stable --tags
git clone -q "${F}" "${S}" 2>/dev/null
pub() { (cd "${S}" && TAPPAAS_REPO_DIR="${S}" bash "${PUB}" "$@" 2>&1); }
train() { TAPPAAS_REPO_DIR="${S}" "${TRAIN}" "$@" 2>&1; }

echo "== the public half"
out="$(pub publish)"; [[ $? == 0 ]] && ok "publish runs" || bad "publish: ${out}"
[[ "$(git -C "${CB}" rev-parse stable)" == "$(git -C "${F}" rev-parse 'v2.4^{commit}')" ]] && ok "Codeberg stable = v2.4" || bad "Codeberg stable wrong"
git -C "${CB}" rev-parse -q --verify refs/tags/v2.5 >/dev/null && bad "v2.5 (staging) reached Codeberg" || ok "the staging release stays on the forge"
git -C "${CB}" rev-parse -q --verify refs/heads/main >/dev/null && bad "main reached Codeberg" || ok "main stays on the forge"
grep -q "no subscriber tag" <<<"${out}" && ok "no subscriber tag: nothing for production" || bad "subscriber half: ${out}"
out="$(PUBLIC_REMOTE="${TMP}/nowhere" pub publish)"; [[ $? == 0 ]] && grep -q "published already" <<<"${out}" \
    && ok "a second run reads only the forge: Codeberg is not contacted" || bad "rerun: ${out}"
git -C "${F}" rev-parse -q --verify refs/tags/published/public >/dev/null && ok "the forge records what was published" || bad "no published/public marker"

echo "== the subscriber half"
train line open 2.4 >/dev/null
FIX="$(c src/app2 "x" "fix(app): data loss" "Patch: data")"; git -C "${W}" push -q origin main
train patch-day >/dev/null; git -C "${S}" fetch -q origin '+refs/heads/*:refs/remotes/origin/*'
SUBTIP="$(git -C "${F}" rev-parse sub/2.4)"
git -C "${S}" tag -a 'v2.4.0+s1' -m "TAPPaaS 2.4.0+s1" -m "line: 2.4
line-base: $(git -C "${F}" rev-parse 'v2.4^{commit}')
ring: release
patches: 
embargoed: ${FIX:0:12}" "${SUBTIP}"; git -C "${S}" push -q origin 'refs/tags/v2.4.0+s1'
out="$(DRY_RUN=1 pub publish)"; grep -q "production → v2.4.0+s1" <<<"${out}" && ok "with no canary site recorded, production would move at once" || bad "no-canary publish: ${out}"
cat > "${TMP}/fakessh" <<FAKE
#!/usr/bin/env bash
# a production canary that updates cleanly, runs \${CANARY_HEAD}, and whose tests end \${CANARY_TEST_RC:-0}
shift
case "\$*" in
  *'.channel'*) echo production ;;
  'date +%s') date +%s ;;
  'site-manager update') echo updated ;;
  *ActiveState*) echo inactive ;;
  *last-update-result*) echo true ;;
  *'rev-parse HEAD'*) echo "\${CANARY_HEAD}" ;;
  'site-manager test') exit "\${CANARY_TEST_RC:-0}" ;;
esac
FAKE
chmod +x "${TMP}/fakessh"; export TAPPAAS_TRAIN_SSH="${TMP}/fakessh" CANARY_HEAD="${SUBTIP}"
out="$(train production-canary htest)"; [[ $? == 0 ]] && ok "the production canary is recorded" || bad "production-canary: ${out}"
git -C "${S}" fetch -q --tags origin; out="$(pub publish)"
[[ "$(git -C "${PR}" rev-parse canary 2>/dev/null)" == "${SUBTIP}" ]] && ok "from then on the canary branch gets v2.4.0+s1 first" || bad "canary: ${out}"
git -C "${PR}" rev-parse -q --verify refs/heads/production >/dev/null && bad "production moved before the canary passed" || ok "production waits for the canary"
out="$(CANARY_TEST_RC=1 train gate canary)"; [[ $? != 0 ]] && grep -q "tests fail" <<<"${out}" && ok "failing tests on the canary record nothing" || bad "canary test failure: ${out}"
out="$(CANARY_HEAD=deadbeef train gate canary)"; [[ $? != 0 ]] && grep -q "did not take the tag" <<<"${out}" && ok "a canary on another revision is not a pass" || bad "canary wrong head: ${out}"
pub publish >/dev/null; git -C "${PR}" rev-parse -q --verify refs/heads/production >/dev/null && bad "production moved on a failed canary" || ok "production still waits"
out="$(train gate canary)"; [[ $? == 0 ]] && ok "the canary updates, tests pass, the pass is recorded" || bad "gate canary: ${out}"
git -C "${S}" fetch -q --tags origin; out="$(pub publish)"
[[ "$(git -C "${PR}" rev-parse production 2>/dev/null)" == "${SUBTIP}" ]] && ok "then subscriber production = v2.4.0+s1" || bad "production: ${out}"
git -C "${PR}" rev-parse -q --verify 'refs/tags/v2.4.0+s1' >/dev/null && ok "the subscriber tag is in production" || bad "no +s1 in production"
[[ "$(git -C "${PR}" rev-parse staging 2>/dev/null)" == "$(git -C "${F}" rev-parse staging)" ]] && ok "paid staging: the subscriber repository's staging = the forge's" || bad "no staging in production: ${out}"
git -C "${CB}" rev-parse -q --verify refs/heads/staging >/dev/null && bad "staging reached Codeberg" || ok "staging never reaches Codeberg"
git -C "${CB}" rev-parse -q --verify 'refs/tags/v2.4.0+s1' >/dev/null && bad "a subscriber tag reached Codeberg" || ok "subscriber tags never reach Codeberg"
git -C "${PR}" rev-parse -q --verify refs/heads/main >/dev/null && bad "main reached production" || ok "production holds no development branch"

echo "== a tag from the release's days on staging waits out its soak"
git -C "${S}" tag -d production/2.4 published/subscriber >/dev/null 2>&1; git -C "${S}" push -q origin :refs/tags/production/2.4 :refs/tags/published/subscriber
git -C "${PR}" update-ref -d refs/heads/production; export TAPPAAS_CANARY_GATE=off
out="$(pub publish)"; grep -q "is due yet" <<<"${out}" && ok "a fresh staging-era tag is held back from production" || bad "soak at the boundary: ${out}"
out="$(TAPPAAS_GATE2_DAYS=0 pub publish)"; [[ "$(git -C "${PR}" rev-parse production 2>/dev/null)" == "${SUBTIP}" ]] && ok "…and published once it has had its days" || bad "soaked tag not published: ${out}"

echo "== nothing embargoed leaves (D3 rule 7)"
git -C "${S}" tag -a v2.4.9 -m "bad" -m "line: 2.4" origin/main; git -C "${S}" push -q origin refs/tags/v2.4.9
git -C "${S}" push -q -f origin origin/main:refs/heads/stable
out="$(pub publish)"; [[ $? != 0 ]] && grep -q "embargoed patch" <<<"${out}" && ok "a stable holding an embargoed fix is refused" || bad "embargo leak: ${out}"
[[ "$(git -C "${CB}" rev-parse stable)" == "$(git -C "${F}" rev-parse 'v2.4^{commit}')" ]] && ok "Codeberg kept its stable" || bad "Codeberg moved"

echo "== design"
out="$(pub design)"; [[ $? == 0 ]] && ok "design runs" || bad "design: ${out}"
[[ "$(git -C "${CB}" ls-tree -r --name-only design)" == "docs/ADR/ADR-001.md" ]] && ok "design holds docs/ADR only" || bad "design tree: $(git -C "${CB}" ls-tree -r --name-only design)"
out="$(pub design)"; grep -q "unchanged" <<<"${out}" && ok "an unchanged ADR set pushes nothing" || bad "design rerun: ${out}"
c docs/ADR/ADR-002.md "two" "docs(adr): two" >/dev/null; git -C "${W}" push -q origin main
D1="$(git -C "${CB}" rev-parse design)"; pub design >/dev/null
[[ "$(git -C "${CB}" rev-parse design^)" == "${D1}" ]] && ok "a new ADR is a new commit on design's own history" || bad "design history"
git -C "${CB}" merge-base --is-ancestor design "$(git -C "${F}" rev-parse main)" 2>/dev/null && bad "design shares history with main" || ok "design shares no history with main"

echo; echo "${PASS} passed, ${FAIL} failed"; (( FAIL == 0 ))
