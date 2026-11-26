#!/usr/bin/env bash
# patch-lines.sh — a release's two patch lines (ADR-048 D2, D3).
#
# Each release in service has two branches on the forge:
#
#     rel/X.Y   the release as cut, plus every patch whose embargo has ended  → public vX.Y.N
#     sub/X.Y   rel/X.Y plus the patches still under embargo                  → subscriber vX.Y.N+sK
#
# A patch is a commit on main that a line takes between boundaries. It enters
# through sub only, as `git cherry-pick -x`, and leaves the embargo in the order
# it entered: cherry-picked from main onto rel, then rel merged back into sub by
# a merge that changes no file. Everything here is computed from git — branches,
# commit messages and tags — so the forge's pipelines, the staging site and the
# signer's machine all see the same state without a shared file.
#
# The line's first commit on sub is an empty marker that names where the line
# was opened and from which main commit on patches are looked for:
#
#     chore(release): open the 2.4 patch lines
#
#     Line-base: <commit both branches started from>
#     Patches-from: <main commit>
#
# A patch's id is its source commit on main: the `(cherry picked from commit …)`
# line, or the commit itself when it is on main already (an urgent fix moved the
# ADR-028 D15 way before this existed).
#
# Sourced, not executed. Needs git; the caller sets PL_REPO (and PL_REMOTE).

PL_REPO="${PL_REPO:-.}"
PL_REMOTE="${PL_REMOTE:-origin}"
# The values a `Patch:` trailer may take (D2), and what each means.
PL_PATCH_VALUES="data security service operation"
# The embargo, in days (D1).
PL_EMBARGO_DAYS="${TAPPAAS_EMBARGO_DAYS:-14}"
# Paths only a feature release may change (D2). Kept with the verifier, which
# applies the same list to every patch tag a site is asked to run.
PL_RELEASE_ONLY_RE="${VERIFY_RELEASE_ONLY_RE:-(^|/)migrations/|(^|/)fields\.json$|(^|/)module-catalog\.json$|(^|/)flake\.nix$}"
# Who the train's own commits are by: the cherry-picks keep their author.
PL_COMMITTER=(-c user.name="tappaas-train" -c user.email="train@tappaas.invalid" -c core.hooksPath=/dev/null)

_pl() { git -C "${PL_REPO}" "$@" 2>/dev/null; }

# pl_rev <ref> — the full commit id, or nothing.
pl_rev() { _pl rev-parse -q --verify "$1^{commit}"; }

# pl_ref <rel|sub> <X.Y> — the remote-tracking ref of a line's branch.
pl_ref() { printf 'refs/remotes/%s/%s/%s' "${PL_REMOTE}" "$1" "$2"; }

# pl_lines — every line in service (a sub/X.Y on the forge), oldest release first.
pl_lines() {
    _pl for-each-ref --format='%(refname:strip=4)' "refs/remotes/${PL_REMOTE}/sub/" | sort -V
}

# pl_is_marker <commit> — 0 for a line's opening marker.
pl_is_marker() { _pl log -1 --format=%B "$1" | grep '^Patches-from: ' >/dev/null; }

# pl_marker_field <sub-ref> <field> — a field of the line's opening marker.
pl_marker_field() {
    _pl log --format=%B --grep='^Patches-from: ' "$1" | sed -n "s/^$2: *//p" | tail -1
}

# pl_source <commit> — the patch id: the main commit it was cherry-picked from.
pl_source() {
    local s
    s="$(_pl log -1 --format=%B "$1" | sed -n 's/^(cherry picked from commit \([0-9a-f]\{40\}\))$/\1/p' | tail -1)"
    [[ -n "${s}" ]] && { printf '%s\n' "${s}"; return 0; }
    pl_rev "$1"
}

# pl_short <commit> — the 12-character form ids are written in.
pl_short() { printf '%s\n' "${1:0:12}"; }

# pl_trailer <commit> <key> — a trailer's value from the commit message.
pl_trailer() {
    _pl log -1 --format="%(trailers:key=$2,valueonly,separator=%x20)" "$1" | head -1 | sed 's/[[:space:]]*$//'
}

# ── what a patch may be (D2) ─────────────────────────────────────────

# pl_scope <commit> — may <commit> go on a patch line?
#   0  it qualifies; PL_KIND = security | decision | data | service | operation
#   1  it is marked but refused; PL_WHY says why
#   2  it is not a patch: unmarked, so it waits for the release
pl_scope() {
    local c="$1" subject type trailer f st path
    PL_KIND="" PL_WHY=""
    c="$(pl_rev "${c}")" || { PL_WHY="unknown commit"; return 1; }
    if [[ "$(_pl rev-list --parents -n1 "${c}" | wc -w)" -gt 2 ]]; then
        PL_WHY="a merge"; return 2
    fi
    subject="$(_pl log -1 --format=%s "${c}")"
    type="${subject%%:*}"
    trailer="$(pl_trailer "${c}" Patch)"
    case "${type}" in
        'build(pin)')
            # A pin move is routine unless its author marks what it fixes.
            PL_KIND="pin"
            if [[ -n "${trailer}" ]]; then
                [[ " ${PL_PATCH_VALUES} " == *" ${trailer} "* ]] \
                    || { PL_WHY="Patch: '${trailer}' is not one of ${PL_PATCH_VALUES// /, }"; return 1; }
                PL_KIND="${trailer}"
            fi ;;
        'chore(vex)')  PL_KIND="decision" ;;
        fix|fix\(*\))
            [[ -n "${trailer}" ]] || { PL_WHY="a fix without a Patch: trailer waits for the release"; return 2; }
            [[ " ${PL_PATCH_VALUES} " == *" ${trailer} "* ]] \
                || { PL_WHY="Patch: '${trailer}' is not one of ${PL_PATCH_VALUES// /, }"; return 1; }
            PL_KIND="${trailer}" ;;
        *)
            if [[ -n "${trailer}" ]]; then
                PL_WHY="'${type}' commits never go on a patch line; only a fix carries Patch:"; return 1
            fi
            PL_WHY="not a patch type"; return 2 ;;
    esac
    # What only a release may change, whatever the commit says it is.
    while IFS=$'\t' read -r st path f; do
        [[ -n "${st}" ]] || continue
        [[ "${st}" == R* || "${st}" == C* ]] && path="${f}"
        if [[ "${path}" =~ ${PL_RELEASE_ONLY_RE} ]]; then
            PL_WHY="changes ${path}, which only a release may change"; return 1
        fi
        if [[ "${st}" == A && "${path}" =~ ^src/[^/]+/([^/]+)/([^/]+)\.json$ && "${BASH_REMATCH[1]}" == "${BASH_REMATCH[2]}" ]]; then
            PL_WHY="adds module ${BASH_REMATCH[1]}, which only a release may do"; return 1
        fi
    done < <(_pl diff-tree --no-commit-id --name-status -r -M "${c}")
    return 0
}

# ── reading a line ───────────────────────────────────────────────────

# pl_base <sub> — the commit both branches of a line were opened at.
pl_base() { pl_marker_field "$1" Line-base; }

# pl_patch_commits <from> <to> — the patch commits in from..to, oldest first:
# not merges, not the marker. One `<commit> <id>` per line.
pl_patch_commits() {
    local c
    _pl rev-list --reverse --topo-order --no-merges "$1..$2" | while IFS= read -r c; do
        pl_is_marker "${c}" && continue
        printf '%s %s\n' "${c}" "$(pl_source "${c}")"
    done
}

# pl_public_ids <base> <rel> — the ids rel has taken, oldest first.
pl_public_ids() { pl_patch_commits "$1" "$2" | awk '{print $2}'; }

# pl_embargoed <base> <rel> <sub> — sub's patches rel has not taken, oldest
# first: `<sub commit> <id>` per line.
pl_embargoed() {
    local base="$1" rel="$2" sub="$3" pub
    pub=" $(pl_public_ids "${base}" "${rel}" | tr '\n' ' ') "
    pl_patch_commits "${base}" "${sub}" | while read -r c id; do
        [[ "${pub}" == *" ${id} "* ]] || printf '%s %s\n' "${c}" "${id}"
    done
}

# pl_taken_ids <base> <sub> — every id the line holds, embargoed or public.
pl_taken_ids() { pl_patch_commits "$1" "$2" | awk '{print $2}' | sort -u; }

# ── the check (D3 rules 3 and 6) ─────────────────────────────────────

# pl_check <base> <rel> <sub> <main> — do the two branches of a line agree?
#   provenance: every patch commit on either branch is on main, or a cherry-pick
#     of a commit on main; the marker and every merge change no file;
#   rel takes no merge and no marker, and sub contains rel;
#   trees: sub's tree is rel's with the embargoed patches applied in order, and
#     with none embargoed the two trees are the same.
# 0 when they agree; 1 with every reason in PL_WHY (one per line).
pl_check() {
    local base="$1" rel="$2" sub="$3" main="$4" c id p1 tmp ok=1
    PL_WHY=""
    _why() { PL_WHY+="${PL_WHY:+$'\n'}$*"; ok=0; }
    [[ -n "${base}" ]] || { PL_WHY="the line has no opening marker"; return 1; }
    _pl merge-base --is-ancestor "${base}" "${rel}" || _why "rel does not start from the line's base $(pl_short "${base}")"
    _pl merge-base --is-ancestor "${rel}" "${sub}" || _why "sub does not contain rel — a port was not merged back"
    [[ -z "$(_pl rev-list --merges "${base}..${rel}")" ]] || _why "rel holds a merge; patches enter rel only as cherry-picks"
    while IFS= read -r c; do
        [[ -n "${c}" ]] || continue
        pl_is_marker "${c}" || continue
        if _pl merge-base --is-ancestor "${c}" "${rel}"; then _why "rel holds the line's marker $(pl_short "${c}")"; fi
        [[ "$(_pl rev-parse "${c}^{tree}")" == "$(_pl rev-parse "${c}^^{tree}")" ]] || _why "the marker $(pl_short "${c}") changes files"
    done < <(_pl rev-list "${base}..${sub}")
    while IFS= read -r c; do
        [[ -n "${c}" ]] || continue
        p1="$(_pl rev-parse "${c}^1")"
        [[ "$(_pl rev-parse "${c}^{tree}")" == "$(_pl rev-parse "${p1}^{tree}")" ]] \
            || _why "the merge $(pl_short "${c}") on sub changes files; a port's merge must change none"
    done < <(_pl rev-list --merges "${base}..${sub}")
    while read -r c id; do
        [[ -n "${c}" ]] || continue
        _pl merge-base --is-ancestor "${id}" "${main}" \
            || _why "$(pl_short "${c}") \"$(_pl log -1 --format=%s "${c}")\" is not on main, nor a cherry-pick of a commit on main"
    done < <({ pl_patch_commits "${base}" "${rel}"; pl_patch_commits "${base}" "${sub}"; } | sort -u)

    # The tree rule: rel with the embargoed patches applied, in order, is sub.
    local -a emb=()
    mapfile -t emb < <(pl_embargoed "${base}" "${rel}" "${sub}" | awk '{print $1}')
    if (( ${#emb[@]} == 0 )); then
        [[ "$(_pl rev-parse "${rel}^{tree}")" == "$(_pl rev-parse "${sub}^{tree}")" ]] \
            || _why "nothing is under embargo, but the trees of rel and sub differ"
    else
        tmp="$(mktemp -d "${TMPDIR:-/tmp}/pl-check.XXXXXX")"
        if _pl worktree add -q --detach "${tmp}/w" "${rel}"; then
            for c in "${emb[@]}"; do
                git -C "${tmp}/w" "${PL_COMMITTER[@]}" cherry-pick --allow-empty --keep-redundant-commits "${c}" >/dev/null 2>&1 || {
                    git -C "${tmp}/w" cherry-pick --abort >/dev/null 2>&1
                    _why "the embargoed patch $(pl_short "${c}") does not apply to rel in order"; break; }
            done
            if (( ok )) && [[ "$(git -C "${tmp}/w" rev-parse HEAD^{tree})" != "$(_pl rev-parse "${sub}^{tree}")" ]]; then
                _why "rel with the ${#emb[@]} embargoed patch(es) applied in order is not sub's tree — the lines have drifted"
            fi
            _pl worktree remove --force "${tmp}/w"
        else
            _why "could not make a scratch worktree to compare the trees"
        fi
        rm -rf "${tmp}"
    fi
    (( ok )) && return 0
    return 1
}

# pl_check_line <X.Y> — pl_check on the forge's branches of one line.
pl_check_line() {
    local sub rel base
    sub="$(pl_rev "$(pl_ref sub "$1")")" || { PL_WHY="no sub/$1 on ${PL_REMOTE}"; return 1; }
    rel="$(pl_rev "$(pl_ref rel "$1")")" || { PL_WHY="no rel/$1 on ${PL_REMOTE}"; return 1; }
    base="$(pl_base "${sub}")"
    pl_check "${base}" "${rel}" "${sub}" "$(pl_rev "refs/remotes/${PL_REMOTE}/main")"
}

# pl_publishable <commit> — 0 when nothing in <commit>'s history is under
# embargo on any line (D3 rule 7): no embargoed patch, nor the main commit it
# came from. What may leave the forge for Codeberg or GitHub. PL_WHY names the
# first patch that holds it back.
pl_publishable() {
    local commit x sub rel base c id
    commit="$(pl_rev "$1")" || { PL_WHY="unknown commit $1"; return 1; }
    PL_WHY=""
    for x in $(pl_lines); do
        sub="$(pl_rev "$(pl_ref sub "${x}")")" || continue
        rel="$(pl_rev "$(pl_ref rel "${x}")")" || continue
        base="$(pl_base "${sub}")"
        while read -r c id; do
            [[ -n "${c}" ]] || continue
            if _pl merge-base --is-ancestor "${c}" "${commit}" || _pl merge-base --is-ancestor "${id}" "${commit}"; then
                PL_WHY="$(pl_short "${id}") \"$(_pl log -1 --format=%s "${id}")\" is under embargo on ${x}"
                return 1
            fi
        done < <(pl_embargoed "${base}" "${rel}" "${sub}")
    done
    return 0
}

# ── the embargo clock ────────────────────────────────────────────────

# pl_released_at <sub commit> — epoch seconds of the first subscriber tag that
# holds <sub commit>: when subscribers got it. Empty when none does yet.
pl_released_at() {
    local t
    t="$(_pl for-each-ref --sort=taggerdate --contains "$1" --format='%(refname:strip=2) %(taggerdate:unix)' 'refs/tags/v*' \
        | awk '$1 ~ /\+s[0-9]+$/ {print $2; exit}')"
    printf '%s\n' "${t}"
}

# pl_subscribed_at <id> — epoch seconds from which subscribers of a PRODUCTION
# line had patch <id>: the embargo's start (D3 rule 2). A subscriber tag counts
# from the later of its own date and the day its release became production (the
# tag production/X.Y); a release that never was production does not count. The
# earliest over every line, so a patch that reached production on the release
# before a boundary keeps that date on the release after it. Empty: not yet.
pl_subscribed_at() {
    local short t d x p best=""
    short="$(pl_short "$1")"
    while read -r t d; do
        [[ "${t}" =~ ^v([0-9]+\.[0-9]+)\.[0-9]+\+s[0-9]+$ ]] || continue
        x="${BASH_REMATCH[1]}"
        [[ " $(_pl cat-file tag "refs/tags/${t}" | sed -n 's/^embargoed: *//p' | head -1) " == *" ${short} "* ]] || continue
        p="$(_pl for-each-ref --format='%(taggerdate:unix)' "refs/tags/production/${x}")"
        [[ -n "${p}" ]] || continue
        (( d < p )) && d="${p}"
        [[ -z "${best}" ]] || (( d < best )) && best="${d}"
    done < <(_pl for-each-ref --format='%(refname:strip=2) %(taggerdate:unix)' 'refs/tags/v*')
    printf '%s\n' "${best}"
}

# pl_ripe <base> <rel> <sub> <now> — the embargoed patches whose 14 days are
# over, oldest first, stopping at the first that is not: a patch leaves the
# embargo in the order it entered (D3 rule 2). `<sub commit> <id>` per line.
pl_ripe() {
    local base="$1" rel="$2" sub="$3" now="$4" c id at
    while read -r c id; do
        [[ -n "${c}" ]] || continue
        at="$(pl_subscribed_at "${id}")"
        [[ -n "${at}" ]] || break
        (( now - at >= PL_EMBARGO_DAYS * 86400 )) || break
        printf '%s %s\n' "${c}" "${id}"
    done < <(pl_embargoed "${base}" "${rel}" "${sub}")
}

# ── moving a line (local commits; the caller checks and pushes) ──────

# pl_scratch <commit> — a scratch worktree detached at <commit>; prints its path.
pl_scratch() {
    local tmp; tmp="$(mktemp -d "${TMPDIR:-/tmp}/pl-line.XXXXXX")"
    _pl worktree add -q --detach "${tmp}/w" "$1" || { rm -rf "${tmp}"; return 1; }
    printf '%s\n' "${tmp}/w"
}
pl_scratch_done() { [[ -n "$1" ]] || return 0; _pl worktree remove --force "$1"; rm -rf "${1%/w}"; }

# pl_pick <worktree> <commit> — cherry-pick <commit> -x; 1 (and no change) on a conflict.
pl_pick() {
    git -C "$1" "${PL_COMMITTER[@]}" cherry-pick -x --allow-empty "$2" >/dev/null 2>&1 && return 0
    git -C "$1" cherry-pick --abort >/dev/null 2>&1
    return 1
}

# pl_open <at> <from> <X.Y> — the marker commit a line's sub starts with.
pl_open_marker() {
    local at="$1" from="$2" x="$3"
    _pl "${PL_COMMITTER[@]}" commit-tree "${at}^{tree}" -p "${at}" \
        -m "chore(release): open the ${x} patch lines" \
        -m "Line-base: ${at}
Patches-from: ${from}"
}

# pl_merge_back <rel> <sub> <ids…> — the merge of rel into sub that ends an
# embargo. It keeps sub's tree: nothing changes for subscribers.
pl_merge_back() {
    local rel="$1" sub="$2"; shift 2
    local ids; ids="$(for i in "$@"; do pl_short "${i}"; done | tr '\n' ' ')"
    _pl "${PL_COMMITTER[@]}" commit-tree "${sub}^{tree}" -p "${sub}" -p "${rel}" \
        -m "chore(release): ${ids% } leave the embargo" -m "Public: ${ids% }"
}

# ── tag names and messages (D3 rule 4, D8) ───────────────────────────

# pl_tag_n <commit> <X.Y> — N of the public tag vX.Y.N (or vX.Y, N=0) on <commit>.
pl_tag_n() {
    local t
    for t in $(_pl tag --points-at "$1" --list "v$2*"); do
        [[ "${t}" == "v$2" ]] && { echo 0; return 0; }
        [[ "${t}" =~ ^v${2//./\\.}\.([0-9]+)$ ]] && { echo "${BASH_REMATCH[1]}"; return 0; }
    done
    return 1
}

# pl_tag_fields <line> <line base> <public ids> <embargoed ids> — the fields a
# patch-line tag carries in its message, which the verifier reads (D8).
pl_tag_fields() {
    printf 'line: %s\nline-base: %s\nring: release\npatches: %s\nembargoed: %s\n' "$1" "$2" "$3" "$4"
}
