#!/usr/bin/env bash
#
# subscription.sh — this site's subscription to the TAPPaaS subscriber line.
#
# A subscribed site reads its TAPPaaS code from the subscriber repository on the
# TAPPaaS forge, with a read-only token issued for this site alone. The token is
# entered once, kept with the site's secrets (never in site.json, a URL or the
# repository config), and handed to git by a credential helper registered for
# the exact repository URLs it reads, and no other (ADR-002 D7): another
# repository on the same forge is answered by no helper. What arrives is
# verified exactly as from anywhere else: the forge is transport, the release
# signatures are the trust.
#
# Usage: subscription.sh <command> [options]
#
#   set [--host <h>] [--repo <org/name>] [--user <account>] [--switch] [--no-check]
#           read the token from the terminal (or stdin) and store it; with
#           --switch, point the TAPPaaS repository at the subscriber line (or, for
#           a staging site, --repo TAPPaaS/TAPPaaS with --branch staging)
#   show [--offline]    the subscription: host, account, since when, whether the
#                       forge accepts it (never the token)
#   clear [--switch]    forget the token; with --switch, point TAPPaaS back at
#                       the public line
#   repo add|remove <org/name>
#                       another repository the subscription token reads (or not)
#   repo-token set <org/name> --user <account> [--host <h>] [--no-check]
#                       a repository read with its own account: the token from
#                       the terminal (or stdin), answered for that URL only
#   repo-token clear <org/name> [--host <h>]
#                       (a repository of this site's licence is licence-manager's:
#                       repo add and repo-token set refuse it, set leaves it)
#   set-artifact-keeper [--host <h>] [--user <account>] [--no-check]
#                       read the site's Artifact Keeper token (a closed
#                       solution's binaries) from the terminal (or stdin) and
#                       store it beside the forge token
#   clear-artifact-keeper   forget the Artifact Keeper token
#   credential get      git's credential helper (git calls it; not for people)
#
# Exit: 0 ok · 1 refused or failed · 2 usage

set -uo pipefail

SECRETS_DIR="${TAPPAAS_SECRETS_DIR:-/home/tappaas/secrets}"
BIN_DIR="${TAPPAAS_BIN_DIR:-/home/tappaas/bin}"
SUB_FILE="${SECRETS_DIR}/subscription.json"
AK_FILE="${SECRETS_DIR}/artifact-keeper.json"
REPO_TOKENS="${SECRETS_DIR}/repo-tokens.json"
DEFAULT_HOST="forgejo.tappaas.org"
DEFAULT_AK_HOST="artifacts.tappaas.org"
SUB_REPO_PATH="TAPPaaSBiz/TAPPaaS"
PUBLIC_URL="https://codeberg.org/TAPPaaS/TAPPaaS"
SITE_MANAGER="${SITE_MANAGER_BIN:-site-manager}"

YW=$'\033[1;33m'; RD=$'\033[01;31m'; GN=$'\033[1;92m'; CL=$'\033[m'
info()  { echo -e "${GN}[Info]${CL} $*"; }
warn()  { echo -e "${YW}[Warning]${CL} $*"; }
error() { echo -e "${RD}[Error]${CL} $*" >&2; }
die()   { error "$*"; exit "${2:-1}"; }
debug() { [[ "${TAPPAAS_DEBUG:-0}" == 1 ]] || return 0; echo "[Debug] $*" >&2; }

usage() { sed -n '14,35p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

sub_field() { jq -r --arg k "$1" '.[$k] // empty' "${SUB_FILE}" 2>/dev/null; }
helper_cmd() { printf '%s/subscription.sh credential' "${BIN_DIR}"; }
sub_url() { printf 'https://%s/%s' "$1" "${2:-$(sub_field repo)}"; }
REPO_RE='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
HOST_RE='^[A-Za-z0-9.-]+(:[0-9]+)?$'

# The file `git config --global` writes, so a refused token can put it back.
gitconfig_file() {
    if [[ -n "${GIT_CONFIG_GLOBAL:-}" ]]; then printf '%s' "${GIT_CONFIG_GLOBAL}"
    elif [[ -f "${HOME}/.gitconfig" || ! -f "${XDG_CONFIG_HOME:-${HOME}/.config}/git/config" ]]; then printf '%s' "${HOME}/.gitconfig"
    else printf '%s' "${XDG_CONFIG_HOME:-${HOME}/.config}/git/config"; fi
}

# The repositories the subscription token reads: its line, and any added.
sub_repos() { jq -r '([.repo // empty] + (.repos // [])) | unique | .[]' "${SUB_FILE}" 2>/dev/null; }

# A repository of this site's licence: licence-manager registered itself for
# it, and from then on owns the entry — its sync keeps the token fresh. This
# script neither writes nor stores a token for it.
licence_owns() {
    local u
    for u in "https://$1/$2" "https://$1/$2.git"; do
        git config --global --get-all "credential.${u}.helper" 2>/dev/null | grep -cE '(^|[ /!])licence-manager credential$' >/dev/null && return 0
    done
    return 1
}
licence_refuse() {
    die "$1: $2 is read with this site's licence (licence-manager show); licence-manager keeps its token"
}

# git's credential configuration, for one repository's URLs and nothing wider
# (ADR-002 D7). The empty value first resets the helpers a wider section (the
# host's, say) registered, so for these URLs only this helper answers;
# useHttpPath hands it the path it checks. Both spellings: git matches
# …/name and …/name.git as different URLs.
register_repo() {
    local u
    if licence_owns "$1" "$2"; then debug "  $1/$2: the licence manager answers for it"; return 0; fi
    for u in "https://$1/$2" "https://$1/$2.git"; do
        git config --global --unset-all "credential.${u}.helper" 2>/dev/null
        git config --global --add "credential.${u}.helper" "" \
            && git config --global --add "credential.${u}.helper" "$(helper_cmd)" \
            && git config --global "credential.${u}.useHttpPath" true || return 1
    done
}
# Undo register_repo — only where this helper is the one registered, and not
# for a repository that still has a token of its own.
unregister_repo() {
    local u
    [[ -z "$(rt_field "$1/$2" token)" ]] || return 0
    for u in "https://$1/$2" "https://$1/$2.git"; do
        git config --global --get-all "credential.${u}.helper" 2>/dev/null | grep -cxF "$(helper_cmd)" >/dev/null || continue
        git config --global --unset-all "credential.${u}.helper" 2>/dev/null
        git config --global --unset-all "credential.${u}.useHttpPath" 2>/dev/null
    done
    return 0
}
# Is this helper registered for both of the repository's URLs?
repo_registered() {
    local u
    licence_owns "$1" "$2" && return 0
    for u in "https://$1/$2" "https://$1/$2.git"; do
        git config --global --get-all "credential.${u}.helper" 2>/dev/null | grep -cxF "$(helper_cmd)" >/dev/null || return 1
    done
}
# What an older release registered for the whole host — removed whenever the
# per-repository entries are written (migration 0030 does it on the update).
unregister_host() {
    git config --global --fixed-value --unset-all "credential.https://$1.helper" "$(helper_cmd)" 2>/dev/null
    return 0
}

# Does the forge accept the stored token? 0 yes; 1 refused (what it said in
# CHECK_WHY); 3 unreachable — a forge outage is not a lapsed subscription.
check_access() {
    local host="$1" repo="${2:-$(sub_field repo)}" branch="${3:-$(sub_field branch)}" out rc
    # Tests stand in for the forge: the command's exit code is the answer.
    if [[ -n "${SUBSCRIPTION_CHECK_BIN:-}" ]]; then
        rc=0; "${SUBSCRIPTION_CHECK_BIN}" "${host}" || rc=$?
        CHECK_WHY="the forge refused the token"; (( rc == 3 )) && CHECK_WHY="the forge did not answer"
        return "${rc}"
    fi
    out="$(GIT_TERMINAL_PROMPT=0 timeout 30 git ls-remote --heads "$(sub_url "${host}" "${repo:-${SUB_REPO_PATH}}")" "${branch:-production}" 2>&1)"; rc=$?
    CHECK_WHY=""
    (( rc == 0 )) && return 0
    case "${out}" in
        *"subscription ended"*) CHECK_WHY="the forge says the subscription ended"; return 1 ;;
        *401*|*403*|*"Authentication failed"*|*"could not read Username"*|*"not found"*|*404*)
            CHECK_WHY="the forge refused the token"; return 1 ;;
    esac
    CHECK_WHY="the forge did not answer ($(tail -1 <<<"${out}"))"
    return 3
}

cmd_set() {
    local host="${DEFAULT_HOST}" user="" switch=0 check=1 token repo="" branch=""
    while (( $# )); do
        case "$1" in
            --host) host="${2:-}"; shift ;;
            --user) user="${2:-}"; shift ;;
            --repo) repo="${2:-}"; shift ;;
            --branch) branch="${2:-}"; shift ;;
            --switch) switch=1 ;;
            --no-check) check=0 ;;
            *) die "set: unknown option $1" 2 ;;
        esac
        shift
    done
    [[ "${host}" =~ ${HOST_RE} ]] || die "set: --host takes a host name"
    [[ -n "${user}" ]] || user="$(sub_field user)"
    [[ -n "${repo}" ]] || repo="$(sub_field repo)"
    [[ -n "${repo}" ]] || repo="${SUB_REPO_PATH}"
    [[ "${repo}" =~ ${REPO_RE} ]] || die "set: --repo takes <org>/<name>"
    [[ -n "${branch}" ]] || branch="$(sub_field branch)"
    [[ -n "${branch}" ]] || branch="production"
    [[ -n "${user}" ]] || die "set: --user <the account the token was issued to> is needed the first time" 2
    if [[ -t 0 ]]; then
        read -r -s -p "Token for ${user}@${host}: " token; echo
    else
        IFS= read -r token || true
    fi
    token="$(tr -d '[:space:]' <<<"${token}")"
    [[ -n "${token}" ]] || die "set: no token given"
    mkdir -p "${SECRETS_DIR}" && chmod 700 "${SECRETS_DIR}" 2>/dev/null
    # What was there before, so a token the forge refuses leaves nothing changed.
    local prev="" prev_gitconfig="" prev_host prev_repos=()
    prev_host="$(sub_field host)"; mapfile -t prev_repos < <(sub_repos)
    local gcf; gcf="$(gitconfig_file)"
    if [[ -f "${gcf}" ]]; then
        prev_gitconfig="$(mktemp "${SECRETS_DIR}/.gitconfig.prev.XXXXXX")" || die "cannot write in ${SECRETS_DIR}"
        chmod 600 "${prev_gitconfig}"; cat "${gcf}" > "${prev_gitconfig}"
    fi
    if [[ -s "${SUB_FILE}" ]]; then
        prev="$(mktemp "${SECRETS_DIR}/.subscription.prev.XXXXXX")" || die "cannot write in ${SECRETS_DIR}"
        chmod 600 "${prev}"; cat "${SUB_FILE}" > "${prev}"
    fi
    local tmp; tmp="$(mktemp "${SECRETS_DIR}/.subscription.XXXXXX")" || die "cannot write in ${SECRETS_DIR}"
    chmod 600 "${tmp}"
    # The repositories added to it stay with it while it stays on the same forge.
    local extra='[]'
    [[ -n "${prev}" && "${prev_host}" == "${host}" ]] && extra="$(jq -c '.repos // []' "${prev}")"
    jq -n --arg h "${host}" --arg u "${user}" --arg t "${token}" --arg d "$(date -u +%Y-%m-%d)" \
        --arg r "${repo}" --arg b "${branch}" --argjson x "${extra}" \
        '{host: $h, user: $u, token: $t, since: $d, repo: $r, branch: $b}
         + (($x - [$r]) as $y | if ($y | length) > 0 then {repos: $y} else {} end)' > "${tmp}" && mv -f "${tmp}" "${SUB_FILE}" \
        || { rm -f "${tmp}" "${prev}" "${prev_gitconfig}"; die "could not store the token"; }
    # The helper answers only for the repositories this token reads; every
    # other remote, on this forge or any other, is untouched.
    local r
    if [[ -n "${prev_host}" ]]; then
        for r in "${prev_repos[@]}"; do unregister_repo "${prev_host}" "${r}"; done
        unregister_host "${prev_host}"
    fi
    unregister_host "${host}"
    while IFS= read -r r; do
        register_repo "${host}" "${r}" || { rm -f "${prev}" "${prev_gitconfig}"; die "could not register the credential helper in git"; }
    done < <(sub_repos)
    local rc=0
    if (( check )); then check_access "${host}" "${repo}" "${branch}" || rc=$?; fi
    if (( rc == 1 )); then
        # Refused: back to what was there, the helper's registration included.
        if [[ -n "${prev}" ]]; then mv -f "${prev}" "${SUB_FILE}"; else rm -f "${SUB_FILE}"; fi
        if [[ -n "${prev_gitconfig}" ]]; then cat "${prev_gitconfig}" > "${gcf}"; rm -f "${prev_gitconfig}"
        else rm -f "${gcf}"; fi
        error "${CHECK_WHY} — check the token with whoever issued it"
        if [[ -s "${SUB_FILE}" ]]; then error "  nothing was changed: the subscription stored before is kept"
        else error "  nothing was stored"; fi
        return 1
    fi
    rm -f "${prev}" "${prev_gitconfig}"
    info "Subscription stored for ${user}@${host} (token in ${SUB_FILE}, readable by this account only)"
    if (( check )); then
        case "${rc}" in
            0) info "  the forge accepts it: $(sub_url "${host}" "${repo}") is readable" ;;
            *) warn "  ${CHECK_WHY}; the token is stored, and the next update tries again" ;;
        esac
    fi
    if (( switch )); then
        "${SITE_MANAGER}" repository modify TAPPaaS --url "$(sub_url "${host}" "${repo}")" --branch "${branch}" \
            || die "could not point the TAPPaaS repository at $(sub_url "${host}" "${repo}")"
        info "  TAPPaaS now follows $(sub_url "${host}" "${repo}") (${branch})"
    else
        info "  to follow it: ${SITE_MANAGER} repository modify TAPPaaS --url $(sub_url "${host}" "${repo}") --branch ${branch}"
    fi
}

cmd_show() {
    local offline=0; [[ "${1:-}" == "--offline" ]] && offline=1
    local forge_rc=0 ak_rc=0
    show_forge "${offline}" || forge_rc=$?
    show_ak "${offline}" || ak_rc=$?
    (( forge_rc == 0 && ak_rc == 0 ))
}

show_forge() {
    local offline="$1"
    [[ -s "${SUB_FILE}" ]] || { info "No subscription: TAPPaaS follows the public line"; return 0; }
    local host user since token r missing=0
    host="$(sub_field host)"; user="$(sub_field user)"; since="$(sub_field since)"; token="$(sub_field token)"
    info "Subscription: ${user}@${host}, since ${since}, token …${token: -4}"
    info "  reads: $(sub_url "${host}" "$(sub_field repo)") ($(sub_field branch))"
    while IFS= read -r r; do
        [[ "${r}" == "$(sub_field repo)" ]] || info "  also reads: $(sub_url "${host}" "${r}")"
        repo_registered "${host}" "${r}" || { warn "  git credential helper: not registered for ${r} — run set again"; missing=1; }
    done < <(sub_repos)
    (( missing )) || info "  git credential helper: registered for these repositories only"
    show_repo_tokens
    (( offline )) && return 0
    local rc=0; check_access "${host}" || rc=$?
    case "${rc}" in
        0) info "  the forge accepts the token" ;;
        1) warn "  ${CHECK_WHY}"; return 1 ;;
        *) warn "  ${CHECK_WHY}" ;;
    esac
}

cmd_clear() {
    local switch=0; [[ "${1:-}" == "--switch" ]] && switch=1
    local host r; host="$(sub_field host)"
    if [[ -n "${host}" ]]; then
        while IFS= read -r r; do unregister_repo "${host}" "${r}"; done < <(sub_repos)
        unregister_host "${host}"
    fi
    rm -f "${SUB_FILE}"
    info "Subscription token removed${host:+ for ${host}}"
    if (( switch )); then
        "${SITE_MANAGER}" repository modify TAPPaaS --url "${PUBLIC_URL}" --branch stable \
            || die "could not point the TAPPaaS repository back at the public line"
        info "  TAPPaaS follows the public line again: ${PUBLIC_URL} (stable)"
    fi
}

# ── Artifact Keeper: the second token a closed solution needs ─────────────────
# A subscribed site reads a closed solution's release from the forge with its
# forge token, and fetches the binary from Artifact Keeper with a read-only
# token of its own, issued with the forge token on the same hand-over sheet.
# Stored like the forge token: in ~/secrets, readable by tappaas only, never in
# site.json, a URL or a repository's configuration.

ak_field() { jq -r --arg k "$1" '.[$k] // empty' "${AK_FILE}" 2>/dev/null; }

# Does Artifact Keeper accept the token? 0 yes; 1 refused; 3 unreachable.
ak_check() {
    local host="$1" token="$2" code rc
    if [[ -n "${SUBSCRIPTION_AK_CHECK_BIN:-}" ]]; then
        rc=0; "${SUBSCRIPTION_AK_CHECK_BIN}" "${host}" || rc=$?
        AK_WHY="Artifact Keeper refused the token"; (( rc == 3 )) && AK_WHY="Artifact Keeper did not answer"
        return "${rc}"
    fi
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -H @<(printf 'Authorization: Bearer %s\n' "${token}") "https://${host}/api/v1/auth/me" 2>/dev/null)"
    case "${code}" in
        2??) return 0 ;;
        401|403) AK_WHY="Artifact Keeper refused the token"; return 1 ;;
    esac
    AK_WHY="Artifact Keeper did not answer (HTTP ${code:-none})"
    return 3
}

cmd_set_ak() {
    local host="" user="" check=1 token
    while (( $# )); do
        case "$1" in
            --host) host="${2:-}"; shift ;;
            --user) user="${2:-}"; shift ;;
            --no-check) check=0 ;;
            *) die "set-artifact-keeper: unknown option $1" 2 ;;
        esac
        shift
    done
    [[ -n "${host}" ]] || host="$(ak_field host)"
    [[ -n "${host}" ]] || host="${DEFAULT_AK_HOST}"
    [[ "${host}" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "set-artifact-keeper: --host takes a host name"
    [[ -n "${user}" ]] || user="$(ak_field user)"
    [[ -n "${user}" ]] || die "set-artifact-keeper: --user <the account on the hand-over sheet> is needed the first time" 2
    if [[ -t 0 ]]; then
        read -r -s -p "Artifact Keeper token for ${user}@${host}: " token; echo
    else
        IFS= read -r token || true
    fi
    token="$(tr -d '[:space:]' <<<"${token}")"
    [[ -n "${token}" ]] || die "set-artifact-keeper: no token given"
    local rc=0
    if (( check )); then ak_check "${host}" "${token}" || rc=$?; fi
    if (( rc == 1 )); then
        error "${AK_WHY} — check the token with whoever issued it"
        if [[ -s "${AK_FILE}" ]]; then error "  nothing was changed: the token stored before is kept"; else error "  nothing was stored"; fi
        return 1
    fi
    mkdir -p "${SECRETS_DIR}" && chmod 700 "${SECRETS_DIR}" 2>/dev/null
    local tmp; tmp="$(mktemp "${SECRETS_DIR}/.artifact-keeper.XXXXXX")" || die "cannot write in ${SECRETS_DIR}"
    chmod 600 "${tmp}"
    jq -n --arg h "${host}" --arg u "${user}" --arg t "${token}" --arg d "$(date -u +%Y-%m-%d)" \
        '{host: $h, user: $u, token: $t, since: $d}' > "${tmp}" && mv -f "${tmp}" "${AK_FILE}" \
        || { rm -f "${tmp}"; die "could not store the token"; }
    info "Artifact Keeper token stored for ${user}@${host} (in ${AK_FILE}, readable by this account only)"
    if (( check )); then
        case "${rc}" in
            0) info "  Artifact Keeper accepts it" ;;
            *) warn "  ${AK_WHY}; the token is stored anyway" ;;
        esac
    fi
}

cmd_clear_ak() {
    local host; host="$(ak_field host)"
    rm -f "${AK_FILE}"
    info "Artifact Keeper token removed${host:+ for ${host}}"
}

show_ak() {
    local offline="$1"
    [[ -s "${AK_FILE}" ]] || { info "No Artifact Keeper token (needed only for a closed solution)"; return 0; }
    local host token
    host="$(ak_field host)"; token="$(ak_field token)"
    info "Artifact Keeper: $(ak_field user)@${host}, since $(ak_field since), token …${token: -4}"
    (( offline )) && return 0
    local rc=0; ak_check "${host}" "${token}" || rc=$?
    case "${rc}" in
        0) info "  Artifact Keeper accepts the token" ;;
        1) warn "  ${AK_WHY}"; return 1 ;;
        *) warn "  ${AK_WHY}" ;;
    esac
}


# ── More repositories: the subscription token's, or each with its own account ──
cmd_repo() {
    local op="${1:-}" repo="${2:-}" host tmp
    [[ "${op}" == add || "${op}" == remove ]] || die "repo: add|remove <org/name>" 2
    [[ "${repo}" =~ ${REPO_RE} ]] || die "repo ${op}: takes <org>/<name>" 2
    [[ -s "${SUB_FILE}" ]] || die "repo ${op}: no subscription — run set first"
    host="$(sub_field host)"
    [[ "${op}" == add ]] && licence_owns "${host}" "${repo}" && licence_refuse "repo add" "${repo}"
    if [[ "${op}" == remove && "${repo}" == "$(sub_field repo)" ]]; then
        die "repo remove: ${repo} is the line this subscription follows — clear the subscription instead"
    fi
    tmp="$(mktemp "${SECRETS_DIR}/.subscription.XXXXXX")" || die "cannot write in ${SECRETS_DIR}"
    chmod 600 "${tmp}"
    if [[ "${op}" == add ]]; then
        jq --arg r "${repo}" '.repos = (((.repos // []) + [$r]) | unique) | if $r == .repo then .repos -= [$r] else . end
                              | if (.repos | length) == 0 then del(.repos) else . end' "${SUB_FILE}" > "${tmp}"
    else
        jq --arg r "${repo}" '.repos = ((.repos // []) - [$r]) | if (.repos | length) == 0 then del(.repos) else . end' "${SUB_FILE}" > "${tmp}"
    fi && mv -f "${tmp}" "${SUB_FILE}" || { rm -f "${tmp}"; die "could not update ${SUB_FILE}"; }
    if [[ "${op}" == add ]]; then
        register_repo "${host}" "${repo}" || die "could not register the credential helper in git"
        info "The subscription token now also reads $(sub_url "${host}" "${repo}")"
    else
        unregister_repo "${host}" "${repo}"
        info "The subscription token no longer reads $(sub_url "${host}" "${repo}")"
    fi
}

rt_field() { jq -r --arg k "$1" --arg f "$2" '.[$k][$f] // empty' "${REPO_TOKENS}" 2>/dev/null; }

cmd_repo_token() {
    local op="${1:-}"; shift || true
    local repo="" host="" user="" check=1 token key
    [[ "${op}" == set || "${op}" == clear ]] || die "repo-token: set|clear <org/name>" 2
    repo="${1:-}"; shift || true
    [[ "${repo}" =~ ${REPO_RE} ]] || die "repo-token ${op}: takes <org>/<name>" 2
    while (( $# )); do
        case "$1" in
            --host) host="${2:-}"; shift ;;
            --user) user="${2:-}"; shift ;;
            --no-check) check=0 ;;
            *) die "repo-token ${op}: unknown option $1" 2 ;;
        esac
        shift
    done
    [[ -n "${host}" ]] || host="$(sub_field host)"
    [[ -n "${host}" ]] || host="${DEFAULT_HOST}"
    [[ "${host}" =~ ${HOST_RE} ]] || die "repo-token: --host takes a host name"
    key="${host}/${repo}"
    [[ "${op}" == set ]] && licence_owns "${host}" "${repo}" && licence_refuse "repo-token set" "${repo}"
    if [[ "${op}" == clear ]]; then
        if [[ -s "${REPO_TOKENS}" ]]; then
            local tmp; tmp="$(mktemp "${SECRETS_DIR}/.repo-tokens.XXXXXX")" || die "cannot write in ${SECRETS_DIR}"
            chmod 600 "${tmp}"
            jq --arg k "${key}" 'del(.[$k])' "${REPO_TOKENS}" > "${tmp}" && mv -f "${tmp}" "${REPO_TOKENS}" || { rm -f "${tmp}"; die "could not update ${REPO_TOKENS}"; }
        fi
        # The subscription token may still read it; otherwise nothing answers.
        if [[ "$(sub_field host)" == "${host}" ]] && sub_repos | grep -cxF "${repo}" >/dev/null; then
            register_repo "${host}" "${repo}"
        else
            unregister_repo "${host}" "${repo}"
        fi
        info "Token for ${key} removed"
        return 0
    fi
    [[ -n "${user}" ]] || user="$(rt_field "${key}" user)"
    [[ -n "${user}" ]] || die "repo-token set: --user <the account the token was issued to> is needed the first time" 2
    if [[ -t 0 ]]; then
        read -r -s -p "Token for ${user}@${key}: " token; echo
    else
        IFS= read -r token || true
    fi
    token="$(tr -d '[:space:]' <<<"${token}")"
    [[ -n "${token}" ]] || die "repo-token set: no token given"
    local rc=0
    if (( check )); then rt_check "${host}" "${repo}" "${user}" "${token}" || rc=$?; fi
    if (( rc == 1 )); then
        error "${CHECK_WHY} — check the token with whoever issued it"
        if [[ -n "$(rt_field "${key}" token)" ]]; then error "  nothing was changed: the token stored before is kept"; else error "  nothing was stored"; fi
        return 1
    fi
    mkdir -p "${SECRETS_DIR}" && chmod 700 "${SECRETS_DIR}" 2>/dev/null
    local tmp; tmp="$(mktemp "${SECRETS_DIR}/.repo-tokens.XXXXXX")" || die "cannot write in ${SECRETS_DIR}"
    chmod 600 "${tmp}"
    { if [[ -s "${REPO_TOKENS}" ]]; then cat "${REPO_TOKENS}"; else echo '{}'; fi; } \
        | jq --arg k "${key}" --arg u "${user}" --arg t "${token}" --arg d "$(date -u +%Y-%m-%d)" \
            '.[$k] = {user: $u, token: $t, since: $d}' > "${tmp}" && mv -f "${tmp}" "${REPO_TOKENS}" \
        || { rm -f "${tmp}"; die "could not store the token"; }
    register_repo "${host}" "${repo}" || die "could not register the credential helper in git"
    info "Token stored for ${user}@${key} (in ${REPO_TOKENS}, readable by this account only)"
    if (( check )); then
        case "${rc}" in
            0) info "  the forge accepts it: https://${key} is readable" ;;
            *) warn "  ${CHECK_WHY}; the token is stored anyway" ;;
        esac
    fi
}

# Does the forge let this account read this repository? 0 yes; 1 refused; 3 unreachable.
rt_check() {
    local host="$1" repo="$2" user="$3" token="$4" out rc
    if [[ -n "${SUBSCRIPTION_CHECK_BIN:-}" ]]; then
        rc=0; "${SUBSCRIPTION_CHECK_BIN}" "${host}" "${repo}" || rc=$?
        CHECK_WHY="the forge refused the token"; (( rc == 3 )) && CHECK_WHY="the forge did not answer"
        return "${rc}"
    fi
    # The token goes to git on its own stdin-fed helper, never on a command line.
    out="$(RT_USER="${user}" RT_TOKEN="${token}" GIT_TERMINAL_PROMPT=0 timeout 30 \
        git -c credential.helper= -c 'credential.helper=!f() { echo "username=${RT_USER}"; echo "password=${RT_TOKEN}"; }; f' \
        ls-remote --heads "https://${host}/${repo}.git" 2>&1)"; rc=$?
    CHECK_WHY=""
    (( rc == 0 )) && return 0
    case "${out}" in
        *401*|*403*|*"Authentication failed"*|*"could not read Username"*|*"not found"*|*404*)
            CHECK_WHY="the forge refused the token"; return 1 ;;
    esac
    CHECK_WHY="the forge did not answer ($(tail -1 <<<"${out}"))"
    return 3
}

show_repo_tokens() {
    [[ -s "${REPO_TOKENS}" ]] || return 0
    local key host repo
    while IFS= read -r key; do
        host="${key%%/*}"; repo="${key#*/}"
        info "  ${key}: read as $(rt_field "${key}" user), since $(rt_field "${key}" since), token …$(rt_field "${key}" token | tail -c 5)"
        repo_registered "${host}" "${repo}" || warn "    git credential helper: not registered — run repo-token set again"
    done < <(jq -r 'keys[]' "${REPO_TOKENS}" 2>/dev/null)
}

# git's credential protocol: key=value lines on stdin, a blank line ends them.
# git calls this helper only for the URLs it is registered for; it answers only
# for a repository whose token it holds — its own, or the subscription's.
cmd_credential() {
    local op="${1:-}" line protocol="" host="" path=""
    while IFS= read -r line && [[ -n "${line}" ]]; do
        case "${line}" in
            protocol=*) protocol="${line#protocol=}" ;;
            host=*)     host="${line#host=}" ;;
            path=*)     path="${line#path=}" ;;
        esac
    done
    [[ "${op}" == get && "${protocol}" == https ]] || return 0
    path="${path#/}"; path="${path%/}"; path="${path%.git}"
    local key="${host}/${path}"
    if [[ -n "${path}" && -n "$(rt_field "${key}" token)" ]]; then
        printf 'username=%s\npassword=%s\n' "$(rt_field "${key}" user)" "$(rt_field "${key}" token)"
        return 0
    fi
    # Registered for the whole host by an older release, before migration 0030
    # rewrites it: answer as that release did, so nothing that fetched stops.
    if [[ -s "${SUB_FILE}" && "${host}" == "$(sub_field host)" ]] \
        && git config --global --fixed-value --get-all "credential.https://${host}.helper" "$(helper_cmd)" >/dev/null 2>&1; then
        printf 'username=%s\npassword=%s\n' "$(sub_field user)" "$(sub_field token)"
        return 0
    fi
    [[ -n "${path}" ]] || return 0
    [[ -s "${SUB_FILE}" && "${host}" == "$(sub_field host)" ]] && sub_repos | grep -cxF "${path}" >/dev/null || return 0
    printf 'username=%s\npassword=%s\n' "$(sub_field user)" "$(sub_field token)"
}

case "${1:-}" in
    set)        shift; cmd_set "$@" ;;
    set-artifact-keeper)   shift; cmd_set_ak "$@" ;;
    clear-artifact-keeper) shift; cmd_clear_ak "$@" ;;
    show)       shift; cmd_show "$@" ;;
    clear)      shift; cmd_clear "$@" ;;
    repo)       shift; cmd_repo "$@" ;;
    repo-token) shift; cmd_repo_token "$@" ;;
    credential) shift; cmd_credential "$@" ;;
    -h|--help|help|"") usage ;;
    *) usage; die "unknown command '$1'" 2 ;;
esac
