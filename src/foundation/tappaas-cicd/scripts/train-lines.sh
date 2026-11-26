#!/usr/bin/env bash
# train-lines.sh — the release train's patch-line commands (ADR-048 D3, D4, D8).
#
# Sourced by tappaas-train.sh, which provides g(), info/warn/error/die, REPO_DIR,
# DRY_RUN, NO_FETCH, WHY, now_epoch, day_utc, release_tags, make_release_tag,
# signing_ready and version_of. The line model itself is lib/patch-lines.sh.
#
#   line open <X.Y> [--at <ref>] [--from <ref>]   start rel/X.Y and sub/X.Y
#   line close <X.Y>                              retire a line whose tips are tagged
#   line [list]                                   every line: tips, tags, embargo, check
#   patch-scope <commit>…                         may each commit go on a patch line?
#   embargo-check [<X.Y>…]                        do each line's two branches agree?
#   embargo-check --publishable <commit>          may <commit> leave the forge?
#   port [<X.Y>…]                                 end the embargo of every ripe patch
#   patch-day [<X.Y>…]                            put main's new patches on every line
#   patch-day --expedite <commit> --why "security: …"
#                                                 a known-exploited fix, on both branches at once
#   gate run <X.Y> [--rel]                        gate 1: build every NixOS system of a line's tip
#   gate pass <X.Y> [--rel]                       record that gate 1 passed on that tip
#   gate auto                                     gate 1 on every tip that waits for it, then the
#                                                 production canary (the timer)
#   gate canary [--skip --why "<reason>"]         update and test the production canary on the tag
#                                                 that waits on the canary branch; record the pass
#   production-canary [<ssh host> | --clear]      the production site that takes each subscriber
#                                                 tag first
#   patch-fault <commit> <what>                   a fault against a patch: holds its subscriber tag
#   sign-day [--yes]                              sign every tag that waits, after one confirmation

_lines_lib="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)/../lib/patch-lines.sh"
# shellcheck source=../lib/patch-lines.sh
. "${_lines_lib}"
PL_REPO="${REPO_DIR}"
# Days a patch runs on the staging site before its production subscriber tag (D4 gate 2).
GATE2_DAYS="${TAPPAAS_GATE2_DAYS:-2}"

# Fetch the line branches and every tag; prune lines that were closed.
lines_fetch() {
    [[ "${NO_FETCH}" == "1" ]] && return 0
    g fetch --quiet --prune --tags origin \
        '+refs/heads/main:refs/remotes/origin/main' \
        '+refs/heads/staging:refs/remotes/origin/staging' \
        '+refs/heads/stable:refs/remotes/origin/stable' \
        '+refs/heads/rel/*:refs/remotes/origin/rel/*' \
        '+refs/heads/sub/*:refs/remotes/origin/sub/*' \
        || warn "could not reach the forge — using this machine's last fetch"
}

# The facts of one line, in LN_* variables. 1 when the line does not exist.
line_read() {
    LN_X="$1"
    LN_SUB="$(pl_rev "$(pl_ref sub "$1")")" || return 1
    LN_REL="$(pl_rev "$(pl_ref rel "$1")")" || return 1
    LN_BASE="$(pl_base "${LN_SUB}")"
    LN_FROM="$(pl_marker_field "${LN_SUB}" Patches-from)"
    LN_MAIN="$(pl_rev refs/remotes/origin/main)"
}

# Which channel a line serves: the release staging or stable runs, else none.
line_role() {
    local x="$1" v
    v="$(version_of refs/remotes/origin/staging)"; [[ "$(cut -d. -f1-2 <<<"${v%%+*}")" == "${x}" ]] && { echo staging; return; }
    v="$(version_of refs/remotes/origin/stable)";  [[ "$(cut -d. -f1-2 <<<"${v%%+*}")" == "${x}" ]] && { echo production; return; }
    echo "out of service"
}

# The lines a command acts on: those named, else every line.
lines_named() { if (( $# )); then printf '%s\n' "$@"; else pl_lines; fi; }

ids_short() { local i out=""; for i in "$@"; do out+="$(pl_short "${i}") "; done; printf '%s' "${out% }"; }

# ── line ─────────────────────────────────────────────────────────────
cmd_line() {
    local verb="${1:-list}"; shift || true
    lines_fetch
    case "${verb}" in
        open)  line_open "$@" ;;
        close) line_close "$@" ;;
        list)  line_list ;;
        *) die "usage: ${SCRIPT_NAME} line [list] | line open <X.Y> [--at <ref>] [--from <ref>] | line close <X.Y>" ;;
    esac
}

line_open() {
    local x="" at="" from="" a
    while (( $# )); do
        case "$1" in
            --at)   at="$2"; shift ;;
            --from) from="$2"; shift ;;
            *) x="$1" ;;
        esac
        shift
    done
    [[ "${x}" =~ ^[0-9]+\.[0-9]+$ ]] || die "line open needs a release as X.Y (2.6)"
    pl_rev "$(pl_ref sub "${x}")" >/dev/null && die "the ${x} lines are already open"
    pl_rev "$(pl_ref rel "${x}")" >/dev/null && die "rel/${x} exists without sub/${x} — look before opening"
    if [[ -z "${at}" ]]; then
        # The release's newest public tag: v2.4.2 over v2.4.
        at="$(release_tags | grep -E "^v${x//./\\.}(\.[0-9]+)?$" | head -1)"
        [[ -n "${at}" ]] || die "no v${x} tag to open the lines at; give --at <ref>"
    fi
    a="$(pl_rev "${at}")" || die "unknown ref: ${at}"
    from="$(pl_rev "${from:-refs/remotes/origin/main}")" || die "unknown ref for --from"
    _pl merge-base --is-ancestor "${from}" refs/remotes/origin/main || die "--from must be a commit on main"
    info "${BOLD}Opening the ${x} patch lines${CL}"
    info "  rel/${x} and sub/${x} at $(pl_short "${a}") ($(version_of "${a}"))"
    info "  patches are taken from main after $(pl_short "${from}") \"$(g log -1 --format=%s "${from}")\""
    [[ "${DRY_RUN}" == "1" ]] && { info "Dry run: nothing was changed."; return 0; }
    local marker; marker="$(pl_open_marker "${a}" "${from}" "${x}")" || die "could not write the line's marker"
    g push -q --atomic origin "${a}:refs/heads/rel/${x}" "${marker}:refs/heads/sub/${x}" \
        || { error "could not publish rel/${x} and sub/${x}"; return 1; }
    lines_fetch
    [[ "$(line_role "${x}")" == production ]] && production_mark "${x}"
    info "  ${GN}✓${CL} rel/${x} → $(pl_short "${a}"), sub/${x} → $(pl_short "${marker}")"
}

# The day a release became production, kept as the tag production/X.Y: the
# embargo of a patch counts from it when the patch was there before (D3).
production_mark() {
    local x="$1"
    _pl rev-parse -q --verify "refs/tags/production/${x}" >/dev/null && return 0
    g tag -a "production/${x}" -m "${x} is production" "$(pl_rev "$(pl_ref rel "${x}")")" \
        && g push -q origin "refs/tags/production/${x}" || warn "  could not record production/${x} on the forge"
}

line_close() {
    local x="${1:-}"
    line_read "${x}" || die "no ${x} lines to close"
    [[ -n "$(release_tag_at "${LN_REL}")" ]] || die "rel/${x}'s tip $(pl_short "${LN_REL}") has no public tag — sign it before closing"
    [[ -n "$(sub_tag_at "${LN_SUB}")" || "$(pl_rev "${LN_SUB}^{tree}")" == "$(pl_rev "${LN_REL}^{tree}")" ]] \
        || die "sub/${x}'s tip $(pl_short "${LN_SUB}") has no subscriber tag — sign it before closing"
    info "Closing the ${x} lines: their tags keep every commit"
    [[ "${DRY_RUN}" == "1" ]] && { info "Dry run: nothing was changed."; return 0; }
    g push -q --atomic origin ":refs/heads/rel/${x}" ":refs/heads/sub/${x}" || { error "could not delete the ${x} branches"; return 1; }
    lines_fetch
    info "  ${GN}✓${CL} rel/${x} and sub/${x} retired"
}

# The subscriber tag exactly on <commit>, or nothing.
sub_tag_at() { g tag --points-at "$1" --list 'v*+s*' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+\+s[0-9]+$' | sort -V | tail -1; }

line_list() {
    local x c id at left any=0
    for x in $(pl_lines); do
        any=1
        line_read "${x}" || continue
        info "${BOLD}${x}${CL} ($(line_role "${x}")), opened at $(pl_short "${LN_BASE}")"
        info "  rel/${x} $(pl_short "${LN_REL}") $(release_tag_at "${LN_REL}" || true)"
        info "  sub/${x} $(pl_short "${LN_SUB}") $(sub_tag_at "${LN_SUB}")"
        while read -r c id; do
            [[ -n "${c}" ]] || continue
            at="$(pl_subscribed_at "${id}")"
            if [[ -z "${at}" ]]; then left="not yet on subscriber production"
            else left="released $(day_utc "${at}"), public from $(day_utc $(( at + PL_EMBARGO_DAYS * 86400 )))"; fi
            info "    embargoed $(pl_short "${id}") $(g log -1 --format=%s "${c}") — ${left}"
        done < <(pl_embargoed "${LN_BASE}" "${LN_REL}" "${LN_SUB}")
        if pl_check "${LN_BASE}" "${LN_REL}" "${LN_SUB}" "${LN_MAIN}"; then info "  ${GN}✓${CL} the two branches agree"
        else warn "  the two branches disagree:"; sed 's/^/    /' <<<"${PL_WHY}"; fi
    done
    (( any )) || info "No patch lines are open."
}

# ── patch-scope ──────────────────────────────────────────────────────
cmd_patch_scope() {
    (( $# )) || die "usage: ${SCRIPT_NAME} patch-scope <commit>…"
    local c rc worst=0
    for c in "$@"; do
        rc=0; pl_scope "${c}" || rc=$?
        case "${rc}" in
            0) info "  ${GN}✓${CL} $(g rev-parse --short "${c}") $(g log -1 --format=%s "${c}") — a ${PL_KIND} patch" ;;
            1) error "  $(g rev-parse --short "${c}" 2>/dev/null || echo "${c}") refused: ${PL_WHY}"; worst=1 ;;
            2) info "  - $(g rev-parse --short "${c}") $(g log -1 --format=%s "${c}") — not a patch (${PL_WHY})"
               (( worst == 0 )) && worst=3 ;;
        esac
    done
    # 0 all qualify · 1 one is refused · 3 one waits for the release
    return "${worst}"
}

# ── embargo-check ────────────────────────────────────────────────────
cmd_embargo_check() {
    lines_fetch
    if [[ "${1:-}" == "--publishable" ]]; then
        [[ -n "${2:-}" ]] || die "usage: ${SCRIPT_NAME} embargo-check --publishable <commit>"
        if pl_publishable "$2"; then info "  ${GN}✓${CL} $(g rev-parse --short "$2") holds no embargoed patch: it may be published"; return 0; fi
        error "  $(g rev-parse --short "$2" 2>/dev/null || echo "$2") may not leave the forge: ${PL_WHY}"
        return 1
    fi
    local x rc=0 any=0
    for x in $(lines_named "$@"); do
        any=1
        if ! line_read "${x}"; then error "  ${x}: no such line"; rc=1; continue; fi
        if pl_check "${LN_BASE}" "${LN_REL}" "${LN_SUB}" "${LN_MAIN}"; then
            info "  ${GN}✓${CL} ${x}: rel and sub agree ($(pl_embargoed "${LN_BASE}" "${LN_REL}" "${LN_SUB}" | wc -l | tr -d ' ') under embargo)"
        else
            error "  ${x}: the lines disagree — nothing may be tagged on them"; sed 's/^/    /' <<<"${PL_WHY}" >&2; rc=1
        fi
    done
    (( any )) || info "No patch lines are open."
    return "${rc}"
}

# ── port: the end of an embargo (D3 rule 2) ──────────────────────────
cmd_port() {
    lines_fetch
    local x rc=0
    for x in $(lines_named "$@"); do
        line_read "${x}" || { error "  ${x}: no such line"; rc=1; continue; }
        line_port "${x}" || rc=1
    done
    return "${rc}"
}

line_port() {
    local x="$1" c id w newrel newsub
    local -a ripe=() ids=()
    mapfile -t ripe < <(pl_ripe "${LN_BASE}" "${LN_REL}" "${LN_SUB}" "$(now_epoch)")
    (( ${#ripe[@]} )) || { info "  ${x}: no patch has finished its ${PL_EMBARGO_DAYS} days"; return 0; }
    pl_check "${LN_BASE}" "${LN_REL}" "${LN_SUB}" "${LN_MAIN}" \
        || { error "  ${x}: the lines disagree before the port:"; sed 's/^/    /' <<<"${PL_WHY}" >&2; return 1; }
    info "${BOLD}${x}: ${#ripe[@]} patch(es) leave the embargo${CL}"
    for c in "${ripe[@]}"; do ids+=("${c#* }"); info "    $(pl_short "${c#* }") $(g log -1 --format=%s "${c%% *}")"; done
    [[ "${DRY_RUN}" == "1" ]] && { info "  Dry run: nothing was changed."; return 0; }
    w="$(pl_scratch "${LN_REL}")" || { error "  could not make a scratch worktree"; return 1; }
    for id in "${ids[@]}"; do
        pl_pick "${w}" "${id}" || { pl_scratch_done "${w}"; error "  $(pl_short "${id}") does not apply to rel/${x} — the lines need a person"; return 1; }
    done
    newrel="$(git -C "${w}" rev-parse HEAD)"; pl_scratch_done "${w}"
    newsub="$(pl_merge_back "${newrel}" "${LN_SUB}" "${ids[@]}")" || { error "  could not write the merge"; return 1; }
    pl_check "${LN_BASE}" "${newrel}" "${newsub}" "${LN_MAIN}" \
        || { error "  ${x}: the port would make the lines disagree — not published:"; sed 's/^/    /' <<<"${PL_WHY}" >&2; return 1; }
    g push -q --atomic origin "${newrel}:refs/heads/rel/${x}" "${newsub}:refs/heads/sub/${x}" \
        || { error "  could not publish the ${x} port"; return 1; }
    info "  ${GN}✓${CL} rel/${x} → $(pl_short "${newrel}"), sub/${x} → $(pl_short "${newsub}"); both wait for sign-day"
}

# ── patch-day (D4) ───────────────────────────────────────────────────
cmd_patch_day() {
    local expedite="" a; local -a named=()
    while (( $# )); do
        case "$1" in
            --expedite) expedite="${2:-}"; shift ;;
            --expedite=*) expedite="${1#*=}" ;;
            *) named+=("$1") ;;
        esac
        shift
    done
    lines_fetch
    if [[ -n "${expedite}" ]]; then patch_expedite "${expedite}" ${named[@]+"${named[@]}"}; return; fi
    local x rc=0 any=0
    for x in $(lines_named ${named[@]+"${named[@]}"}); do
        any=1
        line_read "${x}" || { error "  ${x}: no such line"; rc=1; continue; }
        line_patch_day "${x}" || rc=1
    done
    (( any )) || info "No patch lines are open: nothing to do."
    return "${rc}"
}

line_patch_day() {
    local x="$1" c w newsub n=0 s
    local taken; taken=" $(pl_taken_ids "${LN_BASE}" "${LN_SUB}" | tr '\n' ' ') "
    local -a picks=()
    [[ -n "${LN_FROM}" ]] || { error "  ${x}: the line has no Patches-from marker"; return 1; }
    while IFS= read -r c; do
        [[ -n "${c}" ]] || continue
        [[ "${taken}" == *" ${c} "* ]] && continue
        s=0; pl_scope "${c}" || s=$?
        case "${s}" in
            0) picks+=("${c}") ;;
            1) warn "  ${x}: $(g rev-parse --short "${c}") \"$(g log -1 --format=%s "${c}")\" is marked but refused: ${PL_WHY}" ;;
        esac
    done < <(g rev-list --reverse --topo-order --no-merges "${LN_FROM}..${LN_MAIN}")
    (( ${#picks[@]} )) || { info "  ${x}: no new patch on main"; return 0; }
    info "${BOLD}${x}: ${#picks[@]} patch(es) for sub/${x}${CL}"
    for c in "${picks[@]}"; do pl_scope "${c}"; info "    $(g rev-parse --short "${c}") [${PL_KIND}] $(g log -1 --format=%s "${c}")"; done
    [[ "${DRY_RUN}" == "1" ]] && { info "  Dry run: nothing was changed."; return 0; }
    w="$(pl_scratch "${LN_SUB}")" || { error "  could not make a scratch worktree"; return 1; }
    for c in "${picks[@]}"; do
        if ! pl_pick "${w}" "${c}"; then
            warn "  ${x}: $(g rev-parse --short "${c}") does not apply to sub/${x}; it and every later patch wait for a person"
            break
        fi
        n=$(( n + 1 ))
    done
    newsub="$(git -C "${w}" rev-parse HEAD)"; pl_scratch_done "${w}"
    (( n )) || return 1
    pl_check "${LN_BASE}" "${LN_REL}" "${newsub}" "${LN_MAIN}" \
        || { error "  ${x}: the patched line would disagree with rel — not published:"; sed 's/^/    /' <<<"${PL_WHY}" >&2; return 1; }
    g push -q origin "${newsub}:refs/heads/sub/${x}" || { error "  could not publish sub/${x}"; return 1; }
    info "  ${GN}✓${CL} sub/${x} → $(pl_short "${newsub}") with ${n} patch(es); gate 1 is next"
    (( n == ${#picks[@]} ))
}

# A fix for a known-exploited CVE: on sub and rel the same day, for everyone (D4).
patch_expedite() {
    local c="$1"; shift
    local s=0 x rc=0 w newsub newrel
    c="$(pl_rev "${c}")" || die "unknown commit for --expedite"
    [[ "${WHY}" =~ ^security:\ *[^\ ] ]] || die "--expedite is for a known-exploited CVE: --why \"security: <the CVE and what>\""
    pl_scope "${c}" || s=$?
    (( s == 0 )) || die "$(pl_short "${c}") may not go on a patch line: ${PL_WHY}"
    _pl merge-base --is-ancestor "${c}" refs/remotes/origin/main || die "$(pl_short "${c}") is not on main — land the fix on main first"
    for x in $(lines_named "$@"); do
        line_read "${x}" || { error "  ${x}: no such line"; rc=1; continue; }
        info "${BOLD}${x}: expedited $(pl_short "${c}") $(g log -1 --format=%s "${c}")${CL} — ${WHY}"
        [[ "${DRY_RUN}" == "1" ]] && { info "  Dry run: nothing was changed."; continue; }
        newsub="${LN_SUB}"
        if [[ " $(pl_taken_ids "${LN_BASE}" "${LN_SUB}" | tr '\n' ' ') " != *" ${c} "* ]]; then
            w="$(pl_scratch "${LN_SUB}")" || { rc=1; continue; }
            pl_pick "${w}" "${c}" || { pl_scratch_done "${w}"; error "  does not apply to sub/${x}"; rc=1; continue; }
            newsub="$(git -C "${w}" rev-parse HEAD)"; pl_scratch_done "${w}"
        fi
        w="$(pl_scratch "${LN_REL}")" || { rc=1; continue; }
        pl_pick "${w}" "${c}" || { pl_scratch_done "${w}"; error "  does not apply to rel/${x}"; rc=1; continue; }
        newrel="$(git -C "${w}" rev-parse HEAD)"; pl_scratch_done "${w}"
        newsub="$(pl_merge_back "${newrel}" "${newsub}" "${c}")" || { rc=1; continue; }
        pl_check "${LN_BASE}" "${newrel}" "${newsub}" "${LN_MAIN}" \
            || { error "  ${x}: the lines would disagree — not published:"; sed 's/^/    /' <<<"${PL_WHY}" >&2; rc=1; continue; }
        g push -q --atomic origin "${newrel}:refs/heads/rel/${x}" "${newsub}:refs/heads/sub/${x}" \
            || { error "  could not publish the ${x} lines"; rc=1; continue; }
        info "  ${GN}✓${CL} rel/${x} → $(pl_short "${newrel}"), sub/${x} → $(pl_short "${newsub}"); gate 1, then sign-day signs both"
    done
    return "${rc}"
}

# ── gate 1 (D4) ──────────────────────────────────────────────────────
# Gate 1 builds every NixOS module's system from a line's tip, as update-os.sh
# builds it, so a patch that breaks a build stops here. Its result is a tag on
# the forge, gate1/<commit>, so the signer's machine reads it from git.
cmd_gate() {
    local verb="${1:-}" x="${2:-}" which=sub commit w rc=0
    [[ "${verb}" == auto ]] && { gate_auto; return; }
    [[ "${verb}" == canary ]] && { shift; gate_canary "$@"; return; }
    [[ "${3:-}" == "--rel" ]] && which=rel
    lines_fetch
    line_read "${x}" || die "usage: ${SCRIPT_NAME} gate run|pass <X.Y> [--rel]"
    commit="${LN_SUB}"; [[ "${which}" == rel ]] && commit="${LN_REL}"
    case "${verb}" in
        run)
            info "${BOLD}Gate 1: ${which}/${x} at $(pl_short "${commit}")${CL}"
            w="$(pl_scratch "${commit}")" || die "could not make a scratch worktree"
            local cmd="${TAPPAAS_GATE1_CMD:-}"
            if [[ -n "${cmd}" ]]; then ${cmd} "${w}" || rc=1
            else gate1_build "${w}" || rc=1; fi
            pl_scratch_done "${w}"
            (( rc == 0 )) || { error "  gate 1 failed on ${which}/${x} — nothing is recorded"; return 1; }
            gate_record "${commit}" ;;
        pass) gate_record "${commit}" ;;
        *) die "usage: ${SCRIPT_NAME} gate run|pass <X.Y> [--rel]" ;;
    esac
}

# Gate 1 on every line tip that waits for it: a sub tip whose tree no gate has
# built, and a rel tip that carries a patch subscribers have not had yet (an
# expedited fix). Run by the staging site's timer; quiet when nothing waits.
gate_auto() {
    local x rc=0 c id fresh
    lines_fetch
    for x in $(pl_lines); do
        line_read "${x}" || continue
        if [[ "${LN_SUB}" != "$(pl_marker_rev "${LN_SUB}")" ]] && ! gate1_passed "${LN_SUB}"; then
            NO_FETCH=1 cmd_gate run "${x}" || rc=1
        fi
        fresh=0
        while read -r c id; do
            [[ -n "${c}" ]] || continue
            id_released "${id}" || fresh=1
        done < <(pl_patch_commits "${LN_BASE}" "${LN_REL}")
        if (( fresh )) && ! gate1_passed "${LN_REL}"; then NO_FETCH=1 cmd_gate run "${x}" --rel || rc=1; fi
    done
    gate_canary || rc=1
    return "${rc}"
}

# ── the production canary (D4 gate 3) ────────────────────────────────
# A signed subscriber tag goes first to the subscriber repository's `canary`
# branch, which one production site follows. This updates that site, runs its
# tests, and records the pass on the forge as the tag canary/<commit>; only
# then does the publish job move `stable` for every other subscriber.
CANARY_WAIT="${TAPPAAS_CANARY_WAIT:-60}"
canary_host() { jq -r '.productionCanary // empty' "${STATE_FILE}" 2>/dev/null; }
canary_passed() { _pl rev-parse -q --verify "refs/tags/canary/$(pl_short "$1")" >/dev/null; }
canary_record() {   # <commit> <message>
    local t="canary/$(pl_short "$1")"
    g tag -a -f "${t}" -m "$2" "$1" >/dev/null && g push -q -f origin "refs/tags/${t}" \
        || { error "  could not record ${t} on the forge"; return 1; }
}

gate_canary() {
    local skip=0 commit host since rstate rok head waited=0 tag
    [[ "${1:-}" == "--skip" ]] && skip=1
    lines_fetch
    # What the publish job put on the canary branch.
    commit="$(g ls-remote origin refs/tags/published/subscriber-canary | awk 'NR==1 {print $1}')"
    [[ -n "${commit}" ]] || return 0
    g fetch -q origin "${commit}" 2>/dev/null
    canary_passed "${commit}" && return 0
    tag="$(sub_tag_at "${commit}")"
    if (( skip )); then
        [[ -n "${WHY}" ]] || die "gate canary --skip needs --why \"<why the canary is passed over>\""
        canary_record "${commit}" "skipped: ${WHY}" || return 1
        warn "  ${tag:-$(pl_short "${commit}")} goes to subscribers without the canary: ${WHY}"
        return 0
    fi
    host="$(canary_host)"
    # No canary site yet: the publish job does not hold stable either.
    [[ -n "${host}" ]] || return 0
    info "${BOLD}Production canary: ${host} takes ${tag:-$(pl_short "${commit}")}${CL}"
    [[ "${DRY_RUN}" == "1" ]] && { info "  Dry run: nothing was run."; return 0; }
    since="$(sat_ssh "${host}" 'date +%s' 2>/dev/null)"
    [[ "${since}" =~ ^[0-9]+$ ]] || { error "  cannot reach ${host}: ${tag} waits for the canary"; return 1; }
    sat_ssh "${host}" 'site-manager update' 2>&1 | tail -5 || true
    while :; do
        rstate="$(sat_ssh "${host}" 'systemctl show -p ActiveState --value update-tappaas.service' 2>/dev/null)"
        [[ "${rstate}" =~ ^(active|activating|deactivating)$ ]] || break
        (( waited >= 6 * 3600 )) && { error "  its update is still running after 6h"; return 1; }
        sleep "${CANARY_WAIT}"; waited=$((waited + CANARY_WAIT))
    done
    rok="$(sat_ssh "${host}" "f=~/config/last-update-result.json; st=\$(jq -r '.start_time // empty' \$f); [ -n \"\$st\" ] && [ \$(date -d \"\$st\" +%s) -ge $((since - 60)) ] && jq -r '.ok // false' \$f || echo stale" 2>/dev/null)"
    [[ "${rok}" == "true" ]] || { error "  the canary's update did not finish cleanly (${rok:-no result}): ${tag} stays off subscriber production"; return 1; }
    head="$(sat_ssh "${host}" 'git -C ~/TAPPaaS rev-parse HEAD' 2>/dev/null)"
    [[ "${head}" == "${commit}" ]] || { error "  the canary runs $(pl_short "${head:-unknown}"), not $(pl_short "${commit}"): it did not take the tag"; return 1; }
    sat_ssh "${host}" 'site-manager test' >/dev/null 2>&1 \
        || { error "  the canary's tests fail on ${tag}: it stays off subscriber production (ssh ${host} 'site-manager test')"; return 1; }
    canary_record "${commit}" "passed on ${host} $(day_utc "$(now_epoch)")" || return 1
    info "  ${GN}✓${CL} the canary updated and its tests pass: ${tag} goes to every subscriber"
}

cmd_production_canary() {
    local host="${1:-}" tmp="${STATE_FILE}.tmp.$$" rchan
    if [[ -z "${host}" ]]; then
        host="$(canary_host)"; info "production canary: ${host:-none recorded}"; return 0
    fi
    [[ -f "${STATE_FILE}" ]] || echo '{}' > "${STATE_FILE}"
    if [[ "${host}" == "--clear" ]]; then
        jq 'del(.productionCanary)' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || { rm -f "${tmp}"; die "could not write ${STATE_FILE}"; }
        g tag -d canary-site >/dev/null 2>&1; g push -q origin :refs/tags/canary-site 2>/dev/null
        warn "  production canary cleared: subscriber tags go to every subscriber without it"; return 0
    fi
    [[ "${host}" =~ ^[A-Za-z0-9._@-]+$ ]] || die "not an ssh host name: '${host}'"
    rchan="$(sat_ssh "${host}" 'jq -r ".channel // empty" ~/config/site.json' 2>/dev/null)" \
        || die "cannot reach '${host}' over ssh from this site — nothing recorded"
    [[ "${rchan}" == "production" ]] || die "${host} declares channel '${rchan:-unset}', not 'production'"
    jq --arg h "${host}" '.productionCanary = $h' "${STATE_FILE}" > "${tmp}" && mv -f "${tmp}" "${STATE_FILE}" || { rm -f "${tmp}"; die "could not write ${STATE_FILE}"; }
    # On the forge too: from now on the publish job holds stable for the canary.
    g tag -a -f canary-site -m "${host}" "$(pl_rev refs/remotes/origin/main)" >/dev/null && g push -q -f origin refs/tags/canary-site \
        || die "recorded here, but could not switch the gate on at the forge"
    info "  ${GN}✓${CL} production canary recorded: ${host}. From now on a subscriber tag reaches the others only after it passed there"
}

# Every module's system, evaluated with the baseline and then built.
gate1_build() {
    local w="$1" drvs
    drvs="$(bash "${w}/src/foundation/tappaas-cicd/scripts/nixos-baseline-eval.sh" --drv --src "${w}/src" | awk '/\.drv$/ {print $NF}')" \
        || { error "  a module does not evaluate"; return 1; }
    [[ -n "${drvs}" ]] || { error "  no module system was evaluated"; return 1; }
    info "  building $(wc -l <<<"${drvs}" | tr -d ' ') system(s)"
    # shellcheck disable=SC2086
    nix-store --realise ${drvs} >/dev/null || { error "  a module system does not build"; return 1; }
}

gate_record() {
    local t="gate1/$(pl_short "$1")"
    [[ "${DRY_RUN}" == "1" ]] && { info "  Dry run: would record ${t}"; return 0; }
    g tag -f "${t}" "$1" >/dev/null && g push -q -f origin "refs/tags/${t}" \
        || { error "  could not record ${t} on the forge"; return 1; }
    info "  ${GN}✓${CL} gate 1 passed: ${t}"
}

# Gate 1 is about the tree: a tip whose tree a passed gate already built
# passed too (the merge that ends an embargo changes no file).
gate1_passed() {
    local tree t
    tree="$(_pl rev-parse "$1^{tree}")" || return 1
    for t in $(_pl tag --list 'gate1/*'); do
        [[ "$(_pl rev-parse "refs/tags/${t}^{tree}")" == "${tree}" ]] && return 0
    done
    return 1
}

# Was patch <id> released to subscribers on the current line: is the sub commit
# that carries it in a subscriber tag?
id_released() {
    local c i
    while read -r c i; do
        [[ "${i}" == "$1" ]] || continue
        [[ -n "$(pl_released_at "${c}")" ]] && return 0
    done < <(pl_patch_commits "${LN_BASE}" "${LN_SUB}")
    return 1
}

# ── a fault against a patch (D4 gate 2) ──────────────────────────────
cmd_patch_fault() {
    local c="${1:-}" id; shift || true
    local what="$*"
    [[ -n "${c}" && -n "${what}" && "${what}" != -* ]] || die "usage: ${SCRIPT_NAME} patch-fault <commit> <what went wrong>"
    id="$(pl_source "${c}")" || die "unknown commit: ${c}"
    [[ "${DRY_RUN}" == "1" ]] && { info "Dry run: would record fault/$(pl_short "${id}")"; return 0; }
    g tag -a "fault/$(pl_short "${id}")" -m "${what}" "${id}" && g push -q origin "refs/tags/fault/$(pl_short "${id}")" \
        || die "could not record the fault on the forge"
    warn "  Fault recorded against $(pl_short "${id}"): no subscriber tag carries it until it is reverted on main and on the lines"
}

patch_faulted() { pl_rev "refs/tags/fault/$(pl_short "$1")" >/dev/null; }

# ── sign-day (D4) ────────────────────────────────────────────────────
# Every tag that waits, on one screen each, signed after one confirmation:
# a public tag where rel moved (a port, or an expedited fix), a subscriber tag
# where sub moved and the gates passed. The signer's own machine, own key.
cmd_sign_day() {
    local yes=0 x; [[ "${1:-}" == "--yes" ]] && yes=1
    lines_fetch
    SD_TAGS=(); SD_COMMITS=(); SD_MSGS=(); SD_MOVES=()
    for x in $(pl_lines); do
        line_read "${x}" || continue
        sign_plan_line "${x}"
    done
    (( ${#SD_TAGS[@]} )) || { info "Nothing waits for a signature."; return 0; }
    info "${BOLD}${#SD_TAGS[@]} tag(s) to sign${CL}"
    [[ "${DRY_RUN}" == "1" ]] && { info "Dry run: nothing was signed."; return 0; }
    if (( ! yes )); then
        local ans; read -r -p "Sign all ${#SD_TAGS[@]}? [y/N] " ans
        [[ "${ans}" == y || "${ans}" == Y ]] || { info "Nothing was signed."; return 0; }
    fi
    local i rc=0 v
    for i in "${!SD_TAGS[@]}"; do
        v="${SD_TAGS[$i]#v}"
        make_release_tag "${v}" "${SD_COMMITS[$i]}" "${SD_MSGS[$i]}" || { rc=1; continue; }
        [[ -n "${SD_MOVES[$i]}" ]] && channel_follow "${SD_MOVES[$i]}" "${SD_COMMITS[$i]}"
    done
    return "${rc}"
}

# The forge's channel branch follows a signed line tip, forward only:
# staging follows its line's sub, stable its line's rel.
channel_follow() {
    local branch="$1" commit="$2" at
    at="$(pl_rev "refs/remotes/origin/${branch}")"
    if [[ -n "${at}" ]] && ! _pl merge-base --is-ancestor "${at}" "${commit}"; then
        warn "  ${branch} ($(pl_short "${at}")) is not behind $(pl_short "${commit}") — left where it is"; return 0
    fi
    g push -q origin "${commit}:refs/heads/${branch}" && info "  ${GN}✓${CL} ${branch} → $(pl_short "${commit}")" \
        || warn "  could not move ${branch}"
}

sign_plan_line() {
    local x="$1" role n k c id at days pub emb why="" fresh
    role="$(line_role "${x}")"
    pub="$(pl_public_ids "${LN_BASE}" "${LN_REL}" | while read -r i; do pl_short "${i}"; done | tr '\n' ' ')"
    emb="$(pl_embargoed "${LN_BASE}" "${LN_REL}" "${LN_SUB}" | awk '{print substr($2,1,12)}' | tr '\n' ' ')"
    if ! pl_check "${LN_BASE}" "${LN_REL}" "${LN_SUB}" "${LN_MAIN}"; then
        warn "${x}: the lines disagree — nothing on them is signed:"; sed 's/^/    /' <<<"${PL_WHY}"; return 0
    fi
    # The public tag: rel moved since its last tag.
    if [[ -z "$(release_tag_at "${LN_REL}")" ]]; then
        n="$(next_patch "${x}")"
        fresh=""
        while read -r c id; do
            [[ -n "${c}" ]] || continue
            id_released "${id}" || fresh+="$(pl_short "${id}") "
        done < <(pl_patch_commits "${LN_BASE}" "${LN_REL}")
        if [[ -n "${fresh}" ]] && ! gate1_passed "${LN_REL}"; then
            warn "${x}: rel/${x} carries ${fresh}not yet released to subscribers, and gate 1 has not passed on it"
        else
            sign_screen "v${n}" "${LN_REL}" "public line ${x}" "${pub}" "" "$([[ ${role} == production ]] && echo stable)"
        fi
    fi
    # The subscriber tag: sub moved since its last tag.
    [[ -n "$(sub_tag_at "${LN_SUB}")" ]] && return 0
    [[ "${LN_SUB}" == "$(pl_marker_rev "${LN_SUB}")" ]] && return 0
    gate1_passed "${LN_SUB}" || { warn "${x}: sub/${x} $(pl_short "${LN_SUB}") waits for gate 1"; return 0; }
    while read -r c id; do
        [[ -n "${c}" ]] || continue
        patch_faulted "${id}" && why+="$(pl_short "${id}") has a recorded fault; "
        [[ "${role}" == production ]] || continue
        [[ -n "$(pl_released_at "${c}")" ]] && continue
        at="$(staging_since "${id}")"
        if [[ -z "${at}" ]]; then why+="$(pl_short "${id}") has not run on staging; "
        else
            days=$(( ( $(now_epoch) - at ) / 86400 ))
            (( days >= GATE2_DAYS )) || why+="$(pl_short "${id}") has run ${days} of ${GATE2_DAYS} days on staging; "
        fi
    done < <(pl_embargoed "${LN_BASE}" "${LN_REL}" "${LN_SUB}")
    [[ -z "${why}" ]] || { warn "${x}: sub/${x} waits: ${why% ; }"; return 0; }
    n="$(pl_tag_n "${LN_REL}" "${x}")" || n="$(( $(next_patch "${x}" | awk -F. '{print $3}') ))"
    k="$(wc -w <<<"${emb}" | tr -d ' ')"
    sign_screen "v${x}.${n}+s${k}" "${LN_SUB}" "subscriber line ${x}" "${pub}" "${emb}" "$([[ ${role} == staging ]] && echo staging)"
}

pl_marker_rev() { _pl log -1 --format=%H --grep='^Patches-from: ' "$1"; }

# Since when a patch has run on staging: the first signed tag on the staging
# release's sub that holds it, as epoch seconds.
staging_since() {
    local id="$1" sx sub c
    sx="$(cut -d. -f1-2 <<<"$(version_of refs/remotes/origin/staging | cut -d+ -f1)")"
    sub="$(pl_rev "$(pl_ref sub "${sx}")")" || return 0
    while read -r c i; do
        [[ "${i}" == "${id}" ]] && { pl_released_at "${c}"; return 0; }
    done < <(pl_patch_commits "$(pl_base "${sub}")" "${sub}")
}

# One screen per tag: what it holds and why it may be signed.
sign_screen() {
    local tag="$1" commit="$2" what="$3" pub="$4" emb="$5" move="$6" c id
    info ""
    info "${BOLD}${tag}${CL} — ${what}, $(pl_short "${commit}")"
    while read -r c id; do
        [[ -n "${c}" ]] || continue
        pl_scope "${id}" >/dev/null 2>&1 || true
        info "    $(pl_short "${id}") [${PL_KIND:-?}] $(g log -1 --format=%s "${c}")"
    done < <(pl_patch_commits "${LN_BASE}" "${commit}")
    info "  scope, provenance and trees: ${GN}✓${CL}   gate 1: $(gate1_passed "${commit}" && echo passed || echo 'not needed (every patch already released)')"
    [[ -n "${emb}" ]] && info "  under embargo: ${emb}"
    [[ -n "${move}" ]] && info "  then ${move} follows it"
    # Urgent: sign today. Routine: it can wait for the weekly sitting.
    local urgent=0
    while read -r c id; do
        [[ -n "${c}" ]] || continue
        pl_scope "${id}" >/dev/null 2>&1 || true
        [[ "${PL_KIND}" == security || "${PL_KIND}" == data || "${PL_KIND}" == service ]] && urgent=1
    done < <(pl_patch_commits "${LN_BASE}" "${commit}")
    if (( urgent )); then info "  ${BOLD}urgent${CL}: carries a security, data or service fix — sign today"
    else info "  routine: can wait for the weekly sitting"; fi
    SD_TAGS+=("${tag}"); SD_COMMITS+=("${commit}"); SD_MOVES+=("${move}")
    SD_MSGS+=("$(printf 'TAPPaaS %s — %s\n\n%s' "${tag#v}" "${what}" "$(pl_tag_fields "${LN_X}" "${LN_BASE}" "${pub% }" "${emb% }")")")
}
