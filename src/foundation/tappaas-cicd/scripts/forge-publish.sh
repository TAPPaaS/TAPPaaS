#!/usr/bin/env bash
#
# forge-publish.sh — what leaves the forge, and only that (ADR-048 D6, D10).
#
# The four lines by name: main (private development), staging (patched, paid),
# production (subscribers, paid) and stable (public: production minus the
# patches still under embargo).
#
# Run by the forge's pipelines in a full clone of TAPPaaS/TAPPaaS. It reconciles
# the two copies outside the forge with what the forge says they should be. What
# was last published is kept on the forge itself, as the tags published/public
# and published/subscriber, so a run with nothing new reads only the forge and
# never contacts Codeberg: the pipeline can run often without idle load there.
#
#   publish   public: Codeberg's stable := the forge's stable, when that tip is a
#             public release; plus every public release tag reachable from it.
#             subscribers: the subscriber repository's production := the newest
#             subscriber tag of the release in production that has had its
#             days on staging; its staging := the forge's patched staging.
#
# Remotes (git URLs; credentials come from git's own configuration):
#   PUBLIC_REMOTE      Codeberg's TAPPaaS/TAPPaaS
#   SUBSCRIBER_REMOTE  the forge's TAPPaaSBiz/TAPPaaS
# Either may be unset: that half is skipped and says so.
#
# Nothing is pushed unsigned. A branch moves only to a release whose tag is
# signed by a key the TARGET's own tip lists (lib/verify-repo.sh, as a site
# checks an update): the forge is not trusted to say who may sign, what the
# public and the subscribers already hold is. A target that holds nothing yet
# takes its signers from the public repository's stable, or from
# TAPPAAS_PUBLISH_TRUST_BASE=<commit> when that is empty too (the first publish).
#
# Exit: 0 published or nothing to do · 1 refused · 2 usage

set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO_DIR="${TAPPAAS_REPO_DIR:-$(pwd)}"
DRY_RUN="${DRY_RUN:-0}"
# shellcheck source=../lib/verify-repo.sh
. "${HERE}/../lib/verify-repo.sh"
# shellcheck source=../lib/patch-lines.sh
PL_REPO="${REPO_DIR}"; . "${HERE}/../lib/patch-lines.sh"

info()  { echo "[Info] $*"; }
warn()  { echo "[Warning] $*"; }
error() { echo "[Error] $*" >&2; }
debug() { [[ "${TAPPAAS_DEBUG:-0}" == 1 ]] || return 0; echo "[Debug] $*" >&2; }
g() { git -C "${REPO_DIR}" "$@"; }

PUBLIC_RE='^v[0-9]+\.[0-9]+(\.[0-9]+)?$'
SUB_RE='^v[0-9]+\.[0-9]+\.[0-9]+\+s[0-9]+$'

fetch_forge() {
    g fetch --quiet --prune --tags origin \
        '+refs/heads/main:refs/remotes/origin/main' \
        '+refs/heads/stable:refs/remotes/origin/stable' \
        '+refs/heads/staging:refs/remotes/origin/staging' \
        '+refs/heads/rel/*:refs/remotes/origin/rel/*' \
        '+refs/heads/sub/*:refs/remotes/origin/sub/*' || { error "cannot fetch from the forge"; return 1; }
}

# remote_ref <remote> <ref> — the commit a ref names on a remote, or nothing.
remote_ref() { g ls-remote "$1" "$2" 2>/dev/null | awk 'NR==1 {print $1}'; }

# remote_tags <remote> — the tags a remote has, one name per line.
remote_tags() { g ls-remote --tags --refs "$1" 2>/dev/null | sed 's#.*refs/tags/##'; }

# new_tags <remote> <tag>… — those the remote does not hold yet, in NEW_TAGS.
new_tags() {
    local remote="$1" t have; shift
    have=" $(remote_tags "${remote}" | tr '\n' ' ') "
    NEW_TAGS=()
    for t in "$@"; do [[ "${have}" == *" ${t} "* ]] || NEW_TAGS+=("${t}"); done
}

# push_set <remote> <branch> <commit> <tags…> — push what differs, force-with-lease
# on the branch: a line change at a boundary is not a fast-forward, and the lease
# keeps a run from overwriting a move it did not see.
push_set() {
    local remote="$1" branch="$2" commit="$3"; shift 3
    local have t; local -a refs=()
    have="$(remote_ref "${remote}" "refs/heads/${branch}")"
    local have_tags; have_tags=" $(remote_tags "${remote}" | tr '\n' ' ') "
    for t in "$@"; do [[ "${have_tags}" == *" ${t} "* ]] || refs+=("refs/tags/${t}:refs/tags/${t}"); done
    [[ "${have}" == "${commit}" ]] || refs+=("${commit}:refs/heads/${branch}")
    if (( ${#refs[@]} == 0 )); then info "  nothing new for ${remote##*/}"; return 0; fi
    info "  ${#refs[@]} ref(s) for ${remote}: ${refs[*]##*:}"
    [[ "${DRY_RUN}" == "1" ]] && { info "  dry run: not pushed"; return 0; }
    g push --quiet --atomic --force-with-lease="refs/heads/${branch}:${have}" "${remote}" "${refs[@]}" \
        || { error "  push to ${remote} failed"; return 1; }
}

# trust_base <remote> <branch> — the commit whose signers decide what may be
# published to <remote>'s <branch>: what that branch holds now; for a branch
# that does not exist yet, the public repository's stable; else the operator's
# word. In TRUST_BASE; 1 with the reason in TRUST_WHY when there is none.
trust_base() {
    local remote="$1" branch="$2" c
    TRUST_WHY="" TRUST_BASE=""
    c="$(remote_ref "${remote}" "refs/heads/${branch}")"
    if [[ -z "${c}" && -n "${PUBLIC_REMOTE:-}" ]]; then c="$(remote_ref "${PUBLIC_REMOTE}" refs/heads/stable)"; fi
    [[ -n "${c}" ]] || c="${TAPPAAS_PUBLISH_TRUST_BASE:-}"
    [[ -n "${c}" ]] || { TRUST_WHY="neither ${remote##*/} nor the public repository holds a release to take the signers from (first publish: TAPPAAS_PUBLISH_TRUST_BASE=<commit>)"; return 1; }
    g cat-file -e "${c}^{commit}" 2>/dev/null || { TRUST_WHY="what the target holds, ${c:0:12}, is not in this repository"; return 1; }
    TRUST_BASE="$(g rev-parse "${c}^{commit}")"
}

# signed_release <commit> <tag> <remote> <branch> — is <tag> on <commit> a
# release the target's signers authorized? 0 yes, and SIGN_BASE is the commit
# whose keys count for the tags that travel with it; 1 with SIGN_WHY.
signed_release() {
    local commit="$1" tag="$2" base rc=0 s r sig
    SIGN_WHY="" SIGN_BASE=""
    trust_base "$3" "$4" || { SIGN_WHY="${TRUST_WHY}"; return 1; }
    base="${TRUST_BASE}"
    VERIFY_AT=now verify_target "${REPO_DIR}" "${commit}" "${base}" || rc=$?
    case "${rc}" in
        0) ;;
        4) SIGN_WHY="the target's tip $(pl_short "${base}") lists no signing keys"; return 1 ;;
        *) SIGN_WHY="${VERIFY_REASON:-not a signed release}"; return 1 ;;
    esac
    SIGN_BASE="${VERIFY_BASE}"
    [[ "${VERIFY_TAG}" == "${tag}" ]] && return 0
    # Another tag on the same commit verified: this one must too.
    tag_signed "${tag}" || { SIGN_WHY="${tag}: ${TAG_WHY}"; return 1; }
}

# tag_signed <tag> — signed by a key SIGN_BASE lists as valid today? TAG_WHY says why not.
tag_signed() {
    local s r sig rc=0
    s="$(mktemp)"; r="$(mktemp)"
    if VERIFY_AT=now verify_keyring "${REPO_DIR}" "${SIGN_BASE}" "${s}" "${r}"; then
        sig="$(verify_tag_signature "${REPO_DIR}" "$1" "${s}" "${r}")" || rc=1
    else sig="no signing keys at $(pl_short "${SIGN_BASE}")"; rc=1; fi
    rm -f "${s}" "${r}"
    TAG_WHY="${sig}"
    return "${rc}"
}

# signed_tags <tag>… — those of the tags that are signed (SIGN_BASE's keys), in
# SIGNED_TAGS. An unsigned one never travels: old releases from before signing
# stay where they already are.
signed_tags() {
    local t skipped=0
    SIGNED_TAGS=()
    for t in "$@"; do
        if tag_signed "${t}"; then SIGNED_TAGS+=("${t}"); else skipped=$((skipped + 1)); fi
    done
    (( skipped == 0 )) || info "  ${skipped} tag(s) without a valid signature are not sent"
}

# What was last published, as a tag on the forge; and recording it there.
marker() { g rev-parse -q --verify "refs/tags/published/$1^{commit}" 2>/dev/null; }
mark() {
    [[ "${DRY_RUN}" == "1" ]] && return 0
    g tag -f "published/$1" "$2" >/dev/null && g push --quiet --force origin "refs/tags/published/$1:refs/tags/published/$1" \
        || warn "  published, but could not record it on the forge: the next run checks the target again"
}

publish_public() {
    local tip tags t c
    [[ -n "${PUBLIC_REMOTE:-}" ]] || { warn "PUBLIC_REMOTE unset: the public half is skipped"; return 0; }
    tip="$(g rev-parse -q --verify refs/remotes/origin/stable)" || { error "the forge has no stable"; return 1; }
    t="$(g tag --points-at "${tip}" | grep -E "${PUBLIC_RE}" | sort -V | tail -1)"
    [[ -n "${t}" ]] || { error "stable $(pl_short "${tip}") is not a public release tag — nothing published"; return 1; }
    if [[ "$(marker public)" == "${tip}" ]]; then info "public: ${t} is published already"; return 0; fi
    # Signed first: only a signed tag's fields are a statement to rely on.
    signed_release "${tip}" "${t}" "${PUBLIC_REMOTE}" stable \
        || { error "stable ${t} is not a release the public repository's signers signed: ${SIGN_WHY} — nothing published"; return 1; }
    # A patch tag may not carry an embargoed patch (D3 rule 7). A boundary's
    # feature release (a signed tag with no line field) ends the embargo of what
    # it holds.
    if [[ -n "$(verify_tag_field "${REPO_DIR}" "${t}" line)" ]] && ! pl_publishable "${tip}"; then
        error "stable ${t} holds an embargoed patch: ${PL_WHY} — nothing published"; return 1
    fi
    tags=()
    while IFS= read -r c; do
        [[ "${c}" =~ ${PUBLIC_RE} ]] || continue
        [[ "$(g cat-file -t "refs/tags/${c}")" == tag ]] || continue
        tags+=("${c}")
    done < <(g tag --merged "${tip}")
    new_tags "${PUBLIC_REMOTE}" "${tags[@]}"; signed_tags ${NEW_TAGS[@]+"${NEW_TAGS[@]}"}
    info "public: Codeberg stable → ${t} ($(pl_short "${tip}")), ${#SIGNED_TAGS[@]} new release tag(s)"
    push_set "${PUBLIC_REMOTE}" stable "${tip}" ${SIGNED_TAGS[@]+"${SIGNED_TAGS[@]}"} && mark public "${tip}"
}

publish_subscriber() {
    local x top c; local -a tags=()
    [[ -n "${SUBSCRIBER_REMOTE:-}" ]] || { warn "SUBSCRIBER_REMOTE unset: the subscriber half is skipped"; return 0; }
    # The release in production is the one the forge's stable runs.
    x="$(g describe --tags --abbrev=0 --match 'v[0-9]*' --exclude '*+s*' --exclude '*-rc' refs/remotes/origin/stable 2>/dev/null)"
    x="$(cut -d. -f1-2 <<<"${x#v}")"
    [[ -n "${x}" ]] || { error "cannot tell the release in production"; return 1; }
    # The newest subscriber tag that has had its days on staging: one signed
    # since the release became production (sign-day held it to that), or one
    # from its time on staging that is old enough. A patch that reached staging
    # the day before a boundary does not ride the boundary into production.
    local t d p now; now="$(date -u +%s)"; top=""
    p="$(g for-each-ref --format='%(taggerdate:unix)' "refs/tags/production/${x}")"
    while read -r t d; do
        [[ "${t}" =~ ${SUB_RE} ]] || continue
        if [[ -n "${p}" ]] && (( d >= p )); then top="${t}"
        elif (( now - d >= ${TAPPAAS_GATE2_DAYS:-2} * 86400 )); then top="${t}"; fi
    done < <(g for-each-ref --sort=version:refname --format='%(refname:strip=2) %(taggerdate:unix)' "refs/tags/v${x}.*")
    [[ -n "${top}" ]] || { info "subscribers: no subscriber tag for ${x} is due yet — nothing to publish"; return 0; }
    c="$(g rev-parse "refs/tags/${top}^{commit}")"
    while IFS= read -r t; do
        { [[ "${t}" =~ ${SUB_RE} && "${t}" == "v${x}."* ]] || [[ "${t}" =~ ${PUBLIC_RE} ]]; } || continue
        [[ "$(g cat-file -t "refs/tags/${t}")" == tag ]] && tags+=("${t}")
    done < <(g tag --merged "${c}")
    if [[ "$(marker subscriber)" == "${c}" ]]; then info "subscribers: ${top} is published already"; return 0; fi
    signed_release "${c}" "${top}" "${SUBSCRIBER_REMOTE}" production \
        || { error "subscribers: ${top} is not a release the subscribers' signers signed: ${SIGN_WHY} — nothing published"; return 1; }
    new_tags "${SUBSCRIBER_REMOTE}" "${tags[@]}"; signed_tags ${NEW_TAGS[@]+"${NEW_TAGS[@]}"}; tags=(${SIGNED_TAGS[@]+"${SIGNED_TAGS[@]}"})
    # The production canary takes it first, from the canary branch; production
    # moves for everyone else when the staging site has recorded its pass.
    # The gate is on from the day a canary site is recorded (the tag canary-site,
    # set by `tappaas-train production-canary`); until then production moves at once.
    if g rev-parse -q --verify refs/tags/canary-site >/dev/null && [[ "${TAPPAAS_CANARY_GATE:-on}" != off ]]; then
        if [[ "$(marker subscriber-canary)" != "${c}" ]]; then
            info "subscribers: canary → ${top} ($(pl_short "${c}"))"
            push_set "${SUBSCRIBER_REMOTE}" canary "${c}" ${tags[@]+"${tags[@]}"} && mark subscriber-canary "${c}" || return 1
        fi
        if ! g rev-parse -q --verify "refs/tags/canary/$(pl_short "${c}")" >/dev/null; then
            info "subscribers: ${top} waits for the production canary"; return 0
        fi
    fi
    info "subscribers: production → ${top} ($(pl_short "${c}")), ${#tags[@]} new release tag(s)"
    push_set "${SUBSCRIBER_REMOTE}" production "${c}" ${tags[@]+"${tags[@]}"} && mark subscriber "${c}"
}

# Patched staging is a paid branch too: the subscriber repository's `staging`
# is the forge's staging, when that tip is a signed release of its own (the cut
# vX.Y, or a subscriber tag of the release on staging). Never to Codeberg.
publish_staging() {
    local tip t x; local -a tags=()
    [[ -n "${SUBSCRIBER_REMOTE:-}" ]] || return 0
    tip="$(g rev-parse -q --verify refs/remotes/origin/staging)" || { info "staging: the forge has none"; return 0; }
    t="$(g tag --points-at "${tip}" | grep -E "${PUBLIC_RE}|${SUB_RE}" | sort -V | tail -1)"
    [[ -n "${t}" ]] || { info "staging: its tip $(pl_short "${tip}") is not a signed release yet — nothing to publish"; return 0; }
    if [[ "$(marker subscriber-staging)" == "${tip}" ]]; then info "staging: ${t} is published already"; return 0; fi
    signed_release "${tip}" "${t}" "${SUBSCRIBER_REMOTE}" staging \
        || { error "staging: ${t} is not a release the subscribers' signers signed: ${SIGN_WHY} — nothing published"; return 1; }
    x="$(cut -d. -f1-2 <<<"${t#v}")"
    while IFS= read -r c; do
        { [[ "${c}" =~ ${SUB_RE} && "${c}" == "v${x}."* ]] || [[ "${c}" =~ ${PUBLIC_RE} ]]; } || continue
        [[ "$(g cat-file -t "refs/tags/${c}")" == tag ]] && tags+=("${c}")
    done < <(g tag --merged "${tip}")
    new_tags "${SUBSCRIBER_REMOTE}" "${tags[@]}"; signed_tags ${NEW_TAGS[@]+"${NEW_TAGS[@]}"}
    info "staging: subscriber staging → ${t} ($(pl_short "${tip}")), ${#SIGNED_TAGS[@]} new release tag(s)"
    push_set "${SUBSCRIBER_REMOTE}" staging "${tip}" ${SIGNED_TAGS[@]+"${SIGNED_TAGS[@]}"} && mark subscriber-staging "${tip}"
}

cmd_publish() {
    fetch_forge || return 1
    local rc=0
    publish_public || rc=1
    publish_subscriber || rc=1
    publish_staging || rc=1
    return "${rc}"
}

case "${1:-}" in
    publish) cmd_publish ;;
    *) sed -n '3,29p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
