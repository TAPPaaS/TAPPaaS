#!/usr/bin/env bash
#
# subscription.sh — this site's subscription to the TAPPaaS subscriber line.
#
# A subscribed site reads its TAPPaaS code from the subscriber repository on the
# TAPPaaS forge, with a read-only token issued for this site alone. The token is
# entered once, kept with the site's secrets (never in site.json, a URL or the
# repository config), and handed to git by a credential helper scoped to the
# forge's host. What arrives is verified exactly as from anywhere else: the
# forge is transport, the release signatures are the trust.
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
DEFAULT_HOST="forgejo.tappaas.org"
DEFAULT_AK_HOST="artifact-keeper.tappaas.org"
SUB_REPO_PATH="TAPPaaSBiz/TAPPaaS"
PUBLIC_URL="https://codeberg.org/TAPPaaS/TAPPaaS"
SITE_MANAGER="${SITE_MANAGER_BIN:-site-manager}"

YW=$'\033[1;33m'; RD=$'\033[01;31m'; GN=$'\033[1;92m'; CL=$'\033[m'
info()  { echo -e "${GN}[Info]${CL} $*"; }
warn()  { echo -e "${YW}[Warning]${CL} $*"; }
error() { echo -e "${RD}[Error]${CL} $*" >&2; }
die()   { error "$*"; exit "${2:-1}"; }
debug() { [[ "${TAPPAAS_DEBUG:-0}" == 1 ]] || return 0; echo "[Debug] $*" >&2; }

usage() { sed -n '12,27p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

sub_field() { jq -r --arg k "$1" '.[$k] // empty' "${SUB_FILE}" 2>/dev/null; }
helper_cmd() { printf '%s/subscription.sh credential' "${BIN_DIR}"; }
sub_url() { printf 'https://%s/%s' "$1" "${2:-$(sub_field repo)}"; }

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
    [[ "${host}" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "set: --host takes a host name"
    [[ -n "${user}" ]] || user="$(sub_field user)"
    [[ -n "${repo}" ]] || repo="$(sub_field repo)"
    [[ -n "${repo}" ]] || repo="${SUB_REPO_PATH}"
    [[ "${repo}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || die "set: --repo takes <org>/<name>"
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
    local prev="" prev_helper
    prev_helper="$(git config --global --get "credential.https://${host}.helper" 2>/dev/null || true)"
    if [[ -s "${SUB_FILE}" ]]; then
        prev="$(mktemp "${SECRETS_DIR}/.subscription.prev.XXXXXX")" || die "cannot write in ${SECRETS_DIR}"
        chmod 600 "${prev}"; cat "${SUB_FILE}" > "${prev}"
    fi
    local tmp; tmp="$(mktemp "${SECRETS_DIR}/.subscription.XXXXXX")" || die "cannot write in ${SECRETS_DIR}"
    chmod 600 "${tmp}"
    jq -n --arg h "${host}" --arg u "${user}" --arg t "${token}" --arg d "$(date -u +%Y-%m-%d)" \
        --arg r "${repo}" --arg b "${branch}" \
        '{host: $h, user: $u, token: $t, since: $d, repo: $r, branch: $b}' > "${tmp}" && mv -f "${tmp}" "${SUB_FILE}" \
        || { rm -f "${tmp}" "${prev}"; die "could not store the token"; }
    # The helper answers only for this host; every other remote is untouched.
    git config --global --replace-all "credential.https://${host}.helper" "$(helper_cmd)" \
        || { rm -f "${prev}"; die "could not register the credential helper in git"; }
    local rc=0
    if (( check )); then check_access "${host}" "${repo}" "${branch}" || rc=$?; fi
    if (( rc == 1 )); then
        # Refused: back to what was there, the helper's registration included.
        if [[ -n "${prev}" ]]; then mv -f "${prev}" "${SUB_FILE}"; else rm -f "${SUB_FILE}"; fi
        if [[ -n "${prev_helper}" ]]; then git config --global --replace-all "credential.https://${host}.helper" "${prev_helper}"
        else git config --global --unset-all "credential.https://${host}.helper" 2>/dev/null; fi
        error "${CHECK_WHY} — check the token with whoever issued it"
        if [[ -s "${SUB_FILE}" ]]; then error "  nothing was changed: the subscription stored before is kept"
        else error "  nothing was stored"; fi
        return 1
    fi
    rm -f "${prev}"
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
    local host user since token helper
    host="$(sub_field host)"; user="$(sub_field user)"; since="$(sub_field since)"; token="$(sub_field token)"
    helper="$(git config --global --get "credential.https://${host}.helper" 2>/dev/null || true)"
    info "Subscription: ${user}@${host}, since ${since}, token …${token: -4}"
    info "  reads: $(sub_url "${host}" "$(sub_field repo)") ($(sub_field branch))"
    [[ "${helper}" == "$(helper_cmd)" ]] && info "  git credential helper: registered" \
        || warn "  git credential helper: not registered — run set again"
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
    local host; host="$(sub_field host)"
    [[ -n "${host}" ]] && git config --global --unset-all "credential.https://${host}.helper" 2>/dev/null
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

# git's credential protocol: key=value lines on stdin, a blank line ends them.
cmd_credential() {
    local op="${1:-}" line protocol="" host=""
    while IFS= read -r line && [[ -n "${line}" ]]; do
        case "${line}" in
            protocol=*) protocol="${line#protocol=}" ;;
            host=*)     host="${line#host=}" ;;
        esac
    done
    [[ "${op}" == get ]] || return 0
    [[ -s "${SUB_FILE}" && "${protocol}" == https && "${host}" == "$(sub_field host)" ]] || return 0
    printf 'username=%s\npassword=%s\n' "$(sub_field user)" "$(sub_field token)"
}

case "${1:-}" in
    set)        shift; cmd_set "$@" ;;
    set-artifact-keeper)   shift; cmd_set_ak "$@" ;;
    clear-artifact-keeper) shift; cmd_clear_ak "$@" ;;
    show)       shift; cmd_show "$@" ;;
    clear)      shift; cmd_clear "$@" ;;
    credential) shift; cmd_credential "$@" ;;
    -h|--help|help|"") usage ;;
    *) usage; die "unknown command '$1'" 2 ;;
esac
