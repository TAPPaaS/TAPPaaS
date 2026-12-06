#!/usr/bin/env bash

# Copyright (c) 2025 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

#
# foundation/install.sh — TAPPaaS install ORCHESTRATOR (the entry point).
#
# This is the script the install guide downloads + runs on the FIRST Proxmox node.
# It drives the whole first-node bring-up as a 5-step chain:
#   [1/5] node     — cluster/install.sh: Proxmox post-install, lan/wan bridges,
#                    cluster create named <site-code>, ZFS pools
#   [2/5] firewall — config-firewall.sh: prebuilt OPNsense boots at 10.0.0.1
#   [3/5] cutover  — config-network.sh --swap-gateway: route via firewall (additive)
#   [4/5] sanity   — sanity-check.sh
#   [5/5] platform — install-platform.sh: NixOS template + tappaas-cicd, whose own
#                    install.sh then creates site.json + zones + the mgmt/<org>
#                    environments (the organization is created later, by
#                    rest-of-foundation.sh).
#
# Two names (decoupled — ADR-007d #426):
#   --name <site-code>   the SITE CODE = the Proxmox CLUSTER name + site.json
#                        `.name`. Rigid: capped at 15 chars, fixed at cluster
#                        create, informational afterwards. Prompted when omitted.
#   --organization <org> the default ORGANIZATION = default ENVIRONMENT = default
#                        ZONE name (site.json `.defaultEnvironment`/`.owner`).
#                        Free-form; defaults to the site code when omitted.
# The site code must be known up front because it names the cluster at create time.
#
# On a SECONDARY node (joining an existing cluster) only [1/5] runs — the firewall,
# gateway and platform already exist — and the chain stops after the join.
#
# Usage:
#   install.sh [REPO] [BRANCH] --name <site-code> [--organization <org>] [--domain <d>] [--size <s>]
#              [--cluster|--join|--no-cluster] [--skip-network] [--skip-storage]
#              [--lan-port <if>[,<if>...]] [--lan-mode active-backup|lacp] [--lan-primary <if>]
#              [--wan-port <if> | --no-wan] [--pool <name=topo:disks>]...
#              [--skip-firewall] [--skip-platform] [--non-interactive]
#              [--wan-address <ip> --wan-gateway <ip> --wan-mac <mac>]
#
# A rented server (Hetzner, bootstrap-tappaas.sh choice 6): the firewall's WAN has
# an address and a MAC of its own (an additional IP and its virtual MAC), static,
# and the server's own address stays the node's, closed to all but ssh with a key.
#
# For a fully UNATTENDED first-node install pass --non-interactive together with
# --lan-port/--wan-port (NIC roles) and one or more --pool specs (ZFS pools);
# otherwise the node step auto-detects NICs and creates no storage. These are
# forwarded to cluster/install.sh → config-network.sh / config-storage.sh.

set -euo pipefail
shopt -s inherit_errexit nullglob

RD=$(echo "\033[01;31m"); YW=$(echo "\033[1;33m"); GN=$(echo "\033[1;92m")
CL=$(echo "\033[m"); BL=$(echo "\033[36m"); BOLD=$(echo "\033[1m"); DGN=$(echo "\033[1;92m")
CM="${GN}✓${CL}"; CROSS="${RD}✗${CL}"

# Same output as cluster/install.sh: [Info] ✓ per outcome, the step on the way
# at [Debug] (TAPPAAS_DEBUG=1).
msg_info()  { [[ "${TAPPAAS_DEBUG:-0}" == 1 ]] || return 0; echo -e "${BL}[Debug]${CL} ${1}..."; }
msg_ok()    { echo -e "${DGN}[Info]${CL} ${CM} ${1}"; }
msg_error() { echo -e "${RD}[Error]${CL} ${CROSS} ${1}"; }

# Robust download (see the long note in cluster/install.sh): temp file, checks
# curl status + non-empty, fatal on failure so a broken node is never "good".
fetch() {
  local url="$1" dest="$2" mode="${3:-644}" tmp
  tmp="$(mktemp)" || { msg_error "mktemp failed"; exit 1; }
  # Retry + HTTP/1.1: Codeberg's HTTP/2 front end intermittently resets streams
  # (curl 92 / "CANCEL err 8"), which otherwise aborts the install mid-chain.
  if ! curl -fsSL --http1.1 --retry 4 --retry-delay 2 --retry-all-errors \
            --connect-timeout 15 "$url" -o "$tmp"; then rm -f "$tmp"; msg_error "Download failed: ${url}"; exit 1; fi
  [ -s "$tmp" ] || { rm -f "$tmp"; msg_error "Empty download: ${url}"; exit 1; }
  mkdir -p "$(dirname "$dest")"; mv "$tmp" "$dest"; chmod "$mode" "$dest"
}

# ── Survive an SSH drop: run inside tmux ──────────────────────────────
# The install reconfigures networking (the firewall step especially) and can drop
# the operator's SSH session; run in the foreground, that disconnect kills the
# whole install mid-flight (a real foot-gun — hit in the field). Re-exec inside a
# persistent tmux session so a drop merely DETACHES it: reconnect to the node and
# `tmux attach`. Full interactivity is preserved (tmux is a real TTY). Skipped
# with --no-tmux (or $TAPPAAS_NO_TMUX), when already in tmux/screen, or with no TTY
# (piped curl|bash), and re-entrantly (the wrapped call passes --no-tmux).
if [[ -z "${TMUX:-}${STY:-}${TAPPAAS_NO_TMUX:-}" && -t 0 && -t 1 \
      && " $* " != *" --no-tmux "* && " $* " != *" -h "* && " $* " != *" --help "* ]]; then
  if command -v tmux >/dev/null 2>&1; then
    _sess="tappaas-install"
    _cmd="bash $(printf '%q' "$0")"
    for _a in "$@"; do _cmd+=" $(printf '%q' "$_a")"; done
    _cmd+=" --no-tmux"
    echo -e "${DGN}[Info]${CL} Running the install inside tmux session '${_sess}' so an SSH drop won't abort it."
    echo -e "${DGN}[Info]${CL} If you get disconnected: reconnect to this node and run  ${BOLD}tmux attach -t ${_sess}${CL}"
    tmux kill-session -t "${_sess}" 2>/dev/null || true
    exec tmux new-session -s "${_sess}" \
      "${_cmd}; _ec=\$?; printf '\n[TAPPaaS install exited %s — press any key to close this pane]' \"\$_ec\"; read -rn1"
  else
    echo -e "${YW}[Warning]${CL} tmux not found — running attached. If your SSH connection drops, the install will ABORT."
    echo -e "${YW}[Warning]${CL}   For a resilient remote install, run under 'screen'/'tmux' or from a stable console."
    sleep 3
  fi
fi

# ── Arguments ─────────────────────────────────────────────────────────
REPO="https://codeberg.org/TAPPaaS/TAPPaaS/raw/branch/"
BRANCH="stable"
SITE_CODE=""
ORG=""
SIZE=""
DOMAIN=""
NONINTERACTIVE=0
SKIP_FIREWALL=0
SKIP_PLATFORM=0
NODE_ARGS=()              # pass-through to the node step (cluster/install.sh)
FW_ARGS=()                # the firewall's own WAN (a rented server)
HOSTED_ARG=""
_pos=()
while [ $# -gt 0 ]; do
  case "$1" in
    --name)            SITE_CODE="${2:-}"; shift ;;
    --organization|--org) ORG="${2:-}"; shift ;;
    --size)            SIZE="${2:-}"; shift ;;
    --domain)          DOMAIN="${2:-}"; shift ;;
    --skip-firewall)   SKIP_FIREWALL=1 ;;
    --skip-platform)   SKIP_PLATFORM=1 ;;
    --non-interactive) NONINTERACTIVE=1; NODE_ARGS+=("--non-interactive") ;;
    --no-tmux)         ;;   # consumed by the tmux wrapper above; ignore here
    --cluster|--join|--no-cluster|--skip-network|--skip-storage) NODE_ARGS+=("$1") ;;
    # Unattended config-phase selectors (F1) — forwarded verbatim to the node
    # step, which hands them to config-network.sh / config-storage.sh. --pool may
    # be repeated. Without these, --non-interactive auto-detects NICs and creates
    # NO pools, so a hands-off first-node install needs them.
    --lan-port|--wan-port|--lan-mode|--lan-primary) NODE_ARGS+=("$1" "${2:-}"); shift ;;
    --no-wan) NODE_ARGS+=("$1") ;;
    --pool)                NODE_ARGS+=("$1" "${2:-}"); shift ;;
    --wan-address|--wan-gateway|--wan-mac) FW_ARGS+=("$1" "${2:-}"); HOSTED_ARG="--hosted"; shift ;;
    -h|--help)
      echo "Usage: install.sh [REPO] [BRANCH] --name <site-code> [--organization <org>] [--domain <d>] [--size small|medium|large]"
      echo "                  [--cluster|--join|--no-cluster] [--skip-network] [--skip-storage]"
      echo "                  [--lan-port <if>[,<if>...]] [--lan-mode active-backup|lacp] [--lan-primary <if>]"
      echo "                  [--wan-port <if> | --no-wan] [--pool <name=topo:disks>]..."
      echo "                  [--skip-firewall] [--skip-platform] [--non-interactive]"
      echo ""
      echo "The first-node entry point. Runs the 8-step chain: node → cluster → firewall →"
      echo "gateway cutover → sanity → NixOS template → mothership → site. --name is the SITE CODE (= the Proxmox"
      echo "cluster name + site.json .name, ≤15 chars). --organization names the default"
      echo "environment/zone/org (site.json .defaultEnvironment); defaults to the site code."
      echo "--size says how big the site is: small (a few users, one node or a test system),"
      echo "medium (the default, up to ~50 users) or large (100+ users, 3+ large nodes). It sets"
      echo "the cores, memory and disk every module is installed with."
      echo ""
      echo "Unattended example (no prompts):"
      echo "  install.sh \"\$REPO\" ADR007 --name warmelo1 --organization warmelo --domain warmelo.org \\"
      echo "             --non-interactive --lan-port nic0 --wan-port nic4 --pool 'tanka1=single:nvme1n1'"
      exit 0 ;;
    --*) msg_error "Unknown option: $1"; exit 2 ;;
    *)   _pos+=("$1") ;;
  esac
  shift
done
[ "${#_pos[@]}" -ge 1 ] && REPO="${_pos[0]}"
[ "${#_pos[@]}" -ge 2 ] && BRANCH="${_pos[1]}"
NONINT_ARG=""; [ "$NONINTERACTIVE" = 1 ] && NONINT_ARG="--non-interactive"

# ── Resolve the SITE CODE (names the cluster; needed before cluster create) ──
if [ -z "$SITE_CODE" ]; then
  if [ "$NONINTERACTIVE" = 0 ] && [ -t 0 ]; then
    read -r -p "TAPPaaS site code (names the Proxmox cluster + site.json, ≤15 chars): " SITE_CODE
  fi
  [ -n "$SITE_CODE" ] || { msg_error "--name <site-code> is required (it names the cluster + site.json)."; exit 2; }
fi
if ! printf '%s' "$SITE_CODE" | grep -qE '^[a-z][a-z0-9-]*$'; then
  msg_error "site code '${SITE_CODE}' invalid — use lowercase letters/digits/hyphen, starting with a letter."
  exit 2
fi
# The Proxmox cluster name (corosync) is capped at 15 chars; the site code becomes
# that name, so enforce it up front rather than fail confusingly at pvecm create.
if [ "${#SITE_CODE}" -gt 15 ]; then
  msg_error "site code '${SITE_CODE}' is ${#SITE_CODE} chars — max 15 (it becomes the Proxmox cluster name)."
  exit 2
fi

# ── Resolve the ORGANIZATION (default env/zone/org; free-form) ──
# Decoupled from the site code (#426). Defaults to the site code when omitted —
# no prompt, since most sites use one name for both. Not the cluster name, so no
# 15-char cap.
if [ -z "$ORG" ]; then
  ORG="$SITE_CODE"
  msg_ok "Organization: ${ORG} (defaulted to the site code; override with --organization)"
fi
if ! printf '%s' "$ORG" | grep -qE '^[a-z][a-z0-9-]*$'; then
  msg_error "organization '${ORG}' invalid — use lowercase letters/digits/hyphen, starting with a letter."
  exit 2
fi

mkdir -p ~/tappaas

# The chain's steps, numbered once for all of them: the node and cluster steps
# run in cluster/install.sh, the template, the mothership and the site in
# install-platform.sh, which take their numbers from here.
readonly STEPS=8
export TAPPAAS_STEPS="$STEPS" TAPPAAS_STEP_CLUSTER=2 TAPPAAS_STEP_PLATFORM=6
step() { echo -e "${GN}[Info]${CL} ${BOLD}── Step $1/${STEPS}: $2 ──${CL}"; }

# ── [1/5] node ──────────────────────────────────────────────────────────
step 1 "The node: packages, network ports and bridges"
fetch "${REPO}${BRANCH}/src/foundation/cluster/install.sh" ~/tappaas/cluster-install.sh 755
# A rented server: lan starts at the MTU a vSwitch leaves (1346), so guests
# created now already fit when a second server joins over VXLAN.
[ -n "$HOSTED_ARG" ] && NODE_ARGS+=("--lan-mtu" "1346")
~/tappaas/cluster-install.sh "$REPO" "$BRANCH" --name "$SITE_CODE" ${NODE_ARGS[@]+"${NODE_ARGS[@]}"} \
  || { msg_error "node step (cluster/install.sh) failed — fix it, then re-run."; exit 1; }

# Primary (created the cluster) vs secondary (joined/member): cluster/install.sh
# writes the role to ~/tappaas/.cluster-role. Only the first node runs [2/5]–[5/5].
ROLE="$(cat ~/tappaas/.cluster-role 2>/dev/null || echo '')"
if [ "$ROLE" != "created" ]; then
  msg_ok "Node step complete (cluster role: ${ROLE:-unknown})."
  echo -e "  This node ${BOLD}joined${CL} an existing TAPPaaS cluster — the firewall, gateway"
  echo -e "  and platform already exist, so the chain stops here."
  echo -e "  On ${BL}tappaas-cicd${CL} run ${BL}site-manager update${CL} — it registers this node as its"
  echo -e "  pvehost instance (site-manager node reconcile), with its storage pools, and folds it"
  echo -e "  into HA + replication. Check its pools: ${BL}site-manager node list${CL}."
  exit 0
fi

# ── [2/5] firewall ────────────────────────────────────────────────────
if [ "$SKIP_FIREWALL" = 1 ]; then
  msg_ok "Skipping firewall (--skip-firewall). Run later: ~/tappaas/config-firewall.sh"; exit 0
fi
step 3 "The OPNsense firewall"
# The site's size (ADR-044) reaches the firewall and the mothership as
# TAPPAAS_SIZE, and site.json through install-platform.sh --size.
size_arg=()
if [[ -n "$SIZE" ]]; then
  case "$SIZE" in small|medium|large) ;; *) msg_error "--size must be small, medium or large"; exit 2 ;; esac
  export TAPPAAS_SIZE="$SIZE"; size_arg=(--size "$SIZE")
  msg_ok "Size: ${SIZE}"
fi
fetch "${REPO}${BRANCH}/src/foundation/network/config-firewall.sh" ~/tappaas/config-firewall.sh 755
~/tappaas/config-firewall.sh --repo "$REPO" --branch "$BRANCH" --chained ${NONINT_ARG} ${FW_ARGS[@]+"${FW_ARGS[@]}"} \
  || { msg_error "config-firewall.sh did not complete — fix it, then re-run ~/tappaas/config-firewall.sh and continue."; exit 1; }

# ── [3/5] gateway cutover (additive — no connectivity break) ──────────
step 4 "Gateway cutover: the node routes through the firewall"
~/tappaas/config-network.sh --swap-gateway ${HOSTED_ARG} ${NONINT_ARG} \
  || { msg_error "Gateway cutover failed — re-run ~/tappaas/config-network.sh --swap-gateway, then continue."; exit 1; }

# ── [4/5] sanity check ─────────────────────────────────────────────────
step 5 "Sanity check"
fetch "${REPO}${BRANCH}/src/foundation/cluster/sanity-check.sh" ~/tappaas/sanity-check.sh 755
~/tappaas/sanity-check.sh || msg_error "sanity-check reported problems — review above (continuing)."

# ── [5/5] platform: NixOS template + tappaas-cicd ─────────────────────
if [ "$SKIP_PLATFORM" = 1 ]; then
  msg_ok "Skipping platform (--skip-platform). Run later: ~/tappaas/install-platform.sh --name ${SITE_CODE} --organization ${ORG} --domain <d>"; exit 0
fi
# Steps 6-8 are install-platform.sh's: the NixOS template, the mothership, the site.
fetch "${REPO}${BRANCH}/src/foundation/cluster/install-platform.sh" ~/tappaas/install-platform.sh 755
dom_arg=(); [ -n "$DOMAIN" ] && dom_arg=(--domain "$DOMAIN")
plat_args=(--repo "$REPO" --branch "$BRANCH" --name "$SITE_CODE" --organization "$ORG" "${dom_arg[@]}" "${size_arg[@]}")
~/tappaas/install-platform.sh "${plat_args[@]}" --chained ${NONINT_ARG} \
  || { if [ -n "${HOSTED_ARG:-}" ]; then
         msg_error "install-platform.sh did not complete — after fixing the cause, run ./bootstrap-tappaas.sh again on your computer with the same answers: it goes on from here and enrols your VPN key."
       else
         msg_error "install-platform.sh did not complete — after fixing the cause, re-run: ~/tappaas/install-platform.sh ${plat_args[*]}"
       fi; exit 1; }

# ── Done ───────────────────────────────────────────────────────────────
# Two lines in a frame, every line still tagged; the padding counts the plain text.
_l1="Congratulations! The TAPPaaS foundation's first node is installed."
_l2="Site: ${SITE_CODE}, organisation and default environment: ${ORG}"
_w=$(( ${#_l1} > ${#_l2} ? ${#_l1} : ${#_l2} ))
_bar="$(printf '%*s' $(( _w + 2 )) '' | sed 's/ /─/g')"
echo -e "${GN}[Info]${CL} ┌${_bar}┐"
echo -e "${GN}[Info]${CL} │ ${BOLD}${_l1}${CL}$(printf '%*s' $(( _w - ${#_l1} )) '') │"
echo -e "${GN}[Info]${CL} │ Site: ${BL}${SITE_CODE}${CL}, organisation and default environment: ${BL}${ORG}${CL}$(printf '%*s' $(( _w - ${#_l2} )) '') │"
echo -e "${GN}[Info]${CL} └${_bar}┘"
if [[ -s ~/tappaas/console-next-steps.txt ]]; then
  # Each line of the next steps as an [Info] line; the note's own blank lines dropped.
  while IFS= read -r _l; do [[ -n "${_l// /}" ]] && echo -e "${GN}[Info]${CL} ${_l}"; done < ~/tappaas/console-next-steps.txt
else
  echo -e "${GN}[Info]${CL}   Continue on the mothership: ${BL}ssh tappaas@tappaas-cicd${CL}, then ${BL}rest-of-foundation.sh${CL}"
fi
