#!/usr/bin/env bash
# TAPPaaS Firewall Module Update
#
# Updates the OPNsense firewall software via SSH and applies zone configuration.
#
# Order of operations:
# 1. OPNsense software update (base, kernel, packages)
# 2. Reboot to apply updates + regenerate configs — ONLY when the update actually
#    installed a new base/kernel (skipped on a no-op re-run; see the fingerprint)
# 3. Wait for firewall to come back online
# 4. Verify DNS is working (Unbound health check)
# 5. Apply zone configuration via zone-manager
# 6. Remaining configuration (proxy, net0 trunks, etc.)
#
# This order ensures OPNsense updates are applied BEFORE zone-manager runs,
# which triggers Unbound config regeneration. See DESIGN.md
# ("Troubleshooting: Unbound / DNSBL") for background.
#
# When firewallType is "NONE" (no OPNsense deployed), this script skips all
# OPNsense-specific operations and prints a reminder.
#
# Note: Connectivity checks (ping, SSH) are handled by update-module.sh
# via the pre-update test-module.sh call before this script runs.
#
# Note: OPNsense presents a menu when logging in interactively (option 8 = shell).
# When SSH is used with a command argument, it bypasses the menu and runs directly.

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

readonly CONFIG_DIR="/home/tappaas/config"
# ADR-007 P8: the module is renamed firewall → network. A fresh install deploys
# config/network.json; a not-yet-migrated live system still has config/firewall.json.
# Resolve whichever exists (network first, legacy firewall fallback) so the update
# works on both without any live change. NOTE: FIREWALL_FQDN below is the OPNsense
# HOST (firewall.mgmt.internal) — that is the cicd's lifeline and is intentionally
# NOT renamed here (the host rename is the deferred supervised migration, step 3).
if [[ -f "${CONFIG_DIR}/network.json" ]]; then
    readonly FIREWALL_JSON="${CONFIG_DIR}/network.json"
    readonly NETWORK_MODULE_NAME="network"
else
    readonly FIREWALL_JSON="${CONFIG_DIR}/firewall.json"
    readonly NETWORK_MODULE_NAME="firewall"
fi
FIREWALL_FQDN="firewall.mgmt.internal"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

# ── Check firewallType ───────────────────────────────────────────────

FIREWALL_TYPE="opnsense"
if [[ -f "${FIREWALL_JSON}" ]]; then
    FIREWALL_TYPE=$(jq -r '.firewallType // "opnsense"' "${FIREWALL_JSON}")
fi

if [[ "${FIREWALL_TYPE}" == "NONE" ]]; then
    warn "firewallType=NONE — OPNsense is not managed by TAPPaaS."
    warn "Skipping firewall update. Manage your firewall manually."
    exit 0
fi

# ── OPNsense update ─────────────────────────────────────────────────
#
# Run OPNsense update FIRST, before zone-manager. This ensures any
# package updates (including potential dnspython/unbound fixes) are
# applied before we trigger config regeneration via zone-manager.

debug "Updating OPNsense (base, kernel, and packages)..."
# Fingerprint the installed base+kernel first, so we can tell whether this run
# actually applies a firmware update (→ reboot) vs. a no-op re-run (→ no reboot).
# NOTE: OPNsense's root login shell is csh (opnsense-shell) — it CANNOT parse
# `$(...)`, so run the two version commands plain (csh handles `;`) and join the
# lines locally.
_fw_ver_before="$(ssh root@"$FIREWALL_FQDN" 'freebsd-version -k; freebsd-version -u' 2>/dev/null | tr '\n' '|' || true)"
if [[ "${OPT_DEBUG:-0}" -eq 1 ]]; then
    ssh root@"$FIREWALL_FQDN" "opnsense-update -bkp" || {
        warn "OPNsense update returned non-zero exit code"
    }
else
    # opnsense-update's own output shows with --debug only.
    ssh root@"$FIREWALL_FQDN" "opnsense-update -bkp" 2>&1 | while IFS= read -r _; do
        :
    done || {
        warn "OPNsense update returned non-zero exit code"
    }
fi

# Did the update actually install a new base/kernel? If the fingerprint is
# unchanged, nothing that needs a reboot was applied (package-only updates don't
# need one), so we skip the disruptive firewall reboot on a no-op re-run. If we
# could not read the versions, assume a reboot is needed (safe default).
_fw_ver_after="$(ssh root@"$FIREWALL_FQDN" 'freebsd-version -k; freebsd-version -u' 2>/dev/null | tr '\n' '|' || true)"
_fw_reboot_needed=1
if [[ -n "$_fw_ver_before" && "$_fw_ver_before" == "$_fw_ver_after" ]]; then
    _fw_reboot_needed=0
fi

# ── Reboot firewall ─────────────────────────────────────────────────
#
# Reboot after OPNsense update during the install/update phase. This ensures:
# - Any kernel updates are applied
# - Unbound config is regenerated with current OPNsense state
# - We catch any Unbound/DNSBL issues BEFORE zone-manager runs
# - It serves as a clean slate for zone configuration.
#
# Gated by tappaas.automaticReboot (issue #275): when false the operator
# performs the disruptive firewall reboot manually under supervision, so we
# only warn that it is pending and skip the reboot/wait.

if [[ "$_fw_reboot_needed" -eq 0 ]]; then
    debug "${GN}✓${CL} OPNsense already current (${_fw_ver_after%%|*}) — no base/kernel update, skipping reboot."
elif automatic_reboot_enabled; then
    debug "Rebooting firewall to apply updates..."
    ssh root@"$FIREWALL_FQDN" "shutdown -r now" >/dev/null 2>&1 || true

    # Wait for SSH to go down (firewall is rebooting)
    debug "Waiting for firewall to reboot..."
    sleep 10

    # Wait for SSH to come back (max 5 minutes)
    WAIT_MAX=300
    WAIT_COUNT=0
    while ! ssh -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
            root@"$FIREWALL_FQDN" "echo ok" >/dev/null 2>&1; do
        sleep 5
        WAIT_COUNT=$((WAIT_COUNT + 5))
        if [[ $WAIT_COUNT -ge $WAIT_MAX ]]; then
            error "Firewall did not come back after reboot within ${WAIT_MAX}s"
            exit 1
        fi
    done
    info "  ${GN}✓${CL} OPNsense updated (kernel ${_fw_ver_after%%|*}); firewall rebooted and back online"
else
    warn "${BOLD}automaticReboot=false${CL} — skipping firewall reboot."
    warn "  A reboot is needed to apply OPNsense updates and regenerate Unbound config."
    warn "  Reboot manually under supervision: ssh root@${FIREWALL_FQDN} 'shutdown -r now'"
fi

# ── Verify Unbound DNS is working ────────────────────────────────────
#
# After reboot, OPNsense regenerates Unbound config. If there's a
# Python/dnspython version mismatch (see DESIGN.md, "Troubleshooting:
# Unbound / DNSBL"), Unbound may fail to start. We check DNS here to
# catch the problem early.

debug "Verifying Unbound DNS is responding..."
DNS_CHECK_RETRIES=6
DNS_CHECK_COUNT=0
while ! dig @10.0.0.1 firewall.mgmt.internal +short +timeout=5 >/dev/null 2>&1; do
    DNS_CHECK_COUNT=$((DNS_CHECK_COUNT + 1))
    if [[ $DNS_CHECK_COUNT -ge $DNS_CHECK_RETRIES ]]; then
        warn "Unbound DNS not responding on 10.0.0.1 after ${DNS_CHECK_RETRIES} attempts"
        warn "This may indicate a Python/dnspython version mismatch in OPNsense."
        warn "See src/foundation/network/DESIGN.md (Troubleshooting: Unbound / DNSBL) for recovery steps."
        warn "Quick recovery on the firewall: pluginctl -c unbound_start"
        warn "Attempting to continue, but zone-manager may fail..."
        break
    fi
    sleep 5
    debug "  Unbound not answering yet (attempt ${DNS_CHECK_COUNT} of ${DNS_CHECK_RETRIES})"
done
if [[ $DNS_CHECK_COUNT -lt $DNS_CHECK_RETRIES ]]; then
    debug "${GN}✓${CL} Unbound DNS is responding"
fi

# ── QEMU guest agent: survive a live migration (#793) ───────────────
#
# A live migration resets the agent's virtio channel. FreeBSD's qemu-ga does not
# reopen it unless started with -r (--retry-path), so after a node update or an
# HA move Proxmox lost the agent — no fsfreeze for backups, no clean shutdown —
# until someone restarted it. The os-qemu-guest-agent plugin regenerates
# /etc/rc.conf.d/qemu_guest_agent with no way to add a flag; rc.subr reads
# /usr/local/etc/rc.conf.d/<service> after it, so -r is appended there, keeping
# whatever the plugin set (debug log, blocked RPCs). The agent restarts only
# when the file changed.
_qga_state="$(ssh root@"$FIREWALL_FQDN" 'sh -s' 2>&1 <<'EOF'
f=/usr/local/etc/rc.conf.d/qemu_guest_agent
want='# TAPPaaS (#793): reopen the virtio channel after a live migration resets it.
qemu_guest_agent_flags="${qemu_guest_agent_flags} -r"'
pkg info -e os-qemu-guest-agent || { echo absent; exit 0; }
[ "$(cat "$f" 2>/dev/null)" = "$want" ] && { echo unchanged; exit 0; }
mkdir -p /usr/local/etc/rc.conf.d && printf '%s\n' "$want" > "$f" \
    && service qemu-guest-agent restart >/dev/null 2>&1 && echo changed
EOF
)" || true
case "${_qga_state}" in
    unchanged) debug "${GN}✓${CL} QEMU guest agent reopens its channel after a migration (-r)" ;;
    changed)   info "  ${GN}✓${CL} QEMU guest agent: -r added, so it survives a live migration" ;;
    absent)    warn "QEMU guest agent plugin is not installed on the firewall — Proxmox cannot reach it" ;;
    *)         warn "Could not set the QEMU guest agent's -r flag on the firewall: ${_qga_state:-no answer}" ;;
esac

# ── IPv6 (#149, ADR-030) ─────────────────────────────────────────────
#
# ipv6-manager converges the site's IPv6 from site.json and the zones: the global
# "Allow IPv6" (site.json `ipv6`, absent = false), the WAN's IPv6 (network.wan),
# and each zone with an ipv6Subnet — its /64 and its router advertisements. It
# changes only what differs, reloads only the interfaces it changed, and checks
# the resolver afterwards. A change is shown; an unchanged run is detail.
_ipv6_out="$(/home/tappaas/bin/ipv6-manager --no-ssl-verify apply --config-dir "${CONFIG_DIR}" 2>&1)" && _ipv6_rc=0 || _ipv6_rc=$?
case "${_ipv6_rc}:${_ipv6_out}" in
    0:*changing*|0:*"change(s) applied"*)
                  while IFS= read -r _l; do info "  ${_l}"; done <<< "${_ipv6_out}" ;;
    0:*)          while IFS= read -r _l; do debug "  ${_l}"; done <<< "${_ipv6_out}" ;;
    *)            printf '%s\n' "${_ipv6_out}" >&2
                  warn "ipv6-manager could not bring the site's IPv6 to site.json (continuing)" ;;
esac

# ── DNSSEC (#263) ────────────────────────────────────────────────────
#
# unbound-manager brings Unbound's DNSSEC validation to site.json `dnssec`
# (absent = true). The site's own names are unaffected: OPNsense marks the
# internal domain and the private reverse zones insecure, and split-horizon
# answers are local data. A change reloads Unbound and is checked.
_dnssec="$(jq -r 'if .dnssec == false then "false" else "true" end' "${CONFIG_DIR}/site.json" 2>/dev/null || echo true)"
_sec_out="$(/home/tappaas/bin/unbound-manager --no-ssl-verify dnssec --set "${_dnssec}" 2>&1)" && _sec_rc=0 || _sec_rc=$?
case "${_sec_rc}:${_sec_out}" in
    0:*changing*) while IFS= read -r _l; do info "  ${_l}"; done <<< "${_sec_out}" ;;
    0:*)          while IFS= read -r _l; do debug "  ${_l}"; done <<< "${_sec_out}" ;;
    *)            printf '%s\n' "${_sec_out}" >&2
                  warn "unbound-manager could not bring DNSSEC to site.json (continuing)" ;;
esac

# ── ACME renewal cron ───────────────────────────────────────────────
#
# os-acme-client renews only from a cron job it does not create itself. Setup
# wires it, but a certificate issued before that never got one and expires
# unrenewed: make sure it is there on every update (idempotent).
_cron_out="$(/home/tappaas/bin/acme-manager --no-ssl-verify ensure-cron 2>&1)" && _cron_rc=0 || _cron_rc=$?
case "${_cron_rc}:${_cron_out}" in
    0:*created*) info "  ${_cron_out}" ;;
    0:*)         debug "  ${_cron_out}" ;;
    *)           printf '%s\n' "${_cron_out}" >&2
                 warn "acme-manager could not make sure the certificate renewal cron exists (continuing)" ;;
esac

# ── DNS blocklists (#157) ────────────────────────────────────────────
#
# unbound-manager brings Unbound's DNSBL to site.json `dnsBlocklists` (absent:
# none): the lists, for the zones named (all clients when none), with the
# names never blocked. TAPPaaS owns its own entries only. A change fetches the
# lists, reloads Unbound and is checked. A daily cron job refreshes the lists
# while any blocklist entry exists. A list code the firewall no longer offers
# is skipped, and said as a warning. After a change the resolver is checked
# again five minutes later: a list too big for the firewall is removed again.
_bl_out="$(/home/tappaas/bin/unbound-manager --no-ssl-verify dnsbl --config-dir "${CONFIG_DIR}" 2>&1)" && _bl_rc=0 || _bl_rc=$?
if [[ ${_bl_rc} -eq 0 ]]; then
    while IFS= read -r _l; do
        case "${_l}" in
            "dnsbl: skipped "*|"dnsbl: zone "*) warn "  ${_l}" ;;
            "dnsbl: set "*|"dnsbl: remove "*|"dnsbl: refresh "*|"dnsbl: checking "*|"dnsbl: the resolver "*) info "  ${_l}" ;;
            *) debug "  ${_l}" ;;
        esac
    done <<< "${_bl_out}"
else
    printf '%s\n' "${_bl_out}" >&2
    warn "unbound-manager could not bring the DNS blocklists to site.json (continuing)"
fi

# ── Output levels ───────────────────────────────────────────────────
#
# relog_steps — a filter for a sub-command's stream. Warnings and errors pass
# through as they are; zone-manager's "Step N:" headers and its zone table stay
# [Info] (they say what the update is doing, and what the site looks like);
# everything else — the serves edges, "All planes converged" — is detail, [Debug]. The caller keeps the
# sub-command's exit code (PIPESTATUS), so a failure is never masked.
relog_steps() {
    local line plain table=0
    while IFS= read -r line; do
        plain="$(printf '%s' "${line}" | sed 's/\x1b\[[0-9;]*m//g')"
        # The zone table stays [Info] (operator decision): "Zone Summary:" through
        # its "N zones · …" totals line.
        if [[ "${plain}" == "[Info] Zone Summary:"* ]]; then table=1; fi
        if [[ ${table} -eq 1 ]]; then
            printf '%s\n' "${line}"
            [[ "${plain}" == *" zones · "* ]] && table=0
            continue
        fi
        case "${plain}" in
            "[Warning]"*|"[Error]"*|"[Fatal]"*) printf '%s\n' "${line}" ;;
            "[Info] Step "[0-9]*) printf '%s\n' "${line}" ;;
            "") ;;
            *) debug "  ${plain#\[Info\] }" ;;
        esac
    done
}

# quiet_on_success <label> <command...> — run it with its output captured:
# [Debug] when it succeeds, printed in full (then a warning) when it does not.
quiet_on_success() {
    local label="$1" out rc=0 line
    shift
    out="$("$@" 2>&1)" || rc=$?
    if [[ ${rc} -eq 0 ]]; then
        while IFS= read -r line; do [[ -n "${line}" ]] && debug "  ${line}"; done <<< "${out}"
    else
        printf '%s\n' "${out}"
        warn "${label} returned non-zero (continuing)"
    fi
    return 0
}

# ── Apply zone configuration ────────────────────────────────────────

debug "Applying zone configuration..."
# Via network-manager: it renders zones.effective.json (the environment-link-derived
# edges) and hands THAT to zone-manager. The authored zones.json lacks those
# edges, so the stale-rule reaper would delete them on every update.
_nm_log="$(mktemp "${TMPDIR:-/tmp}/network-reconcile.XXXXXX.log")"
set +e
/home/tappaas/bin/network-manager reconcile --only opnsense --apply 2>&1 | tee "${_nm_log}" | relog_steps
_nm_rc=${PIPESTATUS[0]}
set -e
if [[ ${_nm_rc} -ne 0 ]]; then
    # The filter sent the unlabelled lines to [Debug]; a failure shows them all.
    error "network-manager reconcile --only opnsense --apply failed (rc ${_nm_rc}) — its output:"
    tail -n 60 "${_nm_log}" >&2
    rm -f "${_nm_log}"
    exit "${_nm_rc}"
fi
rm -f "${_nm_log}"

# A module rule that a zone's access-to already passed was left out; the
# sequence map records which. When this update narrowed such an access-to,
# write those modules' rules now rather than at their next update.
if ! /home/tappaas/bin/rules-manager --no-ssl-verify recheck-covered 2>&1 | relog_steps; then
    warn "rules-manager recheck-covered failed — a module whose access-to was narrowed gets its rules at its next update"
fi

# IP blocklists: site.json `ipBlocklists` (empty: none) become URL-table
# aliases the firewall refreshes daily, blocked on the WAN and from every zone.
# After the zones, so every zone's interface exists for the outbound rule.
_ib_out="$(/home/tappaas/bin/rules-manager --no-ssl-verify ip-blocklists --config-dir "${CONFIG_DIR}" 2>&1)" && _ib_rc=0 || _ib_rc=$?
if [[ ${_ib_rc} -eq 0 ]]; then
    while IFS= read -r _l; do
        case "${_l}" in
            "ipbl: zone "*) warn "  ${_l}" ;;
            "ipbl: add "*|"ipbl: update "*|"ipbl: set "*|"ipbl: block "*|"ipbl: remove "*) info "  ${_l}" ;;
            *) debug "  ${_l}" ;;
        esac
    done <<< "${_ib_out}"
else
    printf '%s\n' "${_ib_out}" >&2
    warn "rules-manager could not bring the IP blocklists to site.json (continuing)"
fi

# mDNS across zones (#257): the repeater relays among the zones with
# `"mdns": true` and those modules name in discoveryMdns. After the zone
# reconcile, so a zone's interface exists before it joins.
# A change is shown, a declaration it cannot honour is a warning, an unchanged
# run is detail.
_mdns_out="$(/home/tappaas/bin/mdns-manager --no-ssl-verify apply --config-dir "${CONFIG_DIR}" 2>&1)" && _mdns_rc=0 || _mdns_rc=$?
if [[ ${_mdns_rc} -ne 0 ]]; then
    printf '%s\n' "${_mdns_out}" >&2
    warn "mdns-manager could not bring the mDNS repeater to zones.json (continuing)"
else
    while IFS= read -r _l; do
        case "${_l}" in
            "mdns: relaying among"*|"mdns: no zone relays"*|"") debug "  ${_l}" ;;
            *"left out"*|*"cannot take part"*|*"nothing to relay"*) warn "  ${_l}" ;;
            *) info "  ${_l}" ;;
        esac
    done <<< "${_mdns_out}"
fi

# When zone-manager creates new opt interfaces (e.g. activating testAllowA/testAllowB),
# OPNsense's auto-generated anti-lockout and bootp pass rules for those
# interfaces are NOT regenerated by /api/firewall/filter/apply. Without those
# rules, DHCP DISCOVER from a fresh VM is silently dropped on the new VLAN.
# `configctl filter reload` re-renders the full ruleset, including auto rules.
# A VPN client on the same private LAN as the WAN must reach the WAN's rules. The
# image's config.xml may still block private sources there; drop it before the reload.
if ssh root@"$FIREWALL_FQDN" "grep -q '<blockpriv>' /conf/config.xml" 2>/dev/null; then
    info "Allowing private source addresses on WAN"
    ssh root@"$FIREWALL_FQDN" "sed -i '' '/<blockpriv>/d' /conf/config.xml" \
        || warn "could not clear blockpriv in /conf/config.xml (continuing)"
fi

debug "Reloading OPNsense filter to regenerate auto-rules for any new interfaces..."
ssh root@"$FIREWALL_FQDN" "configctl filter reload" >/dev/null 2>&1 \
    || warn "configctl filter reload returned non-zero (continuing)"

# Compile-check the generated ruleset (#307). OPNsense renders the active filter
# spec to /tmp/rules.debug; `pfctl -nf` parses it WITHOUT loading, so a non-zero
# rc means the ruleset is broken (a malformed rule a reload accepted silently).
# Fail the update here so the deploy stops (and update-module.sh rolls the
# firewall snapshot back) before a broken ruleset is declared healthy.
# Reachability note: the firewall is addressed by FQDN, kept DNS-independent via
# the cicd's static /etc/hosts pin (networking.hosts in tappaas-cicd.nix) so this
# check — and the rollback that may follow — work even if Unbound is down.
debug "Compile-checking the firewall ruleset (pfctl -nf /tmp/rules.debug)..."
if ssh root@"$FIREWALL_FQDN" "pfctl -nf /tmp/rules.debug" >/dev/null 2>&1; then
    debug "${GN}✓${CL} Firewall ruleset compiles cleanly"
else
    error "pfctl ruleset compile-check FAILED — /tmp/rules.debug does not parse."
    error "The firewall ruleset is broken; aborting the update (deploy should roll back)."
    exit 1
fi

# ── Reconcile the firewall's own reverse-proxy entry ────────────────
#
# The firewall is installed in two phases: a bare OPNsense install, then a
# full update once tappaas-cicd exists. The proxy entry that exposes the
# OPNsense GUI (e.g. firewall.<domain>, mgmt-restricted, DNS-01 cert) can only
# be created in the second phase, because it needs caddy-manager and the
# os-caddy plugin — neither present during the bare install. We therefore
# reconcile it here on every update: network:proxy update-service is
# idempotent (creates the domain + handler if missing, re-applies the access
# list / upstream / TLS strategy otherwise), so this is a no-op once converged.
#
# Guarded on the module declaring its self-proxy in its own dependsOn — i.e.
# the operator has opted the GUI in to the reverse proxy. Accept both the new
# network:proxy and the legacy network:proxy (ADR-007 P8 back-compat). The proxy
# details (proxyDomain, proxyPort, proxyUpstreamTls, proxyTls, proxyAllowedZones)
# are read from the deployed module JSON by the service script itself.
if jq -e '(.dependsOn // []) | (index("network:proxy") // index("network:proxy"))' "${FIREWALL_JSON}" >/dev/null 2>&1; then
    debug "Reconciling the network module's own reverse-proxy entry (network:proxy)..."
    if [[ -x "${SCRIPT_DIR}/services/proxy/update-service.sh" ]]; then
        # Reconcile Step 2 already ran this service and reported its warnings;
        # this second pass only matters when it changes something or fails.
        quiet_on_success "network:proxy update-service for the network module" \
            "${SCRIPT_DIR}/services/proxy/update-service.sh" "${NETWORK_MODULE_NAME}"
    else
        warn "  network:proxy update-service.sh not found — skipping self-proxy reconcile"
    fi
fi

# ── Sync Proxmox VM trunks with active VLAN zones (proxmox-manager) ──
#
# A VM's Proxmox netN trunks= list controls which VLAN tags the host's
# vlan-aware bridge forwards to the VM. It is set ONCE at VM creation and never
# updated, so a zone activated afterwards is unreachable: the vlan0.<tag>
# interface exists on OPNsense and dnsmasq listens, but Proxmox's bridge drops
# the VM's tagged frames (the VLAN isn't in the NIC's trunk allowlist) and DHCP
# DISCOVER never arrives. See #194, #335.
#
# `proxmox-manager` (ADR-008) reconciles trunks for EVERY trunk-bearing VM
# (firewall.json carries trunks0="ALL", resolved from zones.json), preserving
# MAC/tag/queues — a trunks-only `qm set` that never recreates the NIC. queues
# is deliberately NOT changed here: changing it on a running VM hot-replugs the
# virtio NIC and drops OPNsense's LAN + VLAN parents until reboot.
debug "Syncing Proxmox VM trunks with active VLAN zones (proxmox-manager)..."
if command -v proxmox-manager >/dev/null 2>&1; then
    # In sync ("0 change(s) applied") is detail; a change or a failure is shown.
    _pm_rc=0
    _pm_out="$(proxmox-manager trunks --apply 2>&1)" || _pm_rc=$?
    if [[ ${_pm_rc} -eq 0 && "${_pm_out}" == *"(0 change(s) applied)"* ]]; then
        while IFS= read -r _l; do [[ -n "${_l}" ]] && debug "  ${_l}"; done <<< "${_pm_out}"
    else
        printf '%s\n' "${_pm_out}"
        [[ ${_pm_rc} -eq 0 ]] || warn "  proxmox-manager reported drift/errors — new VLANs may not receive traffic"
    fi
else
    warn "  proxmox-manager not on PATH — skipping VM trunk sync"
fi

# ── Time service (#716) ─────────────────────────────────────────────
#
# The firewall's ntpd is every guest's first time source, and this update is
# what knocks it over: while the steps above reconfigure OPNsense, its NTP
# replies are held for seconds, the delayed samples poison ntpd's clock filter,
# and it drops to orphan mode for up to an hour (measured on hrossen, 2026-09-24:
# three unrelated servers at an identical −4246.9 ms). Two settings and a
# restart keep guests on real time through that:
#   orphan mode off — an unsynchronised ntpd then says so, and guests move on
#                     to the public servers after their gateway (7f0a23df);
#   iburst + a restart now — the poisoned samples are discarded and the
#                     firewall is disciplined again within seconds.
# Converged on every update (idempotent), so a site gets it at its next sweep.
debug "Converging the firewall's time service (ntpd)..."
_ntp_php="${SCRIPT_DIR}/scripts/ntpd-converge.php"
if [[ -f "${_ntp_php}" ]]; then
    _ntp_out="$(ssh root@"$FIREWALL_FQDN" /bin/sh -c 'php /dev/stdin' < "${_ntp_php}" 2>&1)" || true
    case "${_ntp_out}" in
        CHANGED*)   info "  ${GN}✓${CL} firewall ntpd: ${_ntp_out#CHANGED }" ;;
        UNCHANGED*) debug "  firewall ntpd settings already converged" ;;
        *)          warn "  could not converge the firewall's ntpd settings: ${_ntp_out:-no output}" ;;
    esac
    if ssh root@"$FIREWALL_FQDN" "pluginctl -s ntpd restart" >/dev/null 2>&1; then
        debug "  ntpd restarted (fresh associations after the reconfiguration)"
    else
        warn "  could not restart ntpd on the firewall — it recovers by itself within the hour"
    fi
else
    warn "  ${_ntp_php} missing — firewall ntpd not converged"
fi

# ── CrowdSec (#851) ─────────────────────────────────────────────────
#
# Bans a client at the firewall when the published names' access logs show it
# guessing sign-ins or probing for known exploits — local only, nothing about
# the site's traffic leaves it. Converged on every update (idempotent); a
# failure warns and leaves the rest of the firewall update standing.
debug "Converging CrowdSec on the firewall..."
# Captured: its lines are [Debug] when it converges, and printed as they are
# when it does not, so the warning below has its reason above it.
_cs_out=""
if _cs_out="$(bash "${SCRIPT_DIR}/scripts/crowdsec-converge.sh" 2>&1)"; then
    relog_steps <<< "${_cs_out}"
    debug "  ${GN}✓${CL} CrowdSec converged"
else
    printf '%s\n' "${_cs_out}" | sed 's/\x1b\[[0-9;]*m//g' | while IFS= read -r _l; do [[ -n "${_l}" ]] && warn "  ${_l# }"; done
    warn "  CrowdSec did not converge — the firewall update itself is complete"
fi

# ── The firewall's own log retention ────────────────────────────────
#
# /var/log is a RAM disk: two days when the lines are in Loki, seven when the
# firewall's copy is the only one (scripts/log-retention-converge.sh).
debug "Converging the firewall's log retention..."
if _lr_out="$(bash "${SCRIPT_DIR}/scripts/log-retention-converge.sh" 2>&1)"; then
    relog_steps <<< "${_lr_out}"
else
    printf '%s\n' "${_lr_out}" | sed 's/\x1b\[[0-9;]*m//g' | while IFS= read -r _l; do [[ -n "${_l}" ]] && warn "  ${_l# }"; done
    warn "  the firewall's log retention did not converge — the firewall update itself is complete"
fi

# ── Suricata, alert only (ADR-050 D5) ───────────────────────────────
#
# The IDS on the WAN in PCAP mode with the threat rule sets, its alerts to
# syslog and so to Loki; off while the site's security monitoring is.
debug "Converging Suricata on the firewall..."
_ids_out=""
if _ids_out="$(bash "${SCRIPT_DIR}/scripts/suricata-converge.sh" 2>&1)"; then
    relog_steps <<< "${_ids_out}"
    debug "  ${GN}✓${CL} Suricata converged"
else
    printf '%s\n' "${_ids_out}" | sed 's/\x1b\[[0-9;]*m//g' | while IFS= read -r _l; do [[ -n "${_l}" ]] && warn "  ${_l# }"; done
    warn "  Suricata did not converge — the firewall update itself is complete"
fi

# ── The WAN's address ───────────────────────────────────────────────
#
# site.json network.publicIp "auto" means the provider's address, which the
# firewall's WAN takes by DHCP; nothing in config/ records it. Read what the WAN
# holds now and keep it in /var/lib/tappaas/wan-address.json (run-time state,
# not config), where the topology and the console show it beside "auto". The
# zone record is not touched: the wan zone's ip is a placeholder the schema asks
# for, and rule placement reads it. Exit 3 (the WAN holds no address) drops the
# file; a failed read keeps the last one.
_wan_file="${TAPPAAS_WAN_ADDRESS_FILE:-/var/lib/tappaas/wan-address.json}"
_wan_out="$(/home/tappaas/bin/opnsense-firewall --no-ssl-verify wan --json 2>/dev/null)" && _wan_rc=0 || _wan_rc=$?
if [[ "${_wan_rc}" -eq 0 ]] && jq -e 'type == "object" and has("ipv4")' >/dev/null 2>&1 <<< "${_wan_out}"; then
    if _wan_tmp="$(mktemp "${_wan_file}.XXXXXX" 2>/dev/null)" \
        && jq --arg at "$(date -Is)" '. + {observed: $at}' <<< "${_wan_out}" > "${_wan_tmp}" \
        && mv -f "${_wan_tmp}" "${_wan_file}"; then
        debug "  ${GN}✓${CL} WAN address recorded: $(jq -r '.ipv4 // "no IPv4"' "${_wan_file}")"
    else
        rm -f "${_wan_tmp:-}"
        warn "  could not write ${_wan_file} (continuing)"
    fi
elif [[ "${_wan_rc}" -eq 3 ]]; then
    rm -f "${_wan_file}"
    warn "  the firewall's WAN holds no address"
else
    debug "  could not read the WAN's address (rc ${_wan_rc}); the last one recorded stays"
fi

# Public records TAPPaaS owns (per-service names, experimental) follow the
# WAN: an unchanged address changes nothing, a new one is written to each.
if [[ -s /home/tappaas/config/public-dns.json ]] && command -v ca-manager >/dev/null 2>&1 \
    && ca-manager record sync --help >/dev/null 2>&1; then
    _sync_out="$(ca-manager record sync 2>&1)" \
        || warn "  public DNS records could not all be brought to the WAN's address (ca-manager record list)"
    printf '%s\n' "${_sync_out}" | sed 's/\x1b\[[0-9;]*m//g' | while IFS= read -r _l; do
        case "${_l}" in
            "") ;;
            "[Warning] "*) warn "${_l#\[Warning\] }" ;;
            *"public "*) info "${_l}" ;;
            *) debug "${_l}" ;;
        esac
    done
fi

debug "${GN}✓${CL} Firewall update completed"
