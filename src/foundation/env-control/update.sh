#!/usr/bin/env bash
# update.sh — env-control: check the control plane's directories are there.
# The OS is rebuilt by the nightly run like every NixOS module (ADR-054 D9);
# the Stack managers on it are modules of their own and update themselves.
set -euo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

VMNAME="$(get_config_value 'vmname' "${1:-env-control}")"
ZONE0NAME="$(get_config_value 'zone0' 'srv')"
ENVIRONMENT="$(get_config_value 'environment' '')"
HOST="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 -o BatchMode=yes)
vm() { ssh "${SSH_OPTS[@]}" "tappaas@${HOST}" "$@"; }

for _i in $(seq 1 60); do
    vm "test -d /var/lib/tappaas/stack && test -d /home/tappaas/config" 2>/dev/null && break
    [[ ${_i} -eq 60 ]] && die "  ${VMNAME}: /var/lib/tappaas/stack or ~tappaas/config is missing after 5 minutes — see systemd-tmpfiles on the VM"
    sleep 5
done
info "  ${GN}✓${CL} ${VMNAME} is ready for Stack managers"

# ── The Environment Console (ADR-054 D7) ─────────────────────────────
# The mothership's console build, copied here and run as env-console with the
# environment's settings. A failure here warns: the Stack managers work
# without the console, and the next update tries again.
console_deploy() {
    local cb store gw net group domain cfg
    cb="$(readlink -f "${TAPPAAS_BIN:-/home/tappaas/bin}/console" 2>/dev/null)" || cb=""
    store="${cb%/bin/console}"
    [[ "${store}" =~ ^/nix/store/[a-z0-9]{32}-[^/]+$ ]] \
        || { warn "  the console is not built on the mothership (~/bin/console): ${VMNAME} has no Environment Console yet"; return 0; }
    # Signed with the site's Nix key first, as a guest's own system is: the
    # guest takes nothing else (ADR-033 D8).
    local _nsk="${TAPPAAS_BIN:-/home/tappaas/bin}/nix-site-key.sh" _err
    [[ -r "${_nsk}" ]] && . "${_nsk}"
    if ! declare -F nix_site_key_sign >/dev/null 2>&1 || ! nix_site_key_ensure || ! nix_site_key_sign "${store}"; then
        warn "  could not sign the console with the site's Nix key: ${VMNAME} gets no Environment Console this time"
        return 0
    fi
    _err="$(nix copy --to "ssh-ng://tappaas@${HOST}" "${store}" 2>&1 >/dev/null)" \
        || { warn "  could not copy the console to ${VMNAME}: ${_err##*$'\n'}"; return 0; }
    net="$(jq -r --arg z "${ZONE0NAME}" '.[$z].ip // empty' "${CONFIG_DIR:-/home/tappaas/config}/zones.json" 2>/dev/null)"
    gw="$(awk -F'[./]' 'NF==5 {print $1"."$2"."$3"."($4+1)}' <<<"${net}")"
    [[ -n "${gw}" ]] || { warn "  zone ${ZONE0NAME} has no network in zones.json: the console would believe no sign-in"; return 0; }
    group="${ENVIRONMENT}-admins"
    vm "set -e
sudo ln -sfn '${store}' /var/lib/tappaas/env-console/current
sudo nix-store --add-root /nix/var/nix/gcroots/tappaas-env-console -r '${store}' >/dev/null
printf '%s\\n' 'CONSOLE_ENVIRONMENT=${ENVIRONMENT}' 'CONSOLE_GROUP=${group}' 'CONSOLE_FIREWALL=${gw}' \\
    'CONSOLE_STATE_DIR=/var/lib/tappaas/env-console' 'CONSOLE_GATE_KEY_FILE=/var/lib/tappaas/env-console/gate-key.json' \\
    | sudo install -m 0640 -o root -g env-console /dev/stdin /var/lib/tappaas/env-console/env" \
        || { warn "  could not link the console or write its settings on ${VMNAME}"; return 0; }
    # The gate's key for console.<domain>: read from Authentik here, passed
    # straight to the console's own file; no copy on the mothership.
    cfg="$(cat "${CONFIG_DIR:-/home/tappaas/config}/${VMNAME}.json" 2>/dev/null || echo '{}')"
    domain="$(module_public_domain "${VMNAME}" "${ENVIRONMENT}" "${cfg}")"
    if [[ -n "${domain}" ]]; then
        "${TAPPAAS_BIN:-/home/tappaas/bin}/console" gate-key "${domain}" 2>/dev/null \
            | vm "sudo sh -c 'umask 077 && cat > /var/lib/tappaas/env-console/gate-key.json.new && chown env-console:env-console /var/lib/tappaas/env-console/gate-key.json.new && mv /var/lib/tappaas/env-console/gate-key.json.new /var/lib/tappaas/env-console/gate-key.json'" \
            || warn "  the gate's key for ${domain} could not be handed to the console: sign-in there fails until the next update"
    fi
    vm "sudo systemctl restart tappaas-env-console && sleep 2 && systemctl is-active --quiet tappaas-env-console" \
        && info "  ${GN}✓${CL} the Environment Console runs on ${VMNAME}${domain:+: https://${domain}/} (group ${group})" \
        || warn "  the Environment Console did not start on ${VMNAME} — journalctl -u tappaas-env-console there"
}
console_deploy
install_note "  ${VMNAME} is ${ENVIRONMENT:-the environment}'s control plane: ${HOST}"
