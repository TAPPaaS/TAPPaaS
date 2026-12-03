#!/usr/bin/env bash
#
# TAPPaaS Repository Manager
#
# Manages module repositories for the TAPPaaS platform. Supports adding,
# removing, modifying, and listing external module repositories that
# contain TAPPaaS modules alongside the main TAPPaaS repository.
#
# Storage: the repository list is the canonical `.repositories` array in
# site.json (ADR-007). Reads fall back to the legacy
# configuration.json .tappaas.repositories while both files coexist; writes
# always target site.json .repositories.
#
# Usage: repository.sh <command> [options]
#
# Commands:
#   add <url> [--branch <branch>] [--signer <fp>]... [--unsigned]
#                                      Add a new module repository
#   introduce <name> [--signer <fp>]...
#                                      Check a checkout against its signers' fingerprints (ADR-033 D5)
#   remove <name> [--force]            Remove a module repository
#   modify <name> [--url <url>] [--branch <branch>] [--force]  Modify a repository
#   sync <name> [--dry-run]            Bring one repository to its branch tip (#814)
#   list                               List all tracked repositories
#   validate-catalog [<name>] [--strict]  Check a repository's module catalog (#463)
#
# Examples:
#   repository.sh add github.com/someone/tappaas-community
#   repository.sh add github.com/someone/tappaas-community --branch develop
#   repository.sh remove tappaas-community
#   repository.sh modify tappaas-community --branch stable
#   repository.sh list
#

set -euo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_NAME
# CONFIG_DIR is overridable from the environment so tests can point at an
# isolated fixture dir (default: the live config dir).
CONFIG_DIR="${CONFIG_DIR:-/home/tappaas/config}"
readonly CONFIG_DIR
# Canonical repository store: site.json .repositories (ADR-007). The legacy
# configuration.json .tappaas.repositories is only consulted as a read fallback.
readonly SITE_FILE="${CONFIG_DIR}/site.json"
readonly CONFIG_FILE="${CONFIG_DIR}/configuration.json"
# Where checkouts live; TAPPAAS_CLONE_DIR only for a test harness that cannot use /home/tappaas.
readonly CLONE_DIR="${TAPPAAS_CLONE_DIR:-/home/tappaas}"

# ── Logging ──────────────────────────────────────────────────────────

# Color definitions
readonly YW=$'\033[1;33m'
readonly RD=$'\033[01;31m'
readonly GN=$'\033[1;92m'
readonly DGN=$'\033[1;92m'
readonly BL=$'\033[36m'
readonly CL=$'\033[m'
readonly BOLD=$'\033[1m'

info()  { echo -e "${DGN}$*${CL}"; }
warn()  { echo -e "${YW}[WARN]${CL} $*"; }
error() { echo -e "${RD}[ERROR]${CL} $*" >&2; }
die()   { error "$@"; exit 1; }
debug() { [[ "${TAPPAAS_DEBUG:-0}" == 1 ]] || return 0; echo "[Debug] $*" >&2; }

# Shared repo-checkout reconciler (re-point origin + checkout branch) — also used
# by the routine update path (refresh-control-plane.sh) so `modify` and `update-tappaas`
# apply a url/branch change identically. Sourced after logging so it reuses ours.
_REPO_SYNC_LIB="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)/../../lib/repo-sync.sh"
# shellcheck source=/dev/null
[ -r "${_REPO_SYNC_LIB}" ] && . "${_REPO_SYNC_LIB}"
# ADR-033 D9: whether a repository that signs nothing may move (site.json requireSigned).
REPO_SYNC_REQUIRE_SIGNED="$(jq -r '.requireSigned // false' "${CONFIG_DIR:-/home/tappaas/config}/site.json" 2>/dev/null || echo false)"
# Which of a repository's branches realize which channel (its channels.json).
# shellcheck source=/dev/null
[ -r "${_REPO_SYNC_LIB%/*}/channels-lib.sh" ] && . "${_REPO_SYNC_LIB%/*}/channels-lib.sh"
# The pull hold (#653) — `sync` honours it as the sweep does.
# shellcheck source=/dev/null
[ -r "${_REPO_SYNC_LIB%/*}/repo-hold.sh" ] && . "${_REPO_SYNC_LIB%/*}/repo-hold.sh"

# repo_catalog_file() comes from lib/module-catalog-lib.sh so that this script
# and resolve-module.sh cannot disagree about where a repository's catalog is —
# that disagreement WAS #459. The lib defines only these functions (no logging,
# no colors), so sourcing it here cannot replace this script's own.
for _mcl in /home/tappaas/bin/module-catalog-lib.sh \
            "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../lib/module-catalog-lib.sh"; do
    # shellcheck source=/dev/null
    if [[ -r "${_mcl}" ]]; then . "${_mcl}"; break; fi
done
unset _mcl
declare -F repo_catalog_file >/dev/null 2>&1 \
    || die "module-catalog-lib.sh not found (expected /home/tappaas/bin/module-catalog-lib.sh)"

# ── Usage ────────────────────────────────────────────────────────────

usage() {
    cat << EOF
Usage: ${SCRIPT_NAME} <command> [options]

Manage TAPPaaS module repositories.

Commands:
    add <url> [--branch <branch>] [--managed full|tracked] [--catalog <path>]
        Add a new module repository. The repository is cloned into
        ${CLONE_DIR}/<name>/ where <name> is derived from the URL.
        Default branch: stable.
        --managed full     (default) repo carries TAPPaaS modules; its module
                           catalog is validated. --catalog overrides the catalog
                           path (default: src/module-catalog.json, then
                           module-catalog.json at the root, legacy
                           src/modules.json accepted).
        --managed tracked  register the repo without catalog requirements.
        --signer SHA256:<fp>
                           The fingerprint of a key the repository's
                           owners sign releases with, from them, not from the
                           repository. Give it once per key. Required on a
                           staging or production branch: the branch's current
                           release must be signed by one of them. Recorded as
                           the entry's trust.
        --unsigned         add a staging/production branch without them: a
                           repository that signs nothing, or one taken on trust
                           from the revision cloned now.

    probe <url> [--branch <branch>]
        What add would find, as JSON, without cloning: the branches, the one
        add checks out, its channel, whether it signs, its catalog.

    introduce <name> [--signer SHA256:<fp>]...
        Check <name>'s checkout against its signers' fingerprints and record
        it as the last verified release — the ones in site.json,
        or the ones given here, written to site.json once they hold. After a
        clone (site-manager repository reconcile does this), or to confirm the
        keys an existing repository trusts are its owners'.

    remove <name> [--force]
        Remove a module repository. Blocked if installed modules
        depend on the repository (use --force to override).

    modify <name> [--url <new-url>] [--branch <new-branch>] [--force]
        Modify a repository's URL and/or branch. If only changing
        branch, fetches and checks out the new branch in place; a
        staging or production branch only at a verified release
        only, as a sweep would. For the TAPPaaS repository it warns when the new branch
        disagrees with the site's channel (unstable=main,
        staging=staging, production=stable), and REFUSES a branch whose
        newest migration is older than the newest this site has applied
        — migrations do not run backwards. --force lifts it.
        If changing URL, re-clones and updates module locations.
        A URL change converges the checkout with a hard reset; it is
        refused when the branch carries commits that exist only there
        (use --force to snapshot them to a repo-sync/pre-reset-*
        branch and reset anyway).

    sync <name> [--dry-run]
        Bring one repository to the tip of its declared branch without the
        sweep. Honours a pull hold, auto-stashes local changes and
        never discards commits that exist only in the checkout. REFUSES,
        and proposes site-manager update, when the new tip carries a
        config migration this site has not applied or changes the
        mothership's NixOS configuration. Names every installed module
        whose source moved (it deploys none of them). A change to the
        running control plane is followed by refresh-control-plane.sh
        without a pull. --dry-run reports and moves nothing.

    list
        List all tracked repositories with name, URL, branch,
        and available module count.

    validate-catalog [<name>|<path>] [--strict]
        Does the repository's module catalog say true things: the
        shape, the fields, a moduleJson that exists, `stack` and `vmid`
        agreeing with the module's own file, one name and one VMID per
        module, and every module in the tree listed. With no argument,
        every `managed: full` repository. Reports and exits 0; --strict
        exits non-zero on any finding (for CI and before a pull request).

    stash [list [<name>]|show <name> <sha>|restore <name> <sha>|discard <name> <sha> --force]
        The local changes a sync had to set aside. `list` names every
        auto-stash entry held in a managed checkout with its age and files;
        `show` prints its diff; `restore` puts it back when it still applies;
        `discard` drops it, only with --force. Entries stashed by hand are
        neither listed nor dropped.

Options:
    -h, --help    Show this help message

Examples:
    ${SCRIPT_NAME} add github.com/someone/tappaas-community
    ${SCRIPT_NAME} add github.com/someone/tappaas-community --branch develop
    ${SCRIPT_NAME} remove tappaas-community
    ${SCRIPT_NAME} modify tappaas-community --branch stable
    ${SCRIPT_NAME} modify tappaas-community --url github.com/other/repo --branch main
    ${SCRIPT_NAME} modify tappaas-community --url codeberg.org/other/repo --force
    ${SCRIPT_NAME} list
EOF
}

# ── Helpers ──────────────────────────────────────────────────────────

# Derive repository name from URL (last path segment, strip .git suffix)
# Arguments: <url>
# Outputs: repository name
derive_repo_name() {
    local url="$1"
    local name
    name="${url##*/}"
    name="${name%.git}"
    echo "${name}"
}

# Normalize a user-supplied repo URL to the BARE form this module stores and the
# `https://${url}` call sites expect (site.json stores e.g.
# "codeberg.org/TAPPaaS/TAPPaaS"). Operators may paste a full URL — strip an
# http(s):// scheme (and a trailing slash) so we never build
# "https://https://…". A bare URL passes through unchanged.
# Arguments: <url>
# Outputs: bare url
normalize_repo_url() {
    local u="${1:-}"
    u="${u#https://}"
    u="${u#http://}"
    u="${u%/}"
    printf '%s' "${u}"
}

# Check that site.json exists and is valid (the canonical repository store).
validate_config() {
    if [[ ! -f "${SITE_FILE}" ]]; then
        die "Site configuration file not found: ${SITE_FILE}"
    fi
    if ! jq empty "${SITE_FILE}" 2>/dev/null; then
        die "Invalid JSON in site configuration file: ${SITE_FILE}"
    fi
}

# Echo the repositories JSON array. Reads site.json .repositories if present and
# a non-empty array; otherwise falls back to configuration.json
# .tappaas.repositories; otherwise []. Read-only dual-state helper for list/get.
get_repositories() {
    local arr=""
    if [[ -f "${SITE_FILE}" ]]; then
        arr=$(jq -c '.repositories | select(type == "array" and length > 0)' "${SITE_FILE}" 2>/dev/null) || arr=""
    fi
    if [[ -z "${arr}" && -f "${CONFIG_FILE}" ]]; then
        arr=$(jq -c '.tappaas.repositories | select(type == "array" and length > 0)' "${CONFIG_FILE}" 2>/dev/null) || arr=""
    fi
    [[ -n "${arr}" ]] || arr="[]"
    printf '%s\n' "${arr}"
}

# Get a repository entry by name (reads site.json, falls back to config).
# Arguments: <name>
# Outputs: JSON object or "null"
get_repo_by_name() {
    local name="$1"
    get_repositories | jq -r --arg n "${name}" \
        'map(select(.name == $n)) | .[0] // "null"' 2>/dev/null
}

# Get all installed modules whose location is under a given path
# Arguments: <repo-path>
# Outputs: module names (one per line)
get_modules_in_repo() {
    local repo_path="$1"
    for config_file in "${CONFIG_DIR}"/*.json; do
        [[ -f "${config_file}" ]] || continue
        local module_name
        module_name=$(basename "${config_file}" .json)

        # Skip non-module files
        case "${module_name}" in
            configuration|site|zones|module-fields) continue ;;
        esac
        # Skip .orig backup files
        [[ "${config_file}" == *.orig ]] && continue

        local location
        location=$(jq -r '.moduleSource // .location // empty' "${config_file}" 2>/dev/null)
        if [[ -n "${location}" && "${location}" == "${repo_path}"* ]]; then
            echo "${module_name}"
        fi
    done
}

# Validate a remote git URL is reachable
# Arguments: <url> (without https:// prefix)
# Returns: 0 if reachable, 1 otherwise
validate_git_url() {
    local url="$1"
    if git ls-remote --exit-code "https://${url}" HEAD >/dev/null 2>&1; then
        return 0
    else
        return 1
    fi
}

# Count modules in a repository's module catalog
# Arguments: <repo-path> [declared-catalog]
# Outputs: module count
count_repo_modules() {
    local repo_path="$1"
    local declared="${2:-}"
    local modules_json; modules_json="$(repo_catalog_file "${repo_path}" "${declared}")"
    if [[ -f "${modules_json}" ]]; then
        jq '[(.modules // []),
             (.foundationModules // []),
             (.applicationModules // []),
             (.proxmoxTemplates // []),
             (.testModules // [])
        ] | add | length' "${modules_json}" 2>/dev/null || echo "0"
    else
        echo "0"
    fi
}

# List module names from a repository's module catalog
# Arguments: <repo-path> [declared-catalog]
# Outputs: module names (one per line)
list_repo_modules() {
    local repo_path="$1"
    local declared="${2:-}"
    local modules_json; modules_json="$(repo_catalog_file "${repo_path}" "${declared}")"
    if [[ -f "${modules_json}" ]]; then
        jq -r '[(.modules // []),
             (.foundationModules // []),
             (.applicationModules // []),
             (.proxmoxTemplates // []),
             (.testModules // [])
        ] | add | .[].moduleName' "${modules_json}" 2>/dev/null
    fi
}

# Get all VMIDs from a repository's module catalog. Both catalog shapes (#463):
# the `modules` list, and the four lists other repositories still carry.
# Arguments: <repo-path> [declared-catalog]
# Outputs: VMIDs (one per line)
get_repo_vmids() {
    local repo_path="$1"
    local declared="${2:-}"
    local modules_json; modules_json="$(repo_catalog_file "${repo_path}" "${declared}")"
    if [[ -f "${modules_json}" ]]; then
        jq -r '[(.modules // []),
             (.foundationModules // []),
             (.applicationModules // []),
             (.proxmoxTemplates // []),
             (.testModules // [])
        ] | add | .[].vmid' "${modules_json}" 2>/dev/null
    fi
}

# Update site.json atomically using jq (canonical repository store).
# Arguments: <jq-filter> [jq-args...]
update_config() {
    local filter="$1"
    shift
    local tmp_file
    tmp_file=$(mktemp)
    if jq "$@" "${filter}" "${SITE_FILE}" > "${tmp_file}" 2>/dev/null; then
        mv "${tmp_file}" "${SITE_FILE}"
    else
        rm -f "${tmp_file}"
        die "Failed to update site.json"
    fi
}

# ── Commands ─────────────────────────────────────────────────────────

# Add a new repository
cmd_add() {
    local url=""
    local branch="stable"
    local branch_explicit=0       # was --branch passed, or is 'stable' the default?
    local managed="full"          # ADR-004: full | tracked
    local catalog=""              # ADR-004: catalog path; defaults per managed type
    local signers="" unsigned=0   # ADR-033 D5

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --branch)
                if [[ -z "${2:-}" ]]; then
                    die "Option --branch requires a value"
                fi
                branch="$2"
                branch_explicit=1
                shift 2
                ;;
            --managed)
                if [[ -z "${2:-}" ]]; then
                    die "Option --managed requires a value (full|tracked)"
                fi
                case "$2" in
                    full|tracked) managed="$2" ;;
                    *) die "Invalid --managed value '$2' (expected: full | tracked)" ;;
                esac
                shift 2
                ;;
            --catalog)
                if [[ -z "${2:-}" ]]; then
                    die "Option --catalog requires a value"
                fi
                catalog="$2"
                shift 2
                ;;
            --signer)
                [[ -n "${2:-}" ]] || die "Option --signer requires a key fingerprint (SHA256:...)"
                signers="${signers:+${signers} }$2"; shift 2 ;;
            --unsigned)
                unsigned=1; shift ;;
            --*)
                die "Unknown option: $1"
                ;;
            *)
                if [[ -n "${url}" ]]; then
                    die "Unexpected argument: $1 (URL already set to '${url}')"
                fi
                url="$(normalize_repo_url "$1")"
                shift
                ;;
        esac
    done

    if [[ -z "${url}" ]]; then
        die "Repository URL is required. Usage: ${SCRIPT_NAME} add <url> [--branch <branch>] [--managed full|tracked] [--catalog <path>] [--signer <fp>]... [--unsigned]"
    fi

    # ADR-004 defaults: a 'full' repo carries a catalog (default src/module-catalog.json);
    # a 'tracked' repo has no catalog requirement.
    if [[ "${managed}" == "full" && -z "${catalog}" ]]; then
        catalog="src/module-catalog.json"
    fi
    if [[ "${managed}" == "tracked" && -n "${catalog}" ]]; then
        die "--catalog is not valid with --managed tracked (tracked repos have no catalog)"
    fi
    if [[ -n "${signers}" ]]; then
        [[ "${unsigned}" -eq 0 ]] || die "--unsigned contradicts --signer"
        local _fp
        for _fp in ${signers}; do
            verify_fingerprint_ok "${_fp}" || die "--signer '${_fp}' is not a key fingerprint (SHA256:<43 characters>, as ssh-keygen -l prints it)"
        done
    fi

    local name
    name=$(derive_repo_name "${url}")
    local repo_path="${CLONE_DIR}/${name}"

    info "${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${BOLD}║  TAPPaaS Repository Add: ${BL}${name}${CL}"
    info "${BOLD}╚══════════════════════════════════════════════╝${CL}"

    # ── Step 1: Validate prerequisites ───────────────────────────────
    info "\n${BOLD}Step 1: Validate prerequisites${CL}"
    validate_config

    # Check name doesn't conflict with existing repos
    local existing
    existing=$(get_repo_by_name "${name}")
    if [[ "${existing}" != "null" ]]; then
        die "Repository '${name}' already exists in configuration. Use 'modify' to change it."
    fi

    # Check clone directory doesn't already exist
    if [[ -d "${repo_path}" ]]; then
        die "Directory already exists: ${repo_path}"
    fi

    info "  ${GN}✓${CL} Prerequisites validated"

    # ── Step 2: Validate remote URL ──────────────────────────────────
    info "\n${BOLD}Step 2: Validate remote repository${CL}"

    info "  Checking URL: https://${url} ..."
    if ! validate_git_url "${url}"; then
        die "Cannot reach repository: https://${url}"
    fi
    info "  ${GN}✓${CL} Repository is reachable"

    # ── Step 3: Clone repository ─────────────────────────────────────
    info "\n${BOLD}Step 3: Clone repository${CL}"

    info "  Cloning to ${repo_path} ..."
    if ! git clone "https://${url}" "${repo_path}" 2>&1 | sed 's/^/  /'; then
        # Clean up partial clone
        rm -rf "${repo_path}"
        die "Failed to clone repository"
    fi

    info "  Checking out branch '${branch}' ..."
    if ! (cd "${repo_path}" && git checkout "${branch}") >/dev/null 2>&1; then
        # The requested branch is not on the remote. The clone already checked
        # out the repo's own default branch (HEAD) — discover what that is.
        local default_branch
        default_branch="$(cd "${repo_path}" && git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
        if [[ "${branch_explicit}" -eq 1 ]]; then
            # An explicitly-requested branch that doesn't exist is a real error;
            # point the operator at the actual default rather than guessing.
            rm -rf "${repo_path}"
            die "Branch '${branch}' not found in ${url} (its default branch is '${default_branch:-unknown}'). Re-run with --branch '${default_branch:-<branch>}'."
        fi
        # The default 'stable' is absent — fall back to the repo's own default
        # branch so a plain 'add <url>' just works (the clone is already on it).
        [[ -n "${default_branch}" ]] || { rm -rf "${repo_path}"; die "Branch '${branch}' not found and the repository's default branch could not be determined for ${url}."; }
        warn "  Branch '${branch}' not found; using the repository's default branch '${default_branch}'."
        branch="${default_branch}"
    fi
    info "  ${GN}✓${CL} Repository cloned successfully (branch '${branch}')"

    # ── Step 3b: First trust (ADR-033 D5) ────────────────────────────
    info "\n${BOLD}Step 3b: Verify against the signers' fingerprints${CL}"
    if [[ -n "${signers}" ]]; then
        info "  Signers: ${BL}${signers}${CL}"
        info "  Compare them with what the repository's owners published, out of band."
    fi
    if ! repo_sync_introduce "${repo_path}" "${branch}" "${name}" "${signers}" "${unsigned}"; then
        rm -rf "${repo_path}"
        die "Repository not added: its release is not signed by a key you gave (see above) — check the --signer fingerprints with its owners, or add it with --unsigned"
    fi
    if [[ -n "${REPO_SYNC_INTRO_SIGNERS}" ]]; then
        info "  ${GN}✓${CL} Verified against its signers' fingerprints"
    elif [[ "${unsigned}" -eq 1 ]]; then
        warn "  Added without signer fingerprints (--unsigned)"
    else
        info "  ${GN}✓${CL} '${branch}' is not a staging/production branch — releases are not verified there"
    fi

    # ── Step 4: Validate repository structure ────────────────────────
    info "\n${BOLD}Step 4: Validate repository structure${CL}"

    if [[ "${managed}" == "tracked" ]]; then
        # ADR-004: a 'tracked' repo is registered without catalog requirements.
        info "  ${GN}✓${CL} managed=tracked — skipping module-catalog validation"
    else
        # 'full' repo: a valid module catalog is required. A custom --catalog path
        # overrides the default new/legacy lookup.
        local modules_json
        if [[ -n "${catalog}" && -f "${repo_path}/${catalog}" ]]; then
            modules_json="${repo_path}/${catalog}"
        else
            modules_json="$(repo_catalog_file "${repo_path}")"
        fi
        if [[ ! -f "${modules_json}" ]]; then
            rm -rf "${repo_path}"
            die "Repository does not contain ${catalog:-src/module-catalog.json (or legacy src/modules.json)} — not a valid TAPPaaS module repository (use --managed tracked for a non-module repo)"
        fi

        # #463: say what is wrong with the catalog now, while the operator is
        # here — never refuse the repository for it (every catalog predates the
        # check, and a stale catalog is not a reason to lock someone out).
        _vc="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/validate-catalog.sh"
        [[ -x "${_vc}" ]] && "${_vc}" "${modules_json}" --quiet || true

        if ! jq empty "${modules_json}" 2>/dev/null; then
            rm -rf "${repo_path}"
            die "Invalid JSON in ${modules_json#"${repo_path}/"}"
        fi

        # Record the catalog path actually found (relative to repo root) so the
        # site.json entry points at the real file.
        catalog="${modules_json#"${repo_path}/"}"

        local module_count
        module_count=$(count_repo_modules "${repo_path}" "${catalog}")
        info "  ${GN}✓${CL} Found ${module_count} module(s) in ${catalog}"
    fi

    # ── Step 5: Check for conflicts ──────────────────────────────────
    info "\n${BOLD}Step 5: Check for conflicts${CL}"

    # Check VMID conflicts
    local new_vmids
    new_vmids=$(get_repo_vmids "${repo_path}" "${catalog}")
    local has_conflicts=false

    # Snapshot the existing repositories (site.json, config fallback) once.
    local repos_json
    repos_json=$(get_repositories)
    local repo_count
    repo_count=$(echo "${repos_json}" | jq 'length' 2>/dev/null || echo "0")

    # Get VMIDs from all existing repos
    for i in $(seq 0 $(( repo_count - 1 ))); do
        local existing_path
        existing_path=$(echo "${repos_json}" | jq -r ".[${i}].path")
        local existing_name
        existing_name=$(echo "${repos_json}" | jq -r ".[${i}].name")
        local existing_catalog
        existing_catalog=$(echo "${repos_json}" | jq -r ".[${i}].catalog // \"\"")
        local existing_vmids
        existing_vmids=$(get_repo_vmids "${existing_path}" "${existing_catalog}")

        for vmid in ${new_vmids}; do
            if echo "${existing_vmids}" | grep -qx "${vmid}"; then
                warn "  VMID ${vmid} conflicts with repository '${existing_name}'"
                has_conflicts=true
            fi
        done
    done

    # Check module name conflicts
    local new_modules
    new_modules=$(list_repo_modules "${repo_path}" "${catalog}")
    for i in $(seq 0 $(( repo_count - 1 ))); do
        local existing_path
        existing_path=$(echo "${repos_json}" | jq -r ".[${i}].path")
        local existing_name
        existing_name=$(echo "${repos_json}" | jq -r ".[${i}].name")
        local existing_catalog
        existing_catalog=$(echo "${repos_json}" | jq -r ".[${i}].catalog // \"\"")
        local existing_modules
        existing_modules=$(list_repo_modules "${existing_path}" "${existing_catalog}")

        for mod in ${new_modules}; do
            if echo "${existing_modules}" | grep -qx "${mod}"; then
                warn "  Module '${mod}' conflicts with repository '${existing_name}'"
                has_conflicts=true
            fi
        done
    done

    if [[ "${has_conflicts}" == "true" ]]; then
        warn "  Conflicts detected (see warnings above). Proceeding anyway."
    else
        info "  ${GN}✓${CL} No conflicts detected"
    fi

    # ── Step 6: Update configuration ─────────────────────────────────
    info "\n${BOLD}Step 6: Update configuration${CL}"

    # Build the entry (ADR-004): always include managed; include catalog only
    # for 'full' repos (tracked repos carry no catalog).
    local tmp_file
    tmp_file=$(mktemp)
    if jq --arg name "${name}" --arg url "${url}" --arg branch "${branch}" \
          --arg path "${repo_path}" --arg managed "${managed}" --arg catalog "${catalog}" \
          --arg isigners "${REPO_SYNC_INTRO_SIGNERS:-}" \
        '.repositories = (.repositories // []) + [
            ({"name": $name, "url": $url, "branch": $branch, "path": $path, "managed": $managed})
            + (if $managed == "full" then {"catalog": $catalog} else {} end)
            + (if $isigners != "" then {"trust": {"signers": ($isigners | split(" ") | map(select(. != "")))}} else {} end)
         ]' \
        "${SITE_FILE}" > "${tmp_file}" 2>/dev/null; then
        mv "${tmp_file}" "${SITE_FILE}"
    else
        rm -f "${tmp_file}"
        die "Failed to update site.json"
    fi

    info "  ${GN}✓${CL} Repository added to site.json"

    # ── Done ─────────────────────────────────────────────────────────
    echo ""
    info "${GN}${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${GN}${BOLD}║  Repository '${name}' added successfully        ${CL}"
    info "${GN}${BOLD}╚══════════════════════════════════════════════╝${CL}"
    echo ""
    info "Available modules:"
    list_repo_modules "${repo_path}" "${catalog}" | sed 's/^/  - /'
}

# Remove a repository
cmd_remove() {
    local name=""
    local force=false

    # Parse arguments
    for arg in "$@"; do
        case "${arg}" in
            --force) force=true ;;
            --*)     die "Unknown option: ${arg}" ;;
            *)
                if [[ -n "${name}" ]]; then
                    die "Unexpected argument: ${arg} (name already set to '${name}')"
                fi
                name="${arg}"
                ;;
        esac
    done

    if [[ -z "${name}" ]]; then
        die "Repository name is required. Usage: ${SCRIPT_NAME} remove <name> [--force]"
    fi

    info "${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${BOLD}║  TAPPaaS Repository Remove: ${BL}${name}${CL}"
    info "${BOLD}╚══════════════════════════════════════════════╝${CL}"

    # ── Step 1: Validate prerequisites ───────────────────────────────
    info "\n${BOLD}Step 1: Validate prerequisites${CL}"
    validate_config

    local repo_entry
    repo_entry=$(get_repo_by_name "${name}")
    if [[ "${repo_entry}" == "null" ]]; then
        die "Repository '${name}' not found in configuration"
    fi

    local repo_path
    repo_path=$(echo "${repo_entry}" | jq -r '.path')
    info "  Repository path: ${repo_path}"
    info "  ${GN}✓${CL} Repository found in configuration"

    # ── Step 2: Check for installed modules ──────────────────────────
    info "\n${BOLD}Step 2: Check for installed modules${CL}"

    local installed_modules
    installed_modules=$(get_modules_in_repo "${repo_path}")
    local module_count=0

    if [[ -n "${installed_modules}" ]]; then
        module_count=$(echo "${installed_modules}" | wc -l)
    fi

    if [[ "${module_count}" -gt 0 ]]; then
        error "  ${module_count} installed module(s) depend on this repository:"
        echo "${installed_modules}" | sed 's/^/    - /'
        if [[ "${force}" == "true" ]]; then
            warn "  Proceeding with removal despite installed modules (--force)"
        else
            die "Cannot remove repository with installed modules. Use --force to override."
        fi
    else
        info "  ${GN}✓${CL} No installed modules depend on this repository"
    fi

    # ── Step 3: Remove repository directory ──────────────────────────
    info "\n${BOLD}Step 3: Remove repository directory${CL}"

    if [[ -d "${repo_path}" ]]; then
        rm -rf "${repo_path}"
        info "  ${GN}✓${CL} Removed ${repo_path}"
    else
        warn "  Directory not found: ${repo_path} (already removed?)"
    fi

    # ── Step 4: Update configuration ─────────────────────────────────
    info "\n${BOLD}Step 4: Update configuration${CL}"

    local tmp_file
    tmp_file=$(mktemp)
    if jq --arg name "${name}" \
        '.repositories = [(.repositories // [])[] | select(.name != $name)]' \
        "${SITE_FILE}" > "${tmp_file}" 2>/dev/null; then
        mv "${tmp_file}" "${SITE_FILE}"
    else
        rm -f "${tmp_file}"
        die "Failed to update site.json"
    fi

    info "  ${GN}✓${CL} Repository removed from site.json"

    # ── Done ─────────────────────────────────────────────────────────
    echo ""
    info "${GN}${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${GN}${BOLD}║  Repository '${name}' removed successfully      ${CL}"
    info "${GN}${BOLD}╚══════════════════════════════════════════════╝${CL}"
}

# Modify a repository
cmd_modify() {
    local name=""
    local new_url=""
    local new_branch=""
    local force=false

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --force)
                force=true
                shift
                ;;
            --url)
                if [[ -z "${2:-}" ]]; then
                    die "Option --url requires a value"
                fi
                new_url="$(normalize_repo_url "$2")"
                shift 2
                ;;
            --branch)
                if [[ -z "${2:-}" ]]; then
                    die "Option --branch requires a value"
                fi
                new_branch="$2"
                shift 2
                ;;
            --*)
                die "Unknown option: $1"
                ;;
            *)
                if [[ -n "${name}" ]]; then
                    die "Unexpected argument: $1 (name already set to '${name}')"
                fi
                name="$1"
                shift
                ;;
        esac
    done

    if [[ -z "${name}" ]]; then
        die "Repository name is required. Usage: ${SCRIPT_NAME} modify <name> [--url <url>] [--branch <branch>]"
    fi

    info "${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${BOLD}║  TAPPaaS Repository Modify: ${BL}${name}${CL}"
    info "${BOLD}╚══════════════════════════════════════════════╝${CL}"

    # ── Step 1: Validate prerequisites ───────────────────────────────
    info "\n${BOLD}Step 1: Validate prerequisites${CL}"
    validate_config

    local repo_entry
    repo_entry=$(get_repo_by_name "${name}")
    if [[ "${repo_entry}" == "null" ]]; then
        die "Repository '${name}' not found in configuration"
    fi

    local current_url current_branch current_path
    current_url=$(echo "${repo_entry}" | jq -r '.url')
    current_branch=$(echo "${repo_entry}" | jq -r '.branch')
    current_path=$(echo "${repo_entry}" | jq -r '.path')

    info "  Current URL:    ${current_url}"
    info "  Current branch: ${current_branch}"
    info "  Current path:   ${current_path}"

    # If no changes requested, just show info
    if [[ -z "${new_url}" && -z "${new_branch}" ]]; then
        info "\n  No changes requested. Use --url and/or --branch to modify."
        return 0
    fi

    info "  ${GN}✓${CL} Repository found in configuration"

    # ── Branch-only change ───────────────────────────────────────────
    if [[ -z "${new_url}" && -n "${new_branch}" ]]; then
        info "\n${BOLD}Step 2: Switch branch${CL}"

        if [[ "${new_branch}" == "${current_branch}" ]]; then
            info "  Already on branch '${new_branch}' — nothing to do"
            return 0
        fi

        if [[ ! -d "${current_path}" ]]; then
            die "Repository directory not found: ${current_path}"
        fi

        # Branch-only switch stays on the EXISTING origin (the url is unchanged);
        # only a --url change re-points (see the URL path below).
        info "  Fetching from origin..."
        if ! (cd "${current_path}" && git fetch origin 2>&1 | sed 's/^/  /'); then
            die "Failed to fetch from origin"
        fi

        # ── Does the branch agree with the site's channel? (ADR-028 D9) ──
        # A warning, not a refusal: an operator moving a site between channels
        # changes two things, and for a moment they disagree. Only the TAPPaaS
        # repository runs the train — a community repository has no staging or
        # stable branch to track.
        if [[ "${name}" == "TAPPaaS" ]]; then
            local _chan _want _got _decl
            _chan="$(jq -r '.channel // empty' "${SITE_FILE}" 2>/dev/null)"
            # Which branches realize the channel is the repository's to say, in
            # channels.json on the branch being switched to (the subscriber line
            # realizes production on `production`, the public source on `stable`).
            # A repository that declares nothing is held to the source's own names.
            _decl="$(mktemp -d)"
            if ! (cd "${current_path}" && git show "origin/${new_branch}:channels.json") > "${_decl}/channels.json" 2>/dev/null; then
                rm -f "${_decl}/channels.json"
                [[ -r "${current_path}/channels.json" ]] && cp "${current_path}/channels.json" "${_decl}/channels.json"
            fi
            if [[ -n "${_chan}" ]] && declare -F channel_branches >/dev/null && channels_declared "${_decl}"; then
                _got="$(branch_channel "${_decl}" "${new_branch}")"
                _want="$(channel_branches "${_decl}" "${_chan}" | paste -sd, - | sed 's/,/, /g')"
                [[ "${_got}" == "${_chan}" ]] && _want=""
                [[ -z "${_want}" && "${_got}" != "${_chan}" ]] && _want="(none in this repository)"
            else
                case "${_chan}" in
                    unstable)   _want=main ;;
                    staging)    _want=staging ;;
                    production) _want=stable ;;
                    *)          _want="" ;;
                esac
                [[ "${new_branch}" == "${_want}" ]] && _want=""
            fi
            rm -rf "${_decl}"
            if [[ -n "${_want}" ]]; then
                warn "  This site's channel is '${_chan}', which expects branch '${_want}'."
                warn "    Switching to '${new_branch}' leaves them disagreeing."
                warn "    Bring them together: site-manager site modify --channel <c>"
            fi
        fi

        # ── Would this branch take the site behind its migrations? (ADR-025) ──
        # Config migrations are forward-only: a site that has applied 0010
        # cannot be run by code whose newest migration is 0009 — that code does
        # not know the shape its own config is now in. Checked against the
        # branch as the forge has it, so no checkout is needed to find out.
        # A site that never ran a migration has no ledger: nothing to compare.
        local _applied="" _target_max
        [[ -f "${CONFIG_DIR}/.migrations/applied" ]] \
            && _applied="$(awk '$4 == "applied" {print $1}' "${CONFIG_DIR}/.migrations/applied" | sort -n | tail -1)"
        _target_max="$(cd "${current_path}" && git ls-tree -r --name-only "origin/${new_branch}" \
                        -- src/foundation/tappaas-cicd/migrations/ 2>/dev/null \
                        | sed -n 's#.*/\([0-9][0-9][0-9][0-9]\)-.*#\1#p' | sort -n | tail -1 || true)"
        # Base 10: a migration number has leading zeros, and 0029 is not octal.
        if [[ -n "${_applied}" && -n "${_target_max}" && $((10#${_target_max})) -lt $((10#${_applied})) ]]; then
            warn "  '${new_branch}' carries migrations up to ${_target_max}, but this site has applied ${_applied}."
            warn "    That code predates this site's config: migrations do not run backwards,"
            warn "    so the older code cannot undo what ${_applied} did — it will read a shape it does not know."
            if [[ "${force}" != "true" ]]; then
                die "Refusing to move a site behind its own migrations. Re-run with --force if that is what you mean."
            fi
            warn "  --force given: switching anyway. Restore config/.migrations/backup/ if it goes wrong."
        fi

        # The move goes through the same gate as a sweep: a staging or production
        # branch is checked out only at a verified release (ADR-033 D6).
        info "  Checking out branch '${new_branch}'..."
        local allow_discard=0 rc=0
        if [[ "${force}" == "true" ]]; then allow_discard=1; fi
        REPO_SYNC_ASKED=1 reconcile_repo_checkout "${current_path}" "${current_url}" "${new_branch}" "${allow_discard}" "${name}" || rc=$?
        if [[ ${rc} -eq 3 ]]; then
            die "Refused: the tip of '${new_branch}' is not a verified release (why is listed above). The checkout is unchanged."
        elif [[ ${rc} -ne 0 ]]; then
            die "Failed to switch ${current_path} to '${new_branch}'"
        fi
        info "  ${GN}✓${CL} On branch '${new_branch}' at $(git -C "${current_path}" rev-parse --short HEAD), level with origin/${new_branch}"

        # Update config
        info "\n${BOLD}Step 3: Update configuration${CL}"
        local tmp_file
        tmp_file=$(mktemp)
        if jq --arg name "${name}" --arg branch "${new_branch}" \
            '.repositories = [(.repositories // [])[] | if .name == $name then .branch = $branch else . end]' \
            "${SITE_FILE}" > "${tmp_file}" 2>/dev/null; then
            mv "${tmp_file}" "${SITE_FILE}"
        else
            rm -f "${tmp_file}"
            die "Failed to update site.json"
        fi

        info "  ${GN}✓${CL} Configuration updated"

        echo ""
        info "${GN}${BOLD}╔══════════════════════════════════════════════╗${CL}"
        info "${GN}${BOLD}║  Repository '${name}' branch changed to '${new_branch}'  ${CL}"
        info "${GN}${BOLD}╚══════════════════════════════════════════════╝${CL}"
        return 0
    fi

    # ── URL change (with optional branch change) ─────────────────────
    local target_branch="${new_branch:-${current_branch}}"

    info "\n${BOLD}Step 2: Validate new repository${CL}"

    info "  Checking URL: https://${new_url} ..."
    if ! validate_git_url "${new_url}"; then
        die "Cannot reach repository: https://${new_url}"
    fi
    info "  ${GN}✓${CL} New repository is reachable"

    # ── Step 3: Check installed modules ──────────────────────────────
    info "\n${BOLD}Step 3: Check installed modules${CL}"

    local installed_modules
    installed_modules=$(get_modules_in_repo "${current_path}")

    if [[ -n "${installed_modules}" ]]; then
        info "  Installed modules from this repository:"
        echo "${installed_modules}" | sed 's/^/    - /'

        # Clone new repo to temp dir and validate it has the same modules
        info "  Validating new repository has all installed modules..."
        local tmp_clone
        tmp_clone=$(mktemp -d)
        if ! git clone "https://${new_url}" "${tmp_clone}/repo" >/dev/null 2>&1; then
            rm -rf "${tmp_clone}"
            die "Failed to clone new repository for validation"
        fi
        if ! (cd "${tmp_clone}/repo" && git checkout "${target_branch}" >/dev/null 2>&1); then
            rm -rf "${tmp_clone}"
            die "Failed to checkout branch '${target_branch}' in new repository"
        fi

        local new_repo_modules
        new_repo_modules=$(list_repo_modules "${tmp_clone}/repo")
        local missing_modules=false

        for mod in ${installed_modules}; do
            # The instance's catalog module, not its config name (forgejo-tappaas → forgejo).
            local cat_mod; cat_mod="$(installed_module_name "${CONFIG_DIR}/${mod}.json")"
            if ! echo "${new_repo_modules}" | grep -qx "${cat_mod}"; then
                error "  Module '${cat_mod}' (instance ${mod}) not found in new repository"
                missing_modules=true
            fi
        done

        rm -rf "${tmp_clone}"

        if [[ "${missing_modules}" == "true" ]]; then
            die "New repository is missing installed modules — cannot proceed"
        fi
        info "  ${GN}✓${CL} All installed modules found in new repository"
    else
        info "  No installed modules from this repository"
    fi

    # ── Step 4: Repoint repository ───────────────────────────────────
    info "\n${BOLD}Step 4: Repoint repository${CL}"

    local new_name
    new_name=$(derive_repo_name "${new_url}")
    local new_path="${CLONE_DIR}/${new_name}"

    if [[ "${new_path}" == "${current_path}" && -d "${current_path}/.git" ]]; then
        # Checkout location is unchanged (the primary /home/tappaas/TAPPaaS repo,
        # or any repo whose derived name is unchanged): RE-POINT IN PLACE. Never
        # rm -rf a live checkout just to change its forge — that would destroy the
        # working tree the whole system runs from. This is the forge-migration case
        # (e.g. github.com/TAPPaaS/TAPPaaS -> codeberg.org/TAPPaaS/TAPPaaS).
        info "  Re-pointing existing checkout ${current_path} at the new origin..."
        # Converging on a new origin is a hard reset. Only an operator who has seen
        # the listed commits may authorise discarding them (--force); unattended
        # runs (pre-update.sh) never can. rc 2 == blocked on exactly that (#433).
        local allow_discard=0
        if [[ "${force}" == "true" ]]; then allow_discard=1; fi
        # `|| rc=$?` (not a bare call) — set -e would abort before we can tell
        # "blocked, needs --force" apart from a hard failure.
        local rc=0
        reconcile_repo_checkout "${current_path}" "${new_url}" "${target_branch}" "${allow_discard}" "${name}" || rc=$?
        if [[ ${rc} -eq 3 ]]; then
            die "Refused: the tip of '${target_branch}' is not a verified release (why is listed above). The checkout is unchanged."
        elif [[ ${rc} -eq 2 ]]; then
            die "Refused: '${target_branch}' carries commits that exist only in ${current_path} (listed above). Push them, or re-run with --force to snapshot and discard them."
        elif [[ ${rc} -ne 0 ]]; then
            die "Failed to re-point ${current_path} at https://${new_url} (${target_branch})"
        fi
        info "  ${GN}✓${CL} Repository re-pointed in place"
    else
        # The checkout MOVES (repo name changed): remove the old clone, clone anew.
        if [[ -d "${current_path}" ]]; then
            info "  Removing old clone: ${current_path}"
            rm -rf "${current_path}"
        fi
        info "  Cloning new repository to ${new_path} ..."
        if ! git clone "https://${new_url}" "${new_path}" 2>&1 | sed 's/^/  /'; then
            die "Failed to clone new repository"
        fi
        if ! (cd "${new_path}" && git checkout "${target_branch}" 2>&1 | sed 's/^/  /'); then
            die "Failed to checkout branch '${target_branch}'"
        fi
        info "  ${GN}✓${CL} New repository cloned"
    fi

    # ── Step 5: Update module locations ──────────────────────────────
    if [[ -n "${installed_modules}" ]]; then
        info "\n${BOLD}Step 5: Update module locations${CL}"

        for mod in ${installed_modules}; do
            local mod_config="${CONFIG_DIR}/${mod}.json"
            if [[ -f "${mod_config}" ]]; then
                local old_location
                old_location=$(jq -r '.moduleSource // (.location | select(type == "string" and contains("/"))) // empty' "${mod_config}")
                if [[ -n "${old_location}" ]]; then
                    # Replace old repo path prefix with new repo path
                    local relative_path="${old_location#"${current_path}"}"
                    local new_location="${new_path}${relative_path}"
                    local tmp_file
                    tmp_file=$(mktemp)
                    if jq --arg loc "${new_location}" '.moduleSource = $loc | if (.location | type == "string" and contains("/")) then del(.location) else . end' "${mod_config}" > "${tmp_file}" 2>/dev/null; then
                        mv "${tmp_file}" "${mod_config}"
                        info "  ${GN}✓${CL} Updated location for '${mod}'"
                    else
                        rm -f "${tmp_file}"
                        warn "  Failed to update location for '${mod}'"
                    fi
                fi
            fi
        done
    fi

    # ── Step 6: Update configuration ─────────────────────────────────
    info "\n${BOLD}Step 6: Update configuration${CL}"

    local tmp_file
    tmp_file=$(mktemp)
    if jq --arg name "${name}" --arg new_url "${new_url}" --arg branch "${target_branch}" \
        --arg new_name "${new_name}" --arg new_path "${new_path}" \
        '.repositories = [(.repositories // [])[] | if .name == $name then .name = $new_name | .url = $new_url | .branch = $branch | .path = $new_path else . end]' \
        "${SITE_FILE}" > "${tmp_file}" 2>/dev/null; then
        mv "${tmp_file}" "${SITE_FILE}"
    else
        rm -f "${tmp_file}"
        die "Failed to update site.json"
    fi

    info "  ${GN}✓${CL} Configuration updated"

    echo ""
    info "${GN}${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${GN}${BOLD}║  Repository '${name}' modified successfully     ${CL}"
    info "${GN}${BOLD}╚══════════════════════════════════════════════╝${CL}"
}

# List all repositories
cmd_list() {
    validate_config

    info "${BOLD}╔══════════════════════════════════════════════╗${CL}"
    info "${BOLD}║  TAPPaaS Repositories                        ${CL}"
    info "${BOLD}╚══════════════════════════════════════════════╝${CL}"
    echo ""

    local repos_json
    repos_json=$(get_repositories)
    local repo_count
    repo_count=$(echo "${repos_json}" | jq 'length' 2>/dev/null || echo "0")

    if [[ "${repo_count}" -eq 0 ]]; then
        info "  No repositories configured."
        return 0
    fi

    printf "  ${BOLD}%-20s %-45s %-12s %-8s${CL}\n" "Name" "URL" "Branch" "Modules"
    printf "  %-20s %-45s %-12s %-8s\n" "----" "---" "------" "-------"

    for i in $(seq 0 $(( repo_count - 1 ))); do
        local r_name r_url r_branch r_path r_catalog r_modules
        r_name=$(echo "${repos_json}" | jq -r ".[${i}].name")
        r_url=$(echo "${repos_json}" | jq -r ".[${i}].url")
        r_branch=$(echo "${repos_json}" | jq -r ".[${i}].branch")
        r_path=$(echo "${repos_json}" | jq -r ".[${i}].path")
        r_catalog=$(echo "${repos_json}" | jq -r ".[${i}].catalog // \"\"")

        if [[ -d "${r_path}" ]]; then
            r_modules=$(count_repo_modules "${r_path}" "${r_catalog}")
        else
            r_modules="N/A"
        fi

        printf "  %-20s %-45s %-12s %-8s\n" "${r_name}" "${r_url}" "${r_branch}" "${r_modules}"
    done

    echo ""
}

# ── sync ─────────────────────────────────────────────────────────────

# Bring ONE declared repository to the tip of its branch, outside the sweep
# (#814). The sweep pulls every repository, runs the migrations, rebuilds the
# mothership and then updates every module; a pull by hand skips all of that and
# the guards with it. This is the narrow path between the two:
#
#   - the same guards as the sweep: a pull hold, the auto-stash, and no commits
#     that exist only in the checkout;
#   - it REFUSES, and proposes `site-manager update`, when the new tip carries a
#     migration this site has not applied (ADR-025: config shape moves with the
#     code) or a change to the mothership's own NixOS configuration;
#   - it names every installed module whose source the sync moves, because from
#     here the checkout is ahead of what those modules run. It deploys nothing;
#   - a change to the running control plane (tappaas-cicd in this checkout) is
#     followed by refresh-control-plane.sh without a pull, so ~/bin and the
#     compiled managers do not disagree.
#
# Decided on the fetched tip before the tree moves: a refusal changes nothing
# but origin/<branch>.

readonly SYNC_CICD_REL="src/foundation/tappaas-cicd"
readonly SYNC_MIG_REL="${SYNC_CICD_REL}/migrations"

# The ids in the migration ledger, one per line. Every line counts, whatever its
# reason, exactly as run-migrations.sh reads it.
sync_ledger_ids() {
    local ledger="${CONFIG_DIR}/.migrations/applied"
    [[ -f "${ledger}" ]] || return 0
    grep -Eo '^[0-9]{4}' "${ledger}" 2>/dev/null | sort -u || true
}

# The migration files the tree at <rev> ships that the ledger does not hold.
sync_pending_migrations() {
    local path="$1" rev="$2" applied f id
    applied="$(sync_ledger_ids)"
    while IFS= read -r f; do
        [[ -n "${f}" ]] || continue
        id="${f##*/}"; id="${id:0:4}"
        [[ "${id}" =~ ^[0-9]{4}$ ]] || continue
        grep -qx "${id}" <<<"${applied}" || printf '%s\n' "${f##*/}"
    done < <(git -C "${path}" ls-tree --name-only "${rev}" -- "${SYNC_MIG_REL}/" 2>/dev/null)
}

# Paths in the change that the mothership's running system is built from
# (flake.nix: nixosConfigurations.tappaas-cicd imports tappaas-cicd.nix, which
# runs the alert receiver as a service and imports templates' common module).
# Those need tappaas-self-rebuild.sh, which only the sweep runs. The two
# controllers are in the closure too, but only as a PATH fallback behind
# ~/bin, which the refresh after a sync rebuilds — so they do not count here.
sync_system_paths() {
    grep -E "^(${SYNC_CICD_REL}/(flake\.nix|flake\.lock|tappaas-cicd\.nix|scripts/tappaas-alert-receiver\.py)|src/foundation/templates/tappaas-common\.nix)" || true
}

# Is <path> the checkout the running control plane is linked from? Only then
# does a change under tappaas-cicd/ change what ~/bin runs.
sync_is_control_plane() {
    local path="$1" cicd
    cicd="${TAPPAAS_CICD_DIR:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." && pwd)}"
    [[ "$(readlink -f "${cicd}")" == "$(readlink -f "${path}")/${SYNC_CICD_REL}" ]]
}

cmd_sync() {
    local name="" dry_run=0 a
    for a in "$@"; do
        case "${a}" in
            --dry-run) dry_run=1 ;;
            -*) die "sync: unknown option ${a}" ;;
            *) [[ -z "${name}" ]] || die "sync: one repository at a time (got '${name}' and '${a}') — the whole site is: site-manager update"
               name="${a}" ;;
        esac
    done
    [[ -n "${name}" ]] || die "usage: ${SCRIPT_NAME} sync <name> [--dry-run]   (every repository: site-manager update)"
    validate_config

    local entry path url branch
    entry="$(get_repo_by_name "${name}")"
    [[ "${entry}" != "null" ]] || die "sync: no repository named '${name}' in ${SITE_FILE}"
    path="$(jq -r '.path // empty' <<<"${entry}")"
    url="$(jq -r '.url // empty' <<<"${entry}")"
    branch="$(jq -r '.branch // "stable"' <<<"${entry}")"
    [[ -n "${path}" ]] || path="${CLONE_DIR}/${name}"
    [[ -d "${path}/.git" ]] || die "sync: ${name}'s checkout is missing: ${path} (clone it: site-manager repository reconcile --apply)"

    # ── the hold (#653) ──
    local hold
    hold="$(repo_hold_state "${name}" "${CONFIG_DIR}")"
    case "${hold}" in
        active*)
            error "sync: ${name}'s pull is HELD — ${hold#active }"
            die "  release it first if the hold is over: site-manager repository release ${name}" ;;
        expired*)
            warn "${name}: the pull hold expired ${hold#expired } — it is removed when the sync runs"
            [[ "${dry_run}" == 1 ]] || repo_hold_clear "${name}" "${CONFIG_DIR}" ;;
    esac

    # ── a forge change is not a sync ──
    local cur_url
    cur_url="$(git -C "${path}" remote get-url origin 2>/dev/null || true)"
    if [[ "$(repo_sync_canon "$(repo_sync_clone_url "${url}")")" != "$(repo_sync_canon "${cur_url}")" ]]; then
        error "sync: ${path}'s origin is ${cur_url:-<none>}, but site.json declares ${url}"
        die "  that is an origin change, which resets the checkout: site-manager repository modify ${name} --url ${url}"
    fi

    info "${BOLD}Sync ${name}${CL} (${branch}) ${path}"
    # Before the fetch: a checkout left with empty objects by a hard stop fails
    # every fetch until they are repaired (the shared reconciler does the same).
    if [[ "${dry_run}" != 1 ]]; then
        repo_sync_durable "${path}"
        repo_sync_repair_objects "${path}" "${url}" "${name}" \
            || die "sync: ${name} has git objects that origin does not have (see above)"
        repo_sync_restore_truncated "${path}" "${name}"
    fi
    git -C "${path}" fetch --quiet --prune origin \
        || die "sync: fetch from ${cur_url} failed"
    local tip
    tip="$(git -C "${path}" rev-parse --verify --quiet "refs/remotes/origin/${branch}^{commit}")" \
        || die "sync: origin has no branch '${branch}'"

    # ── commits that exist only here: ff-only would refuse; say why first ──
    local local_ref="refs/heads/${branch}" ahead=0
    git -C "${path}" show-ref --verify --quiet "${local_ref}" || local_ref="HEAD"
    ahead="$(git -C "${path}" rev-list --count "${tip}..${local_ref}" 2>/dev/null || echo 0)"
    if (( ahead > 0 )); then
        error "sync: ${ahead} commit(s) on ${branch} in ${path} are not on origin:"
        git -C "${path}" log --oneline --no-decorate -n 5 "${tip}..${local_ref}" 2>/dev/null \
            | while IFS= read -r c; do error "    ${c}"; done || true
        die "  push them (or move them to a branch) — a sync never discards work"
    fi

    local head on_branch behind
    head="$(git -C "${path}" rev-parse HEAD)"
    on_branch="$(git -C "${path}" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
    behind="$(git -C "${path}" rev-list --count "HEAD..${tip}")"
    if [[ "${head}" == "${tip}" && "${on_branch}" == "${branch}" ]]; then
        info "  ${GN}✓${CL} already at origin/${branch} (${tip:0:8}) — nothing to do"
        return 0
    fi
    [[ "${on_branch}" == "${branch}" ]] \
        || warn "  ${path} is on '${on_branch}', site.json declares '${branch}' — the sync switches it"

    info "  ${behind} commit(s) from ${head:0:8} to ${tip:0:8}:"
    git -C "${path}" log --oneline --no-decorate -n 15 "HEAD..${tip}" | sed 's/^/    /'
    (( behind <= 15 )) || info "    ... and $(( behind - 15 )) more"

    local changed
    changed="$(git -C "${path}" diff --name-only "HEAD" "${tip}")"

    # ── the gates: what only the full update may bring in ──
    local refuse=0 pending system
    pending="$(sync_pending_migrations "${path}" "${tip}")"
    if [[ -n "${pending}" ]]; then
        refuse=1
        error "  the new tip carries config migration(s) this site has not applied:"
        printf '%s\n' "${pending}" | while IFS= read -r m; do error "    ${m}"; done
        error "    migrations run before the rebuild and the sweep; code past them reads a config shape it does not know"
    fi
    if sync_is_control_plane "${path}"; then
        system="$(printf '%s\n' "${changed}" | sync_system_paths)"
        if [[ -n "${system}" ]]; then
            refuse=1
            error "  the change touches the mothership's own NixOS configuration (needs tappaas-self-rebuild):"
            printf '%s\n' "${system}" | head -5 | while IFS= read -r p; do error "    ${p}"; done
        fi
    fi

    # ── what the sync moves under installed modules ──
    local mods mod src rel n shared=0 nmods=0
    mods="$(get_modules_in_repo "${path}")"
    if sync_is_control_plane "${path}"; then
        shared="$(printf '%s\n' "${changed}" | grep -c "^${SYNC_CICD_REL}/lib/" || true)"
    fi
    for mod in ${mods}; do
        src="$(jq -r '.moduleSource // .location // empty' "${CONFIG_DIR}/${mod}.json" 2>/dev/null)"
        [[ "${src}" == "${path}/"* ]] || continue
        rel="${src#"${path}/"}"; rel="${rel%/}"
        [[ -n "${rel}" ]] || continue
        n="$(printf '%s\n' "${changed}" | grep -c "^${rel}/" || true)"
        (( n > 0 )) || continue
        if (( nmods == 0 )); then
            warn "  installed modules whose source this sync changes — they still run the old tree:"
        fi
        nmods=$((nmods + 1))
        warn "    ${mod}: ${n} file(s) in ${rel}/   → module-manager update ${mod}"
    done
    (( nmods > 0 )) || info "  no installed module's own directory changes"
    if (( shared > 0 )); then
        warn "  ${shared} file(s) under ${SYNC_CICD_REL}/lib/ change — every module's update sources them"
    fi

    if (( refuse )); then
        error "sync: REFUSED — nothing moved. This change needs the full update:"
        error "    site-manager update --dry-run    # what it would do"
        error "    site-manager update"
        return 1
    fi
    if [[ "${dry_run}" == 1 ]]; then
        info "  (dry run — nothing moved; run without --dry-run to sync)"
        return 0
    fi

    # ── move: the sweep's own reconciler, without allow_discard ──
    # Its own lines (and the stash pointers it prints) are the operator's; raw
    # git output goes to debug, as in refresh-control-plane.sh.
    local rc=0 out line
    out="$(reconcile_repo_checkout "${path}" "${url}" "${branch}" 0 "${name}" 2>&1)" || rc=$?
    while IFS= read -r line; do
        case "${line}" in
            *repo-sync:*|*'[WARN]'*|*'[ERROR]'*|*'site-manager repository'*) printf '%s\n' "${line}" ;;
            *) debug "  ${line}" ;;
        esac
    done <<<"${out}"
    case "${rc}" in
        0) ;;
        2) die "sync: refused — commits exist only in ${path} (listed above)" ;;
        3) die "sync: refused — the tip of ${branch} is not a verified release (why is listed above); ${name} is unchanged" ;;
        *) die "sync: ${name} did not sync (rc ${rc}) — see above" ;;
    esac
    info "  ${GN}✓${CL} ${name} at origin/${branch} (${tip:0:8})"

    # ── the running control plane follows its checkout ──
    if sync_is_control_plane "${path}" && grep -q "^${SYNC_CICD_REL}/" <<<"${changed}"; then
        local refresh="${TAPPAAS_REFRESH_CMD:-${path}/${SYNC_CICD_REL}/scripts/refresh-control-plane.sh}"
        info "  the control plane changed — relinking ~/bin and rebuilding the managers (no pull)"
        rc=0
        TAPPAAS_NO_GIT_PULL=1 "${refresh}" || rc=$?
        case "${rc}" in
            0)  info "  ${GN}✓${CL} control plane refreshed" ;;
            10) warn "  some component builds failed — those bins are still the previous build (see above)" ;;
            *)  error "  refresh-control-plane.sh exited ${rc} — run it again, or: site-manager update"
                return 1 ;;
        esac
    fi
    if (( nmods > 0 )); then
        info "  deploy the modules listed above with module-manager update <module>, or wait for the sweep"
    fi
    return 0
}

# ── stash ────────────────────────────────────────────────────────────

# When a managed checkout is dirty the sync stashes it so the pull can move
# (#572). An entry that no longer applies is kept, and before #681 nothing ever
# named it again: the sweep printed a count, and `git stash list` against a
# checkout the operator is told not to touch was the only way to see what the
# count meant. These verbs are that missing surface — every entry with its age,
# its repository and its files, and a supported way to inspect, restore or
# discard one.
#
# Only entries carrying the repo-sync tag are ever listed or dropped: an entry
# an operator stashed by hand is not this code's to offer.

# stash_repo_path <name> — the checkout path of a declared repository.
stash_repo_path() {
    local name="$1" path
    path="$(get_repo_by_name "${name}" | jq -r 'select(. != "null") | .path // empty' 2>/dev/null)"
    [[ -n "${path}" ]] || die "stash: no repository named '${name}' in ${SITE_FILE}"
    [[ -d "${path}" ]] || die "stash: ${name}'s checkout is missing: ${path}"
    printf '%s' "${path}"
}

# The entry a sha names, or a clear refusal. A prefix is enough, as with git.
stash_resolve() {
    local path="$1" sha="$2" ref
    ref="$(repo_sync_stash_ref "${path}" "${sha}" 2>/dev/null || true)"
    [[ -n "${ref}" ]] || die "stash: no auto-stash entry ${sha} in ${path} (see: ${SCRIPT_NAME} stash list)"
    printf '%s' "${ref}"
}

cmd_stash_list() {
    local only="${1:-}" count=0 name path
    info "${BOLD}TAPPaaS repo-sync auto-stash entries${CL}"
    echo ""
    while IFS=$'\001' read -r name path; do
        [[ -n "${path}" && "${path}" != "null" && -d "${path}" ]] || continue
        [[ -z "${only}" || "${only}" == "${name}" ]] || continue
        local sha ref age date _subj files n_files
        while IFS=$'\001' read -r sha ref age date _subj; do
            [[ -n "${sha}" ]] || continue
            count=$((count + 1))
            files="$(git -C "${path}" stash show --include-untracked --name-only "${ref}" 2>/dev/null \
                     || git -C "${path}" stash show --name-only "${ref}" 2>/dev/null || true)"
            n_files="$(printf '%s' "${files}" | grep -c . || true)"
            printf "  ${BOLD}%s${CL}  %s\n" "${sha:0:12}" "${name}"
            printf "    stashed %s (%s), %s file(s)\n" "${age}" "${date}" "${n_files}"
            printf '%s\n' "${files}" | grep . | head -5 | while IFS= read -r f; do
                printf "      %s\n" "${f}"
            done
            [[ "${n_files}" -le 5 ]] || printf "      ... and %s more\n" "$(( n_files - 5 ))"
        done < <(repo_sync_stash_entries "${path}")
    done < <(get_repositories | jq -r '.[] | [(.name // ""), (.path // "")] | join("")' 2>/dev/null)

    if [[ "${count}" -eq 0 ]]; then
        info "  No auto-stash entries held${only:+ in ${only}}."
        return 0
    fi
    echo ""
    info "  ${SCRIPT_NAME} stash show <repo> <sha>      the full diff"
    info "  ${SCRIPT_NAME} stash restore <repo> <sha>   put it back in the tree"
    info "  ${SCRIPT_NAME} stash discard <repo> <sha>   drop it (--force to confirm)"
    echo ""
}

cmd_stash_show() {
    local name="${1:-}" sha="${2:-}" path ref
    [[ -n "${name}" && -n "${sha}" ]] || die "usage: ${SCRIPT_NAME} stash show <repo> <sha>"
    path="$(stash_repo_path "${name}")"
    ref="$(stash_resolve "${path}" "${sha}")"
    git -C "${path}" stash show -p --include-untracked "${ref}" 2>/dev/null \
        || git -C "${path}" stash show -p "${ref}"
}

# Restore is the same operation the sync itself performs: apply only when it
# applies cleanly, then drop. A pop that half-applies would leave conflict
# markers in a managed checkout, which the next sweep then refuses.
cmd_stash_restore() {
    local name="${1:-}" sha="${2:-}" path ref
    [[ -n "${name}" && -n "${sha}" ]] || die "usage: ${SCRIPT_NAME} stash restore <repo> <sha>"
    path="$(stash_repo_path "${name}")"
    ref="$(stash_resolve "${path}" "${sha}")"
    if ! repo_sync_stash_applies "${path}" "${ref}"; then
        error "stash: ${sha} does not apply to ${name} as it now stands - nothing changed"
        error "  see what it holds:  ${SCRIPT_NAME} stash show ${name} ${sha}"
        return 1
    fi
    git -C "${path}" stash pop "${ref}" >/dev/null || die "stash: restoring ${sha} failed - entry kept"
    info "Restored ${sha:0:12} into ${path}"
}

cmd_stash_discard() {
    local name="" sha="" force=0 a path ref
    for a in "$@"; do
        case "${a}" in
            --force) force=1 ;;
            -*) die "stash discard: unknown option ${a}" ;;
            *) if [[ -z "${name}" ]]; then name="${a}"; else sha="${a}"; fi ;;
        esac
    done
    [[ -n "${name}" && -n "${sha}" ]] || die "usage: ${SCRIPT_NAME} stash discard <repo> <sha> --force"
    path="$(stash_repo_path "${name}")"
    ref="$(stash_resolve "${path}" "${sha}")"
    if [[ "${force}" != "1" ]]; then
        warn "stash: ${sha:0:12} in ${name} would be dropped permanently. Re-run with --force."
        warn "  first look at it:  ${SCRIPT_NAME} stash show ${name} ${sha}"
        return 1
    fi
    git -C "${path}" stash drop "${ref}" >/dev/null || die "stash: dropping ${sha} failed"
    info "Dropped ${sha:0:12} from ${path}"
}

cmd_stash() {
    local sub="${1:-list}"
    shift || true
    case "${sub}" in
        list)    cmd_stash_list "${1:-}" ;;
        show)    cmd_stash_show "$@" ;;
        restore) cmd_stash_restore "$@" ;;
        discard) cmd_stash_discard "$@" ;;
        *)       die "stash: unknown subcommand '${sub}' (list|show|restore|discard)" ;;
    esac
}

# ── Main ─────────────────────────────────────────────────────────────

# validate-catalog [<name>|<path>] [--strict] — does a repository's catalog say
# true things (#463)? With no argument, every `managed: full` repository in
# site.json. Reports; only --strict makes it fatal.
cmd_validate_catalog() {
    local target="" strict=() rc=0 vc
    for a in "$@"; do
        case "${a}" in
            --strict) strict=(--strict) ;;
            -*) die "validate-catalog: unknown option ${a}" ;;
            *)  target="${a}" ;;
        esac
    done
    vc="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/validate-catalog.sh"
    [[ -x "${vc}" ]] || die "validate-catalog.sh not found beside repository.sh"
    if [[ -n "${target}" ]]; then
        [[ -d "${target}" || -f "${target}" ]] || target="$(jq -r --arg n "${target}" \
            '.repositories[]? | select(.name == $n) | .path // empty' "${SITE_FILE}")"
        [[ -n "${target}" ]] || die "validate-catalog: no such repository or path"
        "${vc}" "${target}" "${strict[@]+"${strict[@]}"}" || rc=$?
        return "${rc}"
    fi
    local name path managed
    while IFS=$'\001' read -r name path managed; do
        [[ -n "${path}" && "${path}" != null ]] || continue
        [[ "${managed}" != "tracked" ]] || continue     # a tracked repo carries no catalog (ADR-004)
        info "${BOLD:-}${name}${CL:-}"
        "${vc}" "${path}" "${strict[@]+"${strict[@]}"}" || rc=$?
    done < <(jq -r '.repositories[]? | [(.name // ""), (.path // ""), (.managed // "")] | join("\u0001")' "${SITE_FILE}" 2>/dev/null)
    return "${rc}"
}

# Check a checkout against its signers' fingerprints and record it (ADR-033 D5):
# the ones in site.json, or the ones given with --signer, written to site.json
# once the checkout verifies against them.
# cmd_probe <url> [--branch <branch>] — what `add` would find, as JSON, without
# cloning or writing anything: the remote's branches, the one add would check out
# (the given one; else stable when it has one, else its default branch), that
# branch's channel, whether it signs its releases, and its module catalog.
cmd_probe() {
    local url="" branch=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --branch) [[ -n "${2:-}" ]] || die "Option --branch requires a value"; branch="$2"; shift 2 ;;
            --json) shift ;;
            --*) die "Unknown option: $1" ;;
            *) url="$(normalize_repo_url "$1")"; shift ;;
        esac
    done
    [[ -n "${url}" ]] || die "Repository URL is required. Usage: ${SCRIPT_NAME} probe <url> [--branch <branch>]"
    local remote="https://${url}" refs head branches
    refs="$(GIT_TERMINAL_PROMPT=0 git ls-remote --symref "${remote}" HEAD 'refs/heads/*' 2>/dev/null)" || die "Cannot reach repository: ${remote}"
    head="$(awk '$1 == "ref:" && $3 == "HEAD" { sub("refs/heads/", "", $2); print $2 }' <<<"${refs}")"
    branches="$(awk '$1 != "ref:" && $2 ~ /^refs\/heads\// { sub("refs/heads/", "", $2); print $2 }' <<<"${refs}" | sort)"
    if [[ -z "${branch}" ]]; then
        if grep -qxF stable <<<"${branches}"; then branch=stable; else branch="${head}"; fi
    fi
    local found=false channel="" signs=false catalog="" name existing installed=false
    name="$(derive_repo_name "${url}")"
    existing="$(get_repo_by_name "${name}" 2>/dev/null || echo null)"
    [[ -n "${existing}" && "${existing}" != "null" ]] && installed=true
    if [[ -n "${branch}" ]] && grep -qxF "${branch}" <<<"${branches}"; then
        found=true
        local tmp; tmp="$(mktemp -d)"
        # A shallow, blobless fetch: the few files read come on demand.
        if git -C "${tmp}" init -q && git -C "${tmp}" remote add origin "${remote}" \
           && GIT_TERMINAL_PROMPT=0 git -C "${tmp}" fetch -q --depth 1 --filter=blob:none origin "refs/heads/${branch}" 2>/dev/null; then
            git -C "${tmp}" show FETCH_HEAD:channels.json >"${tmp}/channels.json" 2>/dev/null || rm -f "${tmp}/channels.json"
            channel="$(branch_channel "${tmp}" "${branch}")"
            verify_repo_signs "${tmp}" FETCH_HEAD && signs=true
            local c
            for c in src/module-catalog.json module-catalog.json src/modules.json; do
                if git -C "${tmp}" cat-file -e "FETCH_HEAD:${c}" 2>/dev/null; then catalog="${c}"; break; fi
            done
        fi
        rm -rf "${tmp}"
    fi
    jq -n --arg url "${url}" --arg name "${name}" --argjson installed "${installed}" \
        --arg default "${head}" --arg branches "${branches}" --arg branch "${branch}" --argjson found "${found}" \
        --arg channel "${channel}" --argjson signs "${signs}" --arg catalog "${catalog}" '
        { url: $url, name: $name, installed: $installed,
          defaultBranch: (if $default == "" then null else $default end),
          branches: ($branches | split("\n") | map(select(. != ""))),
          branch: (if $branch == "" then null else $branch end), branchFound: $found,
          channel: (if $channel == "" then null else $channel end),
          verified: ($channel == "staging" or $channel == "production"),
          signs: $signs,
          catalog: (if $catalog == "" then null else $catalog end) }'
}

cmd_introduce() {
    local name="" signers="" entry path branch
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --signer) [[ -n "${2:-}" ]] || die "Option --signer requires a key fingerprint"; signers="${signers:+${signers} }$2"; shift 2 ;;
            --*) die "Unknown option: $1" ;;
            *) [[ -z "${name}" ]] || die "Unexpected argument: $1"; name="$1"; shift ;;
        esac
    done
    [[ -n "${name}" ]] || die "usage: ${SCRIPT_NAME} introduce <name> [--signer SHA256:<fp>]..."
    validate_config
    entry="$(get_repo_by_name "${name}")"
    [[ "${entry}" != "null" ]] || die "No repository '${name}' in site.json"
    path="$(jq -r '.path // empty' <<<"${entry}")"
    branch="$(jq -r '.branch // "stable"' <<<"${entry}")"
    [[ -d "${path}/.git" ]] || die "${name}'s checkout is missing: ${path}"
    local given=0
    if [[ -n "${signers}" ]]; then
        given=1
    else
        signers="$(jq -r '(.trust.signers // [.trust.signer // empty]) | join(" ")' <<<"${entry}")"
    fi
    # No fingerprints given or recorded: repo_sync_introduce decides — an unstable
    # branch needs none, a staging or production one is refused, and says how
    # to add it. site-manager's reconcile clones through here.
    if [[ -n "${signers}" ]]; then
        info "  Signers: ${BL}${signers}${CL}"
    else
        info "  No signer fingerprints in site.json"
    fi
    repo_sync_introduce "${path}" "${branch}" "${name}" "${signers}" 0 \
        || die "${name} is not trusted on '${branch}': its release is not signed by a key site.json lists (see above)"
    if [[ "${given}" -eq 1 ]]; then
        local tmp; tmp="$(mktemp)"
        jq --arg n "${name}" --arg s "${REPO_SYNC_INTRO_SIGNERS}" \
            '.repositories |= map(if .name == $n then .trust = {signers: ($s | split(" ") | map(select(. != "")))} else . end)' \
            "${SITE_FILE}" >"${tmp}" && mv "${tmp}" "${SITE_FILE}" || { rm -f "${tmp}"; die "Failed to update site.json"; }
        info "  ${GN}✓${CL} Signer fingerprints written to site.json"
    fi
    if [[ -n "${signers}" ]]; then
        info "  ${GN}✓${CL} ${name} verified against its signers"
    else
        info "  ${GN}✓${CL} ${name}: '${branch}' is unstable — nothing is signed there"
    fi
}

main() {
    # Handle help flag
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        usage
        exit 0
    fi

    # Validate command
    if [[ -z "${1:-}" ]]; then
        error "Command is required"
        usage
        exit 1
    fi

    local command="$1"
    shift

    # Check for required commands
    if ! command -v jq &>/dev/null; then
        die "Required command 'jq' not found. Please install it."
    fi
    if ! command -v git &>/dev/null; then
        die "Required command 'git' not found. Please install it."
    fi

    case "${command}" in
        add)    cmd_add "$@" ;;
        introduce) cmd_introduce "$@" ;;
        probe)  cmd_probe "$@" ;;
        remove) cmd_remove "$@" ;;
        modify) cmd_modify "$@" ;;
        list)   cmd_list ;;
        validate-catalog) cmd_validate_catalog "$@" ;;
        stash)  cmd_stash "$@" ;;
        sync)   cmd_sync "$@" ;;
        -h|--help) usage; exit 0 ;;
        *)
            error "Unknown command: ${command}"
            usage
            exit 1
            ;;
    esac
}

main "$@"
