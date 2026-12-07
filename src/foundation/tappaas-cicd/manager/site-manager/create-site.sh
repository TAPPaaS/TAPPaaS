#!/usr/bin/env bash
#
# create-site.sh — site-native installer-config creator (ADR-007 P2 / S3b+).
#
# Discovers the running Proxmox cluster and writes config/site.json DIRECTLY —
# it NEVER reads or writes configuration.json. This is the fresh-install
# replacement for create-configuration.sh: where that script discovers the
# cluster and emits the legacy configuration.json, this one emits the
# site-native site.json (ADR-007d), so configuration.json can eventually be
# retired from the fresh-install flow.
#
# Field mapping (CLI/discovery -> site.json), matching site-fields.json and the
# site.json target shape:
#   name              <- --name (REQUIRED)   the neutral SITE CODE = Proxmox
#                        cluster name (aligned at creation, informational after —
#                        ADR-007d #426)                      [schema: name]
#   defaultEnvironment<- --organization (default: --name)  names the default
#                        environment, its zone, and the owner org  [schema: defaultEnvironment]
#   displayName       <- --name                          [schema: displayName]
#   owner             <- --organization (the owning org, keyed on the org name; an
#                        org file may be created later by identity-manager)  [schema: owner]
#   email             <- --email / Proxmox root@pam user / existing  [schema: email]
#   version           <- git describe of /home/tappaas/TAPPaaS, else "1.0"
#   locations{<name>} <- the primary location, named from the site code:
#     .country        <- derived from system timezone region (fallback NL)
#     .timezone       <- system tz (timedatectl/zoneinfo, fallback Europe/Amsterdam)
#   primaryLocation   <- that name
#   locale            <- system locale ($LANG/localectl, fallback en_US)
#   keyboard          <- the first node's XKBLAYOUT, when it answers
#   network.isp       <- null
#   network.publicIp  <- "auto"
#   backup            <- null
#   updateSchedule    <- [--schedule, --weekday, --hour]
#   automaticReboot   <- preserved from existing site.json, else true
#   ipv6              <- preserved from existing site.json, else false (#149)
#   channel           <- preserved from existing site.json, else absent (= production,
#                        ADR-028 D9)
#   snapshotRetention <- preserved from existing site.json, else 5
#   dnsBlocklists     <- preserved from existing site.json (absent stays absent);
#                        a fresh site gets hagezi Threat Intelligence Mini (hgz013)
#                        for its home and guest zones (those zones.json has)
#   repositories[]    <- built from --upstream-git/--branch (default TAPPaaS repo),
#                        preserving any existing operator-set repositories; the
#                        TAPPaaS entry's trust from config/.trust/TAPPaaS.signers.json
#                        (bootstrap.sh, ADR-033 D5), verified against the checkout
#   (the cluster's nodes are NOT a site.json field — they are their pvehost
#    instances, config/<node>.json, registered by the cluster update and
#    `site-manager node add` with each node's storagePools; a --force re-run
#    keeps a hardware block migration 0022 has not moved yet.)
#   (environments and organizations are NOT site.json fields — they are the
#    config/environments/*.json and config/identities/organizations/*.json
#    files; the site singleton keeps no list of either.)
#
# NOTE on --domain: the PUBLIC domain is per-ENVIRONMENT in the ADR-007 model and
# is NOT a site.json field. --domain is accepted (for parity with
# create-configuration.sh and for the parent installer to forward to the
# environment bootstrap, `environment-manager add`) but it is intentionally NOT
# written to site.json.
#
# Idempotent: if site.json already exists, --force is required to overwrite. On a
# --force re-run, operator-set fields are preserved (repositories, email,
# automaticReboot, ipv6, channel, snapshotRetention, dnsBlocklists, owner, displayName, locations,
# primaryLocation, locale, keyboard, network, backup) — only discovery-derived and explicitly-passed fields are refreshed.
#
# Usage: create-site.sh --name <N> [OPTIONS]
#
# Options:
#   --name N             REQUIRED. Neutral SITE CODE -> site.json .name (= the
#                        Proxmox cluster name; aligned at creation, informational
#                        afterwards — ADR-007d #426).
#   --organization ORG   Default organization/environment/zone name -> site.json
#                        .defaultEnvironment + .owner (default: --name).
#   --domain DOMAIN      Public domain (NOT written to site.json; per-environment).
#   --size SIZE          small|medium|large -> site.json .size: how big guests are
#                        installed (ADR-044). Default: kept from an existing
#                        site.json, else absent (= medium).
#   --branch NAME        Git branch to track (default: stable).
#   --upstream-git URL   Module-catalog git repo (default: codeberg.org/TAPPaaS/TAPPaaS).
#   --email EMAIL        Installer/admin email (default: Proxmox root@pam / existing).
#   --primary-node FQDN  Primary node FQDN for cluster discovery (default: tappaas1).
#   --schedule FREQ      Update frequency: monthly|weekly|daily|none (default: daily).
#   --weekday DAY        Weekday for weekly/monthly updates (default: Tuesday).
#   --hour H             Hour of day 0-23 (default: 2).
#   --config-dir DIR     Config directory (default: ${TAPPAAS_CONFIG:-/home/tappaas/config}).
#   --force              Overwrite an existing site.json.
#   -h, --help           Show this help and exit.
#
# Exit codes: 0 = success; 1 = error / validation failure.
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Logging — reuse common-install-routines.sh when present
# ---------------------------------------------------------------------------
if ! declare -F info >/dev/null 2>&1; then
    if [[ -f "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" ]]; then
        # shellcheck source=/dev/null
        . "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
    else
        : "${YW:=$'\033[33m'}"
        : "${BL:=$'\033[36m'}"
        : "${RD:=$'\033[01;31m'}"
        : "${BGN:=$'\033[4;92m'}"
        : "${GN:=$'\033[1;92m'}"
        : "${DGN:=$'\033[32m'}"
        : "${CL:=$'\033[m'}"
        info()  { echo -e "${DGN}[Info]${CL} $*"; }
        debug() { [[ "${TAPPAAS_DEBUG:-0}" == 1 ]] || return 0; echo -e "${BL}[Debug]${CL} $*"; }
        warn()  { echo -e "${YW}[Warning]${CL} $*"; }
        error() { echo -e "${RD}[Error]${CL} $*" >&2; }
        die()   { error "$*"; exit 1; }
    fi
fi

command -v jq  >/dev/null 2>&1 || die "jq is required but not installed."
command -v ssh >/dev/null 2>&1 || die "ssh is required but not installed."

# ---------------------------------------------------------------------------
# Locate self + schema (create-site.sh is symlinked into /home/tappaas/bin).
# ---------------------------------------------------------------------------
_SELF="$(readlink -f "${BASH_SOURCE[0]}")"
HERE="$(cd "$(dirname "${_SELF}")" && pwd)"
# manager/site-manager -> manager -> tappaas-cicd -> foundation
FOUNDATION_DIR="$(cd "${HERE}/../../.." && pwd)"
SCHEMA_DIR="${SCHEMA_DIR:-${FOUNDATION_DIR}/schemas}"
VALIDATE_SITE="${HERE}/validate-site.sh"

MGMT="mgmt"

# Defaults (overridable by flags)
CONFIG_DIR="${TAPPAAS_CONFIG:-/home/tappaas/config}"
NAME=""
ORG=""               # default organization/environment/zone name (default: NAME)
DOMAIN=""            # accepted, NOT written to site.json (per-environment)
SIZE=""              # small|medium|large; empty keeps the existing value (ADR-044)
BRANCH="stable"
# Default: where the checkout was cloned from (bootstrap may install from a fork).
UPSTREAM_GIT="$(git -C /home/tappaas/TAPPaaS remote get-url origin 2>/dev/null || true)"
UPSTREAM_GIT="${UPSTREAM_GIT#https://}"; UPSTREAM_GIT="${UPSTREAM_GIT%.git}"
[[ "$UPSTREAM_GIT" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || UPSTREAM_GIT="codeberg.org/TAPPaaS/TAPPaaS"
EMAIL=""
PRIMARY_NODE_OVERRIDE=""
UPDATE_SCHEDULE="daily"
UPDATE_WEEKDAY="Tuesday"
UPDATE_HOUR="2"
FORCE=false

# Track explicitly-set flags (so existing values are preserved otherwise)
_set_branch=false _set_upstream=false _set_email=false
_set_schedule=false _set_weekday=false _set_hour=false _set_org=false

usage() {
    sed -n '2,81p' "$_SELF" | sed 's/^# \{0,1\}//'
}

# ---------------------------------------------------------------------------
# Cleanup trap — remove any tmp file we created
# ---------------------------------------------------------------------------
TMP_SITE=""
cleanup() {
    [[ -n "${TMP_SITE:-}" && -f "${TMP_SITE}" ]] && rm -f -- "${TMP_SITE}"
    return 0
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --name)
                [[ -n "${2:-}" ]] || die "--name requires a value"
                NAME="$2"; shift 2 ;;
            --organization|--org)
                [[ -n "${2:-}" ]] || die "--organization requires a value"
                ORG="$2"; _set_org=true; shift 2 ;;
            --domain)
                [[ -n "${2:-}" ]] || die "--domain requires a value"
                DOMAIN="$2"; shift 2 ;;
            --size)
                case "${2:-}" in small|medium|large) ;; *) die "--size must be small, medium or large" ;; esac
                SIZE="$2"; shift 2 ;;
            --branch)
                [[ -n "${2:-}" ]] || die "--branch requires a value"
                BRANCH="$2"; _set_branch=true; shift 2 ;;
            --upstream-git)
                [[ -n "${2:-}" ]] || die "--upstream-git requires a value"
                UPSTREAM_GIT="$2"; _set_upstream=true; shift 2 ;;
            --email)
                [[ -n "${2:-}" ]] || die "--email requires a value"
                EMAIL="$2"; _set_email=true; shift 2 ;;
            --primary-node)
                [[ -n "${2:-}" ]] || die "--primary-node requires a value"
                PRIMARY_NODE_OVERRIDE="$2"; shift 2 ;;
            --schedule)
                [[ -n "${2:-}" ]] || die "--schedule requires a value"
                UPDATE_SCHEDULE="$2"; _set_schedule=true; shift 2 ;;
            --weekday)
                [[ -n "${2:-}" ]] || die "--weekday requires a value"
                UPDATE_WEEKDAY="$2"; _set_weekday=true; shift 2 ;;
            --hour)
                [[ -n "${2:-}" ]] || die "--hour requires a value"
                UPDATE_HOUR="$2"; _set_hour=true; shift 2 ;;
            --config-dir)
                [[ -n "${2:-}" ]] || die "--config-dir requires a path argument"
                CONFIG_DIR="$2"; shift 2 ;;
            --force) FORCE=true; shift ;;
            -*) die "Unknown option: $1. Use --help for usage." ;;
            *)  die "Unexpected argument: $1. Use --help for usage." ;;
        esac
    done

    [[ -n "$NAME" ]] || { error "--name <N> is required."; usage; exit 1; }
    # name must satisfy site-fields.json .name pattern ^[A-Za-z0-9_.-]+$
    [[ "$NAME" =~ ^[A-Za-z0-9_.-]+$ ]] || die "--name '${NAME}' invalid (must match ^[A-Za-z0-9_.-]+\$)."

    # ORG defaults to the site code when --organization is omitted (single-name
    # install; org == site). It names the default environment + its zone, so it
    # must satisfy the zone/environment slug ^[a-z][a-z0-9-]*$.
    [[ -n "$ORG" ]] || ORG="$NAME"
    [[ "$ORG" =~ ^[a-z][a-z0-9-]*$ ]] \
        || die "--organization '${ORG}' invalid (lowercase letters/digits/hyphen, must start with a letter)."
}

# ---------------------------------------------------------------------------
# Validation of schedule inputs
# ---------------------------------------------------------------------------
validate_inputs() {
    case "$UPDATE_SCHEDULE" in
        monthly|weekly|daily|none) ;;
        *) die "Invalid --schedule: '$UPDATE_SCHEDULE'. Must be one of: monthly, weekly, daily, none" ;;
    esac
    case "$UPDATE_WEEKDAY" in
        Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday|null) ;;
        *) die "Invalid --weekday: '$UPDATE_WEEKDAY'." ;;
    esac
    if ! [[ "$UPDATE_HOUR" =~ ^[0-9]+$ ]] || (( UPDATE_HOUR < 0 || UPDATE_HOUR > 23 )); then
        die "Invalid --hour: '$UPDATE_HOUR'. Must be an integer between 0 and 23."
    fi
    if [[ -n "$EMAIL" && "$EMAIL" != CHANGE* ]] \
       && ! [[ "$EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
        warn "Email '$EMAIL' may not be in a valid format."
    fi
}

# ---------------------------------------------------------------------------
# System-fact derivation (timezone / keyboard / country / locale).
#
# THE FIRST NODE IS THE MASTER (#408). Country, keyboard and timezone are
# answered by the operator exactly once — on the first Proxmox install — and
# that node is the only place those answers exist. Deriving them from the
# mothership instead reads a NixOS template's clock, which is how a Danish site
# came to record NL / Europe/Amsterdam while tappaas1 said DK / Europe/Copenhagen
# and every node PXE-installed afterwards inherited the wrong values.
#
# The node holds the timezone (timedatectl), the keyboard (XKBLAYOUT) and the
# locale (LANG). It does NOT hold the country: the installer asks for it, uses it
# for the mirror, and stores it nowhere — so country stays derived from the
# timezone, which is the same answer by another route.
#
# Local detection remains the fallback for a node that cannot be reached, so
# `site add` still works before ssh to the node is possible.
# ---------------------------------------------------------------------------
NODE_TZ="" NODE_KEYBOARD="" NODE_LOCALE=""
detect_from_node() {
    local node="$1" out
    [[ -n "$node" ]] || return 0
    out=$(ssh -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=accept-new "root@${node}" \
        'timedatectl show -p Timezone --value 2>/dev/null; . /etc/default/keyboard 2>/dev/null && printf "%s\n" "${XKBLAYOUT:-}"; . /etc/default/locale 2>/dev/null && printf "%s\n" "${LANG:-}"' 2>/dev/null) || return 0
    NODE_TZ="$(sed -n 1p <<<"$out")"
    NODE_KEYBOARD="$(sed -n 2p <<<"$out")"
    NODE_LOCALE="$(sed -n 3p <<<"$out")"
    NODE_LOCALE="${NODE_LOCALE%%.*}"
    [[ -n "${NODE_TZ}${NODE_KEYBOARD}${NODE_LOCALE}" ]] \
        && debug "  Master data from ${node}: tz=${NODE_TZ:-?} keyboard=${NODE_KEYBOARD:-?} locale=${NODE_LOCALE:-?}"
    return 0
}

detect_timezone() {
    local tz=""
    if command -v timedatectl >/dev/null 2>&1; then
        tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
    fi
    if [[ -z "$tz" && -L /etc/localtime ]]; then
        local target
        target="$(readlink -f /etc/localtime 2>/dev/null || true)"
        tz="${target#*/zoneinfo/}"
        [[ "$tz" == "$target" ]] && tz=""
    fi
    if [[ -z "$tz" && -f /etc/timezone ]]; then
        tz="$(tr -d '[:space:]' < /etc/timezone 2>/dev/null || true)"
    fi
    [[ -n "$tz" ]] || tz="Europe/Amsterdam"
    printf '%s' "$tz"
}

# The node's answer, else this machine's. Same shape for each fact.
master_timezone() { [[ -n "$NODE_TZ" ]] && { printf '%s' "$NODE_TZ"; return; }; detect_timezone; }
master_locale()   { [[ -n "$NODE_LOCALE" ]] && { printf '%s' "$NODE_LOCALE"; return; }; detect_locale; }
master_keyboard() { printf '%s' "$NODE_KEYBOARD"; }

# A location's name from the site code (ADR-036 D1): lower-case, words joined
# by '-', starting with a letter — the rule lib/ts locations.ts locationName
# keeps (a site code is ASCII, so no letter needs transliterating).
location_name() {
    local n
    n="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
    [[ -n "$n" ]] || n="site"
    [[ "$n" =~ ^[a-z] ]] || n="loc-${n}"
    printf '%s' "${n:0:63}"
}

country_from_timezone() {
    case "$1" in
        Europe/Amsterdam) echo "NL" ;;
        Europe/Copenhagen) echo "DK" ;;
        Europe/Berlin) echo "DE" ;;
        Europe/Brussels) echo "BE" ;;
        Europe/Paris) echo "FR" ;;
        Europe/London) echo "GB" ;;
        Europe/Madrid) echo "ES" ;;
        Europe/Rome) echo "IT" ;;
        America/*) echo "US" ;;
        *) echo "NL" ;;
    esac
}

detect_locale() {
    local loc=""
    if command -v localectl >/dev/null 2>&1; then
        loc="$(localectl status 2>/dev/null | sed -n 's/.*LANG=\([^ ]*\).*/\1/p' | head -1 || true)"
    fi
    [[ -z "$loc" ]] && loc="${LANG:-}"
    loc="${loc%%.*}"
    case "$loc" in ""|C|POSIX) loc="en_US" ;; esac
    printf '%s' "$loc"
}

# ---------------------------------------------------------------------------
# Discover admin email from the primary Proxmox node's root@pam user.cfg.
# (Only used when neither --email nor an existing site.json email is present.)
# ---------------------------------------------------------------------------
DISCOVERED_EMAIL=""
discover_node_email() {
    local primary_node="$1"
    local user_cfg
    user_cfg=$(ssh -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=accept-new "root@${primary_node}" \
        "grep '^user:root@pam:' /etc/pve/user.cfg 2>/dev/null" 2>/dev/null || true)
    if [[ -n "$user_cfg" ]]; then
        local pve_email
        pve_email=$(echo "$user_cfg" | cut -d: -f7)
        if [[ -n "$pve_email" && "$pve_email" == *@* ]]; then
            DISCOVERED_EMAIL="$pve_email"
            debug "  Discovered email from Proxmox user.cfg: ${DISCOVERED_EMAIL}"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Read existing site.json so a --force re-run preserves operator-set fields.
# ---------------------------------------------------------------------------
EXISTING_SITE=""          # whole existing site.json (compact), or ""
EXISTING_REPOS="[]"
EXISTING_EMAIL=""
EXISTING_PRIMARY_NODE=""
read_existing_site() {
    if [[ -f "$SITE_FILE" ]] && jq empty "$SITE_FILE" 2>/dev/null; then
        EXISTING_SITE="$(jq -c '.' "$SITE_FILE")"
        EXISTING_REPOS="$(jq -c '.repositories // []' "$SITE_FILE")"
        EXISTING_EMAIL="$(jq -r '.email // ""' "$SITE_FILE")"
        EXISTING_PRIMARY_NODE="$(site_primary_node)"
        return 0
    fi
    return 1
}

# The first of the cluster's nodes (their pvehost instances beside site.json):
# the node discovery asks, as it was when the site was made. "" before any.
site_primary_node() {
    if ! declare -F tappaas_cluster_nodes >/dev/null 2>&1; then
        local _cnl
        for _cnl in "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../lib/cluster-nodes.sh" \
                    /home/tappaas/bin/cluster-nodes.sh; do
            # shellcheck source=/dev/null
            [[ -r "${_cnl}" ]] && { . "${_cnl}"; break; }
        done
    fi
    declare -F tappaas_cluster_nodes >/dev/null 2>&1 || return 0
    tappaas_cluster_nodes "$(dirname "$SITE_FILE")" 2>/dev/null | head -1
}

# ---------------------------------------------------------------------------
# Cluster discovery — the node list (replicates create-configuration.sh) and,
# from the primary node, the email and locale. The nodes are not written here:
# each becomes its pvehost instance, with the zpools it carries as its
# storagePools, when the cluster update registers it.
# ---------------------------------------------------------------------------
NODES=()
discover_cluster() {
    debug "Discovering Proxmox cluster nodes..."

    local primary_node
    if [[ -n "$PRIMARY_NODE_OVERRIDE" ]]; then
        primary_node="$PRIMARY_NODE_OVERRIDE"
    elif [[ -n "${EXISTING_PRIMARY_NODE:-}" ]]; then
        primary_node="${EXISTING_PRIMARY_NODE}.${MGMT}.internal"
    else
        primary_node="tappaas1.${MGMT}.internal"
    fi
    debug "  Primary node for discovery: ${primary_node}"

    # Email discovery (only if still unknown) from the primary node.
    if [[ -z "$EMAIL" && -z "$EXISTING_EMAIL" ]]; then
        discover_node_email "$primary_node"
    fi

    # The same node is the master for country/keyboard/timezone (#408).
    detect_from_node "$primary_node"

    # Node list via pvesh JSON API (most reliable).
    local cluster_nodes=""
    cluster_nodes=$(ssh -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=accept-new "root@${primary_node}" \
        "pvesh get /cluster/status --output-format=json 2>/dev/null | jq -r '[.[] | select(.type==\"node\")] | sort_by(.nodeid) | .[].name' | grep -v '^null$'" 2>/dev/null || true)

    # Fallback: pvecm nodes text parsing (handles the Qdevice/local layouts).
    if [[ -z "$cluster_nodes" ]]; then
        debug "  Falling back to pvecm nodes..."
        cluster_nodes=$(ssh -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=accept-new "root@${primary_node}" \
            "pvecm nodes 2>/dev/null" 2>/dev/null | awk '
                /Name/ { for (i=1; i<=NF; i++) if ($i == "Name") name_col=i; next }
                /^[[:space:]]*[0-9]/ && name_col { print $name_col }
            ' | sed 's/ *(local)$//' || true)
    fi

    if [[ -z "$cluster_nodes" ]]; then
        warn "Could not discover cluster nodes (cluster unreachable?)."
        return 0
    fi

    # One line: the node list is newline-separated, and every line after the
    # first would otherwise print without its [Info] label.
    debug "  Found nodes: $(tr '\n' ' ' <<< "${cluster_nodes}" | sed 's/ *$//')"

    for node in $cluster_nodes; do
        if [[ ! "$node" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]]; then
            warn "Skipping invalid node name: '$node'"
            continue
        fi
        NODES+=("$node")
    done

    debug "  Total nodes: ${#NODES[@]}"
}

# ---------------------------------------------------------------------------
# Resolve TAPPaaS version from git (same approach as create-configuration.sh).
# ---------------------------------------------------------------------------
resolve_version() {
    local v=""
    # 1. Preserve an existing schema-valid version — a --force refresh must NOT
    #    regress an operator-set / migration-sanitized version (only N.N[.N] is
    #    honoured). This is what makes create-site.sh --force safe to re-run to
    #    refresh discovery-derived fields (e.g. storagePools) on a migrated site.
    if [[ -n "${SITE_FILE:-}" && -f "$SITE_FILE" ]]; then
        v="$(jq -r '.version // empty' "$SITE_FILE" 2>/dev/null || true)"
        if [[ "$v" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
            printf '%s' "$v"; return 0
        fi
    fi
    # 2. Newest NUMERIC git tag only. `git describe --tags` returns ANY latest
    #    tag — the repo also carries non-version tags (e.g. "nixos-template-v1.3")
    #    that would produce a schema-invalid version. Match N.N[.N] (strip 'v').
    v=""
    if [[ -d "/home/tappaas/TAPPaaS/.git" ]]; then
        v="$(git -C /home/tappaas/TAPPaaS tag --list --sort=-v:refname 2>/dev/null \
             | grep -E '^v?[0-9]+\.[0-9]+(\.[0-9]+)?$' | head -1 | sed 's/^v//' || true)"
    fi
    # 3. Sane default.
    [[ -n "$v" ]] || v="1.0"
    printf '%s' "$v"
}

# ---------------------------------------------------------------------------
# Build the updateSchedule object (ADR-017 D7; the triple was migration 0003).
#
# A new site is written in TODAY's shape, which is what lets install.sh stamp
# 0003 as `baseline` instead of running it (ADR-025 D4). Writing the old triple
# here would hand every fresh site a migration that its own installer has just
# recorded as already applied.
#
# `weekday` is present only where a reader honours it: under `daily` and `none`
# it was always inert, and carrying it was how a site came to believe in a
# weekly update it was not getting.
# ---------------------------------------------------------------------------
build_schedule_json() {
    case "$UPDATE_SCHEDULE" in
        none)  printf '{"frequency": "none"}' ;;
        daily) printf '{"frequency": "daily", "hour": %s}' "$UPDATE_HOUR" ;;
        *)     printf '{"frequency": "%s", "weekday": "%s", "hour": %s}' \
                      "$UPDATE_SCHEDULE" "$UPDATE_WEEKDAY" "$UPDATE_HOUR" ;;
    esac
}

# ---------------------------------------------------------------------------
# Build repositories[] — preserve existing operator-set repos, else default to
# the live TAPPaaS catalog entry (same shape as live site.json .repositories).
# ---------------------------------------------------------------------------
build_repos_json() {
    if [[ -n "$EXISTING_SITE" && "$EXISTING_REPOS" != "[]" ]]; then
        # Keep existing repos; refresh first repo's branch/url only when the
        # operator explicitly passed --branch / --upstream-git.
        jq -c \
            --arg url "$UPSTREAM_GIT" --arg branch "$BRANCH" \
            --argjson setUrl "$_set_upstream" \
            --argjson setBranch "$_set_branch" \
            'if length == 0 then .
             else
               (.[0].url    = (if $setUrl    then $url    else (.[0].url    // $url)    end))
               | (.[0].branch = (if $setBranch then $branch else (.[0].branch // $branch) end))
             end' <<<"$EXISTING_REPOS"
    else
        jq -nc --arg url "$UPSTREAM_GIT" --arg branch "$BRANCH" \
            '[{name: "TAPPaaS", url: $url, branch: $branch, path: "/home/tappaas/TAPPaaS", managed: "full", catalog: "src/module-catalog.json"}]'
    fi
}

# ---------------------------------------------------------------------------
# ADR-033 D5: the TAPPaaS repository's signer fingerprints. bootstrap.sh verified
# the release it installed against the fingerprints published in INSTALL.md and
# left them in config/.trust/TAPPaaS.signers.json; they go into the TAPPaaS
# entry's trust here unless that entry already has some. Whichever they are, at
# least one must be a key the checkout lists: site.json is never written with
# fingerprints that do not hold. Messages go to stderr — stdout is the JSON.
# ---------------------------------------------------------------------------
apply_tappaas_anchor() {
    local repos="$1" f="${CONFIG_DIR}/.trust/TAPPaaS.signers.json" anchor path fps listed fp signers
    if [[ -r "$f" ]] && jq -e '(.signers | type) == "array" and (.signers | length) > 0' "$f" >/dev/null 2>&1; then
        repos="$(jq -c --slurpfile a "$f" \
            'map(if .name == "TAPPaaS" and (.trust == null) then .trust = $a[0] else . end)' <<<"$repos")"
    fi
    anchor="$(jq -c '.[] | select(.name == "TAPPaaS") | .trust // empty' <<<"$repos")"
    if [[ -z "$anchor" ]]; then printf '%s\n' "$repos"; return 0; fi
    path="$(jq -r '.[] | select(.name == "TAPPaaS") | .path // empty' <<<"$repos")"
    if [[ ! -d "${path}/.git" ]]; then
        warn "TAPPaaS checkout not found at ${path:-?} — its trust anchor is kept but not checked" >&2
        printf '%s\n' "$repos"; return 0
    fi
    fps="$(jq -r '(.signers // [.signer // empty]) | join(" ")' <<<"$anchor")"
    # shellcheck source=../../lib/verify-repo.sh
    declare -F verify_signers_fingerprints >/dev/null 2>&1 || . "${HERE}/../../lib/verify-repo.sh"
    signers="$(mktemp)"
    verify_signers_at "$path" HEAD "$signers" || true
    listed="$(verify_signers_fingerprints "$signers")"; rm -f "$signers"
    for fp in $fps; do
        if grep -qxF "$fp" <<<"$listed"; then
            info "TAPPaaS signers: ${fps} — ${fp} is a key the checkout lists" >&2
            printf '%s\n' "$repos"; return 0
        fi
    done
    die "TAPPaaS signer fingerprints do not hold: none of ${fps} is a key ${path} lists in .tappaas/allowed_signers"
}

# ---------------------------------------------------------------------------
# A fresh site's DNS blocklists: hgz013 (Mini: the full hgz011 needs over 2 GB
# free on the firewall) for home and guest, limited to the ones
# zones.json declares when it is there already (a zone the blocklists name must
# exist, or the network update refuses the entry). Neither: no blocklists.
# ---------------------------------------------------------------------------
default_dns_blocklists() {
    local zones_file="${CONFIG_DIR}/zones.json" zones='["home","guest"]'
    if [[ -f "${zones_file}" ]]; then
        zones="$(jq -c '[("home", "guest") as $z | select(has($z)) | $z]' "${zones_file}" 2>/dev/null)" \
            || zones='["home","guest"]'
    fi
    jq -cn --argjson z "${zones}" 'if ($z | length) == 0 then null else {lists: ["hgz013"], zones: $z, allow: []} end'
}

# ---------------------------------------------------------------------------
# Build and write site.json.
# ---------------------------------------------------------------------------
build_and_write_site() {
    debug "Generating site.json..."

    local tz country locale keyboard version schedule_json repos_json email
    tz="$(master_timezone)"
    country="$(country_from_timezone "$tz")"
    locale="$(master_locale)"
    keyboard="$(master_keyboard)"
    version="$(resolve_version)"
    schedule_json="$(build_schedule_json)"
    # A retired hardware block migration 0022 has not moved yet stays as it is:
    # its storagePools are the nodes' until the migration puts them on their
    # pvehost instances.
    local hardware_json=null
    [[ -n "${EXISTING_SITE}" ]] && hardware_json="$(jq -c '.hardware // null' <<<"${EXISTING_SITE}")"
    repos_json="$(build_repos_json)"
    repos_json="$(apply_tappaas_anchor "$repos_json")"

    # Email precedence: explicit --email > existing site.json > Proxmox-discovered > "".
    if [[ -n "$EMAIL" ]]; then
        email="$EMAIL"
    elif [[ -n "$EXISTING_EMAIL" ]]; then
        email="$EXISTING_EMAIL"
    elif [[ -n "$DISCOVERED_EMAIL" ]]; then
        email="$DISCOVERED_EMAIL"
    else
        email=""
    fi

    # Preserved-from-existing operator fields (defaults on fresh install).
    # Note: use a real fallback var, NOT bash "${X:-{}}" — that expansion appends
    # a stray literal '}' (bash parses ${X:-{} + }) and breaks the jq input.
    local existing="${EXISTING_SITE:-}"
    [[ -n "$existing" ]] || existing='{}'
    local automaticReboot ipv6 channel snapshotRetention owner displayName backup network defaultEnvironment
    local locations primary locale_v keyboard_v
    automaticReboot="$(jq -r 'if .automaticReboot != null then (.automaticReboot|tostring) else "true" end' <<<"$existing")"
    # #149: whether the site supports IPv6 — an operator's statement, kept; absent is false.
    ipv6="$(jq -r 'if .ipv6 == true then "true" else "false" end' <<<"$existing")"
    # ADR-028 D9: the release channel is the operator's choice of risk — kept, as
    # dropping it would silently move an unstable/staging site to production.
    # Absent stays absent (the schema default is production).
    channel="$(jq -c '.channel // null' <<<"$existing")"
    # ADR-044: the site's size — the flag, else what the site already says, else
    # absent (medium). Kept on a re-run like the channel.
    local size_v
    if [[ -n "${SIZE}" ]]; then size_v="\"${SIZE}\""; else size_v="$(jq -c '.size // null' <<<"$existing")"; fi
    snapshotRetention="$(jq -r 'if .snapshotRetention != null then (.snapshotRetention|tostring) else "5" end' <<<"$existing")"
    # DNS blocklists: a fresh site starts with one threat-only list, kept by its
    # publisher, for the people's zones (never the service zones, where a false
    # positive breaks a module's downloads). An existing site keeps what it says,
    # absent included: an update never turns blocking on.
    local blocklists
    if [[ -n "${EXISTING_SITE}" ]]; then
        blocklists="$(jq -c '.dnsBlocklists // null' <<<"$existing")"
    else
        blocklists="$(default_dns_blocklists)"
    fi
    # defaultEnvironment / owner both key on the ORG (the default
    # organization/environment/zone), decoupled from the site code (#426). An
    # explicit --organization overrides; otherwise an existing value is preserved
    # (EMPTY treated as unset so a --force re-run heals a migrated site.json), and
    # a fresh install falls back to ORG (== NAME when --organization is omitted).
    defaultEnvironment="$(jq -r --arg o "$ORG" --argjson set "$_set_org" \
        'if $set then $o elif (.defaultEnvironment // "") != "" then .defaultEnvironment else $o end' <<<"$existing")"
    owner="$(jq -r --arg o "$ORG" --argjson set "$_set_org" \
        'if $set then $o elif (.owner // "") != "" then .owner else $o end' <<<"$existing")"
    displayName="$(jq -r --arg n "$NAME" '.displayName // $n' <<<"$existing")"
    backup="$(jq -c '.backup // null' <<<"$existing")"
    network="$(jq -c '.network // {isp: null, publicIp: "auto"}' <<<"$existing")"
    # The site's place (ADR-036 D1): the primary location holds the country and
    # the timezone; locale and keyboard are site-wide. The operator's values win,
    # and a fact the site never recorded is filled from the master (#408) — so a
    # --force re-run heals a site.json that lacks one without overwriting anything
    # deliberately set. A site.json with the retired location is migration 0019's.
    if jq -e 'has("location") and (has("locations") | not)' <<<"$existing" >/dev/null 2>&1; then
        die "site.json still has the retired location — run run-migrations.sh (migration 0019 moves it into locations), then re-run with --force."
    fi
    primary="$(jq -r '.primaryLocation // empty' <<<"$existing")"
    [[ -n "$primary" ]] || primary="$(location_name "$NAME")"
    locations="$(jq -c --arg n "$primary" --arg c "$country" --arg t "$tz" \
        '(.locations // {}) as $all | $all + {($n): ({country: $c, timezone: $t} + ($all[$n] // {}))}' <<<"$existing")"
    locale_v="$(jq -r --arg l "$locale" '.locale // $l' <<<"$existing")"
    keyboard_v="$(jq -r --arg k "$keyboard" '.keyboard // $k' <<<"$existing")"

    # Recorded values are the operator's and are never overwritten — but a site
    # that disagrees with its own master is worth saying out loud, because every
    # node installed from site.json inherits what is recorded here (#408).
    if [[ -n "${NODE_TZ}${NODE_KEYBOARD}" ]]; then
        local _have_tz
        _have_tz="$(jq -r --arg n "$primary" '.[$n].timezone // ""' <<<"$locations")"
        if [[ -n "$NODE_TZ" && -n "$_have_tz" && "$NODE_TZ" != "$_have_tz" ]]; then
            warn "  site.json says timezone ${_have_tz}, the master node says ${NODE_TZ}"
            warn "    keep it, or adopt the master: site-manager location modify ${primary} --timezone ${NODE_TZ} --country $(country_from_timezone "$NODE_TZ")"
        fi
        if [[ -n "$NODE_KEYBOARD" && -n "$keyboard_v" && "$NODE_KEYBOARD" != "$keyboard_v" ]]; then
            warn "  site.json says keyboard ${keyboard_v}, the master node says ${NODE_KEYBOARD}"
            warn "    keep it, or adopt the master: site-manager site modify --keyboard ${NODE_KEYBOARD}"
        fi
    fi

    mkdir -p "$CONFIG_DIR"
    TMP_SITE="$(mktemp "${SITE_FILE}.XXXXXX")"

    jq -n \
        --arg name "$NAME" \
        --arg defaultEnvironment "$defaultEnvironment" \
        --arg displayName "$displayName" \
        --arg owner "$owner" \
        --arg email "$email" \
        --arg version "$version" \
        --argjson locations "$locations" \
        --arg primary "$primary" \
        --arg locale "$locale_v" \
        --arg keyboard "$keyboard_v" \
        --argjson network "$network" \
        --argjson hardware "${hardware_json}" \
        --argjson backup "$backup" \
        --argjson updateSchedule "$schedule_json" \
        --argjson automaticReboot "$automaticReboot" \
        --argjson ipv6 "$ipv6" \
        --argjson channel "$channel" \
        --argjson size "$size_v" \
        --argjson snapshotRetention "$snapshotRetention" \
        --argjson blocklists "$blocklists" \
        --argjson repositories "$repos_json" \
        '{
            name: $name,
            defaultEnvironment: $defaultEnvironment,
            displayName: $displayName,
            owner: $owner,
            email: $email,
            version: $version,
            locations: $locations,
            primaryLocation: $primary,
            locale: $locale,
            network: $network,
            backup: $backup,
            updateSchedule: $updateSchedule,
            automaticReboot: $automaticReboot,
            ipv6: $ipv6,
            snapshotRetention: $snapshotRetention,
            repositories: $repositories
         } + (if $keyboard == "" then {} else {keyboard: $keyboard} end)
           + (if $channel == null then {} else {channel: $channel} end)
           + (if $size == null then {} else {size: $size} end)
           + (if $hardware == null then {} else {hardware: $hardware} end)
           + (if $blocklists == null then {} else {dnsBlocklists: $blocklists} end)' > "$TMP_SITE"

    jq empty "$TMP_SITE" >/dev/null 2>&1 || die "Generated site.json is invalid JSON."

    mv "$TMP_SITE" "$SITE_FILE"
    TMP_SITE=""
    debug "site.json written: ${SITE_FILE}"
}

# ---------------------------------------------------------------------------
# Post-write validation against site-fields.json via validate-site.sh.
# ---------------------------------------------------------------------------
run_validation() {
    [[ -x "$VALIDATE_SITE" ]] || { warn "validate-site.sh not found/executable — skipping validation."; return 0; }
    debug "Validating site.json against site-fields.json..."
    if ! "$VALIDATE_SITE" --schema-dir "$SCHEMA_DIR" --quiet "$SITE_FILE"; then
        die "site.json failed schema validation (see errors above)."
    fi
    debug "site.json passed schema validation."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"
    validate_inputs

    CONFIG_DIR="${CONFIG_DIR%/}"
    SITE_FILE="${CONFIG_DIR}/site.json"

    # Idempotency guard.
    if [[ -f "$SITE_FILE" && "$FORCE" != "true" ]]; then
        die "site.json already exists at ${SITE_FILE} — refusing to overwrite (use --force)."
    fi

    read_existing_site || true

    [[ -n "$DOMAIN" ]] && debug "  --domain '${DOMAIN}' accepted but NOT written to site.json (per-environment)."

    discover_cluster
    build_and_write_site
    run_validation

    info "${GN:-}✓${CL:-} site.json created — site code '${NAME}', default org/environment '${ORG}' (${#NODES[@]} node(s) discovered)."
    debug "Next steps: review ${SITE_FILE}; create the mgmt + '${ORG}' environments (environment-manager add) with domain '${DOMAIN:-<set later>}'."
}

# Sourceable for tests: TAPPAAS_CREATE_SITE_LIB=1 loads the helpers
# (detect_from_node, the master_* accessors, country_from_timezone) without
# creating a site.
[[ "${TAPPAAS_CREATE_SITE_LIB:-0}" == "1" ]] || main "$@"
