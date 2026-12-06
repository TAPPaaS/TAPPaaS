#!/usr/bin/env bash
#
# tappaas-train.sh — the release train (ADR-028 D9).
#
# Three channels on two-week boundaries: what a site RUNS is its channel
# (unstable | staging | production); where the code SITS is a branch
# (main | staging | stable). Promotion is fast-forward only, in one direction.
#
# The PIN is the single nixpkgs revision every TAPPaaS NixOS system is built
# from — one lock, templates/flake.lock, so moving it moves the whole estate.
# The SOAK is the fortnight a revision must spend running on the staging site
# before it may be promoted to production: evidence it survives real use.
#
#   tappaas-train status [--no-fetch]      where each channel points, and what blocks a boundary
#   tappaas-train init                     verify the train is promotable; start the soak clock
#   tappaas-train boundary [--dry-run]     the boundary: promote staging→stable, main→staging
#                 [--resume] [--force-boundary]
#                 [--staging-host <host>]      verify the promotion on that site (phase 6); without
#                                              it, the staging site recorded with `staging-site`
#                 [--production-branch <b>]    promote onto <b> instead of `stable`
#                 [--staging-branch <b>]       use <b> as the staging channel — set both to
#                                              throwaway refs to rehearse a whole boundary
#                 [--guest <module>]           the guest that meets the new pin first, this run
#                 [--to <nixos-XX.YY>]         a VERSION move: change the release branch itself
#                 [--allow-no-pin-change]      prove the pin already in the tree, without moving it
#                 [--major]                    cut the next MAJOR (3.0) instead of the next minor
#   tappaas-train staging-site [<host> | --clear]
#                                          where phase 6 verifies a boundary: an ssh name this site
#                                          reaches the staging site's mothership by. Recorded once,
#                                          used by every boundary that is not a rehearsal
#   tappaas-train canary [<module> | --clear]
#                                          the NixOS guest that meets a new pin first, recorded
#                                          once; without one, a low-risk app guest by default
#   tappaas-train roadmap-source [roadmap-cut | vikunja <url> <token-file> [<file>] | check]
#                                          what a boundary cuts the roadmap with (ADR-053 D11):
#                                          release/roadmap-cut.py on ROADMAP.md (the default), or
#                                          release/roadmap-generate.py --cut — the cut done in
#                                          Vikunja, <file> (ROADMAP.md) generated. `check` rehearses
#                                          the next cut with --check, writing nothing. Overridden by
#                                          TAPPAAS_ROADMAP_SOURCE (+ _URL, _TOKEN_FILE, _FILE)
#   tappaas-train roadmap-publish [--dry-run | setup <repo> <forgejo-url> <forgejo-token-file> <codeberg-last> | --clear]
#                                          the public roadmap (tappaas.org/roadmap): with the vikunja
#                                          source, seed the public list on the forge, generate
#                                          roadmap/ROADMAP.public.md and push it to the Documentation
#                                          repository <repo>. A boundary runs it after the tag; a
#                                          failure there warns and names this command to rerun
#   tappaas-train fault <what>             record a staging fault; blocks the next promotion
#   tappaas-train fault --resolved <commit>  clear it — the commit must be on main
#   tappaas-train patch <staging|production> <commit> --why "<what>" [--dry-run]
#                                          an urgent fix (ADR-028 D12): fast-forward the channel
#                                          onto <commit>, tag it MAJOR.MINOR.N, record why
#   tappaas-train preview [--to <nixos-XX.YY>] [--since <vX.Y>] [--details-file <f>]
#                                          the last release (default: the newest tag) against
#                                          "if released now" (#788): per module, critical/high now
#                                          and fixed/new/unchanged since; majors. NixOS modules
#                                          evaluated, images scanned by reference — nothing built,
#                                          nothing moved; writes config/train-preview.json and the
#                                          per-module details (config/train-preview-details.json)
#                 [--no-pin-move]          "now" keeps the pin in the tree: what it ships today
#   tappaas-train preview --module <name> [--details-file <f>]
#                                          one module from the last preview, CVE by CVE: what is
#                                          NEW, FIXED and SAME, the image and packages that change
#   tappaas-train ack [--module <m>] --note "<why>"   accept what the last preview reported (one
#                                          module's with --module; acks add up); the boundary goes on
#   tappaas-train candidates               would moving a pin help? every image pin's newer patch and
#                                          latest tag scanned by reference, the nixpkgs pin from the
#                                          last preview: config/pin-candidates.json (the daily check)
#   tappaas-train candidates apply <m>     the proposed move on a branch pin/<m>-<tag>, in a worktree
#                                          of its own; live-test and merge it yourself
#   tappaas-train releases                 every version, its commit, when it reached each channel
#   tappaas-train releases --render        re-render RELEASES.md from release/releases.json (after a hand edit)
#
# Patch lines (ADR-048): each release in service has rel/X.Y (public) and sub/X.Y (subscribers)
#   tappaas-train line [list]              every line: tips, tags, what is under embargo, the check
#   tappaas-train line open <X.Y> [--at <ref>] [--from <main ref>]
#                                          start a release's two lines; patches come from main after --from
#   tappaas-train line close <X.Y>         retire a line whose tips are tagged
#   tappaas-train patch-scope <commit>…    may each commit go on a patch line (type, Patch: trailer, paths)?
#   tappaas-train embargo-check [<X.Y>…]   do each line's two branches agree (provenance and trees)?
#   tappaas-train embargo-check --publishable <commit>   may <commit> leave the forge?
#   tappaas-train patch-day [<X.Y>…]       put main's new marked fixes, pin moves and decisions on sub/
#   tappaas-train patch-day --expedite <commit> --why "security: …"
#                                          a known-exploited fix on rel and sub at once, for everyone
#   tappaas-train port [<X.Y>…]            end the embargo of every patch whose 14 days are over
#   tappaas-train gate run|pass <X.Y> [--rel] | gate auto   gate 1: build every NixOS system of a tip; record it
#   tappaas-train production-canary [<host> | --clear]   the production site that takes each subscriber tag first
#   tappaas-train gate canary [--skip --why "…"]   update and test it on the waiting tag; record the pass
#   tappaas-train patch-fault <commit> <what>   hold a patch's subscriber tag
#   tappaas-train sign-day [--yes]         sign every tag that waits, one screen each, one confirmation
#
# Versions (ADR-028 D13): each boundary cuts the next MAJOR.MINOR into staging
# as an annotated tag, and the same number reaches production one boundary
# later. The history is committed to main: release/releases.json and RELEASES.md.
#
# Release CVE preview (#788): the last release against "if released now", per module,
# found by evaluating in minutes. `preview` shows it, `ack` accepts its majors and new
# critical/high CVEs, and a boundary checks the pin it moves to right away — before
# its deep test — and stops on anything not accepted. Nothing to accept: no ack needed.
#
# One boundary is one command: move the pin, prove it here, land it on main,
# then promote. Its preflight also holds every module to the blueprint
# (ADR-027 D5) and scans for secrets (#378): a missing MUST or a finding refuses
# the boundary, and both results are recorded. Phases 1-2 take hours (a sweep that reboots nodes, then a deep
# test), so a run that stops half way is picked up with --resume rather than
# restarted. Nothing is promoted unless the deep test passed — a promotion is
# never the consolation prize for a failed test.
# Operator reference: ../RELEASE-TRAIN.md · design: docs/design/release-train-promotion.md
#
# NOT `site-manager repository release` — that verb means "release a pull HOLD"
# (#653). Two unrelated operations must not share a name in the one place an
# operator reaches under time pressure.
#
# Exit: 0 sound (or reported) · 1 the train is not promotable · 2 usage
#
# Environment (tests): TAPPAAS_CONFIG_DIR, TAPPAAS_REPO_DIR, TAPPAAS_BIN_DIR, TAPPAAS_TRAIN_NOW

set -uo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
CONFIG_DIR="${TAPPAAS_CONFIG_DIR:-/home/tappaas/config}"
REPO_DIR="${TAPPAAS_REPO_DIR:-/home/tappaas/TAPPaaS}"
BIN_DIR="${TAPPAAS_BIN_DIR:-/home/tappaas/bin}"

# Which branch realizes which channel is the REPOSITORY's statement, not this
# script's (ADR-028 D11). Sourced from beside this script so the tabletop suite
# gets it too.
_chan_lib="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)/../lib/channels-lib.sh"
# shellcheck source=../lib/channels-lib.sh
[[ -r "${_chan_lib}" ]] && . "${_chan_lib}"
# What runs here against what the checkout declares (ADR-028 D12, #746).
# shellcheck source=../lib/deployed-drift.sh
[[ -r "${_chan_lib%/*}/deployed-drift.sh" ]] && . "${_chan_lib%/*}/deployed-drift.sh"
# Signed release tags (ADR-033 D1–D3).
# shellcheck source=../lib/verify-repo.sh
[[ -r "${_chan_lib%/*}/verify-repo.sh" ]] && . "${_chan_lib%/*}/verify-repo.sh"
SITE_FILE="${CONFIG_DIR}/site.json"
STATE_FILE="${CONFIG_DIR}/release-train.json"
# The boundary interval (ADR-028 D2). Policy, so it is named once.
BOUNDARY_DAYS="${TAPPAAS_BOUNDARY_DAYS:-14}"

YW=$'\033[1;33m'; RD=$'\033[01;31m'; GN=$'\033[1;92m'; BL=$'\033[36m'; CL=$'\033[m'; BOLD=$'\033[1m'
info()  { echo -e "${GN}[Info]${CL} $*"; }
warn()  { echo -e "${YW}[Warning]${CL} $*"; }
error() { echo -e "${RD}[Error]${CL} $*" >&2; }
die()   { error "$*"; exit 2; }
debug() { [[ "${TAPPAAS_DEBUG:-0}" == 1 ]] || return 0; echo "[Debug] $*" >&2; }

# The channel → branch map. One place, because every command needs it and a
# second copy is how they come to disagree.
channel_branch() {
    case "$1" in
        unstable)   echo main ;;
        staging)    echo staging ;;
        production) echo stable ;;
        *)          return 1 ;;
    esac
}

now_epoch() { echo "${TAPPAAS_TRAIN_NOW:-$(date -u +%s)}"; }

# ssh to another site. One place, so tests can replace it wholesale and phase 6
# is exercised without a second mothership.
sat_ssh() { ${TAPPAAS_TRAIN_SSH:-ssh -o BatchMode=yes -o ConnectTimeout=15} "$@"; }

# git in the site's checkout, quietly.
g() { git -C "${REPO_DIR}" "$@" 2>/dev/null; }

# ── the facts every command needs ────────────────────────────────────
# Read once, so status and init cannot describe different worlds.
read_train() {
    [[ -e "${REPO_DIR}/.git" ]] || die "not a git checkout: ${REPO_DIR}"
    # Refresh the remote refs first. A channel's position is a fact about the
    # forge, not about when this machine last pulled: without this, `status`
    # reports the distances of whenever the sweep last ran and an operator
    # reasons about a train that has already moved. It touches no working tree
    # and no branch — only refs/remotes. --no-fetch is for tests and offline.
    if [[ "${NO_FETCH}" != "1" ]]; then
        # The publish job moves its published/* markers on the forge; a plain
        # --tags fetch refuses to overwrite them and fails the whole fetch.
        g fetch --quiet --tags origin main staging stable \
            '+refs/heads/rel/*:refs/remotes/origin/rel/*' '+refs/heads/sub/*:refs/remotes/origin/sub/*' \
            '+refs/tags/published/*:refs/tags/published/*' || \
            warn "could not reach the forge — the positions below are this machine's last fetch"
    fi
    SITE_CHANNEL="$(jq -r '.channel // empty' "${SITE_FILE}" 2>/dev/null)"
    SITE_BRANCH="$(jq -r '.repositories[]? | select(.name=="TAPPaaS") | .branch // empty' "${SITE_FILE}" 2>/dev/null)"
    SITE_NAME="$(jq -r '.name // empty' "${SITE_FILE}" 2>/dev/null)"
    # jq fails, not defaults, when the file is absent — so default here.
    [[ -n "${SITE_NAME}" ]] || SITE_NAME="this site"
    REF_MAIN="$(g rev-parse --short origin/main)"
    REF_STAGING="$(g rev-parse --short origin/staging)"
    REF_STABLE="$(g rev-parse --short origin/stable)"
    # The estate pin (ADR-028 D1): one lock, and the mothership follows it.
    PIN_LOCK="${REPO_DIR}/src/foundation/templates/flake.lock"
    PIN_REV="$(jq -r '.nodes.nixpkgs.locked.rev // empty' "${PIN_LOCK}" 2>/dev/null)"
    PIN_EPOCH="$(jq -r '.nodes.nixpkgs.locked.lastModified // empty' "${PIN_LOCK}" 2>/dev/null)"
    PIN_AGE=""
    [[ -n "${PIN_EPOCH}" ]] && PIN_AGE=$(( ( $(now_epoch) - PIN_EPOCH ) / 86400 ))
}

# stable ⊆ staging ⊆ main — the one assertion that makes the train promotable.
# It proves every promotion is a fast-forward and that nothing was pushed
# sideways into a channel. Sets ANCESTRY_OK and ANCESTRY_WHY.
check_ancestry() {
    ANCESTRY_OK=1; ANCESTRY_WHY=""
    # With patch lines (ADR-048 D3 rule 6) a channel may sit on a line, whose
    # cherry-picks are not ancestors of main: provenance and the tree check
    # stand in for ancestry there.
    if ! is_rehearsal && [[ -n "$(pl_lines)" ]]; then check_ancestry_lines; return; fi
    # An alternative production branch that does not exist yet is not a
    # divergence — it is a rehearsal target, and promote_ref creates it.
    if ! g rev-parse --verify --quiet "origin/${PROD_BRANCH}" >/dev/null; then
        [[ "${PROD_BRANCH}" == "stable" ]] && { ANCESTRY_OK=0; ANCESTRY_WHY="origin/stable does not exist"; }
    elif ! g merge-base --is-ancestor "origin/${PROD_BRANCH}" "origin/${STAGING_BRANCH}"; then
        ANCESTRY_OK=0
        ANCESTRY_WHY="${PROD_BRANCH} is not an ancestor of ${STAGING_BRANCH} — something was pushed to ${PROD_BRANCH} directly"
    elif g rev-parse --verify --quiet "origin/${STAGING_BRANCH}" >/dev/null \
         && ! g merge-base --is-ancestor "origin/${STAGING_BRANCH}" origin/main; then
        ANCESTRY_OK=0
        ANCESTRY_WHY="${STAGING_BRANCH} is not an ancestor of main — it has commits main does not"
    fi
}

# check_ancestry with patch lines: staging sits on main or on its release's sub,
# stable on main or on its release's rel, and every line's branches agree.
check_ancestry_lines() {
    local x tx sx
    tx="$(version_of origin/staging | cut -d+ -f1 | cut -d. -f1-2)"
    sx="$(version_of origin/stable | cut -d+ -f1 | cut -d. -f1-2)"
    if ! g rev-parse --verify --quiet origin/stable >/dev/null; then
        ANCESTRY_OK=0; ANCESTRY_WHY="origin/stable does not exist"; return
    fi
    if ! g merge-base --is-ancestor origin/staging origin/main \
       && ! g merge-base --is-ancestor origin/staging "origin/sub/${tx}"; then
        ANCESTRY_OK=0; ANCESTRY_WHY="staging is on neither main nor sub/${tx}"; return
    fi
    if ! g merge-base --is-ancestor origin/stable origin/main \
       && ! g merge-base --is-ancestor origin/stable "origin/rel/${sx}"; then
        ANCESTRY_OK=0; ANCESTRY_WHY="stable is on neither main nor rel/${sx}"; return
    fi
    for x in $(pl_lines); do
        pl_check_line "${x}" || { ANCESTRY_OK=0; ANCESTRY_WHY="the ${x} lines disagree: ${PL_WHY%%$'\n'*}"; return; }
    done
}

# Dates in the state file are written for people (ISO 8601, UTC) and read back
# here. GNU date on the mothership; the BSD forms let the suite run on a Mac.
iso_utc() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ; }
day_utc() { date -u -d "@$1" +%Y-%m-%d 2>/dev/null || date -u -r "$1" +%Y-%m-%d; }
epoch_of() { date -u -d "$1" +%s 2>/dev/null || date -u -j -f %Y-%m-%dT%H:%M:%SZ "$1" +%s 2>/dev/null; }

# The soak's start, in epoch seconds. `soakStartedAt` (epoch) is the shape
# before D13; it is read until the next boundary rewrites the file.
soak_started() {
    local s; s="$(jq -r '.soakStarted // empty' "${STATE_FILE}" 2>/dev/null)"
    if [[ -n "${s}" ]]; then epoch_of "${s}"; return 0; fi
    jq -r '.soakStartedAt // empty' "${STATE_FILE}" 2>/dev/null
}

# ── versions (ADR-028 D13) ───────────────────────────────────────────
# A version is an annotated tag, vMAJOR.MINOR, on the revision a boundary cuts
# into staging. The same number reaches production one boundary later, so one
# number names one revision for its whole life: a fault found while it soaks is
# reported against it and fixed as MAJOR.MINOR.N before production ever sees
# it. Every boundary is the next minor; --major is the next major; an urgent
# fix (D12) is MAJOR.MINOR.N on the channel it reaches. Tags travel with every
# clone, so a site reads its own version from its checkout (`git describe`).
RELEASE_TAG_RE='^v([0-9]+)\.([0-9]+)(\.([0-9]+))?$'
# The history, on main: the data, and the page rendered from it.
RELEASES_FILE="release/releases.json"
RELEASES_PAGE="RELEASES.md"

release_tags() { g tag --list 'v[0-9]*' --sort=-v:refname | grep -E "${RELEASE_TAG_RE}"; }

# "2.1", "2.1.1", or "2.1+14" for a commit 14 past its last release; empty when
# nothing before it is a release.
version_of() {
    local ref="$1" t n
    # A subscriber tag (vX.Y.N+sK) is not a version of its own: it is N plus K patches.
    t="$(g describe --tags --abbrev=0 --match 'v[0-9]*' --exclude '*+s*' --exclude '*-rc' "${ref}")" || return 0
    [[ "${t}" =~ ${RELEASE_TAG_RE} ]] || return 0
    n="$(g rev-list --count "${t}..${ref}")"
    if (( n == 0 )); then echo "${t#v}"; else echo "${t#v}+${n}"; fi
}

# The release tag exactly on <ref>, or nothing.
release_tag_at() {
    local t
    for t in $(g tag --points-at "$1" --list 'v[0-9]*'); do
        [[ "${t}" =~ ${RELEASE_TAG_RE} ]] && { echo "${t}"; return 0; }
    done
    return 0
}

# The version the next boundary cuts: the newest MAJOR.MINOR plus one minor,
# or plus one major with --major. 1.0 in a repository with no release yet.
next_cut() {
    local top; top="$(release_tags | head -1)"
    [[ "${top}" =~ ${RELEASE_TAG_RE} ]] || { echo "1.0"; return 0; }
    if [[ "${MAJOR}" == "1" ]]; then echo "$(( BASH_REMATCH[1] + 1 )).0"
    else echo "${BASH_REMATCH[1]}.$(( BASH_REMATCH[2] + 1 ))"; fi
}

# The next urgent fix on a revision whose version is $1 (2.1, 2.1.1, 2.1+3):
# MAJOR.MINOR.N, one past the highest N already tagged on that MAJOR.MINOR.
next_patch() {
    local base="${1%%+*}" n=0 t z
    base="$(cut -d. -f1-2 <<<"${base}")"
    while IFS= read -r t; do
        [[ "${t}" =~ ${RELEASE_TAG_RE} ]] || continue
        [[ "${BASH_REMATCH[1]}.${BASH_REMATCH[2]}" == "${base}" ]] || continue
        z="${BASH_REMATCH[4]:-0}"; (( z > n )) && n="${z}"
    done < <(release_tags)
    echo "${base}.$(( n + 1 ))"
}

# Tags and the release record describe the REAL channels. A rehearsal onto
# throwaway refs moves code no site runs, so it numbers nothing.
is_rehearsal() { [[ "${STAGING_BRANCH}" != "staging" || "${PROD_BRANCH}" != "stable" ]]; }

# Put an annotated release tag on <commit> and publish it. The same tag on the
# same commit is success (a resumed boundary); on another commit it is a
# refusal — a version names one revision, and is never moved.
#
# ADR-033: every tag carries the tree's SHA-256 (D3). Once <commit> lists keys in
# .tappaas/allowed_signers the tag MUST be signed (D1): with no signing key
# configured the tag is refused, not cut unsigned — a staging or production site
# would refuse to move to it anyway. The signature is checked against the
# signers at <commit> before anything is published.
make_release_tag() {
    local version="$1" commit="$2" msg="$3" t="v$1" at lines signers sig
    at="$(g rev-parse -q --verify "refs/tags/${t}^{commit}")"
    if [[ -n "${at}" ]]; then
        [[ "${at}" == "$(g rev-parse "${commit}^{commit}")" ]] \
            || { error "${t} already names $(g rev-parse --short "${at}") — a version is never moved"; return 1; }
    else
        lines="$(verify_tag_lines "${REPO_DIR}" "${commit}")" || { error "could not hash the tree of ${commit}"; return 1; }
        if verify_repo_signs "${REPO_DIR}" "${commit}"; then
            signing_ready "${commit}" "${t}" || return 1
            info "  signing ${t} — approve it in your SSH agent when it asks"
            # Not through g(): the token's prompt is on stderr.
            git -C "${REPO_DIR}" -c gpg.format=ssh tag -s "${t}" -m "${msg}" -m "${lines}" "${commit}" \
                || { error "could not sign ${t}"; return 1; }
            # Against today's date and the revocation list: an expired, retired or
            # revoked key is refused here, before any site has to refuse it.
            local revoked; signers="$(mktemp)"; revoked="$(mktemp)"
            VERIFY_AT=now verify_keyring "${REPO_DIR}" "${commit}" "${signers}" "${revoked}"
            sig="$(verify_tag_signature "${REPO_DIR}" "${t}" "${signers}" "${revoked}")" || {
                rm -f "${signers}" "${revoked}"; g tag -d "${t}" >/dev/null
                error "${t} was not signed by a key ${commit:0:8} lists as valid today (${sig}) — not published"; return 1; }
            rm -f "${signers}" "${revoked}"
            info "  ${t} signed by ${sig%% *}"
        else
            g tag -a "${t}" -m "${msg}" -m "${lines}" "${commit}" || { error "could not tag ${t}"; return 1; }
        fi
    fi
    g push -q origin "refs/tags/${t}" || { error "could not publish ${t}"; return 1; }
    info "  ${GN}✓${CL} ${t} → $(g rev-parse --short "${commit}")"
}

# signing_ready <commit> [<what>] — 0 when a release tag on <commit> can be made:
# the repository signs nothing at <commit>, or a signing key is configured.
# Asked BEFORE a channel moves, so a missing key stops the run while nothing has
# changed, not after the branch is already published (ADR-033 D1).
signing_ready() {
    verify_repo_signs "${REPO_DIR}" "$1" || return 0
    local key pub blob signers revoked ok=0
    key="$(g config user.signingkey)"
    if [[ -z "${key}" ]]; then
        error "${2:-the release tag} must be signed: this repository lists signers in ${VERIFY_SIGNERS_PATH}, and no signing key is configured"
        error "  git -C ${REPO_DIR} config user.signingkey 'key::<your public key>'   (the key in your vault's SSH agent, via ssh -A)"
        return 1
    fi
    # The configured key must be one <commit> lists as valid TODAY and has not
    # revoked — else the tag would be refused by every site, after the channel
    # had already moved.
    case "${key}" in
        key::*) pub="${key#key::}" ;;
        *)      pub="$(cat "${key%.pub}.pub" 2>/dev/null || true)" ;;
    esac
    blob="$(awk '{print $2}' <<<"${pub}")"
    if [[ -z "${blob}" ]]; then
        warn "  cannot read the public half of ${key} — the signature is checked after signing instead"
        return 0
    fi
    signers="$(mktemp)"; revoked="$(mktemp)"
    VERIFY_AT=now verify_keyring "${REPO_DIR}" "$1" "${signers}" "${revoked}"
    grep -vE '^[[:space:]]*#' "${signers}" | grep -qF " ${blob}" && ok=1
    grep -qF "${blob}" "${revoked}" && ok=0
    rm -f "${signers}" "${revoked}"
    [[ "${ok}" == 1 ]] && return 0
    error "${2:-the release tag} cannot be signed with ${key:0:40}…: ${VERIFY_SIGNERS_PATH} at $(g rev-parse --short "$1") does not list it as valid today, or ${VERIFY_REVOKED_PATH} revokes it"
    return 1
}

# What a release's notes column says, in one place for the page and the CLI.
JQ_NOTES='def notes: [ (if .kind == "patch" then "urgent fix on \(.channel): \(.why // "")" else empty end),
                      (if .kind == "major" then "major" else empty end),
                      (if (.supersedes // []) != [] then "supersedes \(.supersedes | join(", "))" else empty end),
                      (if (.accepted // []) != [] then "accepted: \(.accepted | join("; "))" else empty end),
                      (if .forced then "boundary forced" else empty end),
                      (.note // empty) ] | join("; ");'

render_releases() {
    jq -r "${JQ_NOTES}"'
      "# TAPPaaS releases",
      "",
      "Every version, the revision it names, and when it reached each channel.",
      "A boundary cuts the next version into **staging**; the same version reaches **production**",
      "at the boundary after. To run one: `git checkout v<version>`.",
      "",
      "Generated by `tappaas-train` from [`release/releases.json`](release/releases.json) — edit that, not this page.",
      "",
      "| Version | Commit | Staging | Production | Notes |",
      "|---|---|---|---|---|",
      (.releases[] | "| \(.version) | \(if (.commit // "") == "" then "`v\(.version)`" else "`\(.commit)`" end) | \(.staging // "—") | \(.production // "—") | \(notes) |")
    ' "$1" && jq -r "${JQ_SECURITY}" "$1"
}

# The release notes' security section, from each release's record (`security`,
# `ack`): the release's level and score; each module's against the previous
# release that has one; what was fixed, decided, passed analysed and accepted.
# A module at 0 in both releases, with nothing fixed or decided, is only counted.
JQ_SECURITY='
  def num: tostring | split(".") | map(tonumber? // 0);
  def sl: if . == null then "—" else "\(.score) \(.level)" end;
  def tl($n): if length > $n then (.[0:$n] | join(", ")) + " +\(length - $n)" else join(", ") end;
  def worth($p): (.value.score // 0) > 0 or (($p[.key].score) // 0) > 0 or (.value.fixed // 0) > 0
                 or (.value.decided // 0) > 0 or (.value.ack // 0) > 0;
  ((.releases // []) | sort_by(.version | num) | reverse) as $r
  | [range(0; $r | length) as $i | $r[$i] | select(.security != null)
     | . + {prev: ([$r[$i + 1:][] | select(.security != null)][0] // null)}] as $sec
  | if ($sec | length) == 0 then empty else
    "",
    "## Security",
    "",
    "Each release is scored over the critical/high CVEs it ships, analysed or not: only a module'"'"'s highest category",
    "counts, each further item at half the one before. Levels: ok (0), low, medium (7), high (16), critical (30).",
    "Open: nobody has analysed it · Risk: analysed and exploitable here, at its rating · Carried: analysed for another",
    "version, counted as open until confirmed · Accepted: acknowledged for this release, with the note below.",
    ($sec[] | . as $e | ($e.security.modules // {}) as $m | ($e.prev.security.modules // {}) as $pm
     | ($m | to_entries | map(select(.key != "baseline" or (.value.score // 0) > 0 or (.value.fixed // 0) > 0))) as $all
     | ($all | map(select(worth($pm))) | sort_by(-(.value.score // 0), .key)) as $rows
     | "",
       "### \($e.version) — \($e.security.release.level // "?"), score \($e.security.release.score // "?")"
         + (if ($e.security.release.setBy.module // null) != null then " (set by \($e.security.release.setBy.module))" else "" end),
       "",
       (if $e.prev != null then "Against \($e.prev.version): \($e.prev.security.release.level // "?"), score \($e.prev.security.release.score // "?").\n" else empty end),
       (if ($rows | length) > 0 then
          "| Module | Score | Level | \(if $e.prev != null then $e.prev.version else "Previous" end) | Open | Risk | Carried | Accepted | Fixed | Decided |",
          "|---|---|---|---|---|---|---|---|---|---|",
          ($rows[] | "| \(if .key == "baseline" then "NixOS baseline" else .key end) | \(.value.score // 0) | \(.value.level // "ok") | \($pm[.key] | sl) | \(.value.open // 0) | \(.value.risk // 0) | \(.value.carried // 0) | \(.value.ack // 0) | \(.value.fixed // 0) | \(.value.decided // 0) |")
        else empty end),
       (($all | length) - ($rows | length)) as $quiet
       | (if $quiet > 0 then "\n\($quiet) other module(s) at 0, ok, with nothing fixed or decided." else empty end),
       "",
       ([$all[] | select((.value.fixed // 0) > 0) | "\(if .key == "baseline" then "NixOS baseline" else .key end) \(.value.fixed)"]) as $fx
       | "- **Fixed:** " + (if ($fx | length) == 0 then "nothing" else
           "\([$all[] | .value.fixed // 0] | add) critical/high CVE(s) no longer shipped — \($fx | join(", "))" end) + ".",
       ([$all[] | select((.value.decidedIds // []) | length > 0) | "\(.key) \(.value.decidedIds | tl(8))"]) as $dc
       | "- **Decided** by a VEX statement (its analysis is in the module'"'"'s `<module>-vex.json`): "
           + (if ($dc | length) == 0 then "nothing" else ($dc | join("; ")) end)
           + (if ($e.security.vex // null) != null then
                "; cleanup: \($e.security.vex.removed // 0) statement(s) no channel ships removed, \($e.security.vex.pruned // 0) ref(s) pruned, \($e.security.vex.carried // 0) carried to confirm"
              else "" end) + ".",
       (if (($e.security.passed // []) | length) > 0 then
          "- **Passed without an ack**, already analysed at risk low or medium: \($e.security.passed | map(sub("^cve "; "")) | tl(12))."
        else empty end),
       (if ($e.ack // null) != null and (($e.ack.notes // []) | length) > 0 then
          "- **Accepted** (\($e.ack.items | length) item(s)):",
          ($e.ack.notes[] | "  - \(.module): \(.note // "" | if . == "" then "(no note)" else . end) — \(.items // (.keys // [] | length)) item(s)" + (if ((.keys // []) | length) > 0 then ": \(.keys | map(sub("^cve [^ ]+ "; "")) | tl(8))" else "" end))
        elif (($e.accepted // []) | length) > 0 then
          "- **Accepted:** \($e.accepted | join("; "))."
        else "- **Accepted:** nothing." end)
    )
  end'


# What a boundary cuts the roadmap with (ADR-053 D11, go-live item 6): `roadmap-cut`
# (release/roadmap-cut.py on ROADMAP.md, the default) or `vikunja` (release/
# roadmap-generate.py --cut: the cut is done in Vikunja with the roadmap writer's
# token and the file is generated from it). Recorded with `roadmap-source` in the
# state file; TAPPAAS_ROADMAP_SOURCE, _URL, _TOKEN_FILE and _FILE override it.
# Sets RM_SOURCE, RM_URL, RM_TOKEN_FILE and RM_FILE (relative to the repository).
roadmap_source() {
    RM_SOURCE="${TAPPAAS_ROADMAP_SOURCE:-}"; RM_URL="${TAPPAAS_ROADMAP_URL:-}"
    RM_TOKEN_FILE="${TAPPAAS_ROADMAP_TOKEN_FILE:-}"; RM_FILE="${TAPPAAS_ROADMAP_FILE:-}"
    if [[ -z "${RM_SOURCE}" && -f "${STATE_FILE}" ]]; then
        RM_SOURCE="$(jq -r '.roadmap.source // empty' "${STATE_FILE}" 2>/dev/null)"
        [[ -n "${RM_URL}" ]] || RM_URL="$(jq -r '.roadmap.url // empty' "${STATE_FILE}" 2>/dev/null)"
        [[ -n "${RM_TOKEN_FILE}" ]] || RM_TOKEN_FILE="$(jq -r '.roadmap.tokenFile // empty' "${STATE_FILE}" 2>/dev/null)"
        [[ -n "${RM_FILE}" ]] || RM_FILE="$(jq -r '.roadmap.file // empty' "${STATE_FILE}" 2>/dev/null)"
    fi
    RM_SOURCE="${RM_SOURCE:-roadmap-cut}"
    RM_FILE="${RM_FILE:-ROADMAP.md}"
}

# The Vikunja cut's command line, for a version and a production date (--check added
# by the caller). The token file and URL are checked first: a boundary that cannot
# reach Vikunja stops before it commits anything.
#   $1 the version cut   $2 the version that reached production, or ""
roadmap_generate_args() {
    local v="$1" p="$2" script="${REPO_DIR}/release/roadmap-generate.py"
    [[ -f "${script}" ]] || { error "the roadmap source is vikunja, but this checkout has no release/roadmap-generate.py"; return 1; }
    [[ -n "${RM_URL}" ]] || { error "the roadmap source is vikunja, but no Vikunja URL is recorded (${SCRIPT_NAME} roadmap-source)"; return 1; }
    [[ -r "${RM_TOKEN_FILE}" ]] || { error "the roadmap source is vikunja, but the token file '${RM_TOKEN_FILE}' cannot be read"; return 1; }
    RM_ARGS=("${script}" --file "${REPO_DIR}/${RM_FILE}" --url "${RM_URL}" --token-file "${RM_TOKEN_FILE}"
             --cut "${v}" --date "$(day_utc "$(now_epoch)")")
    [[ -n "${p}" ]] && RM_ARGS+=(--promoted "${p}")
    return 0
}

# Cut the roadmap for the version a boundary cuts, by the recorded source:
#   roadmap-cut  release/roadmap-cut.py on ROADMAP.md (run from the checkout being
#                released, so the script always matches the file it edits): the ✅
#                rows leave the waves for a `## Release <version>` section, `## Next
#                release` becomes its summary, the promoted release gets its production
#                date. A repository without a ROADMAP.md is left alone.
#   vikunja      release/roadmap-generate.py --cut does the same in Vikunja and writes
#                the file. If it fails nothing is committed; to fall back to
#                roadmap-cut.py for this boundary: `roadmap-source roadmap-cut`, then
#                `boundary --resume` (a second Vikunja cut for the version is a no-op).
#                After the freeze ROADMAP.md is a pointer: put release/ROADMAP.frozen.md
#                back as ROADMAP.md on main first.
#   $1  the version cut   $2  the version that reached production, or ""
roadmap_cut() {
    local v="$1" p="$2" script="${REPO_DIR}/release/roadmap-cut.py"
    roadmap_source
    if [[ "${RM_SOURCE}" == "vikunja" ]]; then
        roadmap_generate_args "${v}" "${p}" || { error "the roadmap was not cut for ${v} — nothing was committed"; return 1; }
        local gout grc
        gout="$(python3 "${RM_ARGS[@]}" 2>&1)"; grc=$?
        [[ -n "${gout}" ]] && sed 's/^/  /' <<< "${gout}"
        if (( grc != 0 )); then
            error "the roadmap could not be cut in Vikunja for ${v} — nothing was committed"
            error "  to cut with roadmap-cut.py instead: ${SCRIPT_NAME} roadmap-source roadmap-cut, then boundary --resume"
            [[ -f "${REPO_DIR}/release/ROADMAP.frozen.md" ]] && ! grep -q '^## Wave ' "${REPO_DIR}/ROADMAP.md" 2>/dev/null \
                && error "  (ROADMAP.md is a pointer: put release/ROADMAP.frozen.md back as ROADMAP.md on main first)"
            g checkout -q -- "${RM_FILE}" 2>/dev/null
            return 1
        fi
        g add "${RM_FILE}"
        return 0
    fi
    [[ -f "${REPO_DIR}/ROADMAP.md" ]] || { info "  no ROADMAP.md in this repository — nothing to cut"; return 0; }
    if [[ ! -f "${script}" ]]; then
        warn "  ROADMAP.md is not cut: this checkout has no release/roadmap-cut.py"
        return 0
    fi
    local out rc
    out="$(python3 "${script}" --file "${REPO_DIR}/ROADMAP.md" --version "${v}" \
        --date "$(day_utc "$(now_epoch)")" ${p:+--promoted "${p}"} 2>&1)"; rc=$?
    [[ -n "${out}" ]] && sed 's/^/  /' <<< "${out}"
    if (( rc != 0 )); then
        error "ROADMAP.md could not be cut for ${v} — nothing was committed"
        g checkout -q -- ROADMAP.md 2>/dev/null
        return 1
    fi
    g add ROADMAP.md
}

# Commit the history to main: release/releases.json, and RELEASES.md rendered
# from it. Made AFTER the channels moved, so it records what happened rather
# than what was meant. Idempotent — the first record of a version stands — so a
# resumed run, even days later, cannot record twice:
#   $1  the new release entry (JSON), or "null"
#   $2  the version that has just reached production, or ""
#   $3  the commit subject
#   $4  the commit production now holds (for a version the record lacks)
#   $5  the version a boundary cuts: ROADMAP.md is cut for it in the same commit
#       (release/roadmap-cut.py); "" for an urgent fix, which cuts no roadmap
record_release() {
    local entry="$1" promoted="$2" subject="$3" pcommit="${4:-}" cutv="${5:-}" f="${REPO_DIR}/${RELEASES_FILE}" tmp
    g checkout -q main && g merge -q --ff-only origin/main \
        || { error "main is not at origin/main — the release record was not written"; return 1; }
    mkdir -p "$(dirname "${f}")"
    [[ -f "${f}" ]] || printf '{"releases":[]}\n' > "${f}"
    tmp="${f}.tmp.$$"
    jq --argjson e "${entry}" --arg p "${promoted}" --arg pc "${pcommit}" --arg today "$(day_utc "$(now_epoch)")" '
        (if $e == null or any((.releases // [])[]; .version == $e.version) then . else .releases = ([$e] + (.releases // [])) end)
        | (if $p == "" or any(.releases[]; .version == $p) then . else .releases += [{version: $p, commit: $pc, staging: null, production: null}] end)
        | (if $p == "" then . else .releases |= map(if .version == $p and .production == null then .production = $today else . end) end)
        | (if $p == "" or $pc == "" then . else .releases |= map(if .version == $p and (.commit // "") == "" then .commit = $pc else . end) end)
        | .releases |= (sort_by(.version | split(".") | map(tonumber)) | reverse)
      ' "${f}" > "${tmp}" && mv -f "${tmp}" "${f}" \
        || { rm -f "${tmp}"; error "could not update ${RELEASES_FILE}"; return 1; }
    render_releases "${f}" > "${REPO_DIR}/${RELEASES_PAGE}" \
        || { error "could not render ${RELEASES_PAGE}"; return 1; }
    g add "${RELEASES_FILE}" "${RELEASES_PAGE}"
    if [[ -n "${cutv}" ]]; then
        # A failed cut leaves main as it was: unstage first, then restore (a checkout before
        # the reset would restore the staged record), and drop a record file this made.
        roadmap_cut "${cutv}" "${promoted}" || { g reset -q; g checkout -q -- "${RELEASES_FILE}" "${RELEASES_PAGE}"
                                                 g clean -fq -- "${RELEASES_FILE}" "${RELEASES_PAGE}"; return 1; }
    fi
    if g diff --cached --quiet; then info "  the release record already says this"; return 0; fi
    g commit -q -m "${subject}" || { error "could not commit the release record"; return 1; }
    if ! g push -q origin main; then
        # main moved under us: drop the local commit, so a resume starts clean.
        g fetch --quiet origin main; g reset -q --hard origin/main
        error "could not publish the release record (main moved?) — re-run with --resume"
        return 1
    fi
    g fetch --quiet origin main
    info "  ${GN}✓${CL} recorded on main: ${subject}"
}

# Where each channel is, by version, for the state file. $1/$2: the date the
# staging/production channel last moved ("" keeps what the file says).
channels_state() {
    local s_since="$1" p_since="$2"
    jq -n --arg mc "$(g rev-parse --short origin/main)" --arg mv "$(version_of origin/main)" \
          --arg sb "${STAGING_BRANCH}" --arg sc "$(g rev-parse --short "origin/${STAGING_BRANCH}" 2>/dev/null)" \
          --arg sv "$(version_of "origin/${STAGING_BRANCH}")" --arg ss "${s_since}" \
          --arg pb "${PROD_BRANCH}" --arg pc "$(g rev-parse --short "origin/${PROD_BRANCH}" 2>/dev/null)" \
          --arg pv "$(version_of "origin/${PROD_BRANCH}")" --arg ps "${p_since}" \
          --slurpfile old <( [[ -f "${STATE_FILE}" ]] && cat "${STATE_FILE}" || echo '{}' ) '
        def since($new; $ch): if $new != "" then $new else (($old[0].channels[$ch] | objects | .since) // null) end;
        def v($x): if $x == "" then null else $x end;
        { unstable:   {branch: "main", commit: $mc, version: v($mv)},
          staging:    {branch: $sb, commit: $sc, version: v($sv), since: since($ss; "staging")},
          production: {branch: $pb, commit: $pc, version: v($pv), since: since($ps; "production")} }'
}

# ── status ───────────────────────────────────────────────────────────
CHAN_UNDECLARED=0
CHAN_MISMATCH=0
CHAN_NOBRANCH=0

cmd_status() {
    read_train
    check_ancestry

    echo
    info "${BOLD}Release train — ${SITE_NAME}${CL}"
    printf '  %-12s %-9s %-10s %-10s %s\n' CHANNEL BRANCH COMMIT VERSION "DISTANCE"
    printf '  %-12s %-9s %-10s %-10s %s\n' unstable   main    "${REF_MAIN}"    "$(version_of origin/main)" "—"
    printf '  %-12s %-9s %-10s %-10s %s\n' staging    staging "${REF_STAGING}" "$(version_of origin/staging)" \
        "$(g rev-list --count origin/staging..origin/main) behind main"
    printf '  %-12s %-9s %-10s %-10s %s\n' production stable  "${REF_STABLE}" "$(version_of origin/stable)" \
        "$(g rev-list --count origin/stable..origin/staging) behind staging"
    echo
    # D12: a channel carrying an urgent fix says so until the next boundary.
    local _x
    while IFS= read -r _x; do
        [[ -n "${_x}" ]] && warn "  carrying an urgent fix: ${_x}"
    done < <(jq -r '(.expedited // [])[] | "\(.version) on \(.channel) (\(.date)): \(.why)"' "${STATE_FILE}" 2>/dev/null)

    if [[ -n "${SITE_CHANNEL}" ]]; then
        local want; want="$(channel_branch "${SITE_CHANNEL}")"
        if [[ "${SITE_BRANCH}" == "${want}" ]]; then
            info "  this site runs ${BL}${SITE_CHANNEL}${CL} on ${BL}${SITE_BRANCH}${CL}"
        else
            warn "  this site says channel '${SITE_CHANNEL}' but tracks '${SITE_BRANCH}' (expected '${want}')"
        fi
    else
        warn "  this site declares no channel — site-manager site modify --channel <c>"
    fi
    # D12: a site patched in place runs code its channel does not declare, and
    # the next refresh reverts it silently. Say so while it is true.
    if declare -f deployed_drift >/dev/null 2>&1; then
        local _d
        while IFS= read -r _d; do [[ -n "${_d}" ]] && warn "  ${_d}"; done \
            < <(deployed_drift "${REPO_DIR}" "${BIN_DIR}" "${SITE_BRANCH}")
    fi

    # Every registered repository, not just this one (ADR-028 D11). A site on
    # `production` whose Community checkout sits on somebody's `main` is not a
    # production site, and before D11 nothing could say so.
    if declare -f site_repos >/dev/null 2>&1; then
        echo
        info "${BOLD}Repositories this site tracks${CL}"
        printf '  %-14s %-18s %-11s %s\n' REPOSITORY BRANCH REALIZES NOTE
        local _rn _rb _rp _real _note
        while IFS=$'\t' read -r _rn _rb _rp; do
            [[ -n "${_rn}" ]] || continue
            _note=""
            if ! channels_declared "${_rp}"; then
                _real="?"
                _note="no channels.json — every branch reads as unstable"
                CHAN_UNDECLARED=$((CHAN_UNDECLARED + 1))
            else
                _real="$(branch_channel "${_rp}" "${_rb}")"
                if [[ -n "${SITE_CHANNEL}" && "${_real}" != "${SITE_CHANNEL}" ]]; then
                    # Two different problems, and only one is fixable by moving
                    # a branch. A repository that declares NO branch for this
                    # channel cannot realize it at all — switching branches
                    # inside it will never help, so say that instead of
                    # implying the operator picked the wrong one.
                    if [[ -z "$(channel_branches "${_rp}" "${SITE_CHANNEL}")" ]]; then
                        _note="declares NO branch for '${SITE_CHANNEL}'"
                        CHAN_NOBRANCH=$((CHAN_NOBRANCH + 1))
                    else
                        _note="site claims '${SITE_CHANNEL}' — expected $(channel_branches "${_rp}" "${SITE_CHANNEL}" | head -1)"
                        CHAN_MISMATCH=$((CHAN_MISMATCH + 1))
                    fi
                fi
            fi
            printf '  %-14s %-18s %-11s %s\n' "${_rn}" "${_rb}" "${_real}" "${_note}"
        done < <(site_repos "${CONFIG_DIR}/site.json")
        (( CHAN_UNDECLARED == 0 )) || warn "  ${CHAN_UNDECLARED} repository/repositories declare no channels.json — every branch in them reads as unstable"
        (( CHAN_MISMATCH == 0 )) || warn "  ${CHAN_MISMATCH} repository/repositories are not on the branch this site's channel names"
        # The one an operator cannot resolve by switching a branch.
        if (( CHAN_NOBRANCH > 0 )); then
            warn "  ${CHAN_NOBRANCH} repository/repositories have NO branch for '${SITE_CHANNEL}' —"
            warn "    this site cannot honestly claim that channel for them until one exists."
        fi
    fi

    [[ -n "${PIN_REV}" ]] && info "  estate pin ${BL}${PIN_REV:0:12}${CL}, ${PIN_AGE} days old"
    if [[ -n "${STAGING_HOST}" ]]; then
        local from="--staging-host"
        [[ "${STAGING_HOST_FROM}" == recorded ]] && from="recorded"
        info "  staging site ${BL}${STAGING_HOST}${CL} (${from}): a boundary verifies it in phase 6"
    else
        warn "  no staging site recorded — a boundary skips phase 6: ${SCRIPT_NAME} staging-site <host>"
    fi
    roadmap_source
    if [[ "${RM_SOURCE}" == "vikunja" ]]; then
        info "  roadmap cut in Vikunja (${RM_URL:-no URL}), ${RM_FILE} generated: ${SCRIPT_NAME} roadmap-source check rehearses it"
    fi
    if choose_canary; then
        info "  canary ${BL}${CANARY}${CL} (${CANARY_WHY}): meets a new pin first"
    else
        warn "  no canary: ${CANARY_WHY} — ${SCRIPT_NAME} canary <module>"
    fi

    # What would stop a boundary. Reported, never acted on: status changes
    # nothing, which is what makes it safe to run when something is wrong.
    local blocks=0
    echo
    if (( ANCESTRY_OK )); then
        info "  ${GN}✓${CL} stable ⊆ staging ⊆ main — every promotion is a fast-forward"
    else
        error "  ✗ ${ANCESTRY_WHY}"; blocks=$((blocks+1))
    fi

    blueprint_check
    if [[ "${BP_OK}" == "yes" ]]; then
        info "  ${GN}✓${CL} $(blueprint_line)"
    else
        error "  ✗ $(blueprint_line)"
        local w; for w in ${BP_WHY+"${BP_WHY[@]}"}; do error "      ${w}"; done
        error "      see: ${BIN_DIR}/module-manager validate --blueprint --repo ${REPO_DIR}"
        blocks=$((blocks+1))
    fi

    secrets_check
    if [[ "${SS_OK}" == "yes" ]]; then
        info "  ${GN}✓${CL} $(secrets_line)"
    else
        error "  ✗ $(secrets_line)"
        local sw; for sw in ${SS_WHY+"${SS_WHY[@]}"}; do error "      ${sw}"; done
        error "      a false positive goes in ${REPO_DIR}/.gitleaks.toml; a real one is rotated, then removed"
        blocks=$((blocks+1))
    fi

    images_check
    if (( ${#IMG_MISSING[@]} == 0 && ${#IMG_UNVERIFIED[@]} == 0 )); then
        info "  ${GN}✓${CL} release images: ${IMG_COUNT} named, all published"
    fi
    if (( ${#IMG_MISSING[@]} > 0 )); then
        local im; for im in "${IMG_MISSING[@]}"; do error "  ✗ release image not published: ${im}"; done
        error "      publish it first (a nixos-template-v* / opnsense-firewall-v* tag on the GitHub repo builds it)"
        blocks=$((blocks+1))
    fi
    local iu; for iu in "${!IMG_UNVERIFIED[@]}"; do
        warn "  ⧗ release image not verified, its host did not answer (${IMG_WHY[$iu]}): ${IMG_UNVERIFIED[$iu]}"
    done

    # Container image pins (#750): reported, never a block.
    pins_check
    pins_report

    local fault; fault="$(jq -r '.fault.what // empty' "${STATE_FILE}" 2>/dev/null)"
    if [[ -n "${fault}" ]]; then
        error "  ✗ a staging fault blocks promotion: ${fault}"
        error "      resolve it on main, then: ${SCRIPT_NAME} fault --resolved <commit>"
        blocks=$((blocks+1))
    fi

    local started; started="$(soak_started)"
    if [[ -z "${started}" ]]; then
        warn "  the soak clock has not been started — run: ${SCRIPT_NAME} init"
        blocks=$((blocks+1))
    else
        local days_in=$(( ( $(now_epoch) - started ) / 86400 ))
        if (( days_in >= BOUNDARY_DAYS )); then
            info "  ${GN}✓${CL} soak complete: ${days_in} days, boundary is due"
        else
            info "  soak in progress: ${days_in} of ${BOUNDARY_DAYS} days"
            blocks=$((blocks+1))
        fi
        local _soaking; _soaking="$(version_of origin/staging)"
        info "  next boundary $(day_utc $(( started + BOUNDARY_DAYS * 86400 ))): cuts $(next_cut)${_soaking:+, ${_soaking} reaches production}"
    fi

    echo
    if (( blocks == 0 )); then
        info "${GN}A boundary may run.${CL}"
    else
        info "${YW}Not promotable yet${CL} — ${blocks} thing(s) above."
    fi
    return 0
}

# ── init ─────────────────────────────────────────────────────────────
# Does NOT create the channel refs: they exist (stable since 2026-09-18,
# staging since 2026-09-23), and a command that creates a channel on demand is
# how a typo becomes a release. It verifies them, and starts the soak clock —
# the one thing the first boundary genuinely lacks.
cmd_init() {
    read_train
    local missing=0
    for r in main staging stable; do
        if g rev-parse --verify --quiet "origin/${r}" >/dev/null; then
            info "  ${GN}✓${CL} origin/${r} exists"
        else
            error "  ✗ origin/${r} does not exist — create it from the channel above before using the train"
            missing=$((missing+1))
        fi
    done
    (( missing == 0 )) || { error "The train needs all three refs."; return 1; }

    check_ancestry
    if (( ! ANCESTRY_OK )); then
        error "  ✗ ${ANCESTRY_WHY}"
        error "The train is fast-forward only; a human must reconcile this before a boundary runs."
        return 1
    fi
    info "  ${GN}✓${CL} stable ⊆ staging ⊆ main"

    local started; started="$(soak_started)"
    if [[ -n "${started}" ]]; then
        info "  soak clock already running since $(day_utc "${started}")"
        return 0
    fi
    local now; now="$(now_epoch)"
    local tmp="${STATE_FILE}.tmp.$$" keep_host="" keep_canary="" keep_roadmap="null"
    [[ -f "${STATE_FILE}" ]] && keep_host="$(jq -r '.stagingHost // empty' "${STATE_FILE}" 2>/dev/null)"
    [[ -f "${STATE_FILE}" ]] && keep_canary="$(jq -r '.canaryGuest // empty' "${STATE_FILE}" 2>/dev/null)"
    [[ -f "${STATE_FILE}" ]] && keep_roadmap="$(jq -c '.roadmap // null' "${STATE_FILE}" 2>/dev/null || echo null)"
    jq -n --arg started "$(iso_utc "${now}")" --arg next "$(day_utc $(( now + BOUNDARY_DAYS * 86400 )))" \
          --argjson channels "$(channels_state "" "")" --arg pin "${PIN_REV}" --arg sh "${keep_host}" --arg cg "${keep_canary}" \
          --argjson rm "${keep_roadmap:-null}" '{
            soakStarted: $started,
            nextBoundary: $next,
            channels: $channels,
            pin: $pin,
            fault: null
          } + (if $sh == "" then {} else {stagingHost: $sh} end)
            + (if $cg == "" then {} else {canaryGuest: $cg} end)
            + (if $rm == null then {} else {roadmap: $rm} end)' > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" \
        || { rm -f "${tmp}"; error "could not write ${STATE_FILE}"; return 1; }
    info "  ${GN}✓${CL} soak clock started — a boundary becomes due in ${BOUNDARY_DAYS} days"
    return 0
}

# ── the module blueprint (ADR-027 D5, #674) ──────────────────────────
# Every module in this repository is checked against what a module is made of,
# on the code the boundary is about to promote, once a fortnight — here rather
# than on every push. A missing MUST is BROKEN: a release does not go out with
# a module that is not a whole module. Warnings (a missing test) are reported
# and never block. Community is not checked: this train promotes TAPPaaS only.
#
# Also checked: every service README's generated field section matches its
# fields.json (ADR-027 D3), and every stack README's and INSTALL.md's module
# list matches the catalogue (#421) — a stale one is BROKEN too, since regenerating is one command. Sets BP_OK (yes|no|unchecked), BP_ERRORS, BP_WARNINGS,
# BP_READMES (ok|stale|unchecked), BP_COMMIT and BP_WHY (what to fix).
BP_OK=""; BP_ERRORS=0; BP_WARNINGS=0; BP_READMES=""; BP_COMMIT=""; BP_WHY=()
blueprint_check() {
    BP_OK=""; BP_ERRORS=0; BP_WARNINGS=0; BP_READMES="unchecked"; BP_WHY=()
    BP_COMMIT="$(g rev-parse --short=12 HEAD 2>/dev/null || true)"
    local mm="${BIN_DIR}/module-manager" out
    if [[ ! -x "${mm}" ]]; then
        BP_OK="unchecked"; BP_WHY+=("module-manager not found at ${mm}")
        return 0
    fi
    out="$("${mm}" validate --blueprint --repo "${REPO_DIR}" --json 2>/dev/null || true)"
    if ! jq -e '(.errors | type) == "number"' >/dev/null 2>&1 <<<"${out}"; then
        BP_OK="unchecked"; BP_WHY+=("module-manager validate --blueprint gave no report")
        return 0
    fi
    BP_ERRORS="$(jq -r '.errors' <<<"${out}")"
    BP_WARNINGS="$(jq -r '.warnings // 0' <<<"${out}")"
    local line
    while IFS= read -r line; do
        [[ -n "${line}" ]] && BP_WHY+=("${line}")
    done < <(jq -r '[.findings[]? | select(.severity == "error") | "\(.module): \(.path)"] | .[:8][]' <<<"${out}")
    (( BP_ERRORS <= 8 )) || BP_WHY+=("… and $(( BP_ERRORS - 8 )) more")
    # The generator composes from THIS tree only (no site config), so another
    # repository's READMEs cannot block a TAPPaaS release.
    local gen="${REPO_DIR}/src/foundation/tappaas-cicd/scripts/gen-service-fields-doc.py"
    if [[ -f "${gen}" ]]; then
        if CONFIG_DIR=/nonexistent python3 "${gen}" --check >/dev/null 2>&1; then
            BP_READMES="ok"
        else
            BP_READMES="stale"
            BP_WHY+=("service README field sections are out of date — run: CONFIG_DIR=/nonexistent python3 ${gen}")
        fi
    fi
    # Each stack README's and INSTALL.md's module list (#421) is generated from the catalogue too.
    local sgen="${REPO_DIR}/src/foundation/tappaas-cicd/scripts/gen-stack-readme.py"
    if [[ -f "${sgen}" ]]; then
        if python3 "${sgen}" --check --repo "${REPO_DIR}" >/dev/null 2>&1; then
            [[ "${BP_READMES}" == "stale" ]] || BP_READMES="ok"
        else
            BP_READMES="stale"
            BP_WHY+=("stack README/INSTALL.md module lists are out of date — run: python3 ${sgen}")
        fi
    fi
    if (( BP_ERRORS == 0 )) && [[ "${BP_READMES}" != "stale" ]]; then BP_OK="yes"; else BP_OK="no"; fi
    return 0
}

# One line for status and preflight alike.
blueprint_line() {
    case "${BP_OK}" in
        yes)       printf 'module blueprint met at %s (%s warning(s))' "${BP_COMMIT}" "${BP_WARNINGS}" ;;
        no)        printf 'module blueprint NOT met at %s: %s missing MUST(s)%s' "${BP_COMMIT}" "${BP_ERRORS}" \
                       "$([[ "${BP_READMES}" == "stale" ]] && printf ', generated READMEs stale')" ;;
        *)         printf 'module blueprint could not be checked' ;;
    esac
}

# The boundary keeps what it found: which commit met the blueprint, per release.
record_blueprint() {
    local tmp="${STATE_FILE}.tmp.$$"
    [[ -f "${STATE_FILE}" ]] || return 0
    jq --arg c "${BP_COMMIT}" --arg ok "${BP_OK}" --argjson e "${BP_ERRORS}" --argjson w "${BP_WARNINGS}" \
       --arg r "${BP_READMES}" --arg at "$(iso_utc "$(now_epoch)")" \
       '.blueprint = {commit: $c, checkedAt: $at, ok: ($ok == "yes"), result: $ok, errors: $e, warnings: $w, readmes: $r}' \
       "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || rm -f "${tmp}"
}

# ── no secret in what is released (#378) ─────────────────────────────
# gitleaks, once a fortnight on what the boundary promotes — here rather than
# on every push (operator, 2026-10-03: no daily scans): the commits since the
# last release and the tree as it stands. Findings are BROKEN — a release does
# not go out with a credential in it — and so is a scan that could not run.
# The repository's own .gitleaks.toml (the default rules + the false positives
# it allowlists) is what decides. Values are redacted: the report names the
# file, line and rule, never the secret. Sets SS_OK (yes|no|unchecked),
# SS_FINDINGS, SS_COMMIT, SS_RANGE and SS_WHY.
SS_OK=""; SS_FINDINGS=0; SS_COMMIT=""; SS_RANGE=""; SS_WHY=()
secrets_check() {
    SS_OK=""; SS_FINDINGS=0; SS_WHY=(); SS_RANGE=""
    SS_COMMIT="$(g rev-parse --short=12 HEAD 2>/dev/null || true)"
    # TAPPAAS_GITLEAKS names the binary (tests); otherwise BIN_DIR, then PATH.
    local gl="${TAPPAAS_GITLEAKS:-}"
    if [[ -z "${gl}" ]]; then
        gl="${BIN_DIR}/gitleaks"
        [[ -x "${gl}" ]] || gl="$(command -v gitleaks 2>/dev/null || true)"
    fi
    if [[ -z "${gl}" || ! -x "${gl}" ]]; then
        SS_OK="unchecked"; SS_WHY+=("gitleaks is not installed (tappaas-cicd.nix systemPackages)")
        return 0
    fi
    local prev rep_git rep_dir n_git n_dir cfg=()
    [[ -f "${REPO_DIR}/.gitleaks.toml" ]] && cfg=(--config "${REPO_DIR}/.gitleaks.toml")
    prev="$(release_tags | head -1)"
    rep_git="$(mktemp)"; rep_dir="$(mktemp)"
    if [[ -n "${prev}" ]]; then
        SS_RANGE="${prev}..${SS_COMMIT}"
        "${gl}" git "${REPO_DIR}" ${cfg[@]+"${cfg[@]}"} --log-opts="${prev}..HEAD" --redact --no-banner \
            --report-format json --report-path "${rep_git}" >/dev/null 2>&1
    else
        SS_RANGE="tree only (no release yet)"; echo '[]' > "${rep_git}"
    fi
    "${gl}" dir "${REPO_DIR}" ${cfg[@]+"${cfg[@]}"} --redact --no-banner --report-format json --report-path "${rep_dir}" >/dev/null 2>&1
    if ! n_git="$(jq -e 'length' "${rep_git}" 2>/dev/null)" || ! n_dir="$(jq -e 'length' "${rep_dir}" 2>/dev/null)"; then
        SS_OK="unchecked"; SS_WHY+=("gitleaks gave no report")
        rm -f "${rep_git}" "${rep_dir}"; return 0
    fi
    local line
    while IFS= read -r line; do
        [[ -n "${line}" ]] && SS_WHY+=("${line}")
    done < <(jq -rs --arg r "${REPO_DIR}/" \
        'add | map("\(.File | ltrimstr($r)):\(.StartLine) [\(.RuleID)]\(if .Commit != "" then " in " + .Commit[0:8] else "" end)")
         | unique | .[:8][]' "${rep_git}" "${rep_dir}" 2>/dev/null)
    SS_FINDINGS=$(( n_git + n_dir ))
    (( SS_FINDINGS <= 8 )) || SS_WHY+=("… $(( SS_FINDINGS )) finding(s) in all")
    rm -f "${rep_git}" "${rep_dir}"
    if (( SS_FINDINGS == 0 )); then SS_OK="yes"; else SS_OK="no"; fi
    return 0
}

secrets_line() {
    case "${SS_OK}" in
        yes) printf 'no secret found at %s (%s)' "${SS_COMMIT}" "${SS_RANGE}" ;;
        no)  printf 'SECRETS found at %s: %s finding(s) (%s)' "${SS_COMMIT}" "${SS_FINDINGS}" "${SS_RANGE}" ;;
        *)   printf 'the secret scan could not run' ;;
    esac
}

record_secrets() {
    local tmp="${STATE_FILE}.tmp.$$"
    [[ -f "${STATE_FILE}" ]] || return 0
    jq --arg c "${SS_COMMIT}" --arg ok "${SS_OK}" --argjson n "${SS_FINDINGS}" --arg r "${SS_RANGE}" \
       --arg at "$(iso_utc "$(now_epoch)")" \
       '.secrets = {commit: $c, checkedAt: $at, ok: ($ok == "yes"), result: $ok, findings: $n, range: $r}' \
       "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || rm -f "${tmp}"
}

# Release images (template, firewall) a module downloads from imageLocation (and
# its imageLocationFallback) must be published before the tree that names them
# is promoted: 2.2 named
# nixos-template-v1.4, whose tag never reached the GitHub repo that builds it, so
# makerfloss's first night on 2.2 failed the templates update with a 404.
# The URL is joined as Create-TAPPaaS-VM.sh joins it (one slash between).
# Only a 404/410 means "not published". A 5xx, a timeout or a network error says
# nothing about the image (github.com's edge answered 504 to every page on
# 2026-11-08 while the asset downloaded through the API): the probe retries, then
# asks the GitHub release API, and what it still cannot settle is UNVERIFIED — a
# wait the operator may accept, never a refusal.
# IMG_MISSING / IMG_UNVERIFIED: "<module> <url>" per image (IMG_WHY: why, per
# unverified one). Tests: TAPPAAS_TRAIN_FETCH replaces the download probe
# (`cmd <url>`: rc 0 published, rc 3 unreachable, any other rc not found);
# TAPPAAS_TRAIN_API replaces the release API call (`cmd <api-url>` prints the JSON,
# rc 0 found, rc 3 unreachable, other not found); TAPPAAS_TRAIN_RETRY_SLEEP the pause.
image_probe() {   # $1 = url -> sets IP_STATE (ok|missing|unknown), IP_WHY
    local url="$1" code="" try rc
    IP_STATE="unknown"; IP_WHY=""
    for try in 1 2 3; do
        if [[ -n "${TAPPAAS_TRAIN_FETCH:-}" ]]; then
            rc=0; ${TAPPAAS_TRAIN_FETCH} "${url}" >/dev/null 2>&1 || rc=$?
            case "${rc}" in 0) code=200 ;; 3) code=000 ;; *) code=404 ;; esac
        else
            code="$(curl -sL --max-time 20 -r 0-0 -o /dev/null -w '%{http_code}' "${url}" 2>/dev/null)" || true
            [[ -n "${code}" ]] || code=000
        fi
        case "${code}" in
            200|206) IP_STATE="ok"; return 0 ;;
            404|410) IP_STATE="missing"; return 0 ;;
        esac
        IP_WHY="HTTP ${code/#000/no answer}"
        (( try < 3 )) && sleep "${TAPPAAS_TRAIN_RETRY_SLEEP:-$(( try * 3 ))}"
    done
    # The download URL could not be reached: for a GitHub release, the API knows
    # whether the tag's release holds the asset.
    local re='^https://github\.com/([^/]+)/([^/]+)/releases/download/([^/]+)/([^/]+)$'
    [[ "${url}" =~ ${re} ]] || return 0
    local owner="${BASH_REMATCH[1]}" repo="${BASH_REMATCH[2]}" tag="${BASH_REMATCH[3]}" asset="${BASH_REMATCH[4]}"
    local api="https://api.github.com/repos/${owner}/${repo}/releases/tags/${tag}" body="" acode
    if [[ -n "${TAPPAAS_TRAIN_API:-}" ]]; then
        rc=0; body="$(${TAPPAAS_TRAIN_API} "${api}" 2>/dev/null)" || rc=$?
        case "${rc}" in 0) acode=200 ;; 3) acode=000 ;; *) acode=404 ;; esac
    else
        body="$(curl -s --max-time 20 -w $'\n%{http_code}' "${api}" 2>/dev/null)" || true
        acode="${body##*$'\n'}"; body="${body%$'\n'*}"
    fi
    case "${acode}" in
        200) if jq -e --arg a "${asset}" 'any(.assets[]?; .name == $a and (.state // "uploaded") == "uploaded")' \
                  >/dev/null 2>&1 <<<"${body}"; then IP_STATE="ok"
             else IP_STATE="missing"; fi ;;
        404) IP_STATE="missing" ;;
        *)   acode="${acode:-000}"; IP_WHY="${IP_WHY}; the release API: HTTP ${acode/#000/no answer}" ;;
    esac
}

images_check() {
    IMG_MISSING=(); IMG_UNVERIFIED=(); IMG_WHY=(); IMG_COUNT=0
    local f url
    # Both locations: imageLocation and imageLocationFallback serve the same
    # file, and an install falls back on the second only if it is there.
    while IFS= read -r f; do
        while IFS= read -r url; do
            [[ -n "${url}" ]] || continue
            IMG_COUNT=$((IMG_COUNT+1))
            image_probe "${url}"
            case "${IP_STATE}" in
                ok) ;;
                missing) IMG_MISSING+=("$(basename "${f}" .json) ${url}") ;;
                *)       IMG_UNVERIFIED+=("$(basename "${f}" .json) ${url}"); IMG_WHY+=("${IP_WHY}") ;;
            esac
        done < <(jq -r '(.config["cluster:vm"] // .) | select((.imageType // "") == "img") | . as $c
                     | ($c.imageLocation, $c.imageLocationFallback) | select((. // "") | startswith("http"))
                     | sub("/+$"; "") + "/" + ($c.image | sub("^/+"; ""))' "${REPO_DIR}/${f}" 2>/dev/null)
    done < <(g ls-files -- 'src/*.json' | grep -v -e '/test' -e 'fields.json$' -e 'schemas/')
}

# ── container image pins (#750, ADR-028 D4) ──────────────────────────
# Each pin in src/image-pins.json: its age and how far upstream is ahead, at
# every boundary — the cadence a container pin never had. A pin older than the
# tripwire (45 days, as D4) with a newer upstream is STALE: reported, recorded,
# and NEVER a refusal — moving a pin is its maintainer's reviewed change, and a
# stale pin is a release decision (D4). Sets IP_JSON (the report), IP_STALE,
# IP_OK (yes|unchecked).
IP_JSON=""; IP_STALE=0; IP_OK=""
pins_check() {
    IP_JSON=""; IP_STALE=0; IP_OK="unchecked"
    local tool="${TAPPAAS_IMAGE_PINS:-${REPO_DIR}/src/foundation/tappaas-cicd/scripts/image-pins.py}"
    [[ -f "${REPO_DIR}/src/image-pins.json" && -e "${tool}" ]] || return 0
    IP_JSON="$(python3 "${tool}" --repo "${REPO_DIR}" --json 2>/dev/null || true)"
    jq -e '.pins | type == "array"' >/dev/null 2>&1 <<<"${IP_JSON}" || { IP_JSON=""; return 0; }
    IP_STALE="$(jq -r '.stale // 0' <<<"${IP_JSON}")"
    IP_OK="yes"
}

# One line per pin, for status and the boundary alike.
pins_report() {
    if [[ "${IP_OK}" != "yes" ]]; then
        warn "  ⧗ container image pins could not be checked (src/image-pins.json, scripts/image-pins.py)"
        return 0
    fi
    local line
    while IFS=$'\t' read -r st line; do
        [[ -n "${line}" ]] || continue
        case "${st}" in
            stale) warn "  ⧗ ${line}" ;;
            *)     info "  ${GN}✓${CL} ${line}" ;;
        esac
    done < <(jq -r '.pins[] |
        [.status, (
          if .status == "digest" then "image \(.module): \(.image) by digest, \(.ageDays // "?")d old (age only)"
          elif .status == "unreadable" then "image \(.module): pin not found in \(.file)"
          elif .status == "unknown" then "image \(.module): \(.image):\(.pinned), \(.ageDays // "?")d old — upstream not checked"
          elif (.newer // 0) == 0 then "image \(.module): \(.image):\(.pinned), \(.ageDays)d old — current"
          else "image \(.module): \(.image):\(.pinned), \(.ageDays)d old — \(.newer) newer, latest \(.latest)\(if .status == "stale" then " — STALE (tripwire 45d; \(.maintainer))" else "" end)"
          end) + (if ((.mismatch // []) | length) > 0 then " — a copy differs: \(.mismatch | join("; "))" else "" end)] | @tsv' <<<"${IP_JSON}")
    local n; n="$(jq -r '.unlisted | length' <<<"${IP_JSON}")"
    (( n == 0 )) || info "  · ${n} image(s) in the tree not yet in src/image-pins.json: $(jq -r '[.unlisted[].image] | join(", ")' <<<"${IP_JSON}")"
}

pins_line() {
    case "${IP_OK}" in
        yes) printf '%s pin(s), %s stale' "$(jq -r '.pins | length' <<<"${IP_JSON}")" "${IP_STALE}" ;;
        *)   printf 'not checked' ;;
    esac
}

record_pins() {
    local tmp="${STATE_FILE}.tmp.$$"
    [[ -f "${STATE_FILE}" && "${IP_OK}" == "yes" ]] || return 0
    jq --argjson r "${IP_JSON}" --arg at "$(iso_utc "$(now_epoch)")" \
       '.imagePins = {checkedAt: $at, stale: $r.stale, pins: [$r.pins[] | {module, image, pinned, ageDays, latest, newer, status}], unlisted: [$r.unlisted[].image]}' \
       "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || rm -f "${tmp}"
}

# ── preflight (design: phase 0) ──────────────────────────────────────
# Every one of these is a refusal, not a warning: a release script that warns
# and proceeds is one nobody reads the output of.
#
# Two kinds of "no", and they are not the same (that distinction is why a
# soak-in-progress must not read like a diverged channel):
#   WAIT   — correct today, resolves itself with time. Only --force-boundary.
#   BROKEN — a human must look. --force-boundary does NOT lift these.
PF_WAIT=(); PF_BROKEN=()
preflight() {
    read_train
    check_ancestry
    PF_WAIT=(); PF_BROKEN=()

    # This site must be the unstable one: a production site promoting its own
    # untested code is the failure the train exists to prevent.
    [[ "${SITE_CHANNEL}" == "unstable" ]] \
        || PF_BROKEN+=("this site's channel is '${SITE_CHANNEL:-unset}', not 'unstable' — a boundary is driven from where development is proven")

    # A tree nobody can reproduce must not become a release.
    [[ -z "$(g status --porcelain)" ]] || PF_BROKEN+=("the checkout has uncommitted changes")
    [[ "$(g rev-parse HEAD)" == "$(g rev-parse origin/main)" ]] \
        || PF_BROKEN+=("the checkout is not at origin/main — pull or push before promoting")

    # Find out about the credential now, not after the pin has moved.
    g push --dry-run origin "origin/main:refs/heads/main" >/dev/null 2>&1 \
        || PF_BROKEN+=("cannot push to origin — the boundary would stop halfway")

    (( ANCESTRY_OK )) || PF_BROKEN+=("${ANCESTRY_WHY}")

    # A sweep mid-flight is reading the branch this is about to move.
    local sweep; sweep="$(systemctl show -p ActiveState --value update-tappaas.service 2>/dev/null)"
    case "${sweep}" in active|activating|reloading|deactivating)
        PF_WAIT+=("a sweep is running here (${sweep}) — it is reading the branch this would move") ;;
    esac

    # The design's "no sweep active HERE or on the staging site": a sweep there
    # is reading the branch this is about to move under it. Only checkable when
    # the operator has named the host — there is no cross-site registry.
    if [[ -n "${STAGING_HOST}" ]]; then
        local rsweep
        rsweep="$(sat_ssh "${STAGING_HOST}" 'systemctl show -p ActiveState --value update-tappaas.service' 2>/dev/null)"
        if [[ -z "${rsweep}" ]]; then
            PF_BROKEN+=("cannot reach the staging site '${STAGING_HOST}' — phase 6 could not verify the promotion")
        else
            case "${rsweep}" in active|activating|reloading|deactivating)
                PF_WAIT+=("a sweep is running on the staging site (${rsweep})") ;;
            esac
        fi
    fi

    # Never promote on top of an estate that is already failing: the new pin
    # would be blamed for a failure that predates it.
    local last="${CONFIG_DIR}/last-update-result.json"
    if [[ -r "${last}" ]] && [[ "$(jq -r '.ok // true' "${last}" 2>/dev/null)" != "true" ]]; then
        PF_BROKEN+=("this site's last sweep failed ($(jq -r '(.failed_modules // []) | join(", ")' "${last}" 2>/dev/null)) — fix that first")
    fi

    local fault; fault="$(jq -r '.fault.what // empty' "${STATE_FILE}" 2>/dev/null)"
    [[ -z "${fault}" ]] || PF_BROKEN+=("an unresolved staging fault blocks promotion: ${fault}")

    # Nor with an image a module downloads that nobody can download.
    images_check
    local im; for im in ${IMG_MISSING+"${IMG_MISSING[@]}"}; do
        PF_BROKEN+=("release image not published: ${im} — publish it before promoting")
    done
    local iu; for iu in ${IMG_UNVERIFIED+"${!IMG_UNVERIFIED[@]}"}; do
        PF_WAIT+=("release image not verified, its host did not answer (${IMG_WHY[$iu]}): ${IMG_UNVERIFIED[$iu]} — retry later, or accept it with --force-boundary")
    done

    # A release does not go out with a module that is not a whole module.
    blueprint_check
    if [[ "${BP_OK}" != "yes" ]]; then
        local w; PF_BROKEN+=("$(blueprint_line) — module-manager validate --blueprint --repo ${REPO_DIR}")
        for w in ${BP_WHY+"${BP_WHY[@]}"}; do PF_BROKEN+=("    ${w}"); done
    fi

    # Nor with a credential in it (#378).
    secrets_check
    if [[ "${SS_OK}" != "yes" ]]; then
        local sw; PF_BROKEN+=("$(secrets_line) — false positive: .gitleaks.toml; real: rotate, then remove")
        for sw in ${SS_WHY+"${SS_WHY[@]}"}; do PF_BROKEN+=("    ${sw}"); done
    fi

    local started; started="$(soak_started)"
    if [[ -z "${started}" ]]; then
        PF_BROKEN+=("the soak clock has not been started — run '${SCRIPT_NAME} init'")
    else
        local days_in=$(( ( $(now_epoch) - started ) / 86400 ))
        (( days_in >= BOUNDARY_DAYS )) \
            || PF_WAIT+=("the soak is ${days_in} of ${BOUNDARY_DAYS} days — promoting now makes staging a formality")
    fi
    return 0
}

report_preflight() {
    local b w
    for b in ${PF_BROKEN+"${PF_BROKEN[@]}"}; do error "  ✗ ${b}"; done
    for w in ${PF_WAIT+"${PF_WAIT[@]}"};   do warn  "  ⧗ ${w}"; done
    (( ${#PF_BROKEN[@]} == 0 && ${#PF_WAIT[@]} == 0 )) && info "  ${GN}✓${CL} preflight clear"
    return 0
}

# ── boundary (design: phases 1-6) ────────────────────────────────────
# Recorded after every phase, so a boundary that fails halfway can be resumed
# rather than restarted: phases 3-5 are pushes, and re-running a push that
# already happened is how `main` and `staging` come to disagree about what was
# promoted.
phase_done() {
    local ph="$1" tmp="${STATE_FILE}.tmp.$$"
    jq --arg p "${ph}" '.boundary.phasesDone = ((.boundary.phasesDone // []) + [$p] | unique)' \
       "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || rm -f "${tmp}"
}
phase_pending() {   # 1 = still to do
    local ph="$1"
    [[ "${RESUME}" == "1" ]] || return 0
    jq -e --arg p "${ph}" '((.boundary.phasesDone // []) | index($p)) != null' \
        "${STATE_FILE}" >/dev/null 2>&1 && return 1 || return 0
}

# Fast-forward one channel ref onto another, on the forge. Refuses anything
# else: a channel that would need a merge is a channel someone pushed to.
promote_ref() {
    local from="$1" to="$2"
    # A named alternative may not exist yet: creating it is the point of
    # rehearsing a promotion. `stable` is never created here — a production
    # channel that appears because of a typo is the failure this train prevents.
    if ! g rev-parse --verify --quiet "origin/${to}" >/dev/null; then
        if [[ "${to}" == "stable" ]]; then
            error "origin/stable does not exist — create the production channel deliberately, not from a promotion"
            return 1
        fi
        warn "  origin/${to} does not exist — creating it at ${from} (rehearsal target)"
        [[ "${DRY_RUN}" == "1" ]] && { info "    (dry run: not pushed)"; return 0; }
        g push origin "origin/${from}:refs/heads/${to}" >/dev/null 2>&1 \
            || { error "could not create ${to}"; return 1; }
        g fetch --quiet origin "${to}"; return 0
    fi
    if ! g merge-base --is-ancestor "origin/${to}" "origin/${from}"; then
        error "origin/${to} is not an ancestor of origin/${from} — refusing a non-fast-forward promotion"
        return 1
    fi
    if [[ "$(g rev-parse "origin/${from}")" == "$(g rev-parse "origin/${to}")" ]]; then
        info "  ${to} already matches ${from} — nothing to promote"
        return 0
    fi
    info "  promoting ${from} → ${to} ($(g rev-list --count "origin/${to}..origin/${from}") commits)"
    [[ "${DRY_RUN}" == "1" ]] && { info "    (dry run: not pushed)"; return 0; }
    g push origin "origin/${from}:refs/heads/${to}" >/dev/null 2>&1 \
        || { error "push ${from} → ${to} failed"; return 1; }
    g fetch --quiet origin "${to}"
    return 0
}

# ── promotion with patch lines (ADR-048 D3 "At a boundary") ──────────
# The release leaving staging has two lines. Public production (this forge's
# stable, and from it Codeberg's) moves to its rel tip; subscriber production
# reads its sub tip from TAPPaaSBiz/TAPPaaS, which the forge's publish job
# fills from the signed tags. Neither is a fast-forward of the line before it:
# the verifier's cross-line rule is what lets a site follow.

# The release on staging when it has patch lines; 1 when it has none.
boundary_lines_release() {
    local tx; tx="$(version_of origin/staging | cut -d+ -f1 | cut -d. -f1-2)"
    [[ -n "${tx}" ]] && g rev-parse --verify --quiet "origin/sub/${tx}" >/dev/null || return 1
    echo "${tx}"
}

promote_lines_production() {
    local tx rel old
    tx="$(boundary_lines_release)"
    pl_check_line "${tx}" || { error "the ${tx} lines disagree — no production move: ${PL_WHY}"; return 1; }
    rel="$(g rev-parse "origin/rel/${tx}")"; old="$(g rev-parse origin/stable)"
    [[ -n "$(release_tag_at "${rel}")" ]] || { error "rel/${tx}'s tip $(g rev-parse --short "${rel}") has no public tag — run sign-day first"; return 1; }
    [[ -n "$(sub_tag_at "$(g rev-parse "origin/sub/${tx}")")" ]] \
        || warn "  sub/${tx}'s tip has no subscriber tag: subscribers stay on their last one until sign-day"
    if [[ "${rel}" == "${old}" ]]; then info "  stable already at rel/${tx}"; return 0; fi
    info "  public production: stable $(g rev-parse --short "${old}") → rel/${tx} $(g rev-parse --short "${rel}") ($(release_tag_at "${rel}"))"
    [[ "${DRY_RUN}" == "1" ]] && { info "    (dry run: not pushed)"; return 0; }
    g push -q --force-with-lease="stable:${old}" origin "${rel}:refs/heads/stable" || { error "could not move stable"; return 1; }
    g fetch --quiet origin stable
    production_mark "${tx}"
}

# Staging sits on its release's sub; the new cut comes from main, which does not
# descend from the cherry-picks. The lease keeps it from overwriting a move it
# did not see.
promote_lines_staging() {
    local old; old="$(g rev-parse origin/staging)"
    info "  staging leaves its patch line: $(g rev-parse --short "${old}") → main $(g rev-parse --short origin/main)"
    [[ "${DRY_RUN}" == "1" ]] && { info "    (dry run: not pushed)"; return 0; }
    g push -q --force-with-lease="staging:${old}" origin "origin/main:refs/heads/staging" || { error "could not move staging"; return 1; }
    g fetch --quiet origin staging
}

# After the tag: the new release gets its lines, patches counted from its cut;
# the release that left production is retired once its tips are tagged.
boundary_lines() {
    local cut="$1" x keep_s keep_p
    if ! g rev-parse --verify --quiet "origin/sub/${cut}" >/dev/null; then
        ( line_open "${cut}" --at "v${cut}" --from "$(g rev-parse origin/main)" ) || { error "could not open the ${cut} lines"; return 1; }
    fi
    keep_s="$(version_of origin/staging | cut -d+ -f1 | cut -d. -f1-2)"
    keep_p="$(version_of origin/stable | cut -d+ -f1 | cut -d. -f1-2)"
    for x in $(pl_lines); do
        [[ "${x}" == "${keep_s}" || "${x}" == "${keep_p}" ]] && continue
        ( line_close "${x}" ) || warn "  the ${x} lines stay open: $(echo "retire them with line close ${x} once their tips are signed")"
    done
}

# ── phase 1: branch, and move the estate pin ─────────────────────────
# One lock decides the estate (ADR-028 D1), so this is one command. The branch
# exists so the move is reviewable and revertible before it reaches main.
# Phase 1 leaves the checkout as it found it when it gives up. Preflight has
# already refused a dirty tree (PF_BROKEN), so these two files are ours alone —
# and a half-moved pin left behind would make the NEXT run's preflight refuse.
abandon_phase_branch() {
    # One at a time: a pathspec that matches nothing makes `git checkout --`
    # restore nothing at all, which is the opposite of what this is for.
    local f
    for f in src/foundation/templates/flake.nix \
             src/foundation/templates/flake.lock \
             src/foundation/tappaas-cicd/flake.lock; do
        [[ -e "${REPO_DIR}/${f}" ]] && g checkout -q -- "${f}"
    done
    g checkout -q main
    g branch -D "${1}" >/dev/null 2>&1
    return 1
}

do_phase_branch() {
    local br; br="pin/$(date -u +%Y-w%V)"
    info "${BOLD}Phase 1: ${br} — refresh the estate pin${CL}"
    local before; before="$(jq -r '.nodes.nixpkgs.locked.rev // empty' "${PIN_LOCK}")"
    if [[ "${DRY_RUN}" == "1" ]]; then
        info "  (dry run) would branch ${br} and update ${PIN_LOCK##*/}"
        return 0
    fi

    g rev-parse --verify --quiet "${br}" >/dev/null && g branch -D "${br}" >/dev/null 2>&1
    g checkout -q -b "${br}" origin/main || { error "could not branch ${br}"; return 1; }

    # A version move edits the REF; a patch refresh only re-resolves it. Both
    # then update the lock, which is why they are one rhythm and not two.
    # Only templates/flake.nix carries a ref — the mothership follows it (D1).
    local nixfile="${REPO_DIR}/src/foundation/templates/flake.nix"
    if [[ -n "${TO_BRANCH}" ]]; then
        local from_ref
        from_ref="$(sed -n 's|.*github:NixOS/nixpkgs/\([^"]*\)".*|\1|p' "${nixfile}" | head -1)"
        # Without a ref to replace, the substitution below would corrupt the
        # file rather than fail, so read it as "I do not understand this flake".
        [[ -n "${from_ref}" ]] \
            || { error "no github:NixOS/nixpkgs/<ref> found in ${nixfile#"${REPO_DIR}/"}"
                 abandon_phase_branch "${br}"; return 1; }
        if [[ "${from_ref}" == "${TO_BRANCH}" ]]; then
            info "  already tracking ${TO_BRANCH}"
        else
            info "  version move: ${from_ref} → ${TO_BRANCH}"
            sed -i.bak "s|github:NixOS/nixpkgs/${from_ref}|github:NixOS/nixpkgs/${TO_BRANCH}|" "${nixfile}" \
                && rm -f "${nixfile}.bak" \
                || { error "could not rewrite ${nixfile##*/}"; abandon_phase_branch "${br}"; return 1; }
        fi
    fi

    ( cd "${REPO_DIR}/src/foundation/templates" \
      && nix flake update --extra-experimental-features "nix-command flakes" ) >/dev/null 2>&1 \
        || { error "nix flake update failed"; abandon_phase_branch "${br}"; return 1; }
    # D1 says one pin, but `follows` only decides where the mothership LOOKS —
    # its own lock keeps a copy of the node until it is re-locked (measured on
    # hrossen 2026-09-23: templates moved to 26.05 and the mothership's flake
    # still resolved the old revision). Two locks that disagree is the split
    # pin #709 is about, so both move here or neither does.
    local cicd_dir="${REPO_DIR}/src/foundation/tappaas-cicd"
    if [[ -f "${cicd_dir}/flake.lock" ]]; then
        ( cd "${cicd_dir}" \
          && nix flake update --extra-experimental-features "nix-command flakes" ) >/dev/null 2>&1 \
            || { error "the mothership lock could not follow the new pin"; abandon_phase_branch "${br}"; return 1; }
    fi

    local after; after="$(jq -r '.nodes.nixpkgs.locked.rev // empty' "${PIN_LOCK}")"
    if [[ -f "${cicd_dir}/flake.lock" ]]; then
        local cicd_rev
        cicd_rev="$(jq -r '.nodes.nixpkgs.locked.rev // empty' "${cicd_dir}/flake.lock")"
        # Each update resolves the ref on its own, so a branch tip that moved
        # between the two would leave the mothership on a different revision
        # from every guest — silently, which is the whole danger.
        [[ "${cicd_rev}" == "${after}" ]] || {
            error "the two locks disagree: guests ${after:0:12}, mothership ${cicd_rev:0:12}"
            abandon_phase_branch "${br}"; return 1; }
    fi
    if [[ "${before}" == "${after}" ]]; then
        # A frozen branch, or one already current. Not an error — but an empty
        # commit would make the record claim a move that did not happen.
        warn "  the pin did not move (${before:0:12}) — the branch is likely frozen or already current"
        if [[ "${ALLOW_NO_PIN_CHANGE}" != "1" ]]; then
            info "  a frozen branch cannot refresh. Move the release instead: --to <nixos-XX.YY>"
            info "  or prove what is already pinned: --allow-no-pin-change"
            abandon_phase_branch "${br}"
            return 1
        fi
        # The boundary's value here is the PROOF, not the move: the pin was
        # landed by other means and this run exists to put it through the guest,
        # the sweep and the deep test. There is nothing to branch, so the site
        # proves `main` itself and phase 3 becomes a no-op.
        info "  --allow-no-pin-change: proving what is already pinned, on main"
        abandon_phase_branch "${br}" || true
        local tmp0="${STATE_FILE}.tmp.$$"
        jq --arg p "${before}" \
           '.boundary = ((.boundary // {}) + {branch: "main", pinFrom: $p, pinTo: $p, noPinChange: true})' \
           "${STATE_FILE}" > "${tmp0}" && mv -f "${tmp0}" "${STATE_FILE}" || rm -f "${tmp0}"
        return 0
    fi
    info "  pin ${before:0:12} → ${after:0:12}"
    pin_gate "${REPO_DIR}/src/foundation/templates" "${before}" || { abandon_phase_branch "${br}"; return 1; }
    # One pathspec that matches nothing makes `git add` stage NOTHING, and the
    # commit below then fails with the pin already rewritten on disk — so each
    # path is offered on its own.
    local f
    for f in src/foundation/templates/flake.nix \
             src/foundation/templates/flake.lock \
             src/foundation/tappaas-cicd/flake.lock; do
        [[ -e "${REPO_DIR}/${f}" ]] && g add "${f}"
    done
    local msg="chore(pin): estate nixpkgs ${before:0:12} -> ${after:0:12}"
    [[ -n "${TO_BRANCH}" ]] && msg="chore(pin): estate nixpkgs moves to ${TO_BRANCH}"
    g commit -q -m "${msg}" \
        || { error "could not commit the pin"; abandon_phase_branch "${br}"; return 1; }
    # The site can only TRACK a branch the forge has — repo-sync reconciles
    # against origin, not against whatever happens to be on this disk.
    #
    # --force-with-lease, because this ref is the train's own scratch: it is cut
    # from origin/main afresh every run, so a boundary retried in the SAME week
    # (a blocked one, fixed and re-run) carries a different commit under the
    # same name and a plain push is refused as non-fast-forward. The lease still
    # refuses if the ref moved to something this run has not seen.
    g push -q --force-with-lease origin "${br}" \
        || { error "could not publish ${br}"; abandon_phase_branch "${br}"; return 1; }

    local tmp="${STATE_FILE}.tmp.$$"
    jq --arg b "${br}" --arg f "${before}" --arg t "${after}" \
       '.boundary = ((.boundary // {}) + {branch: $b, pinFrom: $f, pinTo: $t})' \
       "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || rm -f "${tmp}"
    return 0
}

# ── phase 1b: the CVE cleanup (ADR-045 D2) ───────────────────────────
# After the pin gate passed, before anything is proved: the VEX statements no
# channel ships after this boundary — the new main and staging (the candidate)
# and the new stable (the release staging holds now) — leave, committed to the pin
# branch so the change is in the release and in its history. The ones a version
# change made inapplicable (CARRIED) stay, for a person to confirm with
# `cve-triage.sh carry`. Judged by the gate's own preview of this pin; a gate that
# could not judge, or a CVE match that failed, removes nothing.
VEX_CLEAN_FILE="${CONFIG_DIR}/train-vex-clean.json"
do_phase_cve() {
    local br f="${CONFIG_DIR}/train-preview-boundary.json" rc out files n
    br="$(jq -r '.boundary.branch // empty' "${STATE_FILE}")"
    info "${BOLD}Phase 1b: VEX cleanup — statements no channel ships leave the pin branch${CL}"
    if [[ -z "${br}" || "${br}" == "main" ]]; then
        info "  no pin branch (the pin did not move): nothing is cleaned — the next boundary that moves the pin cleans"
        return 0
    fi
    if [[ ! -s "${f}" ]] || ! jq -e '.vexStatements | type == "array"' "${f}" >/dev/null 2>&1; then
        warn "  the pin gate could not judge the VEX statements — none is removed"
        return 0
    fi
    if [[ "$(jq -r '.to // empty' "${f}")" != "$(jq -r '.boundary.pinTo // empty' "${STATE_FILE}")" ]]; then
        warn "  the gate's preview is not of the pin this boundary took — no VEX statement is removed"
        return 0
    fi
    if ! jq -e '(.errors // []) | length == 0' "${f}" >/dev/null 2>&1; then
        warn "  the pin gate's CVE match failed — no VEX statement is removed"
        return 0
    fi
    [[ "$(g rev-parse --abbrev-ref HEAD)" == "${br}" ]] || g checkout -q "${br}" \
        || { error "could not check out ${br}"; return 1; }
    # The release's acks, as deferrals in their component records: committed below
    # with the generated VEX.
    defer_acked
    rm -f "${VEX_CLEAN_FILE}"
    out="$(python3 "${TRAIN_SCRIPTS}/cve-triage.py" --repo "${REPO_DIR}" clean --preview "${f}" --report "${VEX_CLEAN_FILE}" 2>&1)"; rc=$?
    [[ -n "${out}" ]] && sed 's/^/  /' <<<"${out}"
    if (( rc != 0 )) || [[ ! -s "${VEX_CLEAN_FILE}" ]]; then
        error "  the VEX cleanup failed — nothing was committed"
        local x; for x in $(g diff --name-only -- '*-vex.json'); do g checkout -q -- "${x}"; done
        return 1
    fi
    mapfile -t files < <(jq -r '.files[]' "${VEX_CLEAN_FILE}")
    if (( ${#files[@]} > 0 )); then
        local x; for x in "${files[@]}"; do g add -- "${x}"; done
        n="$(jq '.removed | length' "${VEX_CLEAN_FILE}")"
        if ! g diff --cached --quiet; then
            g commit -q -m "chore(vex): remove ${n} statement(s) no channel ships" \
                || { error "could not commit the VEX cleanup"; return 1; }
        fi
    else
        info "  nothing to remove"
    fi
    # A module with component records has its VEX generated from them, for the
    # versions the site and the preview see now.
    local exp_file="${CONFIG_DIR}/train-vex-export.json" gen
    rm -f "${exp_file}"
    out="$(python3 "${TRAIN_SCRIPTS}/cve-triage.py" --repo "${REPO_DIR}" export --report "${exp_file}" 2>&1)"; rc=$?
    [[ -n "${out}" ]] && sed 's/^/  /' <<<"${out}"
    if (( rc != 0 )) || [[ ! -s "${exp_file}" ]]; then
        error "  the VEX could not be generated from the component records — nothing was committed"
        local x; for x in $(g diff --name-only -- '*-vex.json'); do g checkout -q -- "${x}"; done
        return 1
    fi
    mapfile -t gen < <(jq -r '.files[]' "${exp_file}"; g diff --name-only -- '*-components.json')
    if (( ${#gen[@]} > 0 )); then
        local x; for x in "${gen[@]}"; do g add -- "${x}"; done
        if ! g diff --cached --quiet; then
            g commit -q -m "chore(vex): component records and the VEX generated from them" \
                || { error "could not commit the generated VEX"; return 1; }
        fi
    fi
    # Published before the site tracks the branch: phase 2 proves what is on the forge.
    if [[ "$(g rev-parse "${br}")" != "$(g rev-parse "origin/${br}" 2>/dev/null)" ]]; then
        g push -q origin "${br}" || { error "could not publish the VEX cleanup on ${br}"; return 1; }
        g fetch --quiet origin "${br}"
    fi
    local tmp="${STATE_FILE}.tmp.$$"
    jq --slurpfile r "${VEX_CLEAN_FILE}" '.boundary.vex = {removed: $r[0].removed, pruned: ($r[0].pruned | length), carried: $r[0].carried}' \
        "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || rm -f "${tmp}"
    return 0
}

# The plan's line for the cleanup: what the last preview would remove.
vex_plan() {
    if [[ -s "${PREVIEW_FILE}" ]] && jq -e '.vexStatements | type == "array"' "${PREVIEW_FILE}" >/dev/null 2>&1; then
        info "  1b clean VEX on the pin branch: the last preview has $(jq '[.vexStatements[] | select(.class == "gone")] | length' "${PREVIEW_FILE}") statement(s) gone (removed), $(jq '[.vexStatements[] | select(.class == "carried")] | length' "${PREVIEW_FILE}") carried (kept, to confirm)"
    else
        info "  1b clean VEX on the pin branch: what the pin gate finds no channel ships"
    fi
}

# ── phase 2: prove it HERE, guest first ──────────────────────────────
# The order is the point (ADR-028 D9): a guest that fails the new pin is
# snapshot-rolled back by update-module.sh, and the control plane stays able to
# investigate. The mothership meets the revision only after a guest has.
# The site's own declaration of this checkout. `site.json` is what the sweep
# reconciles the working tree to, so moving the checkout without moving this is
# how the pin was silently reverted mid-boundary (measured 2026-09-23).
tracked_repo() {
    local f="${CONFIG_DIR}/site.json"
    jq -r --arg p "${REPO_DIR}" \
       '(.repositories // []) | map(select(.path == $p)) | .[0].name // empty' "${f}" 2>/dev/null
}

# Point the site's declaration at <branch>, so the sweep's repo-sync keeps the
# checkout there instead of resetting it back to `main` half way through.
declare_branch() {
    local repo="$1" branch="$2"
    [[ -n "${repo}" ]] || { error "no repository in site.json has path ${REPO_DIR}"; return 1; }
    site-manager repository modify "${repo}" --branch "${branch}" >/dev/null 2>&1 \
        || { error "could not point ${repo} at ${branch}"; return 1; }
    local on; on="$(g rev-parse --abbrev-ref HEAD)"
    [[ "${on}" == "${branch}" ]] || { error "declared ${branch} but the checkout is on ${on}"; return 1; }
    return 0
}

# While the site tracks the pin branch (from phase 2's declaration until phase 3
# puts it back), ANY exit restores main: a failed step, Ctrl-C, or the ssh session
# dropping under a long deep test (2026-11-08: the run died with the session and
# left hrossen on pin/2026-w45, so the next ordinary update ran the pin branch).
_PIN_TRACK_REPO=""
site_on_pin() {
    _PIN_TRACK_REPO="$1"
    trap 'site_back_to_main' EXIT
    trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
}
site_back_to_main() {   # idempotent; safe in a trap on a dead terminal
    [[ -n "${_PIN_TRACK_REPO}" ]] || return 0
    local repo="${_PIN_TRACK_REPO}"; _PIN_TRACK_REPO=""
    { warn "  restoring the site to main"; } 2>/dev/null || true
    declare_branch "${repo}" main 2>/dev/null \
        || { error "  the site still tracks the pin branch — run: site-manager repository modify ${repo} --branch main"; } 2>/dev/null || true
}
site_off_pin() { _PIN_TRACK_REPO=""; trap - EXIT HUP INT TERM; }

# The canary: the guest that meets a new pin first, so a bad revision is caught
# by a machine that rolls back from a snapshot. Chosen on purpose, in this order:
#   --guest <module>              this run's word
#   `canary <module>` (recorded)   the site's standing choice, in release-train.json
#   the default                   a low-risk app guest, derived from the module configs
# choose_canary sets CANARY and CANARY_WHY; it returns 1 when there is none.
CANARY=""; CANARY_WHY=""
is_nixos_guest() {
    jq -e '(.dependsOn // []) | index("templates:nixos")' "${CONFIG_DIR}/$1.json" >/dev/null 2>&1
}
# The default never risks the estate or the site's data: a NixOS guest outside the
# foundation stack that no other module depends on, with no SSO accounts
# (identity:*), no shared storage (storage:nfs) and no HA placement — then the
# smallest disk, then the name, so the choice is stable from run to run.
default_canary() {
    local files=() f
    for f in "${CONFIG_DIR}"/*.json; do [[ -f "${f}" ]] && files+=("${f}"); done
    (( ${#files[@]} > 0 )) || return 1
    jq -rn '
      [inputs | select(type == "object") | {
          n: (input_filename | split("/") | last | rtrimstr(".json")),
          d: (.dependsOn // []), s: (.stack // ""),
          disk: ((.config // {})["cluster:vm"].diskSize // "" | tostring | ascii_downcase)}] as $m
      | ($m | map(.d[] | split(":")[0]) | unique) as $used
      | $m
      | map(select((.d | index("templates:nixos")) and .s != "foundation"
                   and ((.n | IN($used[])) | not)
                   and (.d | any(startswith("identity:") or . == "storage:nfs" or . == "cluster:ha") | not)))
      | sort_by(((.disk | capture("^(?<v>[0-9.]+)(?<u>[mgt]?)")) // {v: "1e9", u: ""}
                 | (.v | tonumber) * ({"m": 0.001, "g": 1, "t": 1024, "": 1}[.u])), .n)
      | .[0].n // empty' "${files[@]}" 2>/dev/null | grep .
}
choose_canary() {
    CANARY=""; CANARY_WHY=""
    if [[ -n "${GUEST}" ]]; then
        CANARY="${GUEST}"; CANARY_WHY="--guest"; return 0
    fi
    local rec=""
    [[ -f "${STATE_FILE}" ]] && rec="$(jq -r '.canaryGuest // empty' "${STATE_FILE}" 2>/dev/null)"
    if [[ -n "${rec}" ]]; then
        if ! is_nixos_guest "${rec}"; then
            CANARY_WHY="the recorded canary ${rec} is not an installed NixOS guest"
            return 1
        fi
        CANARY="${rec}"; CANARY_WHY="the site's canary"; return 0
    fi
    CANARY="$(default_canary)" || {
        CANARY=""; CANARY_WHY="no low-risk NixOS guest to default to"; return 1; }
    CANARY_WHY="default: an app guest nothing depends on, no accounts or shared data, smallest disk"
    return 0
}

do_phase_prove() {
    local br; br="$(jq -r '.boundary.branch // empty' "${STATE_FILE}")"
    info "${BOLD}Phase 2: prove the pin here${CL}"
    choose_canary || { error "${CANARY_WHY} — record one with: ${SCRIPT_NAME} canary <module> (or --guest)"; return 1; }
    local guest="${CANARY}"
    if [[ "${DRY_RUN}" == "1" ]]; then
        info "  (dry run) would track ${br:-the pin branch}, update ${guest} first, then sweep, then test --deep"
        return 0
    fi

    # THE SITE MUST TRACK THE PIN BRANCH BEFORE ANYTHING SWEEPS.
    # The sweep refreshes the control plane, and that reconciles the checkout to
    # the branch site.json declares — so a checkout merely parked on the pin
    # branch is reset back to `main` mid-phase, and everything after that point
    # builds against the OLD revision while reporting success. Observed on
    # hrossen 2026-09-23: only the guest-first step ran on the new pin; the
    # whole sweep behind it silently did not.
    local repo; repo="$(tracked_repo)"
    [[ -n "${br}" ]] || { error "no branch recorded — re-run without --resume"; return 1; }
    info "  the site now tracks ${br} (the sweep would otherwise reset it to main)"
    declare_branch "${repo}" "${br}" || return 1

    # From here every exit restores the declaration: a site left tracking a pin
    # branch would take its next scheduled sweep from a branch nobody maintains.
    # site_on_pin covers the exits no line here sees (a signal, a dropped session).
    site_on_pin "${repo}"
    _prove_fail() { site_back_to_main; return 1; }

    info "  ${guest} meets the new pin first (a failure there rolls that guest back, not the estate)"
    if ! "${BIN_DIR}/update-module.sh" "${guest}"; then
        error "${guest} failed on the new pin — the estate is untouched and the branch is intact."
        error "  Fix it, then: ${SCRIPT_NAME} boundary --resume"
        _prove_fail; return 1
    fi
    info "  the guest is good; now the whole site"
    site-manager update || { error "the sweep failed on the new pin"; _prove_fail; return 1; }

    # The sweep is the thing that could have moved it back. Say so if it did,
    # rather than testing the old revision and calling it proof.
    local on; on="$(g rev-parse --abbrev-ref HEAD)"
    [[ "${on}" == "${br}" ]] \
        || { error "the sweep left the checkout on ${on}, not ${br} — nothing after the guest was proved"
             _prove_fail; return 1; }

    info "  deep test — nothing is promoted unless this passes"
    site-manager test --deep || { error "the deep test failed on the new pin"; _prove_fail; return 1; }
    return 0
}

# ── phase 3: land it on main ─────────────────────────────────────────
do_phase_main() {
    local br; br="$(jq -r '.boundary.branch // empty' "${STATE_FILE}")"
    [[ -n "${br}" ]] || { error "no branch recorded — re-run without --resume"; return 1; }
    if [[ "${br}" == "main" ]]; then
        # --allow-no-pin-change: nothing was branched, so there is nothing to
        # land. main is already what was proved.
        info "${BOLD}Phase 3: nothing to land — main is what was proved${CL}"
        site_off_pin
        return 0
    fi
    info "${BOLD}Phase 3: land ${br} on main${CL}"
    [[ "${DRY_RUN}" == "1" ]] && { info "  (dry run) would fast-forward main to ${br} and publish it"; return 0; }
    g checkout -q main || return 1
    g merge --ff-only "${br}" >/dev/null 2>&1 || { error "main could not fast-forward to ${br}"; return 1; }
    g push origin main >/dev/null 2>&1 || { error "could not publish main"; return 1; }
    g fetch --quiet origin main
    info "  main is now $(g rev-parse --short origin/main)"

    # Back to the channel this site runs. Until this happens its nightly sweep
    # would pull from a pin branch nobody maintains.
    declare_branch "$(tracked_repo)" main || return 1
    site_off_pin
    # The commit is an ancestor of main now, so the branch holds nothing that
    # main does not. Left behind, one accumulates every fortnight.
    g push -q origin --delete "${br}" >/dev/null 2>&1
    g branch -D "${br}" >/dev/null 2>&1
    return 0
}

# ── phases 5a/5b: number the cut, and record it ─────────────────────
tag_message() {   # $1 = version, $2 = forced (1/0)
    local prev; prev="$(release_tags | grep -vx "v$1" | head -1)"
    printf 'TAPPaaS %s\n\n' "$1"
    printf 'Cut into staging %s; reaches production at the next boundary (due %s).\n' \
        "$(day_utc "$(now_epoch)")" "$(day_utc $(( $(now_epoch) + BOUNDARY_DAYS * 86400 )))"
    printf 'Boundary:   %s\n' "$([[ "$2" == "1" ]] && echo "forced (--force-boundary)" || echo "on schedule")"
    printf 'Estate pin: nixpkgs %s\n' "$(jq -r '.nodes.nixpkgs.locked.rev // "?"' "${PIN_LOCK}" 2>/dev/null | cut -c1-12)"
    printf 'Blueprint:  %s\n' "$(blueprint_line)"
    printf 'Secrets:    %s\n' "$(secrets_line)"
    printf 'Images:     %s\n' "$(pins_line)"
    [[ -n "${prev}" ]] && printf 'Previous:   %s\n' "${prev}"
    return 0
}

do_phase_tag() {   # $1 = the version this boundary cuts, $2 = forced
    local cut="$1" tip="origin/${STAGING_BRANCH}" have
    if is_rehearsal; then
        info "  rehearsal: ${STAGING_BRANCH} would be cut as ${cut} — no version is tagged"
        return 0
    fi
    have="$(release_tag_at "${tip}")"
    # Staging did not move (it already held main), so there is no new
    # revision to number.
    if [[ -n "${have}" && "${have}" != "v${cut}" ]]; then
        info "  staging is still ${have#v} — no new revision, no new version"
        return 0
    fi
    make_release_tag "${cut}" "${tip}" "$(tag_message "${cut}" "$2")"
}

# The ack this boundary used, whole (ADR-045 D2): the items, their fingerprints,
# every note, and the pin and preview digest it was given against — kept with the
# release instead of deleted with the state. null when nothing was acknowledged.
ack_record() {
    # Only the acks the gate used (.boundary.accepted): one for an item that left
    # the gate before the boundary was not an acceptance of anything released.
    jq -c '(.boundary.accepted // null) as $used | (.ack // null) | if . == null or ((.gate // []) | length) == 0 then null else
        ((.gate // []) | if $used == null then . else map(select(. as $k | $used | index($k))) end) as $items
        | if ($items | length) == 0 then null else
        {items: $items, fingerprints: ((.items // {}) | with_entries(select(.key as $k | $items | index($k)))), notes: (.notes // []), pin: (.to // null),
         digest: (.digest // null), at: (.at // null)} end end' "${STATE_FILE}" 2>/dev/null || echo null
}

# Each module's release score and level (ADR-045 D3), its counts, the release's
# own and the values it was computed with — from the pin gate's preview of the pin
# released (or, with no pin move, the last preview of it) — and what the VEX
# cleanup did. null when no preview is of this pin.
security_record() {
    local pin f="" c
    pin="$(jq -r '.nodes.nixpkgs.locked.rev // empty' "${PIN_LOCK}" 2>/dev/null)"
    for c in "${CONFIG_DIR}/train-preview-boundary.json" "${PREVIEW_FILE}"; do
        [[ -s "${c}" && -n "${pin}" && "$(jq -r '.to // empty' "${c}" 2>/dev/null)" == "${pin}" ]] && { f="${c}"; break; }
    done
    [[ -n "${f}" ]] || { echo null; return 0; }
    jq -c --argjson vex "$(jq -c '.boundary.vex // null' "${STATE_FILE}" 2>/dev/null || echo null)" '
        if (.release // null) == null then null else
        {release: .release,
         modules: ([.modules[] | {key: .module, value: ({score, level, open, risk, carried, ack, now, fixed, decided, vex, new, decidedIds}
                     | with_entries(select(.value != null and .value != [])))}] | from_entries),
         model: .scoreModel}
        + (if ((.passedAnalysed // []) | length) > 0 then {passed: .passedAnalysed} else {} end)
        + (if $vex != null then {vex: {removed: ($vex.removed | length), pruned: $vex.pruned, carried: ($vex.carried | length)}} else {} end)
        end' "${f}" 2>/dev/null || echo null
}

# Runs BEFORE main is promoted to staging (operator, 2026-10-07): the record and
# the ROADMAP.md cut are committed to main first, so the revision cut into staging —
# and its tag — already says what it is. The new version's commit is the record
# commit itself, which cannot name its own hash: it is left empty (RELEASES.md shows
# the tag) and filled in when the version reaches production. A resumed run that
# finds staging already tagged records the tagged commit, as before.
do_phase_record() {   # $1 = the version this boundary cuts, $2 = forced, $3 = kind
    local cut="$1" entry="null" promoted subject=() commit=""
    if is_rehearsal; then info "  rehearsal: nothing is added to the release record"; return 0; fi
    if [[ "$(release_tag_at "origin/${STAGING_BRANCH}")" == "v${cut}" ]]; then
        commit="$(g rev-parse --short=12 "origin/${STAGING_BRANCH}")"
    elif g rev-parse --verify --quiet "origin/${STAGING_BRANCH}" >/dev/null \
         && g merge-base --is-ancestor origin/main "origin/${STAGING_BRANCH}"; then
        cut=""          # staging already holds main: nothing new is cut
    fi
    # The urgent fixes the channels carried (D12) are part of what is promoted
    # now: the boundary says so, and its record names them.
    local sup
    sup="$(jq -c '[(.expedited // [])[].version]' "${STATE_FILE}" 2>/dev/null || echo '[]')"
    [[ "${sup}" == "[]" || -z "${sup}" ]] || info "  this boundary supersedes the urgent fixes $(jq -r 'join(", ")' <<<"${sup}")"
    if [[ -n "${cut}" ]]; then
        entry="$(jq -n --arg v "${cut}" --arg c "${commit}" \
            --arg d "$(day_utc "$(now_epoch)")" --arg k "$3" --argjson f "$([[ "$2" == "1" ]] && echo true || echo false)" \
            --arg p "$(jq -r '.nodes.nixpkgs.locked.rev // ""' "${PIN_LOCK}" 2>/dev/null | cut -c1-12)" \
            --argjson s "${sup:-[]}" \
            --argjson acc "$(jq -c '.boundary.accepted // []' "${STATE_FILE}" 2>/dev/null || echo '[]')" \
            --argjson ack "$(ack_record)" --argjson sec "$(security_record)" \
            '{version: $v, commit: $c, staging: $d, production: null, kind: $k, forced: $f, pin: $p}
             + (if ($s | length) > 0 then {supersedes: $s} else {} end)
             + (if ($acc | length) > 0 then {accepted: $acc} else {} end)
             + (if $ack != null then {ack: $ack} else {} end)
             + (if $sec != null then {security: $sec} else {} end)')"
        subject+=("${cut} to staging")
    fi
    # Production holds a release only when the revision it took was one; the
    # first boundary promotes what staging held before versions existed.
    promoted="$(version_of "origin/${PROD_BRANCH}")"
    [[ "${promoted}" == *+* ]] && promoted=""
    [[ -n "${promoted}" ]] && subject+=("${promoted} to production")
    (( ${#subject[@]} > 0 )) || { info "  nothing new to record"; return 0; }
    local joined="${subject[0]}"
    (( ${#subject[@]} > 1 )) && joined+=", ${subject[1]}"
    record_release "${entry}" "${promoted}" "chore(release): ${joined}" "$(g rev-parse --short=12 "origin/${PROD_BRANCH}")" "${cut}"
}

cmd_boundary() {
    preflight
    echo
    info "${BOLD}Boundary preflight${CL}"
    report_preflight
    # Kept whatever the verdict, so the record says which commit met — or did
    # not meet — the blueprint at each boundary. A dry run records nothing.
    pins_check
    info "${BOLD}Container image pins${CL} (reported, never a refusal)"
    pins_report
    [[ "${DRY_RUN}" == "1" ]] || { record_blueprint; record_secrets; record_pins; }
    local forced="${FORCE_BOUNDARY}"
    if (( ${#PF_BROKEN[@]} > 0 )); then
        error "Refusing: the train is not sound. --force-boundary does not lift these."
        return 1
    fi
    if (( ${#PF_WAIT[@]} > 0 )); then
        if [[ "${forced}" != "1" ]]; then
            error "Refusing: not due yet. Re-run with --force-boundary if that is what you mean."
            return 1
        fi
        warn "  --force-boundary given: proceeding despite the above, and recording that."
    fi
    is_rehearsal || signing_ready "origin/main" "this boundary's tag" || return 1

    echo
    info "${BOLD}Plan${CL}"
    if [[ -n "${TO_BRANCH}" ]]; then
        info "  1  branch pin/$(date -u +%Y-w%V), move the release to ${TO_BRANCH} (a VERSION move)"
    else
        info "  1  branch pin/$(date -u +%Y-w%V), refresh the estate pin"
    fi
    preview_plan
    vex_plan
    if choose_canary; then
        info "  2  prove it here: ${BL}${CANARY}${CL} first (${CANARY_WHY}), then the sweep, then --deep"
    else
        warn "  2  prove it here — no guest to try first: ${CANARY_WHY} (${SCRIPT_NAME} canary <module>)"
    fi
    info "  3  land on main (hours: the sweep reboots nodes, the deep test builds guests)"
    # The version is decided once, here, and kept: a resumed run tags what the
    # plan said, not whatever is "next" by the time it gets there.
    local cut kind
    cut="$(jq -r '.boundary.cut // empty' "${STATE_FILE}" 2>/dev/null)"
    kind="$(jq -r '.boundary.kind // empty' "${STATE_FILE}" 2>/dev/null)"
    [[ -n "${cut}" ]] || cut="$(next_cut)"
    [[ -n "${kind}" ]] || kind="$([[ "${MAJOR}" == "1" ]] && echo major || echo minor)"
    local soaked; soaked="$(version_of "origin/${STAGING_BRANCH}")"
    info "  4  promote ${STAGING_BRANCH} → ${PROD_BRANCH}   ($(g rev-list --count "origin/${PROD_BRANCH}..origin/staging" 2>/dev/null || echo "?") commits reach production${soaked:+: ${soaked}})"
    if is_rehearsal; then
        info "  5  promote main → ${STAGING_BRANCH}   (a rehearsal: no version is cut or recorded)"
    else
        info "  5  record the release and cut ROADMAP.md on main, then promote main → ${STAGING_BRANCH} and tag it ${BL}v${cut}${CL}$([[ "${kind}" == major ]] && echo " (a MAJOR)")"
        if [[ "${DRY_RUN}" == "1" ]]; then roadmap_check "${cut}" "${soaked}" "       "; fi
        roadmap_source
        if [[ "${RM_SOURCE}" == "vikunja" ]]; then
            roadmap_public
            if [[ -n "${RP_REPO}" ]]; then
                info "  5b publish the public roadmap to ${RP_REPO}"
            else
                warn "  5b publish the public roadmap — NOT RECORDED: ${SCRIPT_NAME} roadmap-publish setup …"
            fi
        fi
    fi
    if [[ -n "${STAGING_HOST}" ]]; then
        info "  6  verify the staging site: pull ${STAGING_BRANCH} and run its update on ${BL}${STAGING_HOST}${CL}"
    else
        info "  6  verify the staging site — SKIPPED: no staging site recorded (${SCRIPT_NAME} staging-site <host>)"
    fi
    if [[ "${DRY_RUN}" == "1" ]]; then
        echo; info "Dry run: nothing was changed."
        return 0
    fi
    local tmpc="${STATE_FILE}.tmp.$$"
    jq --arg c "${cut}" --arg k "${kind}" '.boundary = ((.boundary // {}) + {cut: $c, kind: $k})' \
       "${STATE_FILE}" > "${tmpc}" && mv -f "${tmpc}" "${STATE_FILE}" || rm -f "${tmpc}"

    # Phases 1-3: move the pin, prove it HERE, land it. Each is recorded, so a
    # run that fails half way is resumed rather than restarted — re-running a
    # push that already happened is how main and staging come to disagree.
    phase_pending "branch" && { do_phase_branch || return 1; phase_done "branch"; }
    phase_pending "cve"    && { do_phase_cve    || return 1; phase_done "cve";    }
    phase_pending "prove"  && { do_phase_prove  || return 1; phase_done "prove";  }
    phase_pending "main"   && { do_phase_main   || return 1; phase_done "main";   }

    # Nothing is promoted unless the deep test passed. If it failed, the branch
    # is intact, the estate is untouched, and the operator fixes it or promotes
    # by hand — a promotion is never the consolation prize for a failed test.
    echo
    info "${BOLD}Promoting${CL}"
    if phase_pending "production"; then
        if ! is_rehearsal && boundary_lines_release >/dev/null; then
            promote_lines_production || return 1
        elif g rev-parse --verify --quiet "origin/${STAGING_BRANCH}" >/dev/null; then
            promote_ref "${STAGING_BRANCH}" "${PROD_BRANCH}" || return 1
        else
            # Nothing has soaked on a ref that does not exist yet, so there is
            # nothing to give production. The staging promotion below creates it.
            warn "  origin/${STAGING_BRANCH} does not exist — nothing has soaked, so no production push"
        fi
        phase_done "production"
    fi
    # The record and the ROADMAP.md cut go onto main FIRST, so what reaches staging
    # — and its tag — already carries them; nobody edits either mid-boundary.
    phase_pending "record"  && { do_phase_record "${cut}" "${forced}" "${kind}" || return 1; phase_done "record"; }
    if phase_pending "staging"; then
        if ! is_rehearsal && [[ -n "$(pl_lines)" ]] && ! g merge-base --is-ancestor origin/staging origin/main; then
            promote_lines_staging || return 1
        else
            promote_ref main "${STAGING_BRANCH}" || return 1
        fi
        phase_done "staging"
    fi
    phase_pending "tag"     && { do_phase_tag "${cut}" "${forced}" || return 1; phase_done "tag"; }
    if ! is_rehearsal && [[ -n "$(pl_lines)" ]] && phase_pending "lines"; then
        boundary_lines "${cut}" || return 1
        phase_done "lines"
    fi
    # The published roadmap follows the cut. Everything above is pushed already,
    # so a failure here warns and names the rerun; it never stops the boundary.
    if ! is_rehearsal && phase_pending "roadmap-public"; then
        roadmap_source
        if [[ "${RM_SOURCE}" == "vikunja" ]]; then
            echo
            info "${BOLD}Publishing the public roadmap${CL}"
            roadmap_publish 0 "${cut}" || warn "  the public roadmap was not published — fix the above, then: ${SCRIPT_NAME} roadmap-publish"
        fi
        phase_done "roadmap-public"
    fi

    # The clock restarts from the promotion, not from when someone remembered.
    # Written for people: dates, and each channel's version. The urgent fixes a
    # channel carried (D12) are now part of what was promoted, so they go.
    local now today tmp="${STATE_FILE}.tmp.$$"
    now="$(now_epoch)"; today="$(day_utc "${now}")"
    jq --arg started "$(iso_utc "${now}")" --arg today "${today}" \
       --arg next "$(day_utc $(( now + BOUNDARY_DAYS * 86400 )))" \
       --argjson channels "$(channels_state "${today}" "${today}")" --arg forced "${forced}" \
       --arg cut "$(is_rehearsal || [[ "$(release_tag_at "origin/${STAGING_BRANCH}")" != "v${cut}" ]] || echo "${cut}")" \
       --arg pin "$(jq -r '.nodes.nixpkgs.locked.rev // empty' "${PIN_LOCK}" 2>/dev/null)" '
        del(.soakStartedAt)
        | .soakStarted = $started
        | .nextBoundary = $next
        | .channels = $channels
        | .lastBoundary = {date: $today, forced: ($forced == "1"), cut: (if $cut == "" then null else $cut end)}
        | .pin = $pin
        | del(.expedited)
        | del(.ack)
        | .boundary = null' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || rm -f "${tmp}"

    echo
    info "${GN}Boundary complete.${CL} The next one is due $(day_utc $(( now + BOUNDARY_DAYS * 86400 )))."

    # Phase 6 — the staging site is the only thing that can find what this just
    # promoted, so a boundary that skips it has moved code and learned nothing.
    if [[ -z "${STAGING_HOST}" ]]; then
        warn "  Phase 6 SKIPPED: no --staging-host given, and this site holds no record of where staging runs."
        warn "    Verify it by hand, then record anything it finds: ${SCRIPT_NAME} fault <what>"
        warn "    Record the staging site once and later boundaries verify it: ${SCRIPT_NAME} staging-site <host>"
        return 0
    fi
    info "${BOLD}Phase 6: verifying the staging site (${STAGING_HOST})${CL}"
    local rchan
    rchan="$(sat_ssh "${STAGING_HOST}" 'jq -r ".channel // empty" ~/config/site.json' 2>/dev/null)"
    if [[ "${rchan}" != "staging" ]]; then
        warn "  ${STAGING_HOST} declares channel '${rchan:-unset}', not 'staging' — verifying it anyway, but it is not the audience this promoted for"
    fi
    info "  pulling the new staging there…"
    sat_ssh "${STAGING_HOST}" 'git -C ~/TAPPaaS pull --ff-only --quiet origin staging' >/dev/null 2>&1 \
        || warn "  could not fast-forward its checkout — it may be mid-update, or have local commits"
    info "  running its update (this is the soak beginning, and it takes a while)…"
    local since rok rstate waited=0
    since="$(sat_ssh "${STAGING_HOST}" 'date +%s' 2>/dev/null)"
    if [[ ! "${since}" =~ ^[0-9]+$ ]]; then
        warn "  could not reach ${STAGING_HOST} — verify by hand"
        return 0
    fi
    # The follow can end before the run does (the rebuild there restarts ssh or
    # systemd): wait for update-tappaas.service itself, then read its result.
    sat_ssh "${STAGING_HOST}" 'site-manager update' 2>&1 | tail -5 || true
    while :; do
        rstate="$(sat_ssh "${STAGING_HOST}" 'systemctl show -p ActiveState --value update-tappaas.service' 2>/dev/null)"
        [[ "${rstate}" =~ ^(active|activating|deactivating)$ ]] || [[ -z "${rstate}" && ${waited} -lt 600 ]] || break
        (( waited >= 6 * 3600 )) && { warn "  its update is still running after 6h — verify by hand"; return 0; }
        sleep 60; waited=$((waited + 60))
    done
    (( waited > 0 )) && info "  the run went on after the follow ended; it finished ${waited}s later"
    # Only a result this run wrote counts: an older one is the last nightly's.
    rok="$(sat_ssh "${STAGING_HOST}" "f=~/config/last-update-result.json; st=\$(jq -r '.start_time // empty' \$f); [ -n \"\$st\" ] && [ \$(date -d \"\$st\" +%s) -ge $((since - 60)) ] && jq -r '.ok // false' \$f || echo stale" 2>/dev/null)"
    if [[ "${rok}" == "true" ]]; then
        info "  ${GN}✓${CL} the staging site updated cleanly onto the new revision"
    elif [[ "${rok}" == "false" ]]; then
        warn "  the staging site's update reported a failure: ssh ${STAGING_HOST} 'jq . ~/config/last-update-result.json'"
        warn "    That is staging doing its job. Record it, and production stays where it is:"
        warn "      ${SCRIPT_NAME} fault <what went wrong>"
    else
        warn "  ${STAGING_HOST} holds no result from this run — verify by hand (journalctl -u update-tappaas.service there)"
    fi
    return 0
}

# ── staging-site ─────────────────────────────────────────────────────
# Where phase 6 verifies a boundary. The train runs on the unstable site, and
# nothing in its configuration says where staging runs, so the operator records
# it once: an ssh name this site reaches the staging site's mothership by. It is
# checked when recorded — reachable, and declaring channel staging — and the
# boundary's preflight checks it again each time.
cmd_staging_site() {
    local host="${1:-}"
    if [[ -z "${host}" ]]; then
        local cur=""
        [[ -f "${STATE_FILE}" ]] && cur="$(jq -r '.stagingHost // empty' "${STATE_FILE}" 2>/dev/null)"
        if [[ -n "${cur}" ]]; then info "staging site: ${cur}"; else info "no staging site recorded"; fi
        return 0
    fi
    local tmp="${STATE_FILE}.tmp.$$"
    if [[ "${host}" == "--clear" ]]; then
        [[ -f "${STATE_FILE}" ]] || { info "no staging site recorded"; return 0; }
        jq 'del(.stagingHost)' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" \
            || { rm -f "${tmp}"; die "could not write ${STATE_FILE}"; }
        info "  ${GN}✓${CL} staging site cleared — a boundary skips phase 6 until one is recorded"
        return 0
    fi
    [[ "${host}" =~ ^[A-Za-z0-9._@-]+$ ]] || die "not an ssh host name: '${host}'"
    local rchan
    rchan="$(sat_ssh "${host}" 'jq -r ".channel // empty" ~/config/site.json' 2>/dev/null)" \
        || die "cannot reach '${host}' over ssh from this site — nothing recorded"
    if [[ "${rchan}" != "staging" ]]; then
        if (( FORCE_BOUNDARY )); then
            warn "  ${host} declares channel '${rchan:-unset}', not 'staging' — recorded anyway (--force-boundary)"
        else
            die "${host} declares channel '${rchan:-unset}', not 'staging' — a boundary would update the wrong site (--force-boundary records it anyway)"
        fi
    fi
    if [[ -f "${STATE_FILE}" ]]; then
        jq --arg h "${host}" '.stagingHost = $h' "${STATE_FILE}" > "${tmp}"
    else
        jq -n --arg h "${host}" '{stagingHost: $h}' > "${tmp}"
    fi
    mv -f "${tmp}" "${STATE_FILE}" || { rm -f "${tmp}"; die "could not write ${STATE_FILE}"; }
    info "  ${GN}✓${CL} staging site recorded: ${host} (channel ${rchan:-unset}) — every boundary that is not a rehearsal verifies it in phase 6"
}

# ── roadmap source ───────────────────────────────────────────────────
# The roadmap cut a boundary would make, with --check (nothing written): the
# dry run's step 5, and `roadmap-source check`, the rehearsal before the first
# boundary on Vikunja.   $1 version  $2 promoted or ""  $3 indent
roadmap_check() {
    local v="$1" p="$2" ind="${3:-  }"
    roadmap_source
    if [[ "${RM_SOURCE}" == "vikunja" ]]; then
        roadmap_generate_args "${v}" "${p}" || return 1
        python3 "${RM_ARGS[@]}" --check 2>&1 | sed "s|^roadmap-generate: |${ind}${RM_FILE} (Vikunja): |"
        return "${PIPESTATUS[0]}"
    fi
    [[ -f "${REPO_DIR}/ROADMAP.md" && -f "${REPO_DIR}/release/roadmap-cut.py" ]] || return 0
    python3 "${REPO_DIR}/release/roadmap-cut.py" --check --file "${REPO_DIR}/ROADMAP.md" --version "${v}" \
        --date "$(day_utc "$(now_epoch)")" ${p:+--promoted "${p}"} 2>&1 | sed "s/^roadmap-cut: /${ind}ROADMAP.md: /"
    return "${PIPESTATUS[0]}"
}

# Which tool a boundary cuts the roadmap with, recorded once for this site
# (roadmap_source). `vikunja` is checked when recorded: the token file is read
# and the generator reaches Vikunja with it (a --check of the file, nothing cut).
cmd_roadmap_source() {
    local what="${1:-}" tmp="${STATE_FILE}.tmp.$$"
    case "${what}" in
        "")
            roadmap_source
            if [[ "${RM_SOURCE}" == "vikunja" ]]; then
                info "roadmap source: vikunja — ${RM_URL:-no URL}, token ${RM_TOKEN_FILE:-none}, writes ${RM_FILE}${TAPPAAS_ROADMAP_SOURCE:+ (from TAPPAAS_ROADMAP_SOURCE)}"
            else
                info "roadmap source: roadmap-cut — release/roadmap-cut.py on ROADMAP.md${TAPPAAS_ROADMAP_SOURCE:+ (from TAPPAAS_ROADMAP_SOURCE)}"
            fi ;;
        check)
            local v p
            v="$(jq -r '.boundary.cut // empty' "${STATE_FILE}" 2>/dev/null)"
            [[ -n "${v}" ]] || v="$(next_cut)"
            p="$(version_of "origin/${STAGING_BRANCH}" 2>/dev/null)"; p="${p%%+*}"
            roadmap_source
            info "Rehearsing the roadmap cut for ${v}${p:+ (${p} reaching production)} with ${RM_SOURCE} — nothing is written"
            roadmap_check "${v}" "${p}" "  " || die "the rehearsal failed: a boundary would stop at its roadmap cut"
            info "  ${GN}✓${CL} the roadmap cut for ${v} would run" ;;
        roadmap-cut)
            if [[ -f "${STATE_FILE}" ]]; then
                jq 'if .roadmap.public then .roadmap = {public: .roadmap.public} else del(.roadmap) end' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" \
                    || { rm -f "${tmp}"; die "could not write ${STATE_FILE}"; }
            fi
            info "  ${GN}✓${CL} roadmap source: roadmap-cut — boundaries cut ROADMAP.md with release/roadmap-cut.py" ;;
        vikunja)
            local url="${2:-}" tok="${3:-}" file="${4:-ROADMAP.md}"
            [[ "${url}" =~ ^https?://[A-Za-z0-9.:_-]+/?$ ]] || die "Usage: ${SCRIPT_NAME} roadmap-source vikunja <http(s)://vikunja-host[:port]> <token-file> [<file>]"
            [[ -r "${tok}" ]] || die "cannot read the token file '${tok}' (the vikunja update writes /home/tappaas/secrets/vikunja-roadmap.<vmname>.token)"
            [[ "${file}" != /* && "${file}" != *..* ]] || die "the file is a path inside the repository, not '${file}'"
            [[ -f "${REPO_DIR}/release/roadmap-generate.py" ]] || die "this checkout has no release/roadmap-generate.py"
            local out
            out="$(python3 "${REPO_DIR}/release/roadmap-generate.py" --check --file "${REPO_DIR}/${file}" \
                --url "${url}" --token-file "${tok}" 2>&1)" \
                || die "the generator cannot read Vikunja at ${url} with that token — nothing recorded: ${out}"
            if [[ -f "${STATE_FILE}" ]]; then
                jq --arg u "${url%/}" --arg t "${tok}" --arg f "${file}" \
                   '.roadmap = ({source: "vikunja", url: $u, tokenFile: $t, file: $f} + (if .roadmap.public then {public: .roadmap.public} else {} end))' "${STATE_FILE}" > "${tmp}"
            else
                jq -n --arg u "${url%/}" --arg t "${tok}" --arg f "${file}" \
                   '{roadmap: {source: "vikunja", url: $u, tokenFile: $t, file: $f}}' > "${tmp}"
            fi
            mv -f "${tmp}" "${STATE_FILE}" || { rm -f "${tmp}"; die "could not write ${STATE_FILE}"; }
            info "  ${GN}✓${CL} roadmap source: vikunja (${url%/}) — boundaries cut in Vikunja and generate ${file}"
            info "    rehearse it: ${SCRIPT_NAME} roadmap-source check; back to roadmap-cut.py: ${SCRIPT_NAME} roadmap-source roadmap-cut" ;;
        *) die "Usage: ${SCRIPT_NAME} roadmap-source [roadmap-cut | vikunja <url> <token-file> [<file>] | check]" ;;
    esac
}

# ── roadmap-publish ──────────────────────────────────────────────────
# tappaas.org/roadmap is built from the Documentation repository's
# roadmap/ROADMAP.public.md, not from TAPPaaS. With the vikunja source a boundary
# cuts in Vikunja, so the published page is current only once the public list on
# the forge is seeded and that file is generated again and pushed. Recorded
# once with `roadmap-publish setup` under .roadmap.public in the state file.
roadmap_public() {
    RP_REPO="$(jq -r '.roadmap.public.repo // empty' "${STATE_FILE}" 2>/dev/null)"
    RP_FORGEJO="$(jq -r '.roadmap.public.forgejoUrl // empty' "${STATE_FILE}" 2>/dev/null)"
    RP_FORGEJO_TOKEN="$(jq -r '.roadmap.public.forgejoTokenFile // empty' "${STATE_FILE}" 2>/dev/null)"
    RP_CODEBERG_LAST="$(jq -r '.roadmap.public.codebergLast // empty' "${STATE_FILE}" 2>/dev/null)"
    RP_FILE="roadmap/ROADMAP.public.md"
}

# Seed, generate, push. $1 = 1 for a dry run (the seed's --dry-run, the file
# compared, nothing pushed); $2 = the version just cut, for the commit message.
roadmap_publish() {
    local dry="${1:-0}" v="${2:-}" work out dryflag=()
    roadmap_source
    if [[ "${RM_SOURCE}" != "vikunja" ]]; then
        info "  the roadmap source is roadmap-cut: the public roadmap is not generated from Vikunja — nothing to publish"
        return 0
    fi
    roadmap_public
    if [[ -z "${RP_REPO}" ]]; then
        warn "  no public roadmap recorded: ${SCRIPT_NAME} roadmap-publish setup <repo> <forgejo-url> <forgejo-token-file> <codeberg-last>"
        return 1
    fi
    [[ -r "${RP_FORGEJO_TOKEN}" ]] || { error "cannot read the forge token file '${RP_FORGEJO_TOKEN}' for the public list"; return 1; }
    [[ -r "${RM_TOKEN_FILE}" ]] || { error "cannot read the Vikunja token file '${RM_TOKEN_FILE}'"; return 1; }
    [[ "${dry}" == "1" ]] && dryflag=(--dry-run)
    out="$(python3 "${REPO_DIR}/release/roadmap-public-seed.py" --url "${RM_URL}" --token-file "${RM_TOKEN_FILE}" \
        --forgejo-url "${RP_FORGEJO}" --forgejo-token-file "${RP_FORGEJO_TOKEN}" \
        --codeberg-last "${RP_CODEBERG_LAST}" "${dryflag[@]}" 2>&1)" \
        || { error "the public list could not be seeded: ${out##*$'\n'}"; return 1; }
    info "  public list: ${out##*$'\n'}"
    work="$(mktemp -d)"
    out="$(python3 "${REPO_DIR}/release/roadmap-generate.py" --url "${RM_URL}" --token-file "${RM_TOKEN_FILE}" \
        --public --codeberg-last "${RP_CODEBERG_LAST}" --file "${work}/ROADMAP.public.md" 2>&1)" \
        || { error "the public roadmap could not be generated: ${out##*$'\n'}"; rm -rf "${work}"; return 1; }
    if ! git clone -q --depth 1 "${RP_REPO}" "${work}/doc" 2>/dev/null; then
        error "cannot clone the Documentation repository ${RP_REPO}"; rm -rf "${work}"; return 1
    fi
    mkdir -p "$(dirname "${work}/doc/${RP_FILE}")"
    cp "${work}/ROADMAP.public.md" "${work}/doc/${RP_FILE}"
    if [[ -z "$(git -C "${work}/doc" status --porcelain -- "${RP_FILE}")" ]]; then
        info "  ${GN}✓${CL} the published roadmap is already current"
        rm -rf "${work}"; return 0
    fi
    if [[ "${dry}" == "1" ]]; then
        info "  the published roadmap would change: $(git -C "${work}/doc" diff --shortstat -- "${RP_FILE}" | sed 's/^ *//')${v:+ (the ${v} cut)}"
        rm -rf "${work}"; return 0
    fi
    git -C "${work}/doc" add -- "${RP_FILE}"
    git -C "${work}/doc" commit -q -m "docs(roadmap): publish ${v:+the ${v} cut }from Vikunja" \
        -m "Generated with roadmap-generate.py --public at TAPPaaS $(g rev-parse --short origin/main)." \
        || { error "could not commit the public roadmap"; rm -rf "${work}"; return 1; }
    if ! git -C "${work}/doc" push -q origin HEAD:main 2>/dev/null; then
        error "could not push the public roadmap to ${RP_REPO} (does this site's git credential have write access there?)"
        rm -rf "${work}"; return 1
    fi
    info "  ${GN}✓${CL} the public roadmap is published to ${RP_REPO}"
    rm -rf "${work}"
}

cmd_roadmap_publish() {
    local what="${1:-}" tmp="${STATE_FILE}.tmp.$$"
    case "${what}" in
        ""|--dry-run)
            local v dry=0; v="$(release_tag_at "origin/${STAGING_BRANCH}" 2>/dev/null)"; v="${v#v}"
            [[ "${what}" == --dry-run || "${DRY_RUN}" == "1" ]] && dry=1
            info "${BOLD}Publishing the public roadmap${CL}$([[ "${dry}" == 1 ]] && echo " (dry run: nothing is pushed)")"
            roadmap_publish "${dry}" "${v}" || die "the public roadmap was not published" ;;
        setup)
            local repo="${2:-}" fj="${3:-}" tok="${4:-}" last="${5:-}"
            [[ -n "${repo}" && "${fj}" =~ ^https?://[A-Za-z0-9.:_-]+/?$ && "${last}" =~ ^[0-9]+$ ]] \
                || die "Usage: ${SCRIPT_NAME} roadmap-publish setup <documentation-repo> <http(s)://forge> <forgejo-token-file> <codeberg-last>"
            [[ -r "${tok}" ]] || die "cannot read the token file '${tok}'"
            git ls-remote -q "${repo}" HEAD >/dev/null 2>&1 || die "cannot read the repository '${repo}' — nothing recorded"
            [[ -f "${STATE_FILE}" ]] || echo '{}' > "${STATE_FILE}"
            jq --arg r "${repo}" --arg f "${fj%/}" --arg t "${tok}" --argjson l "${last}" \
               '.roadmap = ((.roadmap // {}) + {public: {repo: $r, forgejoUrl: $f, forgejoTokenFile: $t, codebergLast: $l}})' \
               "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || { rm -f "${tmp}"; die "could not write ${STATE_FILE}"; }
            info "  ${GN}✓${CL} public roadmap: ${repo} — every boundary that cuts in Vikunja publishes it"
            info "    try it without pushing: ${SCRIPT_NAME} roadmap-publish --dry-run" ;;
        --clear)
            [[ -f "${STATE_FILE}" ]] && { jq 'if .roadmap then .roadmap |= del(.public) else . end' "${STATE_FILE}" > "${tmp}" \
                && mv -f "${tmp}" "${STATE_FILE}" || rm -f "${tmp}"; }
            info "  ${GN}✓${CL} public roadmap cleared — boundaries no longer publish it" ;;
        *) die "Usage: ${SCRIPT_NAME} roadmap-publish [--dry-run | setup <repo> <forgejo-url> <forgejo-token-file> <codeberg-last> | --clear]" ;;
    esac
}

# ── canary ───────────────────────────────────────────────────────────
# Which guest meets a new pin first, recorded once for this site. Without one a
# boundary takes the default (choose_canary). Checked when recorded: it must be
# an installed NixOS guest, since only those build from the pin.
cmd_canary() {
    local m="${1:-}" tmp="${STATE_FILE}.tmp.$$"
    if [[ -z "${m}" ]]; then
        if choose_canary; then info "canary: ${CANARY} (${CANARY_WHY})"; else warn "no canary: ${CANARY_WHY}"; fi
        return 0
    fi
    if [[ "${m}" == "--clear" ]]; then
        if [[ -f "${STATE_FILE}" ]]; then
            jq 'del(.canaryGuest)' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" \
                || { rm -f "${tmp}"; die "could not write ${STATE_FILE}"; }
        fi
        if choose_canary; then info "  ${GN}✓${CL} canary cleared — boundaries take the default: ${CANARY}"
        else info "  ${GN}✓${CL} canary cleared — ${CANARY_WHY}"; fi
        return 0
    fi
    [[ "${m}" =~ ^[A-Za-z0-9._-]+$ ]] || die "not a module name: '${m}'"
    [[ -f "${CONFIG_DIR}/${m}.json" ]] || die "${m} is not installed on this site — nothing recorded"
    is_nixos_guest "${m}" || die "${m} is not a NixOS guest: it does not build from the pin — nothing recorded"
    [[ "$(jq -r '.stack // empty' "${CONFIG_DIR}/${m}.json")" == foundation ]] \
        && warn "  ${m} is a foundation module: a bad pin there reaches what every guest needs"
    if [[ -f "${STATE_FILE}" ]]; then
        jq --arg m "${m}" '.canaryGuest = $m' "${STATE_FILE}" > "${tmp}"
    else
        jq -n --arg m "${m}" '{canaryGuest: $m}' > "${tmp}"
    fi
    mv -f "${tmp}" "${STATE_FILE}" || { rm -f "${tmp}"; die "could not write ${STATE_FILE}"; }
    info "  ${GN}✓${CL} canary recorded: ${m} — every boundary updates it first"
}

# ── fault ────────────────────────────────────────────────────────────
# ADR-028 D9: a fault found in staging blocks promotion until it is resolved,
# and the resolution must be ON MAIN. Nothing rewinds — patch forward.
cmd_fault() {
    read_train
    if [[ "${1:-}" == "--resolved" ]]; then
        local commit="${2:-}"
        [[ -n "${commit}" ]] || die "fault --resolved needs the commit that fixes it"
        [[ -f "${STATE_FILE}" ]] || die "no train state — nothing is recorded as faulty"
        [[ -n "$(jq -r '.fault.what // empty' "${STATE_FILE}" 2>/dev/null)" ]] \
            || die "no fault is recorded"
        # "Resolved" means the fix is an ancestor of main — a checkable fact,
        # not an intention. A hotfix left only on staging would be undone by the
        # very next boundary, which promotes main INTO staging.
        g rev-parse --verify --quiet "${commit}^{commit}" >/dev/null \
            || die "unknown commit: ${commit}"
        if ! on_main "${commit}"; then
            error "${commit} is not on main."
            error "  A fix that lives only on staging is reintroduced by the next boundary,"
            error "  which promotes main into staging. Land it on main first."
            return 1
        fi
        local tmp="${STATE_FILE}.tmp.$$"
        jq --arg c "${commit}" --arg now "$(iso_utc "$(now_epoch)")" \
           '.fault = null | .lastFaultResolved = {commit: $c, at: $now}' \
           "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" \
            || { rm -f "${tmp}"; die "could not update ${STATE_FILE}"; }
        info "  ${GN}✓${CL} fault cleared — ${commit:0:12} is on main. Promotion is unblocked."
        return 0
    fi

    local what="$*"
    [[ -n "${what}" ]] || die "usage: ${SCRIPT_NAME} fault <what went wrong> | fault --resolved <commit>"
    # An option is not a fault: `fault --help` recorded "--help" and blocked
    # promotion (2026-10-11).
    [[ "${what}" != -* ]] || die "usage: ${SCRIPT_NAME} fault <what went wrong> | fault --resolved <commit> ('${1}' is not a description)"
    [[ -f "${STATE_FILE}" ]] || die "no train state — run '${SCRIPT_NAME} init' first"
    local tmp="${STATE_FILE}.tmp.$$"
    jq --arg w "${what}" --arg now "$(iso_utc "$(now_epoch)")" \
       '.fault = {what: $w, at: $now}' "${STATE_FILE}" > "${tmp}" \
        && mv -f "${tmp}" "${STATE_FILE}" || { rm -f "${tmp}"; die "could not update ${STATE_FILE}"; }
    warn "  Fault recorded. Promotion to production is BLOCKED until it is resolved on main."
    info "  Staging keeps the revision; production keeps what it has."
    info "  When the fix is on main: ${SCRIPT_NAME} fault --resolved <commit>"
    return 0
}

# The fix is on main: D9's "resolved" and D12's "may move" are the same fact —
# a fix only on a channel is undone by the next boundary, which promotes main.
on_main() { g merge-base --is-ancestor "$1" origin/main; }

# A D12 reason names its case first, so the bar can be audited from the record.
# Production's three; staging also takes a disruption the boundary would carry on.
D12_CLAUSES="data safety:|security:|service down:"
d12_clause_ok() { # <why> <channel>
    [[ "$1" =~ ^(data\ safety|security|service\ down):\ *[^\ ] ]] && return 0
    [[ "$2" == "staging" && "$1" =~ ^disruption:\ *[^\ ] ]]
}

# ── patch (ADR-028 D12) ──────────────────────────────────────────────
# An urgent fix reaches a channel before its boundary. The fix was authored on
# a branch off the channel's own tip and merged into main; this moves the
# channel onto it, numbers it MAJOR.MINOR.N and records why — the reason in
# the state file BEFORE the move, as D12 asks, and on main after it.
cmd_patch() {
    read_train
    local channel="${1:-}" commit="${2:-}" branch full
    case "${channel}" in
        staging)    branch="${STAGING_BRANCH}" ;;
        production) branch="${PROD_BRANCH}" ;;
        *) die "usage: ${SCRIPT_NAME} patch <staging|production> <commit> --why \"<what>\"" ;;
    esac
    [[ -n "${commit}" ]] || die "patch needs the commit that carries the fix"
    [[ -n "${WHY}" ]] || die "patch needs --why: which urgent-fix case (data safety, a security CVE, a service down) and what"
    d12_clause_ok "${WHY}" "${channel}" || die "--why must start with the urgent-fix case it invokes — ${D12_CLAUSES//|/ or }$([[ ${channel} == staging ]] && echo ' or disruption:') — then what: \"service down: grafana crash-loops on /etc/secrets\". Anything else waits for the next boundary."
    full="$(g rev-parse --verify --quiet "${commit}^{commit}")" || die "unknown commit: ${commit}"
    [[ -z "$(g status --porcelain)" ]] || { error "the checkout has uncommitted changes"; return 1; }

    # Forward only: the channel's tip must be behind the fix (D9 never rewinds).
    if [[ "$(g rev-parse "origin/${branch}")" == "${full}" ]]; then
        error "${branch} is already at ${commit}"; return 1
    fi
    if ! g merge-base --is-ancestor "origin/${branch}" "${full}"; then
        error "${commit} does not build on ${branch}'s tip — author the fix on a branch off ${branch}"
        return 1
    fi
    # On main, or the next boundary reintroduces the fault.
    if ! on_main "${full}"; then
        error "${commit} is not on main. Merge the fix branch into main first —"
        error "  a fix that lives only on a channel is undone by the next boundary."
        return 1
    fi
    # stable ⊆ staging: production may not get ahead of staging.
    if [[ "${channel}" == "production" ]] && ! g merge-base --is-ancestor "${full}" "origin/${STAGING_BRANCH}"; then
        error "${commit} is not on ${STAGING_BRANCH}: production would get ahead of staging."
        error "  Patch staging first (a branch off its tip that merges the fix, landed on main), then production."
        return 1
    fi
    is_rehearsal || signing_ready "${full}" "the ${channel} fix's tag" || return 1

    local now version count
    now="$(now_epoch)"
    count="$(g rev-list --count "origin/${branch}..${full}")"
    version="$(next_patch "$(version_of "origin/${branch}")")"
    [[ "${version}" != .* ]] || { error "${branch} has no release before it to patch"; return 1; }
    info "${BOLD}Urgent fix → ${channel} (${branch})${CL}"
    info "  ${branch} $(g rev-parse --short "origin/${branch}") → $(g rev-parse --short "${full}"), ${count} commit(s):"
    g log --format='      %h %s' "origin/${branch}..${full}"
    # D12 moves a channel by the fix and no more. Not refused — the operator
    # decides — but a long list is the soak being skipped, so it is said.
    (( count <= 3 )) || warn "  ${count} commits: D12 moves a channel by the fix alone — check this is not unsoaked work riding along"
    if is_rehearsal; then info "  rehearsal: no version is tagged or recorded"
    else info "  version ${BL}${version}${CL} — why: ${WHY}"; fi
    if [[ "${DRY_RUN}" == "1" ]]; then echo; info "Dry run: nothing was changed."; return 0; fi

    # Recorded before the move (D12), so a move that fails half way is on file.
    local tmp="${STATE_FILE}.tmp.$$"
    [[ -f "${STATE_FILE}" ]] || echo '{}' > "${STATE_FILE}"
    jq --arg c "${channel}" --arg v "${version}" --arg k "$(g rev-parse --short=12 "${full}")" \
       --arg w "${WHY}" --arg d "$(day_utc "${now}")" \
       '.expedited = ((.expedited // []) + [{channel: $c, version: $v, commit: $k, why: $w, date: $d}])' \
       "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || { rm -f "${tmp}"; error "could not write ${STATE_FILE}"; return 1; }

    g push -q origin "${full}:refs/heads/${branch}" || { error "could not move ${branch}"; return 1; }
    g fetch --quiet origin "${branch}"
    info "  ${GN}✓${CL} ${branch} is at $(g rev-parse --short "origin/${branch}")"
    is_rehearsal && return 0

    make_release_tag "${version}" "${full}" "$(printf 'TAPPaaS %s — urgent fix on %s\n\n%s\n\nADR-028 D12. Moved %s, %s commit(s) on %s.\n' \
        "${version}" "${channel}" "${WHY}" "$(day_utc "${now}")" "${count}" "$(version_of "${full}^" | cut -d+ -f1)")" || return 1
    local entry
    entry="$(jq -n --arg v "${version}" --arg c "$(g rev-parse --short=12 "${full}")" --arg d "$(day_utc "${now}")" \
        --arg ch "${channel}" --arg w "${WHY}" \
        '{version: $v, commit: $c, staging: (if $ch == "staging" then $d else null end),
          production: (if $ch == "production" then $d else null end), kind: "patch", channel: $ch, why: $w}')"
    record_release "${entry}" "" "chore(release): ${version}, an urgent fix on ${channel}" || return 1
    jq --argjson ch "$(channels_state "$([[ ${channel} == staging ]] && day_utc "${now}")" "$([[ ${channel} == production ]] && day_utc "${now}")")" \
       '.channels = $ch' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || rm -f "${tmp}"
    return 0
}

# ── preview / ack (#788) ─────────────────────────────────────────────
# What a pin move brings is found in minutes by EVALUATING the guests against
# the next pin — not after the hours a boundary spends proving it and rolling
# it back. A major version change, or a critical/high CVE the move introduces,
# needs an operator's word; `ack` gives it ahead of time, and the boundary
# checks the pin it takes against that word before its deep test.
PREVIEW_FILE="${CONFIG_DIR}/train-preview.json"
# Per module: each side's CVEs, images and changed packages (`preview --module`).
DETAILS_FILE="${CONFIG_DIR}/train-preview-details.json"
TRAIN_SCRIPTS="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

# pin_findings <dir holding the candidate flake.lock> <from rev> <out json> [<details json>]
# The last release against "if released now" (#788): the release's tree, its
# nixpkgs pin and its image pins on one side; this tree, the candidate pin and
# its image pins on the other — every NixOS module evaluated (nothing built),
# every pinned image scanned by reference, all with today's CVE database.
# rc 1, with the reason on stderr, when it cannot judge: no release tag, no
# security scan to compare with, or a pin that cannot be fetched.
# TAPPAAS_PIN_FINDINGS (tests): a command run as `cmd <dir> <from> <out>`.
pin_findings() {
    local dir="$1" from="$2" out="$3" sbom="${CONFIG_DIR}/sbom" work tag base_src now_src side tree src ok rel drv
    if [[ -n "${TAPPAAS_PIN_FINDINGS:-}" ]]; then
        bash -c "${TAPPAAS_PIN_FINDINGS}" _ "${dir}" "${from}" "${out}" "${4:-}"; return
    fi
    [[ -s "${sbom}/site.cdx.json" && -s "${sbom}/cve-status.json" ]] \
        || { echo "no security scan to compare with — run: health-manager scan security" >&2; return 1; }
    tag="${SINCE_TAG:-$(g tag -l 'v[0-9]*' --sort=-v:refname | head -1)}"
    [[ -n "${tag}" ]] && g rev-parse --verify --quiet "${tag}^{commit}" >/dev/null \
        || { echo "no release to compare with${SINCE_TAG:+ (${SINCE_TAG} unknown)}" >&2; return 1; }
    work="$(mktemp -d)"; mkdir -p "${work}/release" "${work}/base" "${work}/now"
    g archive "${tag}" src | tar -x -C "${work}/release" \
        || { rm -rf "${work}"; echo "could not unpack ${tag}" >&2; return 1; }
    fetch_pin() { nix eval --impure --raw --expr \
        "(builtins.fetchTree (builtins.fromJSON (builtins.readFile $1)).nodes.nixpkgs.locked).outPath" 2>/dev/null; }
    base_src="$(fetch_pin "${work}/release/src/foundation/templates/flake.lock")" \
        || { rm -rf "${work}"; echo "the pin of ${tag} could not be fetched" >&2; return 1; }
    # The release side is named by the release's own pin, the one evaluated above.
    # <from> is this tree's pin: after a pin move between boundaries the two
    # differ, and the release was shown with this tree's pin.
    local base_rev
    base_rev="$(jq -r '.nodes.nixpkgs.locked.rev // empty' "${work}/release/src/foundation/templates/flake.lock" 2>/dev/null)"
    now_src="$(fetch_pin "${dir}/flake.lock")" \
        || { rm -rf "${work}"; echo "the candidate pin could not be fetched" >&2; return 1; }
    local mode files=() running
    # The modules whose NixOS system runs here (the last scan's Nix targets).
    running="$(jq -r '.components[] | select(any(.properties[]?; .name == "tappaas:layer" and .value == "nix")) | .name | split(" ")[0]' "${sbom}/site.cdx.json" 2>/dev/null)"
    for side in base now; do
        # A past release is evaluated as it was built: before #324 its modules
        # carried their own copy of the baseline, so adding today's would clash.
        if [[ "${side}" == base ]]; then tree="${work}/release/src"; src="${base_src}"; mode="--as-is"
        else tree="${REPO_DIR}/src"; src="${now_src}"; mode=""; fi
        # The modules TAPPaaS ships: every NixOS system in the tree but the
        # template, the mothership (a flake of its own), the module template (00-Template) and
        # test fixtures (a path segment test-*, or test-fixtures/).
        mapfile -t files < <(grep -rl --include='*.nix' 'system\.stateVersion' "${tree}" 2>/dev/null \
            | grep -v -e '/foundation/templates/' -e '/flake\.nix$' -e '/tappaas-cicd/tappaas-cicd\.nix$' \
                      -e '/misc/' -e '/00-Template/' -e '/test-' -e '/test-fixtures/' | sort)
        info "  evaluating ${#files[@]} NixOS module(s) of $([[ ${side} == base ]] && echo "${tag}" || echo "this tree") — nothing is built"
        (( ${#files[@]} > 0 )) || continue
        while read -r ok rel drv new; do
            # replaceDependencies: the built system rewrites <drv> (a derivation or
            # an output) into <new>, so pin-preview counts the new version.
            if [[ "${ok}" == "replace:" ]]; then
                if [[ "${drv}" == /nix/store/* && "${new}" == /nix/store/* ]]; then
                    echo "${drv} ${new}" >> "${work}/${side}/$(basename "${rel}" .nix).replace"
                else
                    info "  $(basename "${rel}" .nix) replaces dependencies that did not evaluate — counted without the replacement"
                fi
                continue
            fi
            [[ "${ok}" == "ok:" && "${drv}" == *.drv ]] || continue
            local mname; mname="$(basename "${rel}" .nix)"
            # A module that runs nowhere here has no inventory to say which of its
            # .drv closure runs — that closure holds build inputs too (deconz:
            # qemu's full build → pipewire → ffmpeg, where a guest runs only
            # qemu's guest-agent output). Build its system — mostly fetched; config
            # files built — and read the runtime closure. Unrooted: GC reclaims it.
            # Failing or slow, it stays approximate, and says so.
            if ! grep -qx "${mname}" <<<"${running}"; then
                local outp
                if outp="$(timeout "${PREVIEW_BUILD_TIMEOUT:-900}" nix-store --realise "${drv}" 2>/dev/null | tail -1)" && [[ -n "${outp}" ]]; then
                    nix-store -q --requisites "${outp}" > "${work}/${side}/${mname}.txt" 2>/dev/null && : > "${work}/${side}/${mname}.built" && continue
                fi
                info "  ${mname} runs nowhere here and its system did not build — counted approximately (≈)"
            fi
            nix-store -q --requisites "${drv}" > "${work}/${side}/${mname}.txt" 2>/dev/null || true
        done < <(bash "${TRAIN_SCRIPTS}/nixos-baseline-eval.sh" --src "${tree}" ${mode} --drv --replacements --nixpkgs "${src}" "${files[@]}" 2>&1)
        # The shared baseline: an empty module with templates/tappaas-common.nix added —
        # what every guest starts from. Its packages are the preview's baseline row.
        mkdir -p "${work}/${side}-bl"
        printf '{ ... }: { system.stateVersion = "25.11"; networking.hostName = "baseline"; }\n' > "${work}/${side}-bl/_baseline.nix"
        while read -r ok rel drv; do
            [[ "${ok}" == "ok:" && "${drv}" == *.drv ]] || continue
            nix-store -q --requisites "${drv}" > "${work}/${side}/_baseline.txt" 2>/dev/null || true
        done < <(bash "${TRAIN_SCRIPTS}/nixos-baseline-eval.sh" --src "${tree}" --drv --nixpkgs "${src}" "${work}/${side}-bl/_baseline.nix" 2>&1)
        # The mothership is pinned NixOS too, a flake of its own: evaluated in place —
        # its relative imports (../templates, ./controller) resolve in that tree, and
        # /etc/nixos is this machine's own, which is the mothership being previewed.
        local mf="${tree}/foundation/tappaas-cicd/tappaas-cicd.nix"
        if [[ -f "${mf}" ]]; then
            printf '{ imports = [ %s ]; }\n' "${mf}" > "${work}/${side}-cicd.nix"
            drv="$(nix-instantiate --quiet -A config.system.build.toplevel -I "nixpkgs=${src}" \
                -I "nixos-config=${work}/${side}-cicd.nix" '<nixpkgs/nixos>' 2>/dev/null | tail -1)"
            if [[ "${drv}" == *.drv ]]; then
                nix-store -q --requisites "${drv}" > "${work}/${side}/tappaas-cicd.txt" 2>/dev/null || true
            else
                info "  the mothership's system did not evaluate ($([[ ${side} == base ]] && echo "${tag}" || echo "this tree")) — it is counted as it runs"
            fi
        fi
    done
    python3 "${TRAIN_SCRIPTS}/release-images.py" --repo "${REPO_DIR}" --ref "${tag}" > "${work}/base-images.json" \
        && python3 "${TRAIN_SCRIPTS}/release-images.py" --repo "${REPO_DIR}" > "${work}/now-images.json" \
        || { rm -rf "${work}"; echo "the image pins could not be read" >&2; return 1; }
    info "  scanning the images of both sides by reference (the first run fetches them)"
    local hm="${HEALTH_MANAGER:-health-manager}"
    python3 "${TRAIN_SCRIPTS}/pin-preview.py" \
        --inventory "${sbom}/site.cdx.json" --status "${sbom}/cve-status.json" \
        --base-label "${tag}" --base-closures "${work}/base" --base-images "${work}/base-images.json" \
        --base-nix-scanner "${hm} scan nix-list --components {file} --nixpkgs ${base_src}" \
        --now-closures "${work}/now" --now-images "${work}/now-images.json" \
        --now-nix-scanner "${hm} scan nix-list --components {file} --nixpkgs ${now_src} --no-db-update" \
        --image-scanner "${hm} scan images --refs {file} --no-db-update" \
        --from "${base_rev:-${from}}" --to "$(jq -r '.nodes.nixpkgs.locked.rev // empty' "${dir}/flake.lock")" --out "${out}" \
        --ignore "${REPO_DIR}/release/pin-watch-ignore.json" ${4:+--details "$4"} --acked "${STATE_FILE}" \
        --vex-root "${REPO_DIR}" --scorer "${hm} score --details {file} --json" \
        $([[ "${NO_PIN_MOVE}" == "1" ]] && echo --check-scan)
    local rc=$?
    rm -rf "${work}"
    return "${rc}"
}

# The gate items a preview found that no ack covers, one per line. An ack is
# pinned to the preview it was given against (ADR-045 D2): it covers an item of a
# later preview — the boundary's, on the pin it takes — only while that item is
# unchanged, its packages at the same versions (the fingerprint in .ack.items).
# An ack from before fingerprints (no .items) covers by key, as it always did.
JQ_ACK_COVERS='def covers($a; $p; $k):
    (($a.gate // []) | index($k)) != null
    and ((($a.items // null) | type) != "object" or ($p.gateItems // null) == null
         or ($a.items[$k] // null) == ($p.gateItems[$k] // null));'
ack_state() { jq -c '.ack // {}' "${STATE_FILE}" 2>/dev/null || echo '{}'; }
unacked() {   # $1 = a preview/findings json
    jq -r --argjson a "$(ack_state)" "${JQ_ACK_COVERS}"' . as $p | ($p.gate // [])[] as $k | select(covers($a; $p; $k) | not) | $k' "$1" 2>/dev/null
}
# Acked items whose packages changed since the ack: "<item>\t<acked as>\t<now>".
ack_changed() {   # $1 = a preview/findings json
    jq -r --argjson a "$(ack_state)" '. as $p | ($a.items // {}) as $i | ($p.gate // [])[] as $k
        | select((($a.gate // []) | index($k)) != null and ($i | type) == "object" and ($p.gateItems // null) != null
                 and ($i[$k] // null) != ($p.gateItems[$k] // null))
        | "\($k)\t\($i[$k] // "?")\t\($p.gateItems[$k] // "?")"' "$1" 2>/dev/null
}

cmd_preview() {
    # One module from the last preview's details — nothing is recomputed.
    if [[ -n "${MODULE_SHOW}" ]]; then
        python3 "${TRAIN_SCRIPTS}/pin-preview.py" --show "${MODULE_SHOW}" --details "${DETAILS_PATH:-${DETAILS_FILE}}"
        return
    fi
    read_train
    local t from; t="$(mktemp -d)"
    cp "${REPO_DIR}/src/foundation/templates/flake.nix" "${REPO_DIR}/src/foundation/templates/flake.lock" "${t}/" \
        || die "no templates flake in ${REPO_DIR}"
    if [[ -n "${TO_BRANCH}" ]]; then
        sed -i.bak "s|github:NixOS/nixpkgs/[^\"]*\"|github:NixOS/nixpkgs/${TO_BRANCH}\"|" "${t}/flake.nix" && rm -f "${t}/flake.nix.bak"
    fi
    from="$(jq -r '.nodes.nixpkgs.locked.rev // empty' "${PIN_LOCK}")"
    info "${BOLD}Pin preview${CL} — what the next pin move would bring. Nothing is built or moved."
    if [[ -z "${TAPPAAS_PIN_FINDINGS:-}" && "${NO_PIN_MOVE}" != "1" ]]; then
        ( cd "${t}" && nix flake update --extra-experimental-features "nix-command flakes" ) >/dev/null 2>&1 \
            || { rm -rf "${t}"; die "could not resolve the next pin${TO_BRANCH:+ on ${TO_BRANCH}}"; }
    fi
    if ! pin_findings "${t}" "${from}" "${PREVIEW_FILE}.tmp" "${DETAILS_PATH:-${DETAILS_FILE}}"; then
        rm -rf "${t}" "${PREVIEW_FILE}.tmp"; error "no preview"; return 1
    fi
    rm -rf "${t}"
    jq --arg at "$(iso_utc "$(now_epoch)")" --arg ref "${TO_BRANCH}" '. + {at: $at, toBranch: $ref}' \
        "${PREVIEW_FILE}.tmp" > "${PREVIEW_FILE}" && rm -f "${PREVIEW_FILE}.tmp"
    local open n; open="$(unacked "${PREVIEW_FILE}")"; n="$(grep -c . <<<"${open}")"
    echo
    if [[ "$(jq '.gate | length' "${PREVIEW_FILE}")" == "0" ]]; then
        info "  ${GN}✓${CL} nothing to acknowledge — the next boundary needs no ack for this pin"
    elif [[ -z "${open}" ]]; then
        info "  ${GN}✓${CL} all of it is acknowledged already ($(jq -r '.ack.at // "?"' "${STATE_FILE}"))"
    else
        info "  the next boundary stops before its deep test until ${n} item(s) are accepted: ${SCRIPT_NAME} ack [--module <name>] --note \"<why>\""
    fi
    info "  one module, CVE by CVE: ${SCRIPT_NAME} preview --module <name>"
    info "  written: ${PREVIEW_FILE}, ${DETAILS_PATH:-${DETAILS_FILE}}"
}

# ack [--module <m>] --note "<why>": accept the preview's gate items — all of them,
# or one module's (its new CVEs, and the majors it ships). Acks add up: one module
# accepted today, another tomorrow; each note is kept with what it accepted.
# The release's acks become deferrals in the CVEs' component records (ADR-047 D6),
# written on the pin branch by the boundary's cve phase, which commits them with
# the generated VEX. Never at `ack` time: that would leave the site's checkout
# with uncommitted changes, which the boundary's preflight refuses. Each CVE gets
# the note of the ack that covered it, until the boundary after this one.
defer_acked() {
    local next until m note ids line
    next="$(jq -r '.nextBoundary // empty' "${STATE_FILE}" 2>/dev/null)"
    [[ -n "${next}" ]] || next="$(day_utc "$(now_epoch)")"
    until="$(day_utc $(( $(epoch_of "${next}T00:00:00Z") + 14 * 86400 )))"
    # One line per module and note: module <TAB> note <TAB> CVE ids (space-separated);
    # the note is never empty, so the tab-split cannot shift.
    while IFS=$'\t' read -r m note line; do
        [[ -n "${m}" && -n "${line}" ]] || continue
        read -r -a ids <<<"${line}"
        python3 "${TRAIN_SCRIPTS}/cve-triage.py" --repo "${REPO_DIR}" defer "${m}" "${ids[@]}" --until "${until}" \
            --note "${note:-acknowledged for the release}" --release "$(jq -r '.channels.staging.version // empty' "${STATE_FILE}" 2>/dev/null)" \
            | sed 's/^/  /' || warn "  ${m}: the deferral could not be written into its component record"
    done < <(\
        jq -r '
        (.ack.gate // []) as $g | (.ack.notes // []) as $n
        | ((.ack.note // "") | if . == "" then "acknowledged for the release" else . end) as $d
        | [ $g[] | select(startswith("cve ")) as $k | ($k | split(" ")) as $p
            | { m: $p[1], id: $p[2],
                note: (([ $n[] | select((.keys // []) | index($k)) | .note | select(. != "") ] | last) // $d) } ]
        | group_by([.m, .note])[]
        | "\(.[0].m)\t\(.[0].note)\t\(map(.id) | join(" "))"' "${STATE_FILE}" 2>/dev/null)
}

cmd_ack() {
    [[ -s "${PREVIEW_FILE}" ]] || die "nothing to acknowledge — run: ${SCRIPT_NAME} preview"
    local n sel
    sel="$(jq -c --arg m "${MODULE_SHOW}" '[.gate[] as $g | select($m == "" or ((.gateModules // {})[$g] // [] | index($m)) != null) | $g]' "${PREVIEW_FILE}")"
    n="$(jq 'length' <<<"${sel}")"
    if [[ "${n}" == "0" ]]; then
        [[ -n "${MODULE_SHOW}" ]] && { info "the last preview has nothing to acknowledge for ${MODULE_SHOW}"; return 0; }
        info "the last preview found nothing to acknowledge"; return 0
    fi
    [[ -f "${STATE_FILE}" ]] || echo '{}' > "${STATE_FILE}"
    # What was acknowledged before and is no longer in the gate is stale: dropped
    # here, so an ack never covers an item it was not given for (ADR-045 D2).
    local stale tmp="${STATE_FILE}.tmp.$$"
    stale="$(jq -r --slurpfile p "${PREVIEW_FILE}" '(.ack.gate // [])[] as $k | select(($p[0].gate | index($k)) == null) | $k' "${STATE_FILE}" 2>/dev/null)"
    jq --slurpfile p "${PREVIEW_FILE}" --argjson sel "${sel}" --arg at "$(iso_utc "$(now_epoch)")" --arg note "${NOTE}" --arg m "${MODULE_SHOW}" \
        '($p[0]) as $pv | .ack = ((.ack // {}) as $o | $o
            | .gate = ((($o.gate // []) | map(select(. as $k | $pv.gate | index($k)))) + $sel | unique)
            | .items = ((($o.items // {}) | with_entries(select(.key as $k | $pv.gate | index($k))))
                        + (($pv.gateItems // {}) | with_entries(select(.key as $k | $sel | index($k)))))
            | .digest = $pv.digest | .to = $pv.to | .at = $at | .note = $note
            | .notes = (($o.notes // []) + [{module: (if $m == "" then "all" else $m end), note: $note, at: $at,
                                              items: ($sel | length), keys: $sel, digest: $pv.digest, pin: $pv.to}]))' \
        "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || { rm -f "${tmp}"; die "could not write ${STATE_FILE}"; }
    if [[ -n "${stale}" ]]; then
        info "  dropped $(grep -c . <<<"${stale}") stale ack(s) — no longer in the gate:"
        sed 's/^/    /' <<<"${stale}"
    fi
    # The boundary writes each acked CVE into its component's record as a deferral
    # until the boundary after this one (sites see it as known and deferred).
    info "${GN}✓${CL} acknowledged ${n} item(s)${MODULE_SHOW:+ of ${MODULE_SHOW}} of the preview to ${BL}$(jq -r '.to[0:12]' "${PREVIEW_FILE}")${CL}:"
    jq -r '.[]' <<<"${sel}" | sed 's/^/    /'
    local left; left="$(unacked "${PREVIEW_FILE}")"
    if [[ -n "${left}" ]]; then
        info "  still to acknowledge: $(grep -c . <<<"${left}") item(s) — ${SCRIPT_NAME} preview shows them by module"
    else
        info "  the next boundary goes ahead if the pin it takes brings nothing beyond these"
    fi
}

# The boundary plan's line for the pin gate (#788): what the last preview
# said, against the ack — the gate this run would meet after moving the pin.
preview_plan() {
    if [[ ! -s "${PREVIEW_FILE}" ]]; then
        info "       pin gate: no preview yet — ${SCRIPT_NAME} preview shows what the pin move would bring"
        return 0
    fi
    local open n; open="$(unacked "${PREVIEW_FILE}")"; n="$(jq '.gate | length' "${PREVIEW_FILE}")"
    if [[ "${n}" == "0" ]]; then
        local passed; passed="$(jq '(.passedAnalysed // []) | length' "${PREVIEW_FILE}" 2>/dev/null || echo 0)"
        info "       pin gate: the last preview ($(jq -r '.at // "?"' "${PREVIEW_FILE}")) found nothing to acknowledge$([[ "${passed:-0}" != "0" ]] && echo " (${passed} new item(s) analysed at risk low/medium pass without one)")"
    elif [[ -z "${open}" ]]; then
        info "       pin gate: the last preview's ${n} item(s) are all acknowledged — the gate would pass"
    else
        warn "       pin gate: the gate would STOP on $(wc -l <<<"${open}" | tr -d ' ') unacknowledged item(s) — ${SCRIPT_NAME} ack"
    fi
}

# The boundary's gate, before its deep test: the pin it just moved to, against
# the ack. rc 1 = stop. A gate that cannot judge says why and lets the deep test
# decide — it adds knowledge, it does not replace the proof.
pin_gate() {   # $1 = templates dir with the moved lock, $2 = from rev
    local f="${CONFIG_DIR}/train-preview-boundary.json" open
    info "  pin preview: what this pin brings, before the deep test"
    if ! pin_findings "$1" "$2" "${f}"; then
        warn "  pin preview unavailable — the deep test still proves the pin"
        return 0
    fi
    local passed; passed="$(jq '(.passedAnalysed // []) | length' "${f}" 2>/dev/null || echo 0)"
    [[ "${passed:-0}" != "0" ]] \
        && info "  ${passed} new item(s) already analysed at risk low/medium pass without an ack (they count in the release score)"
    if [[ "$(jq '.gate | length' "${f}")" == "0" ]]; then
        info "  ${GN}✓${CL} no major version change, no new critical/high CVE that needs an ack"
        return 0
    fi
    open="$(unacked "${f}")"
    if [[ -n "${open}" ]]; then
        error "  this pin brings what nobody has accepted:"
        local why
        while IFS= read -r l; do
            why="$(jq -r --arg k "${l}" '(.gateWhy // {})[$k] // empty' "${f}" 2>/dev/null)"
            error "    ${l}${why:+   (${why})}"
        done <<<"${open}"
        local changed; changed="$(ack_changed "${f}")"
        if [[ -n "${changed}" ]]; then
            error "  acknowledged against pin $(jq -r '.ack.to // "?" | .[0:12]' "${STATE_FILE}"), and changed since — the ack does not cover them:"
            while IFS=$'\t' read -r k was now; do error "    ${k}: acked ${was}, now ${now}"; done <<<"${changed}"
        fi
        error "  stopped before the deep test. Read the upstream notes, then:"
        error "    ${SCRIPT_NAME} preview${TO_BRANCH:+ --to ${TO_BRANCH}}   (see it all)"
        error "    ${SCRIPT_NAME} ack --note \"<why>\"   and run the boundary again"
        return 1
    fi
    local tmp="${STATE_FILE}.tmp.$$"
    jq --slurpfile p "${f}" '.boundary = ((.boundary // {}) + {accepted: $p[0].gate})' \
        "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || rm -f "${tmp}"
    info "  ${GN}✓${CL} $(jq '.gate | length' "${f}") item(s), all acknowledged ($(jq -r '.ack.at // "?"' "${STATE_FILE}"))"
    return 0
}

# ── releases ─────────────────────────────────────────────────────────
# The history, from main — so any site with a fetch sees all of it, including
# the versions newer than the one it runs.
cmd_releases() {
    if [[ "${RENDER}" == "1" ]]; then
        [[ -f "${REPO_DIR}/${RELEASES_FILE}" ]] || die "no ${RELEASES_FILE} in ${REPO_DIR}"
        render_releases "${REPO_DIR}/${RELEASES_FILE}" > "${REPO_DIR}/${RELEASES_PAGE}" || die "could not render"
        info "  ${RELEASES_PAGE} rendered from ${RELEASES_FILE}"
        return 0
    fi
    read_train
    local data
    data="$(g show "origin/main:${RELEASES_FILE}")" || data="$(cat "${REPO_DIR}/${RELEASES_FILE}" 2>/dev/null)"
    if [[ -z "${data}" ]]; then warn "no release record yet (${RELEASES_FILE} on main)"; return 0; fi
    echo
    printf '  %-9s %-13s %-11s %-11s %s\n' VERSION COMMIT STAGING PRODUCTION NOTES
    jq -r "${JQ_NOTES}"' .releases[] | [.version, .commit, (.staging // "—"), (.production // "—"), notes] | @tsv' \
        <<<"${data}" | while IFS=$'\t' read -r v c st pr n; do
        printf '  %-9s %-13s %-11s %-11s %s\n' "${v}" "${c}" "${st}" "${pr}" "${n}"
    done
    echo
    info "  now: staging $(version_of origin/staging), production $(version_of origin/stable) — git checkout v<version> to run one"
    return 0
}

# The range must cover the whole header block above: extend it when the header
# grows, or --help quietly stops before its last line.
usage() { sed -n '3,92p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

command -v jq >/dev/null 2>&1 || die "jq is required"
NO_FETCH=0; DRY_RUN=0; RESUME=0; FORCE_BOUNDARY=0
# Cut the next MAJOR at this boundary (ADR-028 D13) — only ever the operator's word.
MAJOR=0
RENDER=0
# Why an urgent fix may skip the soak (ADR-028 D12; D15 moves it) — required by `patch`.
WHY=""
# Where production lives. `stable` unless told otherwise: an alternative lets a
# promotion be rehearsed onto a throwaway ref without touching what sites run.
PROD_BRANCH="stable"
# The staging site, for phase 6. The train runs on the UNSTABLE site, which has
# no configured knowledge that the staging site exists — there is no cross-site
# registry — so the operator names it or phase 6 is skipped with a note.
STAGING_HOST=""
# The staging channel's ref. Overridable with --production-branch so a whole
# boundary can be rehearsed onto throwaway refs — redirecting only one of the
# two promotions would still move the real staging channel, which is not a
# rehearsal at all.
STAGING_BRANCH="staging"
# The guest that meets a new pin BEFORE the mothership does (ADR-028 D9). A
# guest that fails is snapshot-rolled back by update-module.sh; the control
# plane stays able to investigate. Default: any module that dependsOn
# templates:nixos — the reliable signal, since most guests declare no `os`.
GUEST=""
# A VERSION move: the nixpkgs release branch itself (e.g. nixos-26.05), as
# opposed to a patch refresh within the current one. ADR-028 D2 calls this the
# week where the diff is bigger, not a different rhythm — and D9 is explicit
# that the script never picks a branch on its own, so this is only ever an
# operator's word.
TO_BRANCH=""
# Why an acknowledgement was given (`ack --note`), recorded with it.
NOTE=""
# The release a preview compares with (default: the newest v* tag).
SINCE_TAG=""
# `preview --module <m>`: show one module from the details; `--details-file`: where they go.
MODULE_SHOW=""; DETAILS_PATH=""
# `preview --no-pin-move`: "now" is the pin already in the tree, not the next one.
NO_PIN_MOVE=0
# Run a boundary whose value is the PROOF rather than the move: the pin is
# already where it should be (landed by hand, or a frozen branch) and this run
# exists to put it through the guest, the sweep and the deep test.
ALLOW_NO_PIN_CHANGE=0
_args=()
for a in "$@"; do
    case "${a}" in
        --no-fetch)       NO_FETCH=1 ;;
        --dry-run)        DRY_RUN=1 ;;
        --resume)         RESUME=1 ;;
        --allow-no-pin-change) ALLOW_NO_PIN_CHANGE=1 ;;
        --force-boundary) FORCE_BOUNDARY=1 ;;
        --major)          MAJOR=1 ;;
        --render)         RENDER=1 ;;
        --why=*)          WHY="${a#*=}" ;;
        --note=*)         NOTE="${a#*=}" ;;
        --since=*)        SINCE_TAG="${a#*=}" ;;
        --module=*)       MODULE_SHOW="${a#*=}" ;;
        --no-pin-move)    NO_PIN_MOVE=1 ;;
        --details-file=*) DETAILS_PATH="${a#*=}" ;;
        --production-branch=*) PROD_BRANCH="${a#*=}" ;;
        --staging-branch=*)    STAGING_BRANCH="${a#*=}" ;;
        --staging-host=*)      STAGING_HOST="${a#*=}" ;;
        --guest=*)             GUEST="${a#*=}" ;;
        --to=*)                TO_BRANCH="${a#*=}" ;;
        --production-branch|--staging-branch|--staging-host|--guest|--to|--why|--note|--since|--module|--details-file) _want="${a}" ;;
        *)
            if [[ -n "${_want:-}" ]]; then
                case "${_want}" in
                    --production-branch) PROD_BRANCH="${a}" ;;
                    --staging-branch)    STAGING_BRANCH="${a}" ;;
                    --staging-host)      STAGING_HOST="${a}" ;;
                    --guest)             GUEST="${a}" ;;
                    --to)                TO_BRANCH="${a}" ;;
                    --why)               WHY="${a}" ;;
                    --note)              NOTE="${a}" ;;
                    --since)             SINCE_TAG="${a}" ;;
                    --module)            MODULE_SHOW="${a}" ;;
                    --details-file)      DETAILS_PATH="${a}" ;;
                esac
                _want=""
            else
                _args+=("${a}")
            fi ;;
    esac
done
[[ -z "${_want:-}" ]] || { echo "${_want} needs a value" >&2; exit 2; }
set -- ${_args[@]+"${_args[@]}"}

# The staging site phase 6 verifies: --staging-host, else the one recorded with
# `staging-site`. A rehearsal never takes the recorded one — it would run a real
# update on the real staging site for a promotion onto throwaway refs.
STAGING_HOST_FROM=""
if [[ -n "${STAGING_HOST}" ]]; then
    STAGING_HOST_FROM="given"
elif ! is_rehearsal && [[ -f "${STATE_FILE}" ]]; then
    STAGING_HOST="$(jq -r '.stagingHost // empty' "${STATE_FILE}" 2>/dev/null)"
    [[ -n "${STAGING_HOST}" ]] && STAGING_HOST_FROM="recorded"
fi

# The patch-line commands (ADR-048).
# shellcheck source=train-lines.sh
. "${TRAIN_SCRIPTS}/train-lines.sh"

case "${1:-}" in
    status)   cmd_status ;;
    line)     shift; cmd_line "$@" ;;
    patch-scope) shift; cmd_patch_scope "$@" ;;
    embargo-check) shift; cmd_embargo_check "$@" ;;
    port)     shift; cmd_port "$@" ;;
    patch-day) shift; cmd_patch_day "$@" ;;
    gate)     shift; cmd_gate "$@" ;;
    patch-fault) shift; cmd_patch_fault "$@" ;;
    sign-day) shift; cmd_sign_day "$@" ;;
    production-canary) shift; cmd_production_canary "$@" ;;
    init)     cmd_init ;;
    boundary) cmd_boundary ;;
    fault)    shift; cmd_fault "$@" ;;
    patch)    shift; cmd_patch "$@" ;;
    releases) cmd_releases ;;
    preview)  cmd_preview ;;
    ack)      cmd_ack ;;
    candidates) shift; python3 "${TRAIN_SCRIPTS}/pin-candidates.py" --repo "${REPO_DIR}" --config "${CONFIG_DIR}" "$@" ;;
    staging-site) shift; cmd_staging_site "$@" ;;
    canary)   shift; cmd_canary "$@" ;;
    roadmap-source) shift; cmd_roadmap_source "$@" ;;
    roadmap-publish) shift; cmd_roadmap_publish "$@" ;;
    -h|--help|help|"") usage ;;
    *) die "unknown command '${1}' (status | init | boundary | staging-site | canary | roadmap-source | roadmap-publish | fault | patch | preview | ack | candidates | releases | line | patch-scope | embargo-check | patch-day | port | gate | patch-fault | sign-day)" ;;
esac
