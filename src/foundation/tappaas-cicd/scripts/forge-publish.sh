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
#   design    Codeberg's design branch := docs/ADR/ of main, on a history of its
#             own that can hold nothing else.
#
# Remotes (git URLs; credentials come from git's own configuration):
#   PUBLIC_REMOTE      Codeberg's TAPPaaS/TAPPaaS        (publish, design)
#   SUBSCRIBER_REMOTE  the forge's TAPPaaSBiz/TAPPaaS (publish)
# Either may be unset: that half is skipped and says so.
#
# Exit: 0 published or nothing to do · 1 refused · 2 usage

set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
REPO_DIR="${TAPPAAS_REPO_DIR:-$(pwd)}"
DRY_RUN="${DRY_RUN:-0}"
DESIGN_PATH="docs/ADR"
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
    # A patch tag may not carry an embargoed patch (D3 rule 7). A boundary's
    # feature release (no line field) ends the embargo of what it holds.
    if [[ -n "$(verify_tag_field "${REPO_DIR}" "${t}" line)" ]] && ! pl_publishable "${tip}"; then
        error "stable ${t} holds an embargoed patch: ${PL_WHY} — nothing published"; return 1
    fi
    tags=()
    while IFS= read -r c; do
        [[ "${c}" =~ ${PUBLIC_RE} ]] || continue
        [[ "$(g cat-file -t "refs/tags/${c}")" == tag ]] || continue
        tags+=("${c}")
    done < <(g tag --merged "${tip}")
    if [[ "$(marker public)" == "${tip}" ]]; then info "public: ${t} is published already"; return 0; fi
    info "public: Codeberg stable → ${t} ($(pl_short "${tip}")), ${#tags[@]} release tag(s)"
    push_set "${PUBLIC_REMOTE}" stable "${tip}" "${tags[@]}" && mark public "${tip}"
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
    # The production canary takes it first, from the canary branch; production
    # moves for everyone else when the staging site has recorded its pass.
    # The gate is on from the day a canary site is recorded (the tag canary-site,
    # set by `tappaas-train production-canary`); until then production moves at once.
    if g rev-parse -q --verify refs/tags/canary-site >/dev/null && [[ "${TAPPAAS_CANARY_GATE:-on}" != off ]]; then
        if [[ "$(marker subscriber-canary)" != "${c}" ]]; then
            info "subscribers: canary → ${top} ($(pl_short "${c}"))"
            push_set "${SUBSCRIBER_REMOTE}" canary "${c}" "${tags[@]}" && mark subscriber-canary "${c}" || return 1
        fi
        if ! g rev-parse -q --verify "refs/tags/canary/$(pl_short "${c}")" >/dev/null; then
            info "subscribers: ${top} waits for the production canary"; return 0
        fi
    fi
    info "subscribers: production → ${top} ($(pl_short "${c}")), ${#tags[@]} release tag(s)"
    push_set "${SUBSCRIBER_REMOTE}" production "${c}" "${tags[@]}" && mark subscriber "${c}"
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
    x="$(cut -d. -f1-2 <<<"${t#v}")"
    while IFS= read -r c; do
        { [[ "${c}" =~ ${SUB_RE} && "${c}" == "v${x}."* ]] || [[ "${c}" =~ ${PUBLIC_RE} ]]; } || continue
        [[ "$(g cat-file -t "refs/tags/${c}")" == tag ]] && tags+=("${c}")
    done < <(g tag --merged "${tip}")
    info "staging: subscriber staging → ${t} ($(pl_short "${tip}")), ${#tags[@]} release tag(s)"
    push_set "${SUBSCRIBER_REMOTE}" staging "${tip}" "${tags[@]}" && mark subscriber-staging "${tip}"
}

cmd_publish() {
    fetch_forge || return 1
    local rc=0
    publish_public || rc=1
    publish_subscriber || rc=1
    publish_staging || rc=1
    return "${rc}"
}

# The design branch: exactly docs/ADR/ of main, nothing else, ever.
cmd_design() {
    [[ -n "${PUBLIC_REMOTE:-}" ]] || { error "PUBLIC_REMOTE unset"; return 1; }
    fetch_forge || return 1
    local main tree have parent idx commit bad
    main="$(g rev-parse refs/remotes/origin/main)"
    g rev-parse -q --verify "${main}:${DESIGN_PATH}" >/dev/null || { error "main has no ${DESIGN_PATH}"; return 1; }
    idx="$(mktemp)"; rm -f "${idx}"
    GIT_INDEX_FILE="${idx}" g read-tree --empty
    GIT_INDEX_FILE="${idx}" g read-tree --prefix="${DESIGN_PATH}/" "${main}:${DESIGN_PATH}"
    tree="$(GIT_INDEX_FILE="${idx}" g write-tree)"; rm -f "${idx}"
    bad="$(g ls-tree -r --name-only "${tree}" | grep -v "^${DESIGN_PATH}/" | head -1)"
    [[ -z "${bad}" ]] || { error "the design tree would carry ${bad} — refused"; return 1; }
    have="$(remote_ref "${PUBLIC_REMOTE}" refs/heads/design)"
    parent=()
    if [[ -n "${have}" ]]; then
        g fetch --quiet "${PUBLIC_REMOTE}" "+refs/heads/design:refs/remotes/public/design" || { error "cannot fetch design"; return 1; }
        [[ "$(g rev-parse "${have}^{tree}")" == "${tree}" ]] && { info "design: unchanged"; return 0; }
        bad="$(g ls-tree -r --name-only "${have}" | grep -v "^${DESIGN_PATH}/" | head -1)"
        [[ -z "${bad}" ]] || { error "Codeberg's design already holds ${bad} — look before publishing"; return 1; }
        parent=(-p "${have}")
    fi
    commit="$(g -c user.name=tappaas-forge -c user.email=forge@tappaas.invalid commit-tree "${tree}" ${parent[@]+"${parent[@]}"} \
        -m "docs: the ADRs as of main $(pl_short "${main}")")"
    info "design: → $(pl_short "${commit}") (main $(pl_short "${main}"))"
    [[ "${DRY_RUN}" == "1" ]] && { info "  dry run: not pushed"; return 0; }
    g push --quiet "${PUBLIC_REMOTE}" "${commit}:refs/heads/design" || { error "push of design failed"; return 1; }
}

case "${1:-}" in
    publish) cmd_publish ;;
    design)  cmd_design ;;
    *) sed -n '3,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
