#!/usr/bin/env bash
#
# TAPPaaS Firewall Bootstrap (config-firewall.sh)  — issues #141, #182, #231
#
# Stands up the OPNsense firewall VM during foundation bootstrap, BEFORE
# tappaas-cicd exists, with NO operator interaction (issue #231). It imports a
# PRECONFIGURED OPNsense image (built by GitHub Actions, published as a Release;
# see .github/workflows/build-opnsense-image.yml) that boots straight to a
# working firewall at 10.0.0.1, then pushes this deployment's UNIQUE config
# (unique API key + root password) over SSH and reboots into it.
#
# Why SSH (not the API): OPNsense has no API to create/rotate API keys, so the
# unique credentials are applied by replacing /conf/config.xml — the mechanism
# proven by the #231 spike (drop config.xml in /conf + reboot → adopted). The
# bootstrap IMAGE ships SSH-enabled with a well-known bootstrap root password
# (BOOTSTRAP_PW) for exactly this one push; the deployed config (rendered from
# firewall-config.xml.template, SSH off) replaces it, so the running firewall
# ends with SSH disabled and unique creds. The bootstrap creds are only ever
# reachable on the isolated bootstrap LAN during this push.
#
# Run on a PVE node (tappaas1) AFTER config-network.sh has created the lan/wan
# bridges (the node reaches the firewall at 10.0.0.1 over the lan bridge).
#
# Flow:
#   1. Generate a unique API key/secret + root password (+ hashes).
#   2. Render firewall-config.xml.template → unique config.xml (SSH off).
#   3. Create + boot the firewall VM from the prebuilt image (Create-TAPPaaS-VM.sh).
#   4. Wait for the bootstrap SSH, scp the unique config.xml into /conf, reboot.
#   5. Verify the firewall is back at 10.0.0.1; write API creds for cicd.
#
# IMPORTANT: BOOTSTRAP_PW below must match BOOTSTRAP_ROOT_PW baked by the image
# workflow (.github/workflows/build-opnsense-image.yml).
#
# Usage: config-firewall.sh [--repo URL] [--branch NAME] [--root-pw PASS]
#                           [--bootstrap-pw PASS] [--non-interactive] [-h|--help]
#                           [--wan-address IP --wan-gateway IP --wan-mac MAC]
#
# --wan-address/--wan-gateway/--wan-mac: a rented server (Hetzner). The WAN is
# static, IP/32 with its gateway reached on the link (OPNsense's far gateway), on
# the MAC the provider generated for that address: it is set before the VM first
# boots, since the provider's switch accepts no other.
#
# Exit codes: 0 ok, 1 error, 2 usage.

set -euo pipefail

readonly RD=$'\033[01;31m' YW=$'\033[1;33m' GN=$'\033[1;92m' BL=$'\033[36m' CL=$'\033[m' BOLD=$'\033[1m'
info()  { echo -e "${GN}[firewall]${CL} $*"; }
warn()  { echo -e "${YW}[firewall][warn]${CL} $*"; }
error() { echo -e "${RD}[firewall][error]${CL} $*" >&2; }
die()   { error "$*"; exit 1; }
debug() { [[ "${TAPPAAS_DEBUG:-0}" == 1 ]] || return 0; echo "[Debug] $*" >&2; }

# ── Cleanup ──────────────────────────────────────────────────────────
WORKDIR=""
TEMP_FW_ADDED=0   # 1 if we added a temporary host route to reach the firewall
TEMP_FW_SRC=""    # the /32 source address we added (for cleanup)
TEMP_FW_DEV=""    # the bridge it was added on
cleanup() {
  [[ -n "$WORKDIR" && -d "$WORKDIR" ]] && rm -rf "$WORKDIR" 2>/dev/null || true
  if [[ "$TEMP_FW_ADDED" == "1" ]]; then
    ip route del "${FW_IP}/32" dev "$TEMP_FW_DEV" 2>/dev/null || true
    ip addr  del "${TEMP_FW_SRC}/32" dev "$TEMP_FW_DEV" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

usage() { sed -n '2,/^set -euo/p' "$0" | sed 's/^# \{0,1\}//; /^set -euo/d'; }

# ── Arguments ────────────────────────────────────────────────────────
REPO="https://codeberg.org/TAPPaaS/TAPPaaS/raw/branch/"
BRANCH="main"
ROOT_PW=""
# Bootstrap root password baked into the prebuilt image (see workflow). Override
# only if you changed it in the workflow.
BOOTSTRAP_PW="opnsense"
INTERACTIVE=1
CHAINED=0  # Set to 1 when called from install.sh (suppresses end-of-script instructions)
WAN_ADDR="" WAN_GW="" WAN_MAC=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)            REPO="${2:-}"; shift 2 ;;
    --branch)          BRANCH="${2:-}"; shift 2 ;;
    --root-pw)         ROOT_PW="${2:-}"; shift 2 ;;
    --bootstrap-pw)    BOOTSTRAP_PW="${2:-}"; shift 2 ;;
    --non-interactive) INTERACTIVE=0; shift ;;
    --chained)         CHAINED=1; shift ;;
    --wan-address)     WAN_ADDR="${2:-}"; shift 2 ;;
    --wan-gateway)     WAN_GW="${2:-}"; shift 2 ;;
    --wan-mac)         WAN_MAC="${2:-}"; shift 2 ;;
    -h|--help)         usage; exit 0 ;;
    *) error "Unknown argument: $1"; usage; exit 2 ;;
  esac
done
[[ $EUID -eq 0 ]] || die "Must run as root on a PVE node."
[[ -t 0 && -t 1 ]] || INTERACTIVE=0
command -v qm      >/dev/null || die "qm not found — run this on a Proxmox node."
command -v openssl >/dev/null || die "openssl not found."
command -v jq      >/dev/null || die "jq not found."
command -v sshpass >/dev/null || { info "Installing sshpass"; apt-get -y install sshpass >/dev/null 2>&1 || die "could not install sshpass"; }

readonly CONFIG_DIR="/home/tappaas/config"
readonly TAPPAAS_DIR="/root/tappaas"
readonly CREDS_FILE="${HOME}/.opnsense-credentials.txt"
readonly ROOT_PW_FILE="${HOME}/.opnsense-root-password"
readonly FW_JSON="${TAPPAAS_DIR}/network.json"
readonly TEMPLATE="${TAPPAAS_DIR}/firewall-config.xml.template"
readonly CREATE_VM="${TAPPAAS_DIR}/Create-TAPPaaS-VM.sh"
readonly FW_IP="10.0.0.1"
readonly SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8)

bssh() { sshpass -p "$BOOTSTRAP_PW" ssh "${SSH_OPTS[@]}" "root@${FW_IP}" "$@"; }
bscp() { sshpass -p "$BOOTSTRAP_PW" scp -q "${SSH_OPTS[@]}" "$@"; }

# ── Ensure the node can reach the firewall's bootstrap LAN ───────────
# During install the node's lan IP is still on the pre-existing network, so it
# has NO L3 path to FW_IP (10.0.0.1) even though node and firewall share the lan
# bridge at L2 (issue: bootstrap SSH wait times out). Add a SURGICAL host route:
# a /32 source address plus a /32 route to FW_IP only.
#
# NOT a /24 alias: a /24 makes the node treat all of 10.0.0.0/24 as link-local
# and can blackhole an admin session arriving from a client that itself lives in
# 10.0.0.0/24 (observed: it captured the cicd VM's 10.0.0.x address and dropped
# the operator's SSH). The /32 route reaches only the firewall and is removed on
# exit. (Persistent node connectivity to the 10.0.0.0/24 mgmt net is a separate
# concern handled by the node's management IP, not here.)
ensure_fw_reachable() {
  local net="${FW_IP%.*}"   # e.g. "10.0.0"
  if ip -o -4 addr show "$LAN_BRIDGE" 2>/dev/null | grep -qE "inet ${net//./\\.}\."; then
    info "Node already has a ${net}.x address on ${LAN_BRIDGE} — using it to reach the firewall."
    return 0
  fi
  TEMP_FW_SRC="${net}.9"
  TEMP_FW_DEV="$LAN_BRIDGE"
  info "Node has no ${net}.x address; adding a temporary host route ${BL}${TEMP_FW_SRC} → ${FW_IP}${CL} on ${LAN_BRIDGE}."
  ip addr add "${TEMP_FW_SRC}/32" dev "$LAN_BRIDGE" 2>/dev/null || true
  ip route replace "${FW_IP}/32" dev "$LAN_BRIDGE" src "${TEMP_FW_SRC}" \
    || die "Could not add a host route to ${FW_IP} on ${LAN_BRIDGE}."
  TEMP_FW_ADDED=1
}

# ── Fetch network.json + template if not present ────────────────────
mkdir -p "$TAPPAAS_DIR"
fetch() { # fetch <url> <dest>  (fatal on failure, never leaves a partial)
  local tmp; tmp="$(mktemp)"
  curl -fsSL "$1" -o "$tmp" && [[ -s "$tmp" ]] || { rm -f "$tmp"; die "Download failed: $1"; }
  mv "$tmp" "$2"
}
[[ -f "$FW_JSON" ]]   || { info "Fetching network.json";    fetch "${REPO}${BRANCH}/src/foundation/network/network.json" "$FW_JSON"; }
# ADR-044: size a module JSON in place for TAPPAAS_SIZE (small: each
# <field>SmallLarge's min, large its max). The same jq as tappaas-cicd's
# lib/module-sizing.sh, inline because that library is not on the node yet.
size_json_for_site() {
  local f="$1" s="${TAPPAAS_SIZE:-}" tmp
  [[ "$s" == "small" || "$s" == "large" ]] || return 0
  tmp="$(mktemp)"
  if jq --arg size "$s" 'def sized($o): reduce (["cores","coresSmallLarge"],["memory","memorySmallLarge"],["diskSize","diskSmallLarge"]) as $p ($o;
        if ((.[$p[1]]|type) == "array" and (.[$p[1]]|length) == 2) then .[$p[0]] = (if $size == "small" then .[$p[1]][0] else .[$p[1]][1] end) else . end);
      sized(.) | if (.config|type) == "object" then .config |= with_entries(if (.value|type) == "object" then .value |= sized(.) else . end) else . end' "$f" >"$tmp"; then
    mv "$tmp" "$f"
  else
    rm -f "$tmp"; warn "Could not size $(basename "$f") for ${s}; it is created at its medium values"
  fi
}
size_json_for_site "$FW_JSON"

# A rented server: the WAN's own address, gateway and MAC (all three or none).
if [[ -n "$WAN_ADDR$WAN_GW$WAN_MAC" ]]; then
  [[ "$WAN_ADDR" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "--wan-address is an IPv4 address: ${WAN_ADDR:-none}"
  [[ "$WAN_GW" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "--wan-gateway is an IPv4 address: ${WAN_GW:-none}"
  WAN_MAC="$(printf '%s' "$WAN_MAC" | tr 'A-F' 'a-f')"
  [[ "$WAN_MAC" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || die "--wan-mac is a MAC address: ${WAN_MAC:-none}"
  _tmp="$(mktemp)"
  jq --arg m "$WAN_MAC" '.config["cluster:vm"].mac1 = $m' "$FW_JSON" >"$_tmp" && mv "$_tmp" "$FW_JSON" \
    || die "could not record the WAN's MAC in ${FW_JSON}"
  # The provider accepts this MAC on this server only: listed here, it keeps the
  # firewall from being placed on another node (cluster:ha).
  _wm="${TAPPAAS_WAN_MACS_FILE:-/etc/tappaas/wan-macs}"
  mkdir -p "$(dirname "$_wm")" && { grep -qxi -- "$WAN_MAC" "$_wm" 2>/dev/null || printf '%s\n' "$WAN_MAC" >>"$_wm"; } \
    || warn "could not list the WAN's MAC in ${_wm}: the firewall may be given a failover node it cannot run on"
  info "WAN: ${WAN_ADDR}/32 via ${WAN_GW}, MAC ${WAN_MAC}"
fi
[[ -f "$TEMPLATE" ]]  || { info "Fetching config template"; fetch "${REPO}${BRANCH}/src/foundation/network/firewall-config.xml.template" "$TEMPLATE"; }
[[ -x "$CREATE_VM" ]] || die "Create-TAPPaaS-VM.sh not found at ${CREATE_VM} (run the PVE node bootstrap first)."

VMID="$(jq -r '.vmid' "$FW_JSON")"
VMNAME="$(jq -r '.vmname' "$FW_JSON")"
LAN_BRIDGE="$(jq -r '.bridge0 // "lan"' "$FW_JSON")"
[[ -n "$VMID" && "$VMID" != "null" ]] || die "vmid missing in network.json"

# ── Preconditions ────────────────────────────────────────────────────
ip link show "$LAN_BRIDGE" >/dev/null 2>&1 || die "Bridge '${LAN_BRIDGE}' not found — run config-network.sh first (it builds lan/wan)."
if qm status "$VMID" >/dev/null 2>&1; then
  # A re-run of the install: the firewall this script built answers with its own key.
  # It may still be booting: wait as long as a fresh build does. Its web GUI and API
  # are on 443 until the reverse proxy is set up, on 8443 after that.
  if [[ -f "$CREDS_FILE" ]]; then
    for _ in $(seq 1 36); do
      for port in 443 8443; do
        if curl -ksS --max-time 6 -u "$(sed -n 's/^key=//p' "$CREDS_FILE"):$(sed -n 's/^secret=//p' "$CREDS_FILE")" \
             "https://${FW_IP}:${port}/api/core/firmware/status" 2>/dev/null | grep -q '"product'; then
          info "${GN}✓${CL} The firewall (VM ${VMID}) is built and answers at ${FW_IP} — nothing to do."
          exit 0
        fi
      done
      sleep 5
    done
  fi
  die "VM ${VMID} already exists. Delete it first if you intend to rebuild the firewall."
fi

# ── 1. Generate unique credentials ───────────────────────────────────
# API key/secret for the opnsense-controller (cicd). OPNsense stores the key in
# clear and the secret as a sha512-crypt hash; it re-crypts with the embedded
# salt, so a random-salt `openssl passwd -6` hash is accepted.
info "Generating unique API credentials"
API_KEY="$(openssl rand -base64 60 | tr -d '\n')"
API_SECRET="$(openssl rand -base64 60 | tr -d '\n')"
API_SECRET_HASH="$(openssl passwd -6 "$API_SECRET")"

# Root password for the DEPLOYED firewall (replaces the bootstrap password). Nothing
# in TAPPaaS logs in with it (API key, SSH key); it is the operator's way in at the
# console. Generated unless --root-pw gives one, and kept in a file, never printed:
# the install's output goes to logs.
ROOT_PW_GENERATED=0
if [[ -z "$ROOT_PW" ]]; then
  ROOT_PW="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-20)"
  ROOT_PW_GENERATED=1
fi
ROOT_PW_HASH="$(openssl passwd -6 "$ROOT_PW")"

# Guard: `openssl passwd -6 ""` emits literal "<NULL>" which would break the XML.
for _h in "$API_SECRET_HASH" "$ROOT_PW_HASH"; do
  case "$_h" in '$6$'*) ;; *) die "Generated hash is invalid ('${_h}') — refusing to build a broken config.xml" ;; esac
done

# ── 2. Render the unique config.xml (SSH KEY-ONLY — deployed posture) ─
# The deployed firewall enables SSH but ONLY for key auth (no password login),
# with the TAPPaaS control plane's key authorized. The cicd mothership manages
# the firewall over SSH (the VLAN-assign PHP patch, the QEMU guest agent) in
# addition to the API — so SSH must be reachable, but key-only keeps it hardened
# (the bootstrap image's password login is replaced by this push).
WORKDIR="$(mktemp -d)"
CONFIG_XML="${WORKDIR}/config.xml"
APIKEYS_VALUE="${API_KEY}|${API_SECRET_HASH}"

# Control-plane public key to authorize for root SSH on the firewall. This node
# (and, via Phase B of install-platform, the cicd) uses it to reach the firewall.
NODE_PUBKEY_FILE=""
for _k in /root/.ssh/id_rsa.pub /root/.ssh/id_ed25519.pub; do
  [[ -f "$_k" ]] && { NODE_PUBKEY_FILE="$_k"; break; }
done
[[ -n "$NODE_PUBKEY_FILE" ]] || die "No node root SSH public key (/root/.ssh/id_rsa.pub) — cannot authorize control-plane SSH to the firewall."
# OPNsense stores <authorizedkeys> as base64 of the authorized_keys file content.
ROOT_AUTHKEYS_B64="$(base64 -w0 "$NODE_PUBKEY_FILE")"

export APIKEYS_VALUE ROOT_PW_HASH
awk '
  { gsub(/@APIKEYS@/, ENVIRON["APIKEYS_VALUE"]);
    gsub(/@ROOT_PW_HASH@/, ENVIRON["ROOT_PW_HASH"]);
    print }
' "$TEMPLATE" > "$CONFIG_XML"

# Enable SSH KEY-ONLY (add <enabled>/<permitrootlogin>, but NOT <passwordauth>),
# and authorize the control-plane key on root. Done here (not in the template) so
# the shared template + the password-login bootstrap image are unaffected.
# base64 uses only [A-Za-z0-9+/=], none of which clash with the '#' sed delimiter.
sed -i 's#<ssh>#<ssh><enabled>enabled</enabled><permitrootlogin>1</permitrootlogin>#' "$CONFIG_XML"
sed -i "s#<authorizedkeys/>#<authorizedkeys>${ROOT_AUTHKEYS_B64}</authorizedkeys>#" "$CONFIG_XML"

# A static WAN: the address on the wan interface, and the gateway as the default,
# reached on the link (far gateway), since a /32 has no subnet to hold it.
if [[ -n "$WAN_ADDR" ]]; then
  _gwid="$(cat /proc/sys/kernel/random/uuid)"
  awk -v ip="$WAN_ADDR" '
    /<wan>/ { inwan = 1 }
    inwan && /<ipaddr>dhcp<\/ipaddr>/ { sub(/<ipaddr>dhcp<\/ipaddr>/, "<ipaddr>" ip "</ipaddr>") }
    inwan && /<ipaddrv6>dhcp6<\/ipaddrv6>/ { sub(/<ipaddrv6>dhcp6<\/ipaddrv6>/, "<ipaddrv6/>") }
    inwan && /<subnet\/>/ { sub(/<subnet\/>/, "<subnet>32</subnet>") }
    inwan && /<gateway\/>/ { sub(/<gateway\/>/, "<gateway>WAN_GW</gateway>") }
    /<\/wan>/ { inwan = 0 }
    { print }' "$CONFIG_XML" >"${CONFIG_XML}.wan" && mv "${CONFIG_XML}.wan" "$CONFIG_XML"
  _gwxml="<Gateways version=\"1.0.0\" description=\"Gateways configuration\"><gateway_item uuid=\"${_gwid}\"><disabled>0</disabled><name>WAN_GW</name><descr>The provider's gateway</descr><interface>wan</interface><ipprotocol>inet</ipprotocol><gateway>${WAN_GW}</gateway><defaultgw>1</defaultgw><fargw>1</fargw><monitor_disable>1</monitor_disable><monitor_noroute>0</monitor_noroute><priority>255</priority><weight>1</weight></gateway_item></Gateways>"
  sed -i -E "s#<Gateways version=\"1.0.0\"[^>]*/>#${_gwxml}#" "$CONFIG_XML"
  grep -q "<ipaddr>${WAN_ADDR}</ipaddr>" "$CONFIG_XML" && grep -q "<fargw>1</fargw>" "$CONFIG_XML" \
    || die "the static WAN could not be written into config.xml — check the <wan> and <Gateways> blocks of the template"
fi

grep -qE '@[A-Z_]+@' "$CONFIG_XML" && warn "Unsubstituted @PLACEHOLDER@ remains in config.xml — check the template."
grep -q '<enabled>enabled</enabled>' "$CONFIG_XML" || warn "SSH enable not applied to config.xml — check the <ssh> block."
info "Rendered unique config.xml ($(wc -l <"$CONFIG_XML") lines; SSH key-only, control-plane key authorized)"

# ── 3. Create + boot the firewall VM from the prebuilt image ─────────
info "Creating the firewall VM from the prebuilt image (downloads + imports)..."
cp "$FW_JSON" "${CONFIG_DIR}/network.json" 2>/dev/null || true
"$CREATE_VM" "$VMNAME"   # imageType img → download, import, boot (bootstrap config: 10.0.0.1, SSH on)

# ── 4. Wait for the firewall to FULLY boot, then swap config + reboot ─
ensure_fw_reachable
info "Waiting for the firewall's bootstrap SSH at ${FW_IP} (first boot ~90s)..."
ok=0
for _ in $(seq 1 40); do
  if bssh true 2>/dev/null; then ok=1; break; fi
  sleep 5
done
[[ "$ok" == "1" ]] || die "Bootstrap SSH on ${FW_IP} never came up — check the VM console (is it the prebuilt image with SSH enabled?)."
# Wait until OPNsense has FULLY finished first boot (GUI answering on 443).
# OPNsense rewrites /conf/config.xml during first-boot settling; scp'ing before
# that races and is overwritten. The GUI answering means settling is done.
info "${GN}✓${CL} Bootstrap SSH up. Waiting for OPNsense to finish booting (GUI)..."
for _ in $(seq 1 30); do
  curl -ksS -o /dev/null --max-time 5 "https://${FW_IP}/" 2>/dev/null && break
  sleep 5
done
sleep 8   # small extra settle margin

info "Applying this deployment's unique config..."
# Upload to a TEMP path first: this does NOT change /conf/config.xml, so the
# bootstrap root password stays valid for the SSH auth below.
bscp "$CONFIG_XML" "root@${FW_IP}:/tmp/tappaas-deploy-config.xml" || die "Failed to upload config.xml to the firewall."
# Apply in two deterministic stages (subtleties learned on the test bench):
#   1. cp the config into place + rc.reload_all. rc.reload_all re-reads
#      /conf/config.xml into memory and rotates the API key + root password live,
#      so in-memory == deployed. (It does NOT reliably stop a running sshd, and a
#      reboot chained after it gets killed when the reload restarts sshd — so we
#      don't chain it.) Run detached + piped to /bin/sh (the OPNsense root shell
#      is csh and would mangle the redirects).
printf '%s\n' \
  'cp /tmp/tappaas-deploy-config.xml /conf/config.xml' \
  'rm -f /tmp/config.cache' \
  'nohup /usr/local/etc/rc.reload_all >/tmp/tappaas-apply.log 2>&1 &' \
  'sleep 1' \
  | bssh /bin/sh >/dev/null 2>&1 || true
info "Reloading firewall config (rotating credentials)..."
# Wait for the rotation to take effect: the UNIQUE API key must authenticate.
for _ in $(seq 1 30); do
  curl -ksS --max-time 6 -u "${API_KEY}:${API_SECRET}" "https://${FW_IP}/api/core/firmware/status" 2>/dev/null | grep -q '"product' && break
  sleep 5
done
#   2. Reboot the VM from the NODE (qm) — deterministic and independent of the
#      firewall's SSH (which the deployed config disables). Because in-memory is
#      now the deployed config, the clean boot persists it and brings sshd down.
info "Rebooting the firewall (clean boot into the hardened deployed config)..."
qm reboot "$VMID" >/dev/null 2>&1 || qm stop "$VMID" >/dev/null 2>&1 && qm start "$VMID" >/dev/null 2>&1 || true

# ── 5. Verify + write credentials for cicd ───────────────────────────
umask 077
cat > "$CREDS_FILE" <<EOF
key=${API_KEY}
secret=${API_SECRET}
EOF
info "Wrote API credentials → ${CREDS_FILE} (for tappaas-cicd / opnsense-controller)"
if [[ "$ROOT_PW_GENERATED" == 1 ]]; then
  printf '%s\n' "$ROOT_PW" > "$ROOT_PW_FILE"
  info "Wrote the firewall's root password → ${ROOT_PW_FILE}"
fi

info "Verifying the firewall comes back at ${FW_IP} with the deployed config..."
ok=0
sleep 20
for _ in $(seq 1 24); do
  if ping -c1 -W2 "$FW_IP" >/dev/null 2>&1; then ok=1; break; fi
  sleep 5
done
if [[ "$ok" == "1" ]]; then
  info "${GN}✓${CL} Firewall reachable at ${FW_IP}"
  # Confirm the DEPLOYED config is live: the unique API key must authenticate
  # (proves rotation succeeded, not the bootstrap config). Give the GUI a moment.
  api_ok=0
  for _ in $(seq 1 18); do
    if curl -ksS --max-time 6 -u "${API_KEY}:${API_SECRET}" "https://${FW_IP}/api/core/firmware/status" 2>/dev/null | grep -q '"product'; then api_ok=1; break; fi
    sleep 5
  done
  if [[ "$api_ok" == "1" ]]; then
    info "${GN}✓${CL} Unique API key authenticates — deployed config is live."
  else
    warn "Unique API key did not authenticate yet — the rotation may not have applied; check the console."
  fi
else
  warn "Firewall not yet answering at ${FW_IP} — give it a moment, then verify the console."
fi

info "${GN}✓${CL} Firewall bootstrap complete."

# Only show manual next-steps when running standalone (not chained from install.sh).
# When called with --chained, the install.sh chain continues automatically.
if [[ "$CHAINED" == "0" ]]; then
cat <<EOF

${GN}${BOLD}========================  Firewall bootstrap complete  ========================${CL}

Next steps to finish the TAPPaaS foundation (run on this node unless noted):

  ${BOLD}1. Gateway cutover.${CL}
     Point this node's routing + DNS at the firewall (additive — keeps upstream
     connectivity, no cable swapping needed):
        ${BL}~/tappaas/config-network.sh --swap-gateway${CL}

  ${BOLD}2. Run the sanity checks.${CL}
        ${BL}~/tappaas/sanity-check.sh${CL}
     Confirms gateway, internal/external DNS and internet all work before you
     build on top. Fix anything red before continuing.

  ${BOLD}3. Install additional cluster nodes${CL}  ${YW}(optional — skip for a single node).${CL}
     On each extra node, run the same node bootstrap (cluster install.sh); it
     auto-joins this cluster.

  ${BOLD}4. Build the management platform${CL} (once all nodes are up):
        ${BL}~/tappaas/install-platform.sh${CL}
     Creates the NixOS template + tappaas-cicd VM. cicd then takes over VLANs,
     reverse proxy and firewall rules (via the API key in ${BL}${CREDS_FILE}${CL}).
${GN}${BOLD}==============================================================================${CL}
EOF
fi
