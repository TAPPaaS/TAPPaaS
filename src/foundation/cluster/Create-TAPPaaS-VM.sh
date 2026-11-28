#!/usr/bin/env bash

# Copyright (c) 2025 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.
#
# This file incorporates work covered by the following copyright and permission notice:
# Copyright (c) 2021-2025 community-scripts ORG
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
#

# This script creates a VM on Proxmox for TAPPaaS usage.
# Supports NixOS, Debian/Ubuntu and Windows Server VMs.
#
# Usage: bash Create-TAPPaaS-VM.sh name-of-VM  (name of VM will be used to reference the json config file in ~/tappaas/)

function error_handler() {
  local exit_code="$?"
  local line_number="$1"
  local command="$2"
  local error_message="${RD}[Error]${CL} in line ${RD}$line_number${CL}: exit code ${RD}$exit_code${CL}: while executing command ${YW}$command${CL}"
  echo -e "$error_message"
  if qm status $VMID &>/dev/null; then
     qm stop $VMID &>/dev/null
     qm destroy $VMID &>/dev/null
  fi
  local ds="${STORAGE_DATASET:-${STORAGE:-}}"
  if [ -n "$ds" ] && zfs list "$ds/vm-$VMID-disk-0" &>/dev/null; then
    zfs destroy "$ds/vm-$VMID-disk-0"
  fi
  if [ -n "$ds" ] && zfs list "$ds/vm-$VMID-disk-1" &>/dev/null; then
    zfs destroy "$ds/vm-$VMID-disk-1"
  fi
}

function cleanup() {
  popd >/dev/null
  rm -rf $TEMP_DIR
}

function info() {
  local msg="$1"
  echo -e "${DGN}[Info]${CL} ${msg}"
}

function warn() {
  local msg="$1"
  echo -e "${YW}[Warning]${CL} ${msg}"
}

function error() { echo -e "${RD}[Error]${CL} $*" >&2; }

# info_n: an [Info] line that progress dots continue; the dots' owner ends it.
function info_n() { printf '%b' "${DGN}[Info]${CL} $* "; }

# fetch_dots <out> <url> — download quietly, a dot every 5 seconds on the line
# the caller started with info_n; curl's own meter is not shown.
function fetch_dots() {
  local out="$1" url="$2" pid rc=0
  curl -fsSL -o "$out" "$url" &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do printf '.'; sleep 5; done
  wait "$pid" || rc=$?
  printf '\n'
  return "$rc"
}

# [Debug] lines are silent unless TAPPAAS_DEBUG=1 (matches the platform convention).
function debug() { [[ "${TAPPAAS_DEBUG:-0}" -eq 1 ]] || return 0; echo -e "${BL}[Debug]${CL} $*"; }

# die: print an error and stop the build (#368). The image-prep paths below call
# this to fail loudly on a bad decompression or an empty/truncated disk image —
# without it a silently truncated zstd (the #368 symptom) imported a broken disk
# with no diagnostic. Disable the ERR trap first so the message isn't buried
# under error_handler's generic output (no VM/disk exists yet at call sites).
function die() { trap - ERR; error "$*"; exit 1; }

# >>> image-sha256 (ADR-033 D7)
# A downloaded image is checked by hash, never trusted by URL: the module JSON
# carries `imageSha256` next to `imageLocation` (release/bump-version.sh writes
# it), and the signed release tag covers the JSON. A pointer without one is
# warned about and used as before, so sites on older pointers keep working.
# Kept self-contained: this script runs on a node with no TAPPaaS libraries.
# scripts/test/test-image-hashes.sh exercises this block.

# image_sha256_want <value> — the expected hash as bare lowercase hex ('' if none).
function image_sha256_want() {
  local v
  v="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  printf '%s' "${v#sha256:}"
}

# image_sha256_of <file> — the file's SHA-256 as hex.
function image_sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# image_sha256_check <file> <expected> — 0 when it matches or none is recorded;
# on a mismatch the file is removed and the run stops before anything imports it.
function image_sha256_check() {
  local file="$1" want have
  want="$(image_sha256_want "$2")"
  if [[ -z "$want" ]]; then
    warn "No imageSha256 recorded for ${file##*/} — the download is used without a checksum check."
    return 0
  fi
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || die "imageSha256 '$2' is not a SHA-256 hash; refusing ${file##*/}."
  have="$(image_sha256_of "$file")"
  if [[ "$have" != "$want" ]]; then
    rm -f "$file"
    die "SHA-256 mismatch for ${file##*/}: expected ${want}, got ${have:-nothing}. The download was removed and not imported."
  fi
  info "SHA-256 verified: ${file##*/}"
}

# image_fetch <out> <image> <sha256> <location>... — download <image> into <out>
# from the first location that serves it with the recorded hash: imageLocation,
# then imageLocationFallback. A location that does not answer, answers an error
# or serves another file is reported and the next one is tried; the hash, not
# the host, is what is trusted. Without a recorded hash the first download is
# used, with a warning. When no location serves it, the run stops.
function image_fetch() {
  local out="$1" image="$2" raw="$3" want loc url have n=0
  shift 3
  want="$(image_sha256_want "$raw")"
  [[ -z "$want" || "$want" =~ ^[0-9a-f]{64}$ ]] || die "imageSha256 '${raw}' is not a SHA-256 hash; refusing ${image##*/}."
  for loc in "$@"; do
    [[ -n "$loc" ]] || continue
    n=$((n + 1))
    url="${loc%/}/${image#/}"
    (( n == 1 )) || info "Trying the next location for ${image##*/}"
    info_n "Downloading ${image##*/}: ${url}"
    if ! fetch_dots "$out" "$url"; then
      rm -f "$out"
      warn "Could not download ${url}"
      continue
    fi
    if [[ -z "$want" ]]; then
      warn "No imageSha256 recorded for ${image##*/} — the download is used without a checksum check."
      return 0
    fi
    have="$(image_sha256_of "$out")"
    if [[ "$have" == "$want" ]]; then
      info "SHA-256 verified: ${image##*/}"
      return 0
    fi
    rm -f "$out"
    warn "SHA-256 mismatch for ${url}: expected ${want}, got ${have:-nothing}. The download was removed and not imported."
  done
  (( n > 0 )) || die "No location to download ${image##*/} from: set imageLocation."
  die "${image##*/} could not be downloaded with the recorded SHA-256 from any location ($*)."
}
# <<< image-sha256

# The VM's Proxmox summary note (#764): the TAPPaaS turtle, the module's
# description, and three links — docs (tappaas.org; module pages under Stacks),
# code (the module's own directory when it comes from the TAPPaaS repo, else the
# repo) and issues. The old logo URL was dead (404) and "Discussions" pointed at
# GitHub, which the project has left.
# Size with width/height attributes: Proxmox's note sanitiser keeps those and
# drops every `style` attribute, so a styled size renders the 612x426 image
# full-size.
function create_vm_descriptions_html() {
  local TEXT="$1" SOURCE="${2:-}" REPO="https://codeberg.org/TAPPaaS/TAPPaaS" CODE
  CODE="${REPO}"
  if [[ "${SOURCE}" == */TAPPaaS/src/* ]]; then
    CODE="${REPO}/src/branch/stable/src/${SOURCE##*/TAPPaaS/src/}"
  fi
  DESCRIPTION_HTML=$(
    cat <<EOF
<div align='center'>
  <a href='https://tappaas.org' target='_blank' rel='noopener noreferrer'>
    <img src='https://tappaas.org/tappaas-icon.png' alt='TAPPaaS' width='60' height='42'/>
  </a>

  <h2 style='font-size: 24px; margin: 20px 0;'>$TEXT</h2>

  <span style='margin: 0 10px;'>
    <i class="fa fa-book fa-fw" style="color: #f5f5f5;"></i>
    <a href='https://tappaas.org' target='_blank' rel='noopener noreferrer' style='text-decoration: none; color: #00617f;'>docs</a>
  </span>
  <span style='margin: 0 10px;'>
    <i class="fa fa-code-fork fa-fw" style="color: #f5f5f5;"></i>
    <a href='${CODE}' target='_blank' rel='noopener noreferrer' style='text-decoration: none; color: #00617f;'>code</a>
  </span>
  <span style='margin: 0 10px;'>
    <i class="fa fa-exclamation-circle fa-fw" style="color: #f5f5f5;"></i>
    <a href='${REPO}/issues' target='_blank' rel='noopener noreferrer' style='text-decoration: none; color: #00617f;'>Issues</a>
  </span>
  <br>
  <br>
  A TAPPaaS configured VM
</div>
EOF
  )
}


YW=$(echo "\033[1;33m")    # Yellow
BL=$(echo "\033[36m")    # Cyan
RD=$(echo "\033[01;31m") # Red
BGN=$(echo "\033[4;92m") # Bright Green with underline
GN=$(echo "\033[1;92m")  # Green with bold
DGN=$(echo "\033[1;92m")   # Green
CL=$(echo "\033[m")      # Clear
BOLD=$(echo "\033[1m")   # Bold
#
# ok here we go
#

# The placement rules (ADR-037 D1): beside this script on a node, lib/ in the repo.
_sp_lib="$(dirname "$(readlink -f "$0")")/storage-placement.sh"
[ -r "${_sp_lib}" ] || _sp_lib="$(dirname "$(readlink -f "$0")")/lib/storage-placement.sh"
# shellcheck source=lib/storage-placement.sh
. "${_sp_lib}" || { echo "storage-placement.sh not found beside $0 — run the cluster update" >&2; exit 1; }

set -e
trap 'error_handler $LINENO "$BASH_COMMAND"' ERR
trap cleanup EXIT
# On disk, not in /tmp: Proxmox 9 keeps /tmp in memory (half of it), and an image
# unpacked there takes memory from the guests, or does not fit on a small node.
TEMP_DIR=$(mktemp -d -p /var/tmp tappaas-vm.XXXXXX)
pushd $TEMP_DIR >/dev/null

# test to see if the json config file exist
if [ -z "$1" ]; then
  echo -e "${RD}[Error]${CL} Missing required argument VMNAME."
  echo -e "Usage: bash TAPPaaS-NixOS-Cloning.sh <VMNAME>"
  echo -e "A JSON configuration file is expected to be located at: /root/tappaas/<VMNAME>.json"
  exit 1
fi
JSON_CONFIG="/root/tappaas/$1.json"
if [ ! -f "$JSON_CONFIG" ]; then
  echo -e "${RD}[Error]${CL} JSON configuration file not found: ${YW}$JSON_CONFIG${CL}"
  exit 1
fi
JSON=$(cat "$JSON_CONFIG")
ZONES=$(cat /root/tappaas/zones.json)

function get_config_value() {
  # Retrieves a configuration value from the module JSON.
  # Supports both flat (top-level) and Pattern-A (nested under .config."<module>:<service>") layouts.
  # Search order: top-level key first, then any nested config block.
  local key="$1"
  local default="$2"
  local value=""
  if echo "$JSON" | jq -e --arg K "$key" 'has($K)' >/dev/null ; then
    # Found at top level
    value=$(echo "$JSON" | jq -r --arg KEY "$key" '.[$KEY]')
  elif echo "$JSON" | jq -e --arg K "$key" '.config // {} | to_entries[] | select(.value | has($K))' >/dev/null 2>&1; then
    # Found in a nested config block (Pattern-A)
    value=$(echo "$JSON" | jq -r --arg K "$key" '[.config // {} | to_entries[] | select(.value | has($K)) | .value[$K]][0]')
  else
    # Key not found anywhere
    if [ -z "$default" ]; then
      echo -e "${RD}[Error]${CL} Missing required key '${YW}$key${CL}' in JSON configuration." >&2
      exit 1
    else
      value="$default"
    fi
  fi
  debug "     - $key has value: ${BGN}${value}" >&2
  echo -n "${value}"
  return 0
}

function get_vlan_value() {
  local key="$1"
  if ! echo "$ZONES" | jq -e --arg K "$key" 'has($K)' >/dev/null ; then
  # VLAN lacks the key
    echo -e "${RD}[Error]${CL} Missing required zone '${YW}$key${CL}' in \"zones.json\" configuration." >&2
    exit 1
  fi
  state=$(echo $ZONES | jq -r --arg KEY "$key" '.[$KEY].state')
  value=$(echo $ZONES | jq -r --arg KEY "$key" '.[$KEY].vlantag')
  if [ "$state" == "Inactive" ]; then
    echo -e "${RD}[Error]${CL} Zone '${YW}$key${CL}' in \"zones.json\" is not active. Current state: '${YW}$state${CL}'." >&2
    exit 1
  fi
  debug "     - $key has vlan value: ${BGN}${value}" >&2
  echo -n "${value}"
  return 0
}

function resolve_trunks() {
  # Converts a semicolon-separated list of zone names to their VLAN tags
  # e.g. "srv;private;iot;dmz" -> "210;310;410;610"
  # The sentinel "ALL" (or "*") expands to every Active/Mandatory zone that has
  # a VLAN tag — the firewall trunk uses this so new zones are picked up with no
  # config edit (matches vmnet_resolve_trunks used by the update flow).
  # Fails if a zone is not defined in zones.json, but only warns and skips if inactive.
  local zone_list="$1"
  local result=""
  if [[ "$zone_list" == "ALL" || "$zone_list" == "*" ]]; then
    echo "$ZONES" | jq -r '
      [ to_entries[]
        | select((.value.state == "Active" or .value.state == "Mandatory")
                 and ((.value.vlantag // 0) > 0))
        | .value.vlantag ]
      | sort | unique | map(tostring) | join(";")'
    return 0
  fi
  IFS=';' read -ra zone_names <<< "$zone_list"
  for zone_name in "${zone_names[@]}"; do
    if ! echo "$ZONES" | jq -e --arg K "$zone_name" 'has($K)' >/dev/null ; then
      echo -e "${RD}[Error]${CL} Trunk zone '${YW}$zone_name${CL}' is not defined in \"zones.json\"." >&2
      exit 1
    fi
    local state
    state=$(echo $ZONES | jq -r --arg KEY "$zone_name" '.[$KEY].state')
    # Allowlist (#211): only Active/Mandatory/Manual zones go on the trunk;
    # Inactive/Disabled and any future state are skipped. Manual zones are
    # kept on explicit lists (operator intent) but excluded from the ALL
    # sentinel above.
    case "$state" in
      Active|Mandatory|Manual) ;;
      *)
        echo -e "${YW}[WARN]${CL} Trunk zone '${YW}$zone_name${CL}' (state: '${YW}$state${CL}') is not trunkable, skipping." >&2
        continue
        ;;
    esac
    local tag
    tag=$(echo $ZONES | jq -r --arg KEY "$zone_name" '.[$KEY].vlantag')
    # Reject vlantag=0 (untagged is meaningless on a trunk list).
    if [ -z "$tag" ] || [ "$tag" -le 0 ] 2>/dev/null; then
      echo -e "${YW}[WARN]${CL} Trunk zone '${YW}$zone_name${CL}' has vlantag=${tag} (untagged), skipping." >&2
      continue
    fi
    debug "     - trunk $zone_name has vlan value: ${BGN}${tag}" >&2
    if [ -n "$result" ]; then
      result="${result};${tag}"
    else
      result="${tag}"
    fi
  done
  echo -n "${result}"
}

function zfs_recv_preflight() {
  # Pre-flight guard against poisoned-pool hangs (issue #308).
  #
  # A prior failed migration or receive can leave a D-state 'zfs recv' process
  # (uninterruptible — cannot be killed, only a reboot clears it) or an orphan
  # '@__migration__' snapshot on this (target) node. Any subsequent write into
  # the poisoned pool then hangs indefinitely in __flush_workqueue with no
  # diagnostic output. That covers every ZFS-writing creation path on this node:
  #   - imageType=img : qm importdisk into ${STORAGE}
  #   - imageType=iso : pvesm alloc / --scsi0 into ${STORAGE}
  #   - clone (local or migrated): clone / migration recv into ${STORAGE}
  # Originally this check only ran on the remote-clone path; #308 hoists it so it
  # runs for every imageType before any ZFS work. The checks are read-only/cheap.
  #
  # Arguments:
  #   $1  target storage pool (e.g. tanka1) — detection is scoped to this pool so
  #       a stuck recv on a different, healthy pool does not block the deploy.
  #   $2  "true" to also check for orphan @__migration__ snapshots (clone path).
  local pool="$1"
  local check_snaps="${2:-false}"
  local node
  node="$(hostname -s)"

  debug "Pre-flight check for stale ZFS state on ${node} (pool ${BL}${pool}${CL})..."

  # D-state 'zfs recv'/'zfs receive' whose target dataset is in THIS pool. The
  # hang is pool-local, so we only abort when the stuck recv targets ${pool}.
  local STUCK_RECV
  STUCK_RECV=$(ps -eo pid,stat,args --no-headers 2>/dev/null \
    | awk -v p="$pool" '$2 ~ /D/ && /zfs[[:space:]]+(recv|receive)/ && $0 ~ ("(^| )" p "/")' \
    || true)

  local STALE_SNAPS=""
  if [[ "$check_snaps" == "true" ]]; then
    STALE_SNAPS=$(zfs list -H -t snapshot -o name 2>/dev/null | grep '@__migration__' || true)
  fi

  if [ -n "$STUCK_RECV" ] || [ -n "$STALE_SNAPS" ]; then
    local LOG
    LOG="/root/tappaas/migration-stale-${node}-$(date +%Y%m%d-%H%M%S).log"
    mkdir -p /root/tappaas
    {
      echo "=== Pre-flight detected stale ZFS state on ${node} (pool ${pool}) at $(date) ==="
      echo
      echo "--- Stale '@__migration__' snapshots ---"
      echo "${STALE_SNAPS:-<none>}"
      echo
      echo "--- D-state 'zfs recv' processes (pool ${pool}) ---"
      echo "${STUCK_RECV:-<none>}"
      echo
      echo "--- Kernel stacks of stuck zfs recv PIDs ---"
      echo "$STUCK_RECV" | awk '{print $1}' | while read -r pid; do
        [ -n "$pid" ] || continue
        echo "-- PID $pid --"
        cat "/proc/${pid}/stack" 2>/dev/null || echo "(no /proc/${pid}/stack)"
      done
      echo
      echo "--- zpool status ${pool} ---"
      zpool status "$pool" 2>&1
      echo
      echo "--- zpool events (last 100) ---"
      zpool events -v 2>/dev/null | tail -100
      echo
      echo "--- dmesg (last 500 lines) ---"
      dmesg -T 2>/dev/null | tail -500
    } > "$LOG" 2>&1
    echo -e "${RD}[Error]${CL} Stale ZFS state detected on ${YW}${node}${CL} (pool ${YW}${pool}${CL})." >&2
    echo -e "A previous migration/receive likely left a stuck 'zfs recv' (D-state) or an" >&2
    echo -e "orphan '@__migration__' snapshot. New writes to this pool will hang indefinitely." >&2
    echo -e "Diagnostics captured to: ${YW}${LOG}${CL}" >&2
    echo -e "Inspect the log; D-state processes cannot be killed and require a reboot" >&2
    echo -e "of ${node} to clear. Orphan snapshots can be removed with 'zfs destroy -r'.\n" >&2
    trap - ERR
    exit 1
  fi
  debug "Pre-flight check passed — no stale ZFS state on ${node} (pool ${pool})"
}

# ── storage, resolved against the node it will live on (#692) ───────────────
# `tanka1` used to be the fallback whatever node the guest landed on, and
# nothing checked the node had it. On an estate with per-node pools — which
# cluster/install.sh supports with --pool 'tankc1=…' — the guest was created,
# a disk image was downloaded, and `qm importdisk` then failed with Proxmox's
# own "storage 'tanka1' is not available on node 'tappaas3'". Late, expensive,
# and naming a pool the operator never wrote down.
#
# Proxmox is the authority here, not site.json: this script runs on the node
# and site.json lives on the mothership.

# node_storage_json <node> — the node's storage list, or non-zero when Proxmox
# cannot be asked. "Could not ask" and "the node has none" are different answers
# and must never be conflated: the first is a reason to carry on as before, the
# second is a reason to refuse.
node_storage_json() {
  local raw=""
  raw="$(pvesh get "/nodes/$1/storage" --output-format json 2>/dev/null)" || return 1
  [ -n "${raw}" ] || return 1
  printf '%s' "${raw}" | jq -e 'type == "array"' >/dev/null 2>&1 || return 1
  printf '%s' "${raw}"
}

# image_pools <storage-json> [<type>] — the storages that can actually hold a VM
# disk: content includes images, and the storage is active and enabled. With
# <type> (zfspool) only that kind.
image_pools() {
  printf '%s' "$1" | jq -r --arg T "${2:-}" '
      .[]
      | select(((.content // "") | test("images")))
      | select(((.active  // 1) | tonumber) != 0)
      | select(((.enabled // 1) | tonumber) != 0)
      | select($T == "" or .type == $T)
      | .storage' 2>/dev/null || true
}

# resolve_storage <node> <schema-default> <disk-size> — the storage to build this
# guest on (ADR-037 D1, lib/storage-placement.sh). The module's `storage` is a
# preference: when the node lacks it, the guest goes to the same class, any
# tanka<N>, then the boot pool (keeping it 20 % free), with a warning; the
# mothership records the storage used in the module's config.
resolve_storage() {
  local node="$1" fallback="$2" disk="$3" raw="" pools="" zfs_pools="" want="" chosen="" boot="" pool_size="" pool_alloc=""
  want="$(get_config_value 'storage' "${fallback}")"
  if ! raw="$(node_storage_json "${node}")"; then
    # Proxmox could not be asked. Carry on exactly as before rather than block a
    # build that would have worked; the create path reports the truth either way.
    printf '%s' "${want}"
    return 0
  fi
  pools="$(image_pools "${raw}")"
  zfs_pools="$(image_pools "${raw}" zfspool)"
  boot="$(sp_boot_storage)"
  if ! chosen="$(sp_choose "${want}" "${pools}" "${zfs_pools}" "${boot}")"; then
    die "node '${node}' has no storage that can hold this guest ('${want}' asked for, no tank pool, no ZFS boot pool).
      ${node} offers: $(printf '%s' "${pools}" | tr '\n' ' ')
      Create a ZFS pool on ${node}, or place the guest on another node."
  fi
  if [[ -n "${boot}" && "${chosen}" == "${boot}" ]]; then
    # The root filesystem lives in the boot pool: a guest may not take it under 20 % free.
    read -r pool_size pool_alloc < <(zpool list -Hp -o size,alloc "$(sp_dataset "${boot}" | cut -d/ -f1)" 2>/dev/null || true)
    sp_reserve_ok "${pool_size:-0}" "${pool_alloc:-0}" "$(sp_size_bytes "${disk}")" \
      || die "a ${disk} disk on the boot pool ('${boot}') would leave it under 20 % free — the node's root filesystem shares it.
      Give the guest less disk (diskSize), add a data pool to ${node}, or place it on another node."
  fi
  if [[ "${chosen}" != "${want}" ]]; then
    # To stderr: this function's stdout IS the storage name.
    warn "storage '${want}' is not on node '${node}' — building on '${chosen}' (a module's storage is a preference, not a requirement); the module's config records it" >&2
  fi
  printf '%s' "${chosen}"
}

# generate some MAC addresses
info "${BOLD}Creating TAPPaaS VM in proxmox...${CL}"
NODE="$(get_config_value 'node' "$(hostname)")"

# Check if the specified node exists in the cluster
CLUSTER_NODES=$(pvesh get /cluster/resources --type node --output-format json 2>/dev/null | jq -r '.[].node' 2>/dev/null || echo "")
if [ -n "$CLUSTER_NODES" ]; then
  if ! echo "$CLUSTER_NODES" | grep -qx "$NODE"; then
    FALLBACK_NODE=$(echo "$CLUSTER_NODES" | head -1)
    warn "Node '${NODE}' does not exist in the cluster. Available nodes: $(echo "$CLUSTER_NODES" | tr '\n' ' ')"
    warn "Falling back to first cluster node '${FALLBACK_NODE}'"
    NODE="$FALLBACK_NODE"
  fi
else
  # If we can't query cluster nodes (single node or API issue), just continue with specified node
  info "Could not query cluster nodes, proceeding with node '${NODE}'"
fi

VMID="$(get_config_value 'vmid')"

# Check if VMID already exists - exit without destroying the existing VM
if qm status $VMID &>/dev/null; then
  echo -e "${RD}[Error]${CL} VM with VMID ${YW}$VMID${CL} already exists on this node."
  echo -e "Please choose a different VMID or manually remove the existing VM if intended."
  trap - ERR  # Disable error handler to prevent cleanup of existing VM
  exit 1
fi

VMNAME="$(get_config_value 'vmname' "$1")"
# Optional, exactly as in Create-TAPPaaS-LXC.sh: an unspecified vmtag means the
# schema default 'TAPPaaS' (module-fields.json). Reading it without a default
# made this a hard error mid-install for a VM while the LXC path defaulted
# silently — the same field behaving differently per guest type (ADR-020 D9).
VMTAG="$(get_config_value 'vmtag' 'TAPPaaS')"
BIOS="$(get_config_value 'bios' 'ovmf')"
# Fail loudly on an unknown firmware rather than silently mis-provisioning (#341).
case "$BIOS" in
  ovmf|seabios) ;;
  *)
    echo -e "${RD}[Error]${CL} unsupported bios '${YW}${BIOS}${CL}' — expected 'ovmf' or 'seabios'."
    exit 1 ;;
esac
CORE_COUNT="$(get_config_value 'cores' '2')"
VM_OSTYPE="$(get_config_value 'ostype' 'l26')"
# Proxmox `localtime` says how the guest READS the emulated RTC, so it follows
# the guest OS and nothing else. Windows expects the RTC in local time; Linux
# and FreeBSD keep it in UTC (NixOS: boot.hardwareClockInLocalTime defaults to
# false). Getting it wrong does not fail the boot — it boots the guest a whole
# TZ offset AHEAD of real time, until NTP walks it back, which looks like a
# healthy VM whose time-sensitive services are briefly wrong (#166, #699).
#
# It is derived here, once, because the four `qm create` calls below had four
# independent literals: one was corrected by #166 and the other three were not,
# so which clock a guest booted with depended on which creation path it took.
# Every Proxmox Windows ostype starts with 'w' (win7…win11, wvista, wxp, w2k*).
case "$VM_OSTYPE" in
  w*) RTC_LOCALTIME=1 ;;
  *)  RTC_LOCALTIME=0 ;;
esac
# 'host' stays the default: a guest outside HA is never moved live behind the
# operator's back (a node reboot restarts it in place), and a deliberate move is
# gated by live-ok. HA guests get the level the pair shares (cluster:ha haCpu).
CPU_TYPE="$(get_config_value 'cputype' 'host')"
RAM_SIZE="$(get_config_value 'memory' '4096')"
DISK_SIZE="$(get_config_value 'diskSize' '8G')"
# #692: resolved against NODE, not assumed. 'tanka1' stays the preferred name,
# so an estate whose nodes all carry it sees no change.
STORAGE="$(resolve_storage "${NODE}" 'tanka1' "${DISK_SIZE}")"
# The storage's ZFS dataset and pool: local-zfs is rpool/data in rpool, a tank
# pool is itself. zfs and zvol paths take the dataset, never the storage name.
STORAGE_DATASET="$(sp_dataset "${STORAGE}")"
STORAGE_POOL="${STORAGE_DATASET%%/*}"
IMAGETYPE="$(get_config_value 'imageType')"
IMAGE="$(get_config_value 'image' '8080')"
if [ "${IMAGETYPE:-}" != "clone" ]; then
  IMAGELOCATION="$(get_config_value 'imageLocation' '')"
  # Optional (ADR-033 D7), so read directly: get_config_value treats '' as no default.
  IMAGESHA256="$(echo "$JSON" | jq -r '[.imageSha256?, (.config // {} | .[]? | .imageSha256?)] | map(select(type == "string" and . != "")) | .[0] // empty' 2>/dev/null)"
  # A second location with the same file, tried when imageLocation fails. Optional.
  IMAGELOCATIONFALLBACK="$(echo "$JSON" | jq -r '[.imageLocationFallback?, (.config // {} | .[]? | .imageLocationFallback?)] | map(select(type == "string" and . != "")) | .[0] // empty' 2>/dev/null)"
fi
BRIDGE0="$(get_config_value 'bridge0' 'lan')"
GEN_MAC0=02:$(openssl rand -hex 5 | awk '{print toupper($0)}' | sed 's/\(..\)/\1:/g; s/.$//')
MAC0="$(get_config_value 'mac0' "$GEN_MAC0")"
ZONE0="$(get_config_value 'zone0' 'mgmt')"
VLANTAG0=$(get_vlan_value "$ZONE0")
TRUNKS0="$(get_config_value 'trunks0' 'NONE')"
if [[ "$TRUNKS0" != "NONE" ]]; then
  TRUNKS0=$(resolve_trunks "$TRUNKS0")
fi
BRIDGE1="$(get_config_value 'bridge1' 'NONE')"
if [[ "$BRIDGE1" != "NONE" ]]; then
  GEN_MAC1=02:$(openssl rand -hex 5 | awk '{print toupper($0)}' | sed 's/\(..\)/\1:/g; s/.$//')
  MAC1="$(get_config_value 'mac1' "$GEN_MAC1")"
  ZONE1="$(get_config_value 'zone1' 'mgmt')"
  VLANTAG1=$(get_vlan_value "$ZONE1")
  TRUNKS1="$(get_config_value 'trunks1' 'NONE')"
  if [[ "$TRUNKS1" != "NONE" ]]; then
    TRUNKS1=$(resolve_trunks "$TRUNKS1")
  fi
else
  debug "No second bridge configured"
fi
CLOUDINIT="$(get_config_value 'cloudInit' 'true')"
DESCRIPTION="$(get_config_value 'description')"

# not needed if clone, but no harm either
DISK0="vm-${VMID}-disk-0"
DISK0_REF=${STORAGE}:${DISK0}
DISK1="vm-${VMID}-disk-1"
DISK1_REF=${STORAGE}:${DISK1}

# moduleSource is optional (older configs, Community modules): read it directly,
# not through get_config_value, which treats a missing key as fatal.
create_vm_descriptions_html "$DESCRIPTION" "$(echo "$JSON" | jq -r '.moduleSource // .location // empty' 2>/dev/null)"

# Pre-flight (issue #308): abort before any ZFS work — and before a potentially
# large image download — if a stuck D-state 'zfs recv' is poisoning the target
# pool. Runs for every imageType (img/iso/clone); the remote-clone path re-runs
# it with the migration-snapshot check just before migrating.
zfs_recv_preflight "$STORAGE_POOL" false

if [ "${IMAGETYPE:-}" != "clone" ]; then
  if [ "$IMAGETYPE" = "iso" ]; then
    if [ -f "/var/lib/vz/template/iso/$IMAGE" ]; then
      # ISO already present locally (pre-placed or previously downloaded) — skip download.
      # Still derive ISO_NAME so the VM creation section below can reference it consistently.
      ISO_NAME="$(basename "$IMAGE")"
      info "ISO already present locally: /var/lib/vz/template/iso/${IMAGE} — skipping download"
    elif [ -n "${IMAGELOCATION:-}" ]; then
      mkdir -p /var/lib/vz/template/iso
      # Support compressed installer ISOs (e.g. the OPNsense dvd .iso.bz2).
      # Decompress to a plain .iso under template/iso; ISO_NAME is what qm attaches.
      if [[ "$IMAGE" == *.bz2 ]]; then
        ISO_NAME="$(basename "${IMAGE%.bz2}")"
        image_fetch "${TEMP_DIR}/${IMAGE##*/}" "$IMAGE" "${IMAGESHA256:-}" "$IMAGELOCATION" "${IMAGELOCATIONFALLBACK:-}"
        info "Decompressing ISO, have patience"
        bzip2 -dc "${TEMP_DIR}/${IMAGE##*/}" > "/var/lib/vz/template/iso/${ISO_NAME}"
        rm -f "${TEMP_DIR}/${IMAGE##*/}"
      elif [[ "$IMAGE" == *.xz ]]; then
        ISO_NAME="$(basename "${IMAGE%.xz}")"
        image_fetch "${TEMP_DIR}/${IMAGE##*/}" "$IMAGE" "${IMAGESHA256:-}" "$IMAGELOCATION" "${IMAGELOCATIONFALLBACK:-}"
        info "Decompressing ISO, have patience"
        xz -dc "${TEMP_DIR}/${IMAGE##*/}" > "/var/lib/vz/template/iso/${ISO_NAME}"
        rm -f "${TEMP_DIR}/${IMAGE##*/}"
      else
        ISO_NAME="$(basename "$IMAGE")"
        image_fetch "/var/lib/vz/template/iso/${ISO_NAME}" "$IMAGE" "${IMAGESHA256:-}" "$IMAGELOCATION" "${IMAGELOCATIONFALLBACK:-}"
      fi
      info "Downloaded ISO file to /var/lib/vz/template/iso/${ISO_NAME}"
    else
      echo -e "${RD}[Error]${CL} ISO '${IMAGE}' not found at /var/lib/vz/template/iso/ and no imageLocation set to download from"
      exit 1
    fi
  elif [ "$IMAGETYPE" = "img" ]; then
    # templates/update.sh downloads and checks the image into /root/tappaas before
    # it replaces a template; a file there that matches the recorded hash is
    # moved into place instead of being fetched again.
    PREFETCHED="${IMAGE_PREFETCH_DIR:-/root/tappaas}/${IMAGE##*/}"
    if [[ -n "${IMAGESHA256:-}" && -f "$PREFETCHED" ]] \
       && [[ "$(image_sha256_of "$PREFETCHED")" == "$(image_sha256_want "$IMAGESHA256")" ]]; then
      mv "$PREFETCHED" "$IMAGE"
      info "Using the downloaded, hash-verified Disk Image: ${PREFETCHED}"
    else
      image_fetch "$IMAGE" "$IMAGE" "${IMAGESHA256:-}" "$IMAGELOCATION" "${IMAGELOCATIONFALLBACK:-}"
    fi
    if [[ "$IMAGE" == *.bz2 ]]; then
      TARGET_IMAGE="${IMAGE%.bz2}"
      info "Decompressing $TARGET_IMAGE after download, have patience"
      bzip2 -dc "$IMAGE" > "$TARGET_IMAGE" || die "Failed to decompress ${IMAGE} with bzip2"
    elif [[ "$IMAGE" == *.xz ]]; then
      TARGET_IMAGE="${IMAGE%.xz}"
      info "Decompressing $TARGET_IMAGE after download, have patience"
      xz -d "$IMAGE" || die "Failed to decompress ${IMAGE} with xz"
    elif [[ "$IMAGE" == *.zst ]]; then
      # The prebuilt tappaas-nixos image ships as .qcow2.zst (zstd is fast to
      # decompress and present on every Proxmox node). --long=27 must match the
      # window the image was compressed with, else zstd silently truncates (#368).
      TARGET_IMAGE="${IMAGE%.zst}"
      info "Decompressing $TARGET_IMAGE after download, have patience"
      # -q silences zstd's "<file>: N bytes" summary line (console noise); real
      # errors still print and the exit code still trips `|| die`.
      zstd -q -d --long=27 -f "$IMAGE" -o "$TARGET_IMAGE" || die "Failed to decompress ${IMAGE} with zstd"
    else
      TARGET_IMAGE="$IMAGE"
    fi
    # Guard against a silently truncated/empty result before importing it (#368):
    # a broken disk imports without error and the VM then never boots.
    [[ -s "$TARGET_IMAGE" ]] || die "Image preparation failed; expected a usable disk image at ${TARGET_IMAGE}"
    info "Downloaded and prepared IMG: ${CL}${BL}${TARGET_IMAGE}${CL}"
  else
    info "unknown image type: ${IMAGETYPE}, exiting"
    exit 1
  fi
fi

info "${BOLD}Starting the $VMNAME VM creation process..."
if [ "$IMAGETYPE" == "img" ]; then  # First use: this is used to stand up a firewall vm from a disk image
  info "${BOLD}Creating a Image based VM"
  # Attach a serial console (#368). The prebuilt OPNsense firewall image bakes
  # primaryconsole=serial (firewall-config.xml.template) and the maurice-w base
  # image is serial-oriented, so FreeBSD directs its console to com1. Without a
  # serial0 device that output goes nowhere — the VM "never comes alive" (blank
  # Proxmox/noVNC display, no usable terminal). serial0=socket gives the serial
  # console a sink and makes `qm terminal $VMID` work; VGA (std) remains as the
  # image's secondaryconsole=video.
  qm create $VMID -agent 1 -tablet 0 -localtime $RTC_LOCALTIME -serial0 socket \
    -name $VMNAME  -onboot 1 -bios $BIOS -ostype $VM_OSTYPE -cpu "$CPU_TYPE" -scsihw virtio-scsi-single 1>/dev/null
  qm importdisk $VMID ${TARGET_IMAGE} $STORAGE  1>/dev/null   # OS image → vm-${VMID}-disk-0
  if [ "$BIOS" == "ovmf" ]; then
    # OVMF needs a PERSISTENT EFI vars disk. Without efidisk0 Proxmox synthesises an
    # ephemeral /run NVRAM, so EFI boot entries / SecureBoot keys reset every power
    # cycle and the declared bios=ovmf disagrees with what's actually provisioned
    # (issue #341 — the ISO/clone paths already attach efidisk0; only img omitted it).
    # importdisk took disk-0 for the OS image, so put the EFI disk on disk-1, and seed
    # it from the vars template — Proxmox 9 leaves a fresh efidisk all-zeros, which
    # hangs OVMF (same reason the ISO path dd's it). Plain (non-SecureBoot) vars suit
    # these Linux images (firewall/nixos/debian/hass).
    pvesm alloc $STORAGE $VMID $DISK1 4M 1>/dev/null
    dd if=/usr/share/pve-edk2-firmware/OVMF_VARS_4M.fd \
       of=/dev/zvol/${STORAGE_DATASET}/${DISK1} bs=1M 2>/dev/null || true
    qm set $VMID -efidisk0 ${DISK1_REF},efitype=4m 1>/dev/null
    debug " - Created persistent EFI disk (NVRAM initialised from OVMF_VARS_4M.fd)"
  fi
  qm set $VMID \
    -scsi0 ${DISK0_REF} \
    -boot order=scsi0   >/dev/null
  qm resize $VMID scsi0 $DISK_SIZE  >/dev/null
fi

if [ "$IMAGETYPE" == "iso" ]; then # First use: this is used to stand up a template vm from an iso image
  info "${BOLD}Creating an ISO based VM"

  # Detect Windows OS types for special handling
  IS_WINDOWS=false
  case "$VM_OSTYPE" in
    win10|win11|win2k19|win2k22|win2k25) IS_WINDOWS=true ;;
  esac

  if [ "$IS_WINDOWS" == "true" ]; then
    # Windows VM: use q35 machine type, add TPM 2.0, mount VirtIO drivers ISO
    info " - Windows OS detected ($VM_OSTYPE) — using q35 machine type with TPM"

    # Remove any leftover VM or disk from a previous failed run.
    # Use --purge so all disks on all storage pools are cleaned up cleanly.
    if qm status $VMID >/dev/null 2>&1; then
      warn " - VMID ${VMID} already exists — destroying before recreating"
      qm stop $VMID --skiplock 2>/dev/null || true
      qm destroy $VMID --destroy-unreferenced-disks 1 --purge 1 2>/dev/null || true
    fi
    for _stale_disk in 0 1 2 3; do
      pvesm free "${STORAGE}:vm-${VMID}-disk-${_stale_disk}" 2>/dev/null || true
    done

    qm create $VMID --agent 1 --tablet 1 --localtime $RTC_LOCALTIME --bios $BIOS \
      --machine q35 --vga std \
      --name $VMNAME --onboot 1 --ostype $VM_OSTYPE --cpu "$CPU_TYPE" --scsihw virtio-scsi-pci >/dev/null
    info " - Created base VM configuration (q35)"

    pvesm alloc $STORAGE $VMID $DISK0 4M  1>/dev/null
    pvesm alloc $STORAGE $VMID $DISK1 $DISK_SIZE  1>/dev/null
    # Proxmox 9/QEMU 10.x does not auto-populate the EFI NVRAM disk even when
    # pre-enrolled-keys=1 is set — the ZFS volume stays all-zeros, causing OVMF
    # to hang with no display.  Copy the MS vars template explicitly so OVMF gets
    # valid NVRAM with SecureBoot keys on first boot.
    dd if=/usr/share/pve-edk2-firmware/OVMF_VARS_4M.ms.fd \
       of=/dev/zvol/${STORAGE_DATASET}/vm-${VMID}-disk-0 bs=1M 2>/dev/null || true
    info " - Created EFI disk (NVRAM initialised from OVMF_VARS_4M.ms.fd)"

    # Add TPM 2.0 (required for Windows Server 2025 / Windows 11)
    # TPM on local-zfs: vTPM state is cryptographically node-bound; keep on fast local storage.
    qm set $VMID --tpmstate0 local-zfs:1,version=v2.0 >/dev/null
    info " - Added TPM 2.0"

    qm set $VMID \
      -ide2 local:iso/${IMAGE},media=cdrom \
      -efidisk0 ${DISK0_REF},efitype=4m,ms-cert=2023k,pre-enrolled-keys=1 \
      -scsi0 ${DISK1_REF},discard=on,ssd=1,size=${DISK_SIZE} \
      -boot order='scsi0;ide2' >/dev/null

    # Mount VirtIO drivers ISO as secondary CD-ROM (if available)
    VIRTIO_ISO=$(ls /var/lib/vz/template/iso/virtio-win*.iso 2>/dev/null | sort -V | tail -1)
    if [ -n "$VIRTIO_ISO" ]; then
      VIRTIO_ISO_NAME=$(basename "$VIRTIO_ISO")
      qm set $VMID -ide3 local:iso/${VIRTIO_ISO_NAME},media=cdrom >/dev/null
      info " - Mounted VirtIO drivers ISO: ${VIRTIO_ISO_NAME}"
    else
      warn "VirtIO drivers ISO not found in /var/lib/vz/template/iso/ — Windows will need drivers during install"
      warn "Download from: https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso"
    fi

    # Attach unattended config ISO if provided — enables fully automated install.
    # Also includes startup.nsh so the OVMF EFI Shell auto-launches the Windows
    # bootloader: with a zeroed NVRAM the shell runs startup.nsh instead of the
    # "Please select boot device" menu.
    if [[ -f "/root/tappaas/autounattend.xml" ]]; then
      apt-get install -y -q genisoimage 2>/dev/null || true
      mkdir -p /tmp/tappaas-winconfig
      cp /root/tappaas/autounattend.xml /tmp/tappaas-winconfig/
      # startup.nsh: refresh device map, then scan FS0-FS9 for the Windows bootloader
      cat > /tmp/tappaas-winconfig/startup.nsh <<'STARTUP_NSH'
@echo -off
map -r
for %f run (0 9)
  if exist FS%f:\EFI\BOOT\BOOTX64.EFI then
    FS%f:\EFI\BOOT\BOOTX64.EFI
  endif
endfor
STARTUP_NSH
      genisoimage -quiet -J -o /var/lib/vz/template/iso/tappaas-winconfig.iso \
          /tmp/tappaas-winconfig/ 2>/dev/null
      rm -rf /tmp/tappaas-winconfig /root/tappaas/autounattend.xml
      qm set $VMID -ide1 local:iso/tappaas-winconfig.iso,media=cdrom >/dev/null
      info " - Mounted unattended config ISO (ide1)"
    fi
  elif [ "$BIOS" == "seabios" ]; then
    # BIOS install-from-ISO (e.g. the OPNsense firewall, issue #182): a blank
    # expandable target disk plus the installer CD. The operator runs the short
    # OPNsense installer once (UFS, pick disk); config-firewall.sh then seeds
    # the config via the importer drive and flips the boot order to the disk.
    qm create $VMID --agent 1 --tablet 0 --localtime $RTC_LOCALTIME --bios seabios \
      --name $VMNAME --onboot 1 --ostype $VM_OSTYPE --cpu "$CPU_TYPE" --scsihw virtio-scsi-single >/dev/null
    qm set $VMID --scsi0 ${STORAGE}:${DISK_SIZE%G},discard=on,ssd=1 >/dev/null
    qm set $VMID --ide2 local:iso/${ISO_NAME},media=cdrom >/dev/null
    qm set $VMID --boot order='ide2;scsi0' >/dev/null
    info " - Created BIOS install VM (target disk ${DISK_SIZE}, installer ${ISO_NAME})"
  else
    # UEFI install-from-ISO (NixOS template): EFI disk + installer CD.
    # --localtime 0: NixOS keeps the RTC in UTC (boot.hardwareClockInLocalTime
    # defaults to false). localtime 1 makes the guest read the clock as TZ-local
    # and boot ahead of real time until NTP corrects it (issue #166 fix #4).
    qm create $VMID --agent 1 --tablet 0 --localtime $RTC_LOCALTIME --bios $BIOS \
      --name $VMNAME --onboot 1 --ostype $VM_OSTYPE --cpu "$CPU_TYPE" --scsihw virtio-scsi-pci >/dev/null
    info " - Created base VM configuration"
    pvesm alloc $STORAGE $VMID $DISK0 4M  1>/dev/null
    pvesm alloc $STORAGE $VMID $DISK1 $DISK_SIZE  1>/dev/null
    info " - Created EFI disk"
    qm set $VMID \
      -ide3 local:iso/${ISO_NAME},media=cdrom\
      -efidisk0 ${DISK0_REF} \
      -scsi0 ${DISK1_REF},discard=on,ssd=1,size=${DISK_SIZE} \
      -boot order='ide3;scsi0' >/dev/null
  fi
fi
# qm resize $VMID scsi0 ${DISK_SIZE} >/dev/null

if [ "$IMAGETYPE" == "clone" ]; then
  info "${BOLD}Creating a Clone based VM"

  # Find the cluster node that has the template
  TEMPLATE_NODE=""
  CURRENT_NODE="$(hostname -s)"
  
  while read -r node; do
    debug "Checking for template $IMAGE on node: $node"
    if ssh -n -o StrictHostKeyChecking=no -o LogLevel=ERROR root@"${node}.mgmt.internal" "qm status $IMAGE" >/dev/null 2>&1; then
      TEMPLATE_NODE="$node"
      debug "Found template $IMAGE on ${node}.mgmt.internal"
      break
    else
      debug "Template $IMAGE not found on ${node}.mgmt.internal"
    fi
  # Use a management cluster node to list all cluster nodes (pvesh may only
  # return local node info on some hosts). We use the current node's hostname
  # to query the cluster via pvesh.
  done < <(ssh -n -o StrictHostKeyChecking=no -o LogLevel=ERROR "root@$(hostname).mgmt.internal" "pvesh get /cluster/resources --type node --output-format json | jq --raw-output '.[] | select(.type==\"node\") | .node'")
  
  if [ -z "$TEMPLATE_NODE" ]; then
    error "Template $IMAGE not found on any cluster node"
    exit 1
  fi

  # Helper: clone with live progress output via pvesh task log
  # Usage: _clone_with_progress <node> <src-vmid> <new-vmid> <name> [via-ssh] [storage]
  # Without a storage the clone's disks stay on the template's (the boot pool when
  # the template was built before the node had a data pool).
  _clone_with_progress() {
    local _node="$1" _src="$2" _new="$3" _name="$4" _via_ssh="${5:-}" _storage="${6:-}"
    local _pvesh_cmd="pvesh create /nodes/${_node}/qemu/${_src}/clone --newid ${_new} --name '${_name}' --full 1${_storage:+ --storage ${_storage}} 2>&1"
    debug "  Cloning template ${_src} → VM ${_new} on ${_node}..."
    info_n "Cloning the template's disk"
    # Progress: 'transferred X of Y (Z%)' lines → a single dot each (visible
    # progress without flooding); every other clone line → [Debug].
    if [[ -n "$_via_ssh" ]]; then
      # shellcheck disable=SC2029
      ssh -o StrictHostKeyChecking=no -o LogLevel=ERROR "root@${_node}.mgmt.internal" "${_pvesh_cmd}" \
        | while IFS= read -r _line; do
            [[ "$_line" =~ ^UPID: ]] && continue
            [[ -z "$_line" ]] && continue
            if [[ "$_line" == *transferred* ]]; then printf '.'; else debug "  ${_line}"; fi
          done
    else
      eval "${_pvesh_cmd}" \
        | while IFS= read -r _line; do
            [[ "$_line" =~ ^UPID: ]] && continue
            [[ -z "$_line" ]] && continue
            if [[ "$_line" == *transferred* ]]; then printf '.'; else debug "  ${_line}"; fi
          done
    fi
    _clone_rc=${PIPESTATUS[0]}
    if [[ $_clone_rc -ne 0 ]]; then
      printf '\n'
      error "Clone failed (exit ${_clone_rc})"
      exit 1
    fi
    debug "  ${GN}✓${CL} Clone complete"
  }

  # Check if we're running on the node that has the template
  if [ "$CURRENT_NODE" == "$TEMPLATE_NODE" ]; then
    # Local clone - template is on this node
    _clone_with_progress "${CURRENT_NODE}" "${IMAGE}" "${VMID}" "${VMNAME}" "" "${STORAGE}"
  else
    # Remote clone - need to clone on template node then migrate to current node
    debug "Template is on ${TEMPLATE_NODE}, current node is ${CURRENT_NODE}"

    # Pre-flight (issue #308): a prior failed migration can leave orphan
    # '@__migration__' snapshots or a D-state 'zfs recv' on the target; a new
    # recv into the poisoned pool hangs indefinitely in __flush_workqueue. Re-run
    # the shared check here (immediately before migrating) with the
    # migration-snapshot check enabled — the early call only covers stuck recvs.
    zfs_recv_preflight "$STORAGE_POOL" true

    debug "Cloning on ${TEMPLATE_NODE} and migrating to ${CURRENT_NODE}..."

    # Clone on the template node via SSH (with live progress)
    _clone_with_progress "${TEMPLATE_NODE}" "${IMAGE}" "${VMID}" "${VMNAME}" "ssh"

    # Migrate the VM to the current node (online=0 means offline migration)
    debug " - Migrating VM ${VMID} from ${TEMPLATE_NODE} to ${NODE}..."
    ssh -o StrictHostKeyChecking=no -o LogLevel=ERROR root@${TEMPLATE_NODE}.mgmt.internal "qm migrate $VMID $NODE --online 0 --targetstorage ${STORAGE}" >/dev/null
    debug " - Migration complete"
  fi

  # Set CPU type after cloning (clone inherits from template)
  qm set $VMID --cpu "$CPU_TYPE" >/dev/null
  printf '\n'   # terminate the clone progress-dot line
fi

info "${BOLD}Configuring the $VMNAME VM settings..."

# Proxmox's Perl API emits a benign "Wide character in print at …/PVE/API2/Qemu.pm"
# warning to stderr whenever the description contains a non-ASCII char (here the
# em-dash "—"): qm writes to a filehandle that is not flagged UTF-8. It is purely
# cosmetic — the description is stored correctly. Drop just that line from stderr
# while preserving qm's own exit code (process substitution, not a pipe).
qm set $VMID --description "$DESCRIPTION_HTML" >/dev/null \
    2> >(grep -v 'Wide character in print' >&2 || true)
qm set $VMID --tags $VMTAG >/dev/null
# Wait for the firewall before every start (#127): the hook and its settings are
# installed by cluster's update (setup-guest-hook.sh); the firewall itself and a
# site without them get nothing.
if [[ -x /var/lib/vz/snippets/tappaas-guest-hook.sh ]] \
   && ! grep -qx "FW_VMID=${VMID}" /etc/tappaas/firewall-wait.env 2>/dev/null; then
  qm set "${VMID}" --hookscript local:snippets/tappaas-guest-hook.sh >/dev/null \
    || warn "could not attach the firewall-wait hook to ${VMID}"
fi
qm set $VMID --agent enabled=1 >/dev/null
qm set $VMID --cores $CORE_COUNT --memory $RAM_SIZE >/dev/null
NET0_OPTS="virtio,bridge=${BRIDGE0},macaddr=${MAC0}"
if [ "$VLANTAG0" != "0" ]; then
  NET0_OPTS="${NET0_OPTS},tag=${VLANTAG0}"
fi
if [ "$TRUNKS0" != "NONE" ]; then
  NET0_OPTS="${NET0_OPTS},trunks=${TRUNKS0}"
fi
qm set $VMID --net0 "${NET0_OPTS}" >/dev/null
if [[ "$BRIDGE1" == "NONE" ]]; then
  debug "No second bridge configured"
else
  NET1_OPTS="virtio,bridge=${BRIDGE1},macaddr=${MAC1}"
  if [ "$VLANTAG1" != "0" ]; then
    NET1_OPTS="${NET1_OPTS},tag=${VLANTAG1}"
  fi
  if [ "$TRUNKS1" != "NONE" ]; then
    NET1_OPTS="${NET1_OPTS},trunks=${TRUNKS1}"
  fi
  qm set $VMID --net1 "${NET1_OPTS}" >/dev/null
  debug "Configured second bridge on $BRIDGE1"
fi
if [[ "$CLOUDINIT" == "true" ]]; then
  info "Configuring Cloud-init for VM $VMNAME"
  if [[ "$IMAGETYPE" != "clone" ]]; then
    qm set $VMID -scsi1 ${STORAGE}:cloudinit >/dev/null
  fi
  qm set $VMID --ciuser tappaas >/dev/null
  qm set $VMID --ipconfig0 ip=dhcp >/dev/null
  if [[ "$VMNAME" == "tappaas-cicd" ]]; then
    qm set $VMID --sshkey ~/.ssh/id_rsa.pub >/dev/null
  elif [[ -f ~/tappaas/tappaas-cicd.pub ]]; then
    qm set $VMID --sshkey ~/tappaas/tappaas-cicd.pub >/dev/null
  fi
  debug " - Hostname set to $VMNAME via cloud-init"
  qm cloudinit update $VMID >/dev/null
else
  debug "Cloud-init configuration skipped as per JSON configuration"
fi


function resize_disk_in_vm() {
  # Resize the filesystem inside the VM after Proxmox disk resize.
  # Uses QEMU guest agent for OS detection and IP discovery (no SSH from Proxmox node needed).
  # For NixOS: skips manual resize (boot.growPartition handles it automatically).
  # For Debian/Ubuntu: uses guest agent exec for growpart + resize2fs.
  local vm_hostname="$1"
  local vmid="$2"
  local max_wait=60
  local waited=0

  info "Waiting for VM $vm_hostname guest agent to become available..."

  # Wait for QEMU guest agent to respond
  while ! qm guest cmd "$vmid" ping &>/dev/null; do
    sleep 2
    waited=$((waited + 2))
    if [ $waited -ge $max_wait ]; then
      warn "VM $vm_hostname: guest agent not responding after ${max_wait}s, skipping filesystem resize"
      return 1
    fi
  done

  debug "VM $vm_hostname guest agent is responding"

  # Detect OS type via guest agent exec (no SSH needed)
  local os_id=""
  local exec_result
  exec_result=$(qm guest exec "$vmid" -- grep '^ID=' /etc/os-release 2>/dev/null) || true
  os_id=$(echo "$exec_result" | jq -r '."out-data" // ""' 2>/dev/null | cut -d= -f2 | tr -d '"' | tr -d '[:space:]')
  debug "Detected OS: $os_id"

  case "$os_id" in
    nixos)
      # NixOS handles partition and filesystem growth automatically via boot.growPartition
      debug "NixOS detected — boot.growPartition handles disk resize automatically, skipping manual resize"
      return 0
      ;;
    debian|ubuntu)
      # Find the root partition device via guest agent
      local root_dev
      root_dev=$(qm guest exec "$vmid" -- bash -c '
        dev=$(findmnt -n -o SOURCE /)
        if [[ "$dev" == /dev/disk/by-* ]]; then
          readlink -f "$dev"
        else
          echo "$dev"
        fi
      ' 2>/dev/null | jq -r '."out-data" // ""' | tr -d '[:space:]')
      info "Root device: $root_dev"

      # Extract disk and partition number (e.g., /dev/sda2 -> disk=/dev/sda, partnum=2)
      local disk partnum
      if [[ "$root_dev" =~ ^(/dev/[a-z]+)([0-9]+)$ ]]; then
        disk="${BASH_REMATCH[1]}"
        partnum="${BASH_REMATCH[2]}"
      elif [[ "$root_dev" =~ ^(/dev/nvme[0-9]+n[0-9]+)p([0-9]+)$ ]]; then
        disk="${BASH_REMATCH[1]}"
        partnum="${BASH_REMATCH[2]}"
      else
        warn "Cannot parse root device $root_dev, skipping filesystem resize"
        return 1
      fi
      info "Disk: $disk, Partition: $partnum"

      # Detect filesystem type
      local fstype
      fstype=$(qm guest exec "$vmid" -- findmnt -n -o FSTYPE / 2>/dev/null | jq -r '."out-data" // ""' | tr -d '[:space:]')
      info "Filesystem type: $fstype"

      info "Resizing partition on Debian/Ubuntu using growpart..."
      qm guest exec "$vmid" -- growpart "${disk}" "${partnum}" &>/dev/null || true
      if [ "$fstype" == "ext4" ]; then
        info "Resizing ext4 filesystem..."
        qm guest exec "$vmid" -- resize2fs "${root_dev}" &>/dev/null || true
      else
        warn "Unsupported filesystem $fstype, partition resized but filesystem not expanded"
        return 1
      fi
      ;;
        "")
      # Empty os_id may indicate Windows (no /etc/os-release)
      # Try Windows resize via guest agent
      info "No Linux OS detected — attempting Windows disk extend via guest agent"
      qm guest exec "$vmid" -- powershell -NoProfile -Command "
        \$partition = Get-Partition -DriveLetter C -ErrorAction SilentlyContinue
        if (\$partition) {
          \$maxSize = (Get-PartitionSupportedSize -DriveLetter C).SizeMax
          if (\$partition.Size -lt \$maxSize) {
            Resize-Partition -DriveLetter C -Size \$maxSize
            Write-Output 'Partition C: extended'
          } else {
            Write-Output 'Partition C: already at maximum size'
          }
        }
      " &>/dev/null || true
      ;;
    *)
      warn "Unsupported OS '$os_id', skipping filesystem resize"
      return 1
      ;;
  esac

  info "Filesystem resize completed for $vm_hostname"
  return 0
}

# Resize disk if this is a clone and target size is larger than current
NEEDS_RESIZE=false
if [ "$IMAGETYPE" == "clone" ]; then
  # Get current disk size from VM config (e.g., "size=16G" -> "16G")
  CURRENT_SIZE=$(qm config $VMID | grep -oP 'scsi0:.*size=\K[0-9]+[GMTK]?' || echo "0")
  # Convert both sizes to bytes for comparison
  size_to_bytes() {
    local size="$1"
    local num="${size%[GMTK]}"
    local unit="${size: -1}"
    case "$unit" in
      G) echo $((num * 1024 * 1024 * 1024)) ;;
      M) echo $((num * 1024 * 1024)) ;;
      T) echo $((num * 1024 * 1024 * 1024 * 1024)) ;;
      K) echo $((num * 1024)) ;;
      *) echo "$num" ;;  # Assume bytes if no unit
    esac
  }
  CURRENT_BYTES=$(size_to_bytes "$CURRENT_SIZE")
  TARGET_BYTES=$(size_to_bytes "$DISK_SIZE")

  if [ "$TARGET_BYTES" -gt "$CURRENT_BYTES" ]; then
    info "Resizing disk from $CURRENT_SIZE to $DISK_SIZE..."
    qm resize $VMID scsi0 ${DISK_SIZE} >/dev/null
    NEEDS_RESIZE=true
  elif [ "$TARGET_BYTES" -lt "$CURRENT_BYTES" ]; then
    warn "Target size $DISK_SIZE is smaller than current $CURRENT_SIZE - disk shrinking not supported"
  else
    info "Disk already at target size $DISK_SIZE"
  fi
fi

# Thin provisioning (cluster:vm thinDisk, #773). The pools are not sparse, so a
# zvol reserves its full size; thinDisk=true drops that reservation on every ZFS
# disk of the guest, after the last create/resize above. The HA replica follows
# through replication (zfs send -p). Same volume loop as lib/zfs-thin.sh — this
# script runs on the node and carries its own copy; keep the two in step.
if [[ "$(get_config_value 'thinDisk' 'false')" == "true" ]]; then
  while IFS= read -r vol; do
    case "$vol" in *cloudinit*) continue ;; esac
    zpath="$(pvesm path "$vol" 2>/dev/null)" || continue
    [[ "$zpath" == /dev/zvol/* ]] || continue
    if zfs set refreservation=none "${zpath#/dev/zvol/}"; then
      info "Thin-provisioned ${zpath#/dev/zvol/}"
    else
      warn "Could not thin-provision ${zpath#/dev/zvol/} — it stays thick"
    fi
  done < <(qm config "$VMID" | sed -n -E 's/^(scsi|virtio|sata|ide|efidisk|tpmstate)[0-9]+: ([^,]+).*/\2/p')
fi

# Windows clone VMs: OOBE setup is handled via QEMU guest agent in
# cluster/services/vm/install-service.sh after this script returns.
# Windows post-sysprep ignores CDROMs for answer files (only reads
# C:\Windows\Panther\unattend.xml), so the old ISO approach is not used.

if [[ "${IMAGETYPE}" != "iso" ]]; then
    qm start $VMID >/dev/null
    info "${BOLD}TAPPaaS $VMNAME VM started successfully"
fi

# Resize filesystem inside VM if disk was expanded
if [ "$NEEDS_RESIZE" == "true" ]; then
  resize_disk_in_vm "$VMNAME" "$VMID" || info "Filesystem resize skipped or failed"
fi

info "${BOLD}TAPPaaS $VMNAME VM creation completed successfully"

