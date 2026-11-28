#!/usr/bin/env bash
#
# test-forge-publish.sh — what leaves the forge (ADR-048 D6, D10), on throwaway
# repositories standing in for the forge, Codeberg and TAPPaaSBiz/TAPPaaS.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TRAIN="${HERE}/../tappaas-train.sh"; PUB="${HERE}/../forge-publish.sh"
command -v jq >/dev/null || { echo "jq not found — cannot run here."; exit 77; }
command -v ssh-keygen >/dev/null || { echo "ssh-keygen not found — cannot run here."; exit 77; }
# shellcheck source=../../lib/verify-repo.sh
. "${HERE}/../../lib/verify-repo.sh"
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
# Releases are signed: alice is the release key the repository lists, eve is nobody.
ssh-keygen -q -t ed25519 -N '' -C alice -f "${TMP}/alice" </dev/null
ssh-keygen -q -t ed25519 -N '' -C eve   -f "${TMP}/eve"   </dev/null
# stag <repo> <key> <tag> <commit> [<fields>] — a signed release tag as tappaas-train writes it.
stag() {
    local lines; lines="$(verify_tag_lines "$1" "$4")"
    git -C "$1" -c gpg.format=ssh -c user.signingkey="${TMP}/$2" tag -s "$3" -m "TAPPaaS ${3#v}" ${5:+-m "$5"} -m "${lines}" "$4"
}
c docs/ADR/ADR-001.md "one" "docs(adr): one" >/dev/null
printf 'alice@x namespaces="git,tappaas-image" %s\n' "$(cut -d' ' -f1-2 "${TMP}/alice.pub")" > "${TMP}/signers"
mkdir -p "${W}/.tappaas"; cp "${TMP}/signers" "${W}/.tappaas/allowed_signers"; git -C "${W}" add -A; git -C "${W}" commit -qm "chore: signers"
ROOT="$(git -C "${W}" rev-parse HEAD)"
c src/app "a" "feat(app): a" >/dev/null
stag "${W}" alice v2.4 HEAD; git -C "${W}" branch -f stable HEAD
git -C "${W}" tag -a v2.3 -m "TAPPaaS 2.3, from before signing" HEAD~1
c src/app "b" "feat(app): b" >/dev/null; stag "${W}" alice v2.5 HEAD; git -C "${W}" branch -f staging HEAD
git -C "${W}" push -q origin main staging stable --tags
git clone -q "${F}" "${S}" 2>/dev/null
pub() { (cd "${S}" && TAPPAAS_REPO_DIR="${S}" bash "${PUB}" "$@" 2>&1); }
train() { TAPPAAS_REPO_DIR="${S}" "${TRAIN}" "$@" 2>&1; }

echo "== the public half"
out="$(pub publish)"; [[ $? != 0 ]] && grep -q "first publish" <<<"${out}" && ok "with nothing published yet and no trust base, nothing is published" || bad "first publish without a base: ${out}"
git -C "${CB}" rev-parse -q --verify refs/heads/stable >/dev/null && bad "Codeberg got a stable without a trust base" || ok "…and Codeberg stays empty"
out="$(TAPPAAS_PUBLISH_TRUST_BASE="${ROOT}" pub publish)"; [[ $? == 0 ]] && ok "the first publish, on the operator's trust base" || bad "publish: ${out}"
git -C "${CB}" rev-parse -q --verify refs/tags/v2.4 >/dev/null && ok "the signed release tag is sent" || bad "v2.4 missing on Codeberg"
git -C "${CB}" rev-parse -q --verify refs/tags/v2.3 >/dev/null && bad "an unsigned tag was sent" || ok "an unsigned tag in the history is not sent"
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
stag "${S}" alice 'v2.4.0+s1' "${SUBTIP}" "line: 2.4
line-base: $(git -C "${F}" rev-parse 'v2.4^{commit}')
ring: release
patches: 
embargoed: ${FIX:0:12}"; git -C "${S}" push -q origin 'refs/tags/v2.4.0+s1'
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
stag "${S}" alice v2.4.9 origin/main "line: 2.4
line-base: $(git -C "${F}" rev-parse 'v2.4^{commit}')"; git -C "${S}" push -q origin refs/tags/v2.4.9
git -C "${S}" push -q -f origin origin/main:refs/heads/stable
out="$(pub publish)"; [[ $? != 0 ]] && grep -q "embargoed patch" <<<"${out}" && ok "a stable holding an embargoed fix is refused" || bad "embargo leak: ${out}"
[[ "$(git -C "${CB}" rev-parse stable)" == "$(git -C "${F}" rev-parse 'v2.4^{commit}')" ]] && ok "Codeberg kept its stable" || bad "Codeberg moved"

echo "== nothing unsigned leaves"
V24="$(git -C "${F}" rev-parse 'v2.4^{commit}')"
git -C "${W}" fetch -q origin; git -C "${W}" checkout -q -B rogue origin/main
ROGUE="$(c src/app9 "rogue" "feat(app): pushed by someone who can push")"
# an unsigned annotated tag with no line field: what skipped every check before
git -C "${W}" tag -a v2.6 -m "TAPPaaS 2.6" "${ROGUE}"; git -C "${W}" push -q -f origin "${ROGUE}:refs/heads/stable" refs/tags/v2.6
git -C "${S}" fetch -q --tags -f origin '+refs/heads/*:refs/remotes/origin/*'
CBTIP="$(git -C "${CB}" rev-parse stable)"
out="$(pub publish)"; [[ $? != 0 ]] && grep -q "not a release the public repository's signers signed" <<<"${out}" && ok "an unsigned tag on stable is refused" || bad "unsigned stable published: ${out}"
[[ "$(git -C "${CB}" rev-parse stable)" == "${CBTIP}" ]] && ok "…and Codeberg keeps its stable" || bad "Codeberg moved to an unsigned release"
git -C "${W}" tag -d v2.6 >/dev/null; git -C "${W}" push -q origin :refs/tags/v2.6; git -C "${S}" tag -d v2.6 >/dev/null
stag "${W}" eve v2.6 "${ROGUE}"; git -C "${W}" push -q origin refs/tags/v2.6; git -C "${S}" fetch -q --tags -f origin
out="$(pub publish)"; [[ $? != 0 ]] && [[ "$(git -C "${CB}" rev-parse stable)" == "${CBTIP}" ]] && ok "a tag signed by a key the public repository does not list is refused" || bad "unknown signer published: ${out}"
# the same commit adding eve to the signers does not help: the target's tip decides who may sign
git -C "${W}" tag -d v2.6 >/dev/null; git -C "${W}" push -q origin :refs/tags/v2.6; git -C "${S}" tag -d v2.6 >/dev/null
printf 'eve@x namespaces="git" %s\n' "$(cut -d' ' -f1-2 "${TMP}/eve.pub")" >> "${W}/.tappaas/allowed_signers"; git -C "${W}" commit -qam "chore: eve adds herself"
ROGUE2="$(git -C "${W}" rev-parse HEAD)"; stag "${W}" eve v2.6 "${ROGUE2}"; git -C "${W}" push -q -f origin "${ROGUE2}:refs/heads/stable" refs/tags/v2.6; git -C "${S}" fetch -q --tags -f origin '+refs/heads/*:refs/remotes/origin/*'
out="$(pub publish)"; [[ $? != 0 ]] && [[ "$(git -C "${CB}" rev-parse stable)" == "${CBTIP}" ]] && ok "a signer who enrols herself in the release she signs is refused" || bad "self-enrolled signer published: ${out}"
git -C "${W}" tag -d v2.6 >/dev/null; git -C "${W}" push -q origin :refs/tags/v2.6; git -C "${S}" tag -d v2.6 >/dev/null
git -C "${W}" push -q -f origin "${V24}:refs/heads/stable"; git -C "${S}" fetch -q --tags -f origin '+refs/heads/*:refs/remotes/origin/*'; git -C "${W}" checkout -q main
# staging: an unsigned tag on the forge's staging does not reach subscribers either
PRST="$(git -C "${PR}" rev-parse staging 2>/dev/null)"
git -C "${W}" tag -a v2.7 -m "TAPPaaS 2.7" "${ROGUE}"; git -C "${W}" push -q -f origin "${ROGUE}:refs/heads/staging" refs/tags/v2.7; git -C "${S}" fetch -q --tags -f origin '+refs/heads/*:refs/remotes/origin/*'
out="$(pub publish)"; [[ $? != 0 ]] && grep -q "staging: v2.7 is not a release" <<<"${out}" && [[ "$(git -C "${PR}" rev-parse staging 2>/dev/null)" == "${PRST}" ]] && ok "an unsigned tag on staging is refused" || bad "unsigned staging published: ${out}"

echo "== no design branch"
git -C "${CB}" rev-parse -q --verify refs/heads/design >/dev/null && bad "a design branch reached Codeberg" || ok "Codeberg gets no design branch"
(cd "${S}" && bash "${PUB}" design >/dev/null 2>&1); [[ $? == 2 ]] && ok "the design mode is gone" || bad "design mode still answers"

echo; echo "${PASS} passed, ${FAIL} failed"; (( FAIL == 0 ))
