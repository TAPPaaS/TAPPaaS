#!/usr/bin/env bash
# lib/satellite-lib.sh — what the satellite module's lifecycle scripts share
# (ADR-010 §8.4). The satellite is a `kind: machine` module: module-manager adds,
# updates, tests and deletes it through install.sh / update.sh / test.sh /
# delete.sh, which are thin wrappers over the functions here.
#
# Sourced after common-install-routines.sh (info/warn/error/die, colours).
# sat_load sets: INSTANCE SAT_CFG SAT_NAME ADDRESS SAT_USER SAT_ROLES SAT_OS SAT_MGMT
#
# shellcheck shell=bash

SAT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SATELLITE_SRC="${SATELLITE_SRC:-$(cd "${SAT_LIB_DIR}/.." && pwd)}"
# shellcheck source=provision.sh
. "${SAT_LIB_DIR}/provision.sh"
# shellcheck source=tunnel.sh
. "${SAT_LIB_DIR}/tunnel.sh"
# shellcheck source=../../tappaas-cicd/lib/opnsense-wg.sh
. "${SATELLITE_SRC}/../tappaas-cicd/lib/opnsense-wg.sh"

# The mothership's own key: authorized on a managed satellite, removed by lockdown.
SAT_CICD_PUB="${SAT_CICD_PUB:-${HOME}/.ssh/id_ed25519.pub}"
# Roles a satellite takes at `module add` (or modify); `backup` is set by
# --lockdown (§8.4.4). mail-relay needs a managed satellite (§8.4.11).
SAT_ADD_ROLES="reverse-proxy admin-vpn mail-relay"

# sat_load <instance> — load config/<instance>.json. A satellite from before
# ADR-010 §8.4 is config/satellite-<name>.json; naming it by <name> still works
# for one release.
sat_load() {
    INSTANCE="${1:?usage: <instance>}"
    local dir="${CONFIG_DIR:-/home/tappaas/config}"
    SAT_CFG="${dir}/${INSTANCE}.json"
    if [[ ! -f "${SAT_CFG}" && -f "${dir}/satellite-${INSTANCE}.json" ]]; then
        SAT_CFG="${dir}/satellite-${INSTANCE}.json"
        INSTANCE="satellite-${INSTANCE}"
    fi
    [[ -f "${SAT_CFG}" ]] || die "no config for '${INSTANCE}' (${SAT_CFG}) — add one: module-manager module add satellite --address <public-ip>"
    jq empty "${SAT_CFG}" 2>/dev/null || die "${SAT_CFG} is not valid JSON"
    # The name the OPNsense side knows it by (tappaas-<name>, tappaas-edge-<name>).
    SAT_NAME="$(jq -r '.name // empty' "${SAT_CFG}")"
    [[ -n "${SAT_NAME}" ]] || SAT_NAME="${INSTANCE}"
    # Its public address: how the tunnel, the relay and a managed login reach it.
    ADDRESS="$(jq -r '.address // .host.publicIp // empty' "${SAT_CFG}")"
    SAT_USER="$(jq -r '.host.sshUser // "root"' "${SAT_CFG}")"
    SAT_ROLES="$(jq -r '(.roles // []) | join(",")' "${SAT_CFG}")"
    SAT_OS="$(jq -r '.os // "debian"' "${SAT_CFG}")"
    SAT_MGMT="$(jq -r '.management // "managed"' "${SAT_CFG}")"
    return 0
}

# sat_load_or_name <instance> [name] — sat_load, or, when the config is gone (a
# failed install removed it, an archive was moved away), the satellite known by
# its name alone: what decommission needs to find its OPNsense objects
# (tappaas-edge-<name>, tappaas-<name>, its tunnel). The name defaults to the
# instance. SAT_NO_CONFIG=1 then.
sat_load_or_name() {
    local dir="${CONFIG_DIR:-/home/tappaas/config}"
    SAT_NO_CONFIG=0
    if [[ -f "${dir}/${1}.json" || -f "${dir}/satellite-${1}.json" ]]; then sat_load "$1"; return 0; fi
    INSTANCE="${1:?usage: <instance> [name]}"
    SAT_CFG="${dir}/${INSTANCE}.json"   # absent: every config read finds nothing
    SAT_NAME="${2:-${INSTANCE}}"
    ADDRESS=""; SAT_USER="root"; SAT_ROLES=""; SAT_OS="debian"; SAT_MGMT="managed"
    SAT_NO_CONFIG=1
    return 0
}

# sat_has_role <role>
sat_has_role() { [[ ",${SAT_ROLES}," == *",$1,"* ]]; }

# sat_set <jq-filter> [jq args...] — rewrite the instance's config in place,
# keeping its mode and owner (#525).
sat_set() {
    local filter="$1"; shift
    local tmp="${SAT_CFG}.sat.tmp"
    cp -p "${SAT_CFG}" "${tmp}" || die "cannot stage ${SAT_CFG}"
    if jq "$@" "${filter}" "${SAT_CFG}" > "${tmp}" && jq empty "${tmp}" 2>/dev/null; then
        mv -f "${tmp}" "${SAT_CFG}"
    else
        rm -f "${tmp}"; die "could not update ${SAT_CFG}"
    fi
}

# sat_ssh <command...> — root on the satellite by the mothership's key only (no
# agent), as the sweep reaches a managed machine. The one way update/test log in.
sat_ssh() {
    SSH_AUTH_SOCK='' ssh -n -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new \
        -o IdentitiesOnly=yes -i "${SAT_CICD_PUB%.pub}" -o LogLevel=ERROR \
        "${SAT_USER}@${ADDRESS}" "$@"
}

# sat_pulse_ensure — the satellite watches its home site (ADR-031 P3): the pulse,
# with postfix delivering directly, mails the Site's operator when the home
# firewall's handshake on the infra tunnel goes stale. Installed on a managed
# satellite by install and every update; it keeps running after a lockdown.
sat_pulse_ensure() {
    local lib="${SAT_LIB_DIR:-$(dirname "${BASH_SOURCE[0]}")}/../../backup/lib/pbs-pulse.sh"
    [[ -r "${lib}" ]] || { warn "  the pulse is not available (${lib})"; return 1; }
    # shellcheck source=../../backup/lib/pbs-pulse.sh disable=SC1091
    . "${lib}"
    pulse_ensure "${ADDRESS}" "$(pulse_satellite_json)"
}

# sat_key_only_wanted — rc 0 unless the config says sshKeyOnly=false (#756).
sat_key_only_wanted() { [[ "$(jq -r 'if has("sshKeyOnly") then .sshKeyOnly else true end' "${SAT_CFG}")" != "false" ]]; }

# sat_key_only <user@host> <apply|remove|check> — tappaas-cicd/scripts/ssh-key-only.sh
# on the satellite, fed over a key login (the operator's, during provisioning).
sat_key_only() {
    local script cmd="bash -s -- $2"
    script="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../tappaas-cicd/scripts" && pwd)/ssh-key-only.sh"
    [[ "${SAT_USER}" == root ]] || cmd="sudo -n ${cmd}"
    ssh -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        -o ConnectTimeout=10 -o BatchMode=yes -o PasswordAuthentication=no "$1" "${cmd}" < "${script}"
}

# sat_operator_keys — the operator's out-of-band public keys, one per line: the
# config's host.operatorSshKeys, else TAPPAAS_OPERATOR_KEY (a key or a file),
# else what the forwarded agent holds (`module add` runs over `ssh -A`). Never
# the mothership's own key: that one is for managing, and lockdown removes it.
sat_operator_keys() {
    local keys cicd=""
    keys="$(jq -r '(.host.operatorSshKeys // [])[]' "${SAT_CFG}")"
    if [[ -z "${keys}" && -n "${TAPPAAS_OPERATOR_KEY:-}" ]]; then
        if [[ -f "${TAPPAAS_OPERATOR_KEY}" ]]; then keys="$(cat "${TAPPAAS_OPERATOR_KEY}")"; else keys="${TAPPAAS_OPERATOR_KEY}"; fi
    fi
    [[ -n "${keys}" ]] || keys="$(ssh-add -L 2>/dev/null | grep -E '^(ssh-|ecdsa-|sk-)' || true)"
    [[ -f "${SAT_CICD_PUB}" ]] && cicd="$(awk '{print $2}' "${SAT_CICD_PUB}")"
    awk -v c="${cicd}" 'NF>=2 && (c == "" || $2 != c)' <<< "${keys}"
}

# sat_check_roles — the roles a satellite can be added with.
sat_check_roles() {
    [[ -n "${SAT_ROLES}" ]] || die "${INSTANCE}: no roles — give them at add: --roles '[\"reverse-proxy\",\"admin-vpn\"]'"
    local r
    for r in ${SAT_ROLES//,/ }; do
        if [[ "${r}" == backup ]]; then
            [[ "${SAT_MGMT}" == unmanaged ]] && continue
            die "${INSTANCE}: the backup role is set by locking the satellite down as a pull vault — add it without, then: module-manager module modify ${INSTANCE} --lockdown"
        fi
        [[ " ${SAT_ADD_ROLES} " == *" ${r} "* ]] || die "${INSTANCE}: unknown role '${r}' (${SAT_ADD_ROLES// /, })"
        if [[ "${r}" == mail-relay && "${SAT_MGMT}" != managed ]]; then
            die "${INSTANCE}: mail-relay on a locked-down satellite is refused — a vault opens no path home"
        fi
    done
}

# sat_edge_rules_ensure — the OPNsense edge rules the roles need (idempotent).
sat_edge_rules_ensure() {
    if sat_has_role reverse-proxy || sat_has_role admin-vpn; then
        sat_ensure_edge_rules "${SAT_ROLES}" >/dev/null || return 1
    fi
    return 0
}

# sat_opnsense_uuid <client|server> — the tunnel's OPNsense object, by name.
sat_opnsense_uuid() {
    local path name
    case "$1" in
        client) path=/api/wireguard/client/searchClient; name="tappaas-${SAT_NAME}" ;;
        server) path=/api/wireguard/server/searchServer; name="tappaas-edge-${SAT_NAME}" ;;
        *) return 1 ;;
    esac
    _ow_api "${path}" | jq -r --arg n "${name}" '.rows[]? | select(.name==$n) | .uuid' | head -1
}

# sat_install — provision the machine and wire the home side (ADR-010 §5, §8.4.1).
# Everything that can refuse runs before anything is wired on OPNsense: the
# config checks, the logins, the InterfaceAssign patch (mail-relay) and the
# rendering of the machine's config. From the first OPNsense object on, a
# failure takes what this run wired away again (sat_unwire), so the next `module
# add` starts clean. A role whose home side cannot be set up fails the install.
sat_install() {
    [[ -n "${ADDRESS}" ]] || die "${INSTANCE}: no address — give the satellite's public IPv4: module-manager module add satellite --address <public-ip>"
    # A satellite is Debian (ADR-010 §5.1). The NixOS option was retired in #712:
    # it tracked an end-of-life branch with no lock, no test exercised it, and the
    # vault role refused it outright — so selecting it got you an unpinned,
    # untested machine that could not do the job most satellites exist for.
    [[ "${SAT_OS}" == debian ]] || die "${INSTANCE}: os must be debian, not '${SAT_OS}' — the NixOS satellite is no longer supported"
    sat_check_roles
    sat_check_ssh_config "${SAT_CFG}" || die "${INSTANCE}: the sshPort settings are refused (above)"
    sat_check_mail_config "${SAT_CFG}" || die "${INSTANCE}: the mail-relay settings are refused (above)"
    command -v jq >/dev/null || die "jq required"

    local keys; keys="$(sat_operator_keys)"
    [[ -n "${keys}" ]] || die "no operator key — run 'module add' over 'ssh -A' so your workstation's key is forwarded, or set TAPPAAS_OPERATOR_KEY (a public key or a file)"
    if ! jq -e '(.host.operatorSshKeys // []) | length > 0' "${SAT_CFG}" >/dev/null; then
        sat_set '.host = ((.host // {}) + {operatorSshKeys: ($k | split("\n") | map(select(length > 0)))})' --arg k "${keys}"
        info "  recorded $(wc -l <<< "${keys}" | tr -d ' ') operator key(s) — your out-of-band access"
    fi

    local sname="tappaas-edge-${SAT_NAME}" cname="tappaas-${SAT_NAME}" target="${SAT_USER}@${ADDRESS}"
    if [[ -n "$(sat_opnsense_uuid server)" ]]; then
        die "OPNsense already has ${sname} — a satellite of this name is wired. To provision it again, take that down first: module-manager module delete ${INSTANCE} --decommission (works with its config gone; for an instance not named after the module: ${SATELLITE_SRC}/delete.sh ${INSTANCE}), then add it"
    fi

    info "${BOLD}Satellite ${BL}${INSTANCE}${CL}${BOLD}: ${ADDRESS}, os ${SAT_OS}, roles ${SAT_ROLES}, ${SAT_MGMT}${CL}"
    # The operator's key (forwarded agent) reaches the stock Debian host.
    ssh -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=10 -o BatchMode=yes "${target}" true 2>/dev/null \
        || die "cannot log in to ${target} — run 'module add' over 'ssh -A' so your operator key reaches it"
    [[ "${SAT_MGMT}" != managed || -f "${SAT_CICD_PUB}" ]] || die "no ${SAT_CICD_PUB} — a managed satellite authorizes the mothership's key"
    if sat_has_role mail-relay; then
        # The tunnel is assigned as an interface through the InterfaceAssign patch.
        sat_patch_ensure || die "${INSTANCE}: mail-relay needs OPNsense's InterfaceAssign patch (above) — nothing was wired"
        local relayed=()
        mapfile -t relayed < <(sat_relay_modules "${SAT_CFG}")
        sat_relay_mark ${relayed[@]+"${relayed[@]}"} || die "${INSTANCE}: the relayed modules could not be marked natVia=satellite (above) — nothing was wired"
    fi

    info "  [1/6] render Debian configs"
    local kp home_priv home_pub cdir cicd_key=""
    kp="$(ow_genkey)" || die "could not generate the tunnel's home key"
    home_priv="${kp% *}"; home_pub="${kp#* }"
    cdir="$(mktemp -d)"
    [[ "${SAT_MGMT}" == managed ]] && cicd_key="${SAT_CICD_PUB}"
    sat_gen_debian_configs "${SAT_CFG}" "${home_pub}" "${cdir}" "${cicd_key}" \
        || die "Debian config generation failed — nothing was wired"

    # From here a failure undoes what this run wired on OPNsense.
    SAT_INSTALL_WIRED=1
    trap '_sat_install_undo' EXIT
    info "  [2/6] OPNsense home WG server ${sname}"
    local srv
    srv="$(ow_add_server "${sname}" "${SAT_HOME_ADDR}/31" "${home_priv}" "${home_pub}")"
    [[ -n "${srv}" ]] || die "OPNsense addServer failed"

    info "  [3/6] provision Debian on ${target}"
    sat_provision_debian "$(sat_assemble_debian_deploy "${cdir}")" "${target}" || die "Debian provisioning failed"

    # Key-only SSH, unless the config says sshKeyOnly=false (#756): TAPPaaS built
    # this machine from keys, so no one's password access is lost. Over the
    # operator's key, which reaches a managed and an unmanaged satellite alike; a
    # managed one is re-checked by every update (debianhost/update.sh).
    if sat_key_only_wanted; then
        local ko
        ko="$(sat_key_only "${target}" apply 2>&1)" || { printf '%s\n' "${ko}" >&2; die "key-only SSH could not be enforced on ${target} — or add it with --sshKeyOnly false"; }
        info "  ${GN}✓${CL} ${ko##*$'\n'}"
    else
        info "  sshKeyOnly is false — SSH left as the image has it"
    fi

    info "  [4/6] read back the satellite's tunnel key"
    local sat_pub
    sat_pub="$(sat_read_pubkey "${target}")" || die "could not read the satellite's public key — run 'module add' over 'ssh -A'"

    info "  [5/6] OPNsense peer ${cname}"
    local cli
    cli="$(ow_add_client "${cname}" "${sat_pub}" "${ADDRESS}" "${SAT_WGPORT}" "${SAT_KEEPALIVE}" "${SAT_SAT_ADDR}/32" "${srv}")"
    [[ -n "${cli}" ]] || die "OPNsense addClient failed"
    ow_link_server_peer "${srv}" "${sname}" "${SAT_HOME_ADDR}/31" "${home_priv}" "${home_pub}" "${cli}" >/dev/null
    ow_enable_and_apply >/dev/null

    info "  [6/6] OPNsense edge rules for ${SAT_ROLES}; ${SAT_NAME}.${SAT_DNS_ZONE}.internal at the tunnel end"
    sat_edge_rules_ensure || warn "  edge rule setup reported an issue"
    sat_ssh_home ensure || warn "  the sshPort path to the mothership could not be set up — the next update retries"
    if sat_has_role mail-relay; then
        # The role's home side — the tunnel's interface, gateway and outbound NAT —
        # is what mail-relay is: without it the install has not succeeded.
        sat_mail_home ensure || die "the mail path through ${SAT_NAME} could not be set up at home (above)"
        sat_mail_modules_reconcile || warn "  some relayed modules' forwards could not be re-derived (above) — they are held, not on the WAN; the next update retries"
    fi
    sat_dns_ensure || warn "  the satellite's DNS entry could not be registered"
    sleep 12
    info "  peer: $(ow_peer_status)"

    if [[ "${SAT_MGMT}" == managed ]]; then
        sat_ssh true || die "the mothership's key does not reach ${target} — it should have been authorized by provisioning"
        info "  ${GN}✓${CL} managed: the mothership reaches ${ADDRESS}; the sweep patches it"
        sat_pulse_ensure || warn "  the satellite does not watch the home site yet — the next update retries"
    fi
    SAT_INSTALL_WIRED=0
    trap - EXIT
    rm -rf "${cdir}"
    info "${GN}✓${CL} satellite ${INSTANCE} provisioned"
}

# _sat_install_undo — the EXIT trap of a failing install: take what it wired on
# OPNsense away again. The machine keeps what was provisioned; adding it again
# provisions it over.
_sat_install_undo() {
    local rc=$?
    [[ "${rc}" -ne 0 && "${SAT_INSTALL_WIRED:-0}" == 1 ]] || return 0
    SAT_INSTALL_WIRED=0
    warn "  the install failed — taking what it wired on OPNsense away again"
    ( sat_unwire ) || warn "  not all of it could be removed — finish with: module-manager module delete ${INSTANCE} --decommission"
    return "${rc}"
}

# sat_unwire — the Site's side of the satellite, taken down: the relayed
# modules' forwards (held, never moved to the WAN) and the tunnel's mail objects,
# the OPNsense peer and tunnel server, the sshPort path, the DNS entry, a
# vault's read access to the Site's PBS, and the edge rules when no other
# satellite needs them. Found by name (tappaas-edge-<name>), so it works from
# the name alone when the config is gone. The machine is never touched.
sat_unwire() {
    local cli srv
    # Mail through it, first — its tunnel interface is found through the server.
    # The modules it relays are marked natVia=satellite, so they keep that after
    # this config is gone: their forwards and outbound SMTP are taken away, never
    # moved to the WAN (another satellite naming them takes them over). Then the
    # tunnel's objects go.
    local mods=() ifn
    ifn="$(sat_tunnel_ifname)"
    mapfile -t mods < <({ sat_relay_modules "${SAT_CFG}"; [[ -z "${ifn}" ]] || sat_mail_tunnel_modules; } | sort -u | grep .)
    if [[ ${#mods[@]} -gt 0 ]]; then
        sat_relay_mark "${mods[@]}" \
            || die "${INSTANCE}: the modules it relays could not all be marked natVia=satellite (above) — nothing is taken down, so none of them moves to the WAN"
        TAPPAAS_RELAY_EXCLUDE="${TAPPAAS_RELAY_EXCLUDE:+${TAPPAAS_RELAY_EXCLUDE} }${INSTANCE}" sat_mail_modules_reconcile || true
    fi
    [[ -z "${ifn}" ]] || sat_mail_home remove || true
    cli="$(sat_opnsense_uuid client)"; srv="$(sat_opnsense_uuid server)"
    [[ -n "${cli}" ]] && { ow_del_client "${cli}"; info "  removed OPNsense peer tappaas-${SAT_NAME}"; }
    [[ -n "${srv}" ]] && { ow_del_server "${srv}"; info "  removed OPNsense server tappaas-edge-${SAT_NAME}"; }
    [[ -n "${cli}${srv}" ]] || info "  no OPNsense tunnel objects for ${SAT_NAME} — nothing to remove there"
    local r; r="$(sat_pbs_rule_uuid)"
    [[ -n "${r}" ]] && { _ow_api -X POST "/api/firewall/filter/delRule/${r}" >/dev/null; info "  removed $(sat_pbs_rule_desc)"; }
    sat_ssh_home remove || true
    sat_dns_remove || true
    # A vault's read access to the Site's PBS (the `remote` peer lockdown added).
    if [[ -f "${CONFIG_DIR:-/home/tappaas/config}/remote-${SAT_NAME}.json" ]]; then
        if backup-manager peer delete remote "${SAT_NAME}"; then
            info "  revoked ${SAT_NAME}'s read access to the Site's PBS"
        else
            warn "  could not revoke ${SAT_NAME}'s read access to the Site's PBS — run: backup-manager peer delete remote ${SAT_NAME}"
        fi
    fi
    if [[ -z "$(sat_other_satellites)" ]]; then
        local d uuid
        for d in "tappaas-satellite edge->caddy 80" "tappaas-satellite edge->caddy 443" \
                 "tappaas-satellite edge->admin-wg" "tappaas-satellite edge->home-pbs"; do
            uuid="$(_ow_api /api/firewall/filter/searchRule | jq -r --arg d "${d}" '.rows[]? | select(.description==$d) | .uuid' | head -1)"
            [[ -n "${uuid}" ]] && { _ow_api -X POST "/api/firewall/filter/delRule/${uuid}" >/dev/null; info "  removed rule '${d}'"; }
        done
        _ow_api -X POST /api/firewall/filter/apply >/dev/null
    else
        info "  edge rules kept — still used by: $(sat_other_satellites | tr '\n' ' ')"
    fi
    ow_enable_and_apply >/dev/null
}

# sat_decommission — take the Site's side of the satellite down (ADR-010 §8.4.5):
# sat_unwire, for a satellite that is not the Site's PBS Host. The machine
# itself — and any copy a vault holds — is never touched.
sat_decommission() {
    sat_is_pbs_host && die "${INSTANCE} is the Site's PBS Host (backup.json node) — taking it down would cut every backup; move the PBS first"
    if [[ "${SAT_NO_CONFIG:-0}" == 1 ]]; then
        # By name alone: only when OPNsense has something under it, so a mistyped
        # name takes nothing down (not even the shared edge rules).
        [[ -n "$(sat_opnsense_uuid server)$(sat_opnsense_uuid client)" ]] \
            || die "no config for '${INSTANCE}', and OPNsense has nothing named tappaas-edge-${SAT_NAME} or tappaas-${SAT_NAME} — nothing to take down (another name? ${0##*/} ${INSTANCE} <name>)"
        info "  no config for '${INSTANCE}' — taking down what OPNsense has under the name ${SAT_NAME}"
    fi
    sat_unwire
    warn "  the machine at ${ADDRESS:-?} is untouched — destroying it is yours to do in the provider's console"
    info "${GN}✓${CL} ${INSTANCE}: the Site's side is taken down"
}

# sat_other_satellites — the other satellite instances in config/, one per line.
sat_other_satellites() {
    local dir="${CONFIG_DIR:-/home/tappaas/config}" f
    for f in "${dir}"/*.json; do
        [[ -f "${f}" && "${f}" != "${SAT_CFG}" ]] || continue
        if [[ "$(basename "${f}")" == satellite-*.json ]] \
           || jq -e '((.moduleSource // .location // "") | split("/") | last) == "satellite"' "${f}" >/dev/null 2>&1; then
            basename "${f}" .json
        fi
    done
}

# sat_home_pbs_address — the address of the Site's PBS, as the vault reaches it
# through the tunnel: vault.pull.homePbsHost when recorded, else the PBS's own
# DNS name (backup's instance name in its zone, ADR-012 §2.7) resolved here — the
# satellite resolves no home names, and its tunnel admits addresses only.
sat_home_pbs_address() {
    local dir="${CONFIG_DIR:-/home/tappaas/config}" h zone
    h="$(jq -r '(.vault // .backup // {}).pull.homePbsHost // empty' "${SAT_CFG}")"
    if [[ -z "${h}" ]]; then
        zone="$(jq -r '.zone0 // "mgmt"' "${dir}/backup.json" 2>/dev/null)"
        h="backup.${zone:-mgmt}.internal"
    fi
    if [[ "${h}" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then printf '%s' "${h}"; return 0; fi
    getent ahostsv4 "${h}" 2>/dev/null | awk 'NR==1 {print $1}'
}

# sat_pbs_fingerprint <address> — the SHA-256 fingerprint of the PBS's TLS
# certificate, as the PBS itself reports it, read over the mothership's root key
# on its Host (as the `remote` peer's onboarding does): the vault pins it.
sat_pbs_fingerprint() {
    ssh -n -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
        "root@$1" 'proxmox-backup-manager cert info' 2>/dev/null \
        | sed -n 's/^Fingerprint (sha256): //p' | head -1
}

# sat_lockdown — make a managed satellite the Site's off-site vault (ADR-010
# §8.4.4). Everything is done over the mothership's key, and removing that key is
# the last thing that happens: until then a failure leaves a managed satellite
# that can be fixed and locked down again.
#   home: a read-only login on the Site's PBS, granted like any `remote` peer
#         (DatastoreReader, one namespace, not propagated — ADR-012 §1.4)
#   OPNsense: edge -> the PBS :8007
#   satellite: the backup role (PBS, datastore, pull, prune), unattended
#         security upgrades, and — last — the mothership's key removed
# Recorded after: roles + backup, vault.pull, management: unmanaged.
sat_lockdown() {
    local dir="${CONFIG_DIR:-/home/tappaas/config}" bj
    bj="${dir}/backup.json"
    [[ "${SAT_MGMT}" == managed ]] || die "${INSTANCE} is already locked down (management: ${SAT_MGMT})"
    [[ "${SAT_OS}" == debian ]] || die "${INSTANCE} runs ${SAT_OS}: the vault runs only on a Debian satellite (it uses the official PBS packages)"
    [[ -n "${ADDRESS}" ]] || die "${INSTANCE} records no address"
    [[ -f "${bj}" ]] || die "no config/backup.json — there is no Site PBS for the vault to pull"
    [[ "$(jq -r '.node // empty' "${bj}")" != "${INSTANCE}" ]] \
        || die "${INSTANCE} is the Site's PBS Host (backup.json node) — the Site's only copy cannot also be its protected copy"
    case "$(jq -r '.placementState // empty' "${bj}")" in
        node|node:*|local) ;;
        *) die "backup placement is '$(jq -r '.placementState // "empty"' "${bj}")' — the vault pulls a PBS of the Site's own; there is none; place the Site's PBS first (backup-manager placement)" ;;
    esac
    jq -e '(.host.operatorSshKeys // []) | length > 0' "${SAT_CFG}" >/dev/null \
        || die "${INSTANCE} records no operator key — after lockdown nothing else could log in"
    [[ -z "$(sat_ssh_port)" ]] \
        || die "${INSTANCE} relays SSH to the mothership (sshPort) — a vault opens no path home; turn it off first: module-manager module modify ${INSTANCE} --set sshPort=0"
    ! sat_has_role mail-relay \
        || die "${INSTANCE} carries mail into the Site (mail-relay) — a vault opens no path home; take the role off first, or relay mail through another satellite"
    sat_ssh true || die "the mothership cannot log in to ${ADDRESS} — lockdown runs over its key"
    command -v backup-manager >/dev/null || die "backup-manager not on PATH"

    local pbs fp store authid="${SAT_NAME}@pbs" pw home_pub srv
    pbs="$(sat_home_pbs_address)"
    [[ -n "${pbs}" ]] || die "cannot resolve the Site's PBS to an address — set vault.pull.homePbsHost"
    fp="$(sat_pbs_fingerprint "${pbs}")"
    [[ -n "${fp}" ]] || die "cannot read the PBS certificate's fingerprint on ${pbs} (root by the mothership's key: proxmox-backup-manager cert info)"
    store="$(jq -r '.pbsStorageName // "tappaas_backup"' "${bj}")"
    srv="$(sat_opnsense_uuid server)"
    [[ -n "${srv}" ]] || die "OPNsense has no tunnel server tappaas-edge-${SAT_NAME} — is ${INSTANCE} wired?"
    home_pub="$(_ow_api "/api/wireguard/server/getServer/${srv}" | jq -r '.server.pubkey // empty')"
    [[ -n "${home_pub}" ]] || die "cannot read the OPNsense end of the tunnel"
    info "${BOLD}Locking ${BL}${INSTANCE}${CL}${BOLD} down as the off-site vault: pulls ${pbs}:${SAT_HOME_PBS_PORT} (${store}) as ${authid}${CL}"

    # 1. home: the read-only login, as a `remote` peer of the satellite's name
    pw="$(head -c 48 /dev/urandom | base64 | tr -d '/+=\n' | head -c 40)"
    [[ ${#pw} -ge 32 ]] || die "could not generate a password for ${authid}"
    # Where the vault is: the location it names (ADR-036 D2); a satellite
    # migration 0021 has not reached still carries a physicalLocation.
    local place=()
    local c; c="$(jq -r 'if (.location | type) == "string" and (.location | contains("/") | not) then .location else empty end' "${SAT_CFG}")"
    if [[ -n "${c}" ]]; then
        place=(--location "${c}")
    elif c="$(jq -r '.physicalLocation.country // empty' "${SAT_CFG}")"; [[ -n "${c}" ]]; then
        place=(--country "${c}")
        c="$(jq -r '.physicalLocation.city // empty' "${SAT_CFG}")"; [[ -n "${c}" ]] && place+=(--city "${c}")
        c="$(jq -r '.physicalLocation.building // empty' "${SAT_CFG}")"; [[ -n "${c}" ]] && place+=(--building "${c}")
    fi
    info "  [1/4] the Site's PBS: read-only login ${authid}"
    TAPPAAS_REMOTE_PASSWORD="${pw}" backup-manager peer add remote "${SAT_NAME}" --auth-id "${authid}" \
        ${place[@]+"${place[@]}"} --force \
        || die "could not grant ${authid} read access on the Site's PBS — nothing on the satellite changed"

    # 2. what the satellite is told (rendered as the locked-down config)
    sat_set '.vault = ((.vault // {}) + {pull: (((.vault // {}).pull // {}) + {homePbsHost: $h, homeDatastore: $st, authId: $a, fingerprint: $fp})})' \
        --arg h "${pbs}" --arg st "${store}" --arg a "${authid}" --arg fp "${fp}"
    local cdir tmpcfg; cdir="$(mktemp -d)"; tmpcfg="${cdir}/instance.json"
    jq '.management = "unmanaged" | .roles = ((.roles // []) + ["backup"] | unique)' "${SAT_CFG}" > "${tmpcfg}"
    sat_gen_debian_configs "${tmpcfg}" "${home_pub}" "${cdir}" "${SAT_CICD_PUB}" || die "config rendering failed"
    TAPPAAS_SAT_PBS_TOKEN="${pw}" sat_gen_backup_config "${tmpcfg}" "${cdir}"
    rm -f "${tmpcfg}"
    sat_assemble_debian_deploy "${cdir}" >/dev/null
    sat_assemble_backup_deploy "${cdir}"

    info "  [2/4] OPNsense: edge -> ${pbs}:${SAT_HOME_PBS_PORT}"
    sat_ensure_edge_pbs_rule "${pbs}" >/dev/null || die "could not add the edge -> PBS rule — nothing on the satellite changed"

    info "  [3/4] the satellite: the vault, self-patching, and — last — the mothership's key removed"
    sat_deploy_run "${cdir}" "${SAT_USER}@${ADDRESS}" "${SAT_CICD_PUB%.pub}" \
        provision-debian.sh provision-backup.sh set-management.sh \
        || die "provisioning the vault failed — see above. If the mothership still logs in, fix the cause and run --lockdown again"
    rm -rf "${cdir}"

    info "  [4/4] check and record"
    if sat_ssh true 2>/dev/null; then
        die "the mothership can still log in to ${ADDRESS} — the lockdown did not take; ${INSTANCE} stays managed"
    fi
    sat_set '.management = "unmanaged" | .roles = ((.roles // []) + ["backup"] | unique)'
    info "${GN}✓${CL} ${INSTANCE} is locked down: it pulls the Site's PBS, patches itself, and admits no login from home"
    info "  Only your operator key reaches it now. The sweep skips it; 'module-manager module test ${INSTANCE}' checks it from OPNsense."
}


# ── The satellite as the Site's PBS Host (ADR-010 §8.4.3) ────────────
#
# The nodes reach a satellite only through its tunnel, so being the PBS Host
# needs three things a relay does not: a DNS entry at its tunnel end (the PBS
# name is an alias of it, ADR-012 §2.7), an OPNsense rule letting the nodes
# reach it, and the tunnel and host firewall admitting them — to :8007 only.

SAT_DNS_ZONE="${SAT_DNS_ZONE:-mgmt}"

# sat_mgmt_subnet / sat_mgmt_iface — the nodes' zone, from zones.json.
sat_mgmt_subnet() { jq -r '.mgmt.ip // "10.0.0.0/24"' "${CONFIG_DIR:-/home/tappaas/config}/zones.json" 2>/dev/null || echo 10.0.0.0/24; }
sat_mgmt_iface()  { jq -r '.mgmt.bridge // "lan"' "${CONFIG_DIR:-/home/tappaas/config}/zones.json" 2>/dev/null || echo lan; }

# sat_is_pbs_host — rc 0 when backup.json places the Site's PBS on this satellite.
sat_is_pbs_host() {
    local bj="${CONFIG_DIR:-/home/tappaas/config}/backup.json"
    [[ -f "${bj}" ]] && jq -e --arg i "${INSTANCE}" \
        '(.placementState == "node" and .node == $i) or .placementState == ("node:" + $i)' "${bj}" >/dev/null 2>&1
}

# sat_dns_ensure — <name>.<zone>.internal → the satellite's tunnel end, the
# address the Site reaches it at (never its public one). Idempotent; an entry
# pointing elsewhere is replaced.
sat_dns_ensure() {
    local fqdn="${SAT_NAME}.${SAT_DNS_ZONE}.internal" cur
    command -v dns-manager >/dev/null || { warn "  dns-manager not on PATH — ${fqdn} not registered"; return 1; }
    cur="$(dns-manager --no-ssl-verify list 2>/dev/null | awk -v f="${fqdn}" '$1 == f {print $3; exit}')"
    [[ "${cur}" == "${SAT_SAT_ADDR}" ]] && return 0
    if [[ -n "${cur}" ]]; then
        dns-manager --no-ssl-verify delete "${SAT_NAME}" "${SAT_DNS_ZONE}.internal" >/dev/null \
            || { warn "  could not replace ${fqdn} → ${cur}"; return 1; }
    fi
    dns-manager --no-ssl-verify add "${SAT_NAME}" "${SAT_DNS_ZONE}.internal" "${SAT_SAT_ADDR}" \
        --description "TAPPaaS satellite ${SAT_NAME} (its tunnel end)" >/dev/null \
        || { warn "  could not register ${fqdn} → ${SAT_SAT_ADDR}"; return 1; }
    info "  ${fqdn} → ${SAT_SAT_ADDR} (the satellite's tunnel end)"
}

sat_dns_remove() {
    command -v dns-manager >/dev/null || return 0
    dns-manager --no-ssl-verify list 2>/dev/null | awk '{print $1}' | grep -qx "${SAT_NAME}.${SAT_DNS_ZONE}.internal" || return 0
    dns-manager --no-ssl-verify delete "${SAT_NAME}" "${SAT_DNS_ZONE}.internal" >/dev/null \
        && info "  removed ${SAT_NAME}.${SAT_DNS_ZONE}.internal"
}

# The OPNsense rule letting the nodes reach this satellite's PBS.
sat_pbs_rule_desc() { printf 'tappaas-satellite mgmt->pbs %s' "${SAT_NAME}"; }
sat_pbs_rule_uuid() {
    _ow_api /api/firewall/filter/searchRule \
        | jq -r --arg d "$(sat_pbs_rule_desc)" '.rows[]? | select(.description==$d) | .uuid' | head -1
}

# sat_home_pubkey — the OPNsense end of this satellite's tunnel.
sat_home_pubkey() {
    local srv; srv="$(sat_opnsense_uuid server)"
    [[ -n "${srv}" ]] || return 1
    _ow_api "/api/wireguard/server/getServer/${srv}" | jq -r '.server.pubkey // empty'
}

# sat_pbs_path_is_open — rc 0 when the satellite's firewall admits :8007 from the tunnel.
sat_pbs_path_is_open() {
    sat_ssh "nft list ruleset 2>/dev/null | grep -q 'tcp dport ${SAT_HOME_PBS_PORT} accept'"
}

# sat_pbs_path <open|close> — converge the path from the nodes to this
# satellite's PBS. Open: the DNS entry, the OPNsense rule, and the satellite
# re-provisioned with the nodes' subnet admitted. Close: the rule goes and the
# satellite is re-provisioned without. Managed satellites only (a locked-down one
# is never a PBS Host, and admits no login). Re-provisions only on a change.
sat_pbs_path() {
    local want="$1" subnet iface uuid pub cdir
    [[ "${SAT_MGMT}" == managed ]] || { [[ "${want}" == close ]] && return 0; die "${INSTANCE} is locked down — it cannot be the Site's PBS Host"; }
    subnet="$(sat_mgmt_subnet)"; iface="$(sat_mgmt_iface)"
    uuid="$(sat_pbs_rule_uuid)"
    if [[ "${want}" == open ]]; then
        sat_dns_ensure || return 1
        if [[ -z "${uuid}" ]]; then
            _ow_api -X POST -H 'Content-Type: application/json' \
                -d "{\"rule\":{\"enabled\":\"1\",\"action\":\"pass\",\"interface\":\"${iface}\",\"direction\":\"in\",\"ipprotocol\":\"inet\",\"protocol\":\"TCP\",\"source_net\":\"${subnet}\",\"destination_net\":\"${SAT_SAT_ADDR}\",\"destination_port\":\"${SAT_HOME_PBS_PORT}\",\"description\":\"$(sat_pbs_rule_desc)\"}}" \
                /api/firewall/filter/addRule >/dev/null
            _ow_api -X POST /api/firewall/filter/apply >/dev/null
            [[ -n "$(sat_pbs_rule_uuid)" ]] || { warn "  could not add the OPNsense rule ${subnet} -> ${SAT_SAT_ADDR}:${SAT_HOME_PBS_PORT}"; return 1; }
            info "  OPNsense: ${subnet} -> ${SAT_SAT_ADDR}:${SAT_HOME_PBS_PORT} on ${iface}"
        fi
        sat_pbs_path_is_open && return 0
    else
        if [[ -n "${uuid}" ]]; then
            _ow_api -X POST "/api/firewall/filter/delRule/${uuid}" >/dev/null
            _ow_api -X POST /api/firewall/filter/apply >/dev/null
            info "  OPNsense: removed $(sat_pbs_rule_desc)"
        fi
        sat_pbs_path_is_open || return 0
    fi
    pub="$(sat_home_pubkey)" || die "cannot read the OPNsense end of ${INSTANCE}'s tunnel"
    cdir="$(mktemp -d)"
    local clients=""; [[ "${want}" == open ]] && clients="${subnet}"
    SAT_PBS_CLIENTS="${clients}" sat_gen_debian_configs "${SAT_CFG}" "${pub}" "${cdir}" "${SAT_CICD_PUB}" \
        || { rm -rf "${cdir}"; die "config rendering failed"; }
    sat_assemble_debian_deploy "${cdir}" >/dev/null
    info "  re-provisioning ${INSTANCE}: :${SAT_HOME_PBS_PORT} from ${subnet} through the tunnel $([[ "${want}" == open ]] && echo admitted || echo closed)"
    sat_deploy_run "${cdir}" "${SAT_USER}@${ADDRESS}" "${SAT_CICD_PUB%.pub}" provision-debian.sh set-management.sh \
        || { rm -rf "${cdir}"; die "re-provisioning ${INSTANCE} failed"; }
    rm -rf "${cdir}"
}


# ── sshPort: SSH to the mothership through the satellite (ADR-010 §4.4.2) ───
#
# Satellite: nftables admits tcp/<sshPort> from sshAllow only, and nginx
# `stream` (which sees the real client) allows the same list and passes the
# connection, blind, to the OPNsense end of the tunnel. Home: a port forward on
# the tunnel interfaces, <home end>:<sshPort> -> the mothership :22, and the
# edge rule admitting it. Both are this satellite's, by name: created by
# install/update while sshPort is set, removed by update when it is not and by
# decommission. The mothership sees every relayed login from the satellite's
# tunnel end, which its sshd exempts from PerSourcePenalties (tappaas-cicd.nix).

sat_ssh_port() { sat_cfg_ssh_port "${SAT_CFG}"; }
sat_ssh_nat_desc()  { printf 'tappaas-satellite %s sshPort->mothership' "${SAT_NAME}"; }
sat_ssh_rule_desc() { printf 'tappaas-satellite edge->mothership ssh %s' "${SAT_NAME}"; }

# sat_mothership_addr — the address the port forward targets: this machine's
# name in mgmt, else the source address of its default route.
sat_mothership_addr() {
    local a="${SAT_MOTHERSHIP_ADDR:-}"
    [[ -n "${a}" ]] || a="$(getent ahostsv4 "tappaas-cicd.${SAT_DNS_ZONE}.internal" 2>/dev/null | awk 'NR==1 {print $1}')"
    [[ -n "${a}" ]] || a="$(ip -4 -o route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="src") {print $(i+1); exit}}')"
    printf '%s' "${a}"
}

# sat_ssh_nat_row / sat_ssh_rule_row — this satellite's OPNsense objects, as
# their search rows (JSON), or nothing.
sat_ssh_nat_row() {
    _ow_api /api/firewall/d_nat/searchRule \
        | jq -c --arg d "$(sat_ssh_nat_desc)" '[.rows[]? | select(.descr==$d)] | first // empty'
}
sat_ssh_rule_row() {
    _ow_api /api/firewall/filter/searchRule \
        | jq -c --arg d "$(sat_ssh_rule_desc)" '[.rows[]? | select(.description==$d)] | first // empty'
}

# sat_ssh_home <ensure|remove> — converge the home half. ensure needs sshPort
# set; a rule that no longer matches (another port, another mothership address)
# is replaced. Idempotent; applies only on a change.
sat_ssh_home() {
    local want="$1" port="" target="" row uuid changed=0 nat_ok=0
    if [[ "${want}" == ensure ]]; then
        port="$(sat_ssh_port)"
        [[ -n "${port}" ]] || return 0
        target="$(sat_mothership_addr)"
        [[ -n "${target}" ]] || { warn "  cannot tell the mothership's address — set SAT_MOTHERSHIP_ADDR"; return 1; }
    fi
    row="$(sat_ssh_nat_row)"
    if [[ -n "${row}" ]]; then
        if [[ "${want}" == ensure ]] && jq -e --arg p "${port}" --arg t "${target}" \
               '.["destination.port"] == $p and .target == $t and (.["local-port"] // "22") == "22" and .disabled != "1"' <<< "${row}" >/dev/null; then
            nat_ok=1
        else
            _ow_api -X POST "/api/firewall/d_nat/delRule/$(jq -r .uuid <<< "${row}")" >/dev/null; changed=1
            info "  OPNsense: removed the port forward $(sat_ssh_nat_desc)"
        fi
    fi
    if [[ "${want}" == ensure && "${nat_ok}" == 0 ]]; then
        _ow_api -X POST -H 'Content-Type: application/json' \
            -d "{\"rule\":{\"disabled\":\"0\",\"interface\":\"wireguard\",\"ipprotocol\":\"inet\",\"protocol\":\"tcp\",\"source\":{\"network\":\"${SAT_SAT_ADDR}\"},\"destination\":{\"network\":\"${SAT_HOME_ADDR}\",\"port\":\"${port}\"},\"target\":\"${target}\",\"local-port\":\"22\",\"pass\":\"\",\"descr\":\"$(sat_ssh_nat_desc)\"}}" \
            /api/firewall/d_nat/addRule >/dev/null
        changed=1
        info "  OPNsense: port forward ${SAT_HOME_ADDR}:${port} -> ${target}:22 on the tunnel"
    fi
    row="$(sat_ssh_rule_row)"; uuid=""
    [[ -n "${row}" ]] && uuid="$(jq -r '.uuid // empty' <<< "${row}")"
    if [[ -n "${uuid}" && "${want}" == ensure ]] \
       && ! jq -e --arg t "${target}" '.destination_net == $t and (.destination_port // "") == "22"' <<< "${row}" >/dev/null; then
        _ow_api -X POST "/api/firewall/filter/delRule/${uuid}" >/dev/null; uuid=""; changed=1
    fi
    if [[ "${want}" == ensure && -z "${uuid}" ]]; then
        sat_ensure_edge_rule "$(sat_ssh_rule_desc)" TCP "${target}" 22 >/dev/null; changed=1
        info "  OPNsense: $(sat_ssh_rule_desc) (${SAT_SAT_ADDR} -> ${target}:22)"
    elif [[ "${want}" == remove && -n "${uuid}" ]]; then
        _ow_api -X POST "/api/firewall/filter/delRule/${uuid}" >/dev/null; changed=1
        info "  OPNsense: removed $(sat_ssh_rule_desc)"
    fi
    if [[ "${changed}" == 1 ]]; then
        _ow_api -X POST /api/firewall/d_nat/apply >/dev/null
        _ow_api -X POST /api/firewall/filter/apply >/dev/null
    fi
    if [[ "${want}" == ensure ]]; then
        [[ -n "$(sat_ssh_nat_row)" && -n "$(sat_ssh_rule_row)" ]] \
            || { warn "  OPNsense did not take the sshPort port forward or its rule"; return 1; }
    fi
    return 0
}

# _sat_conf_norm — a rendered config without comments or blank lines, so the
# satellite's files compare by what they do, not how they are annotated.
_sat_conf_norm() { sed -e 's/#.*$//' -e 's/[[:space:]]*$//' | grep -v '^[[:space:]]*$'; }

# sat_relay_converge — the satellite's firewall and nginx as the config says
# (sshPort, mail-relay on or off): render them, compare with the machine's, and
# re-provision only when they differ. Managed satellites only.
sat_relay_converge() {
    [[ "${SAT_MGMT}" == managed ]] || return 0
    local pub cdir clients="" cur want f differ=""
    sat_is_pbs_host && clients="$(sat_mgmt_subnet)"
    pub="$(sat_home_pubkey)" || { warn "  cannot read the OPNsense end of ${INSTANCE}'s tunnel"; return 1; }
    cdir="$(mktemp -d)"
    SAT_PBS_CLIENTS="${clients}" sat_gen_debian_configs "${SAT_CFG}" "${pub}" "${cdir}" "${SAT_CICD_PUB}" \
        || { rm -rf "${cdir}"; warn "  config rendering failed"; return 1; }
    for f in nftables.conf:/etc/nftables.conf nginx-stream.conf:/etc/nginx/nginx.conf; do
        want=""; [[ -f "${cdir}/${f%%:*}" ]] && want="$(_sat_conf_norm < "${cdir}/${f%%:*}")"
        cur="$(sat_ssh "cat ${f#*:} 2>/dev/null" | _sat_conf_norm)"
        if [[ "${f%%:*}" == nginx-stream.conf && -z "${want}" ]]; then
            # No nginx wanted: only a running one of ours is a difference.
            sat_ssh 'systemctl is-active --quiet nginx' 2>/dev/null && differ+=" nginx"
        elif [[ "${cur}" != "${want}" ]]; then
            differ+=" ${f#*:}"
        fi
    done
    if [[ -z "${differ}" ]]; then rm -rf "${cdir}"; return 0; fi
    sat_assemble_debian_deploy "${cdir}" >/dev/null
    info "  re-provisioning ${INSTANCE}:${differ} not as the config says (sshPort $(sat_ssh_port | grep . || echo off), mail-relay $(sat_has_role mail-relay && echo on || echo off))"
    sat_deploy_run "${cdir}" "${SAT_USER}@${ADDRESS}" "${SAT_CICD_PUB%.pub}" provision-debian.sh set-management.sh \
        || { rm -rf "${cdir}"; warn "  re-provisioning ${INSTANCE} failed"; return 1; }
    rm -rf "${cdir}"
}

# sat_paths_converge — the paths through the satellite into the Site (sshPort,
# mail-relay) as the config says, home and satellite. A path turned on opens at
# home first, then on the satellite; one turned off closes on the satellite
# first, then at home — the satellite never forwards into a home that is not
# ready, and home never keeps a path the satellite no longer feeds.
sat_paths_converge() {
    sat_check_ssh_config "${SAT_CFG}" || return 1
    sat_check_mail_config "${SAT_CFG}" || return 1
    if [[ -n "$(sat_ssh_port)" ]]; then sat_ssh_home ensure || return 1; fi
    local mods=()
    if sat_has_role mail-relay; then
        mapfile -t mods < <(sat_relay_modules "${SAT_CFG}")
        sat_relay_mark ${mods[@]+"${mods[@]}"} || return 1
        sat_mail_home ensure || return 1
        sat_mail_modules_reconcile || return 1
    fi
    sat_relay_converge || return 1
    [[ -n "$(sat_ssh_port)" ]] || sat_ssh_home remove || return 1
    if ! sat_has_role mail-relay && [[ -n "$(sat_tunnel_ifname)" ]]; then
        # The modules still on the tunnel lose their forwards; none goes to the WAN.
        mapfile -t mods < <(sat_mail_tunnel_modules)
        sat_relay_mark ${mods[@]+"${mods[@]}"} || return 1
        sat_mail_modules_reconcile || return 1
        sat_mail_home remove || return 1
    fi
    return 0
}
# sat_ssh_converge — the name update.sh used before mail-relay.
sat_ssh_converge() { sat_paths_converge; }


# ── mail-relay: a module's mail through the satellite (ADR-010 §8.4.11) ─────
#
# Inbound, routed: the satellite forwards the relayed modules' declared ports to
# the OPNsense end of the tunnel without source NAT, so the module sees the
# client's address. OPNsense takes them on the tunnel's own interface — the
# module's network:nat forwards land there instead of on the WAN, each with a
# filter rule replying through the tunnel (reply-to its gateway). WireGuard
# admits only sources in a peer's AllowedIPs, so the satellite's peer carries
# 0.0.0.0/0 with the instance's route installation off (the tunnel /31 stays a
# connected route).
# Outbound: the module's network:rules egress to the internet on TCP 25 is policy
# routed to the tunnel's gateway; an outbound NAT on the tunnel interface makes it
# the tunnel's home address, and the satellite masquerades it to its own.
# This lib owns the tunnel's half (the WireGuard settings, the interface, its
# gateway and the outbound NAT); the forwards and the policy route stay the
# module's, re-derived by its own services, which ask config/ which satellite
# relays them.

# sat_tunnel_ifdescr / sat_tunnel_gw — the names OPNsense knows the tunnel's
# interface and gateway by. network:nat and rules-manager derive the same.
sat_tunnel_ifdescr() {
    local n; n="$(tr '[:lower:]' '[:upper:]' <<< "${SAT_NAME}" | tr -c 'A-Z0-9\n' '_')"
    printf 'SAT_%s' "${n:0:24}"
}
sat_tunnel_gw() { printf '%s_GW' "$(sat_tunnel_ifdescr)"; }
sat_mail_snat_desc() { printf 'tappaas-satellite %s mail-relay outbound' "${SAT_NAME}"; }

# sat_tunnel_device — the kernel device of this satellite's OPNsense WireGuard
# instance (wg<instance>), or nothing.
sat_tunnel_device() {
    local srv inst; srv="$(sat_opnsense_uuid server)"
    [[ -n "${srv}" ]] || return 0
    inst="$(_ow_api "/api/wireguard/server/getServer/${srv}" | jq -r '.server.instance // empty')"
    [[ -n "${inst}" ]] && printf 'wg%s' "${inst}"
    return 0
}

# sat_tunnel_ifname — the OPNsense interface (opt<n>) the tunnel is assigned
# to, or nothing when it is not assigned.
sat_tunnel_ifname() {
    local dev; dev="$(sat_tunnel_device)"
    [[ -n "${dev}" ]] || return 0
    _ow_api /api/interfaces/overview/interfacesInfo \
        | jq -r --arg d "${dev}" '[.rows[]? | select(.device == $d) | .identifier] | first // empty'
}

# _sat_wg_relay_set <on|off> — the WireGuard half: the instance's routes and the
# peer's AllowedIPs. Routes go off before 0.0.0.0/0 is admitted, and come back
# only once it is gone, so the tunnel is never the default route. Echoes
# "changed" when it wrote anything.
_sat_wg_relay_set() {
    local want="$1" srv cli rec_s rec_c changed=0
    srv="$(sat_opnsense_uuid server)"; cli="$(sat_opnsense_uuid client)"
    [[ -n "${srv}" && -n "${cli}" ]] || { warn "  OPNsense has no tunnel tappaas-edge-${SAT_NAME} / tappaas-${SAT_NAME}"; return 1; }
    rec_s="$(_ow_record server "${srv}")"; rec_c="$(_ow_record client "${cli}")"
    if [[ "${want}" == on ]]; then
        if [[ "$(jq -r '.disableroutes // "0"' <<< "${rec_s}")" != 1 ]]; then
            ow_update server "${srv}" '{"disableroutes":"1"}' >/dev/null || return 1; changed=1
        fi
        if [[ "$(jq -r '.tunneladdress // empty' <<< "${rec_c}")" != "0.0.0.0/0" ]]; then
            ow_update client "${cli}" '{"tunneladdress":"0.0.0.0/0"}' >/dev/null || return 1; changed=1
        fi
    else
        if [[ "$(jq -r '.tunneladdress // empty' <<< "${rec_c}")" != "${SAT_SAT_ADDR}/32" ]]; then
            ow_update client "${cli}" "{\"tunneladdress\":\"${SAT_SAT_ADDR}/32\"}" >/dev/null || return 1; changed=1
        fi
        if [[ "$(jq -r '.disableroutes // "0"' <<< "${rec_s}")" == 1 ]]; then
            ow_update server "${srv}" '{"disableroutes":"0"}' >/dev/null || return 1; changed=1
        fi
    fi
    if [[ "${changed}" == 1 ]]; then ow_enable_and_apply >/dev/null; echo changed; fi
    return 0
}

# _sat_snat_rule_uuid — this satellite's outbound NAT rule, from the stored
# model (a search hides custom rules while the mode is automatic).
_sat_snat_rule_uuid() {
    _ow_api /api/firewall/source_nat/get \
        | jq -r --arg d "$(sat_mail_snat_desc)" '(.filter.snatrules.rule // {}) | if type == "object" then to_entries[] | select(.value.description == $d) | .key else empty end' \
        | head -1
}

# _sat_snat_mode — the firewall-wide outbound NAT mode.
_sat_snat_mode() {
    _ow_api /api/firewall/source_nat/get \
        | jq -r '(.filter.general.snat_mode // {}) | if type == "object" then (to_entries[] | select((.value.selected // 0) | tostring == "1") | .key) else . end' | head -1
}

# _sat_gateway_row — this satellite's tunnel gateway, as its search row (JSON).
_sat_gateway_row() {
    _ow_api /api/routing/settings/searchGateway \
        | jq -c --arg n "$(sat_tunnel_gw)" '[.rows[]? | select(.name == $n)] | first // empty'
}

# The tunnel is assigned as an OPNsense interface through TAPPaaS's
# InterfaceAssign API patch, which opnsense-ensure-patches copies onto the
# firewall — the control plane's update runs it, a network or satellite update
# does not. So mail-relay checks the firewall's copy against this checkout's
# before it assigns anything, runs opnsense-ensure-patches when it differs, and
# fails with the command to run when that does not make it current.
SAT_PATCH_DIR="${SAT_PATCH_DIR:-${SATELLITE_SRC}/../tappaas-cicd/controller/opnsense-controller/patches}"
SAT_PATCH_FILES="InterfaceAssignController.php:/usr/local/opnsense/mvc/app/controllers/OPNsense/Interfaces/Api/InterfaceAssignController.php ACL.xml:/usr/local/opnsense/mvc/app/models/OPNsense/Interfaces/ACL/ACL.xml"

# _sat_fw_sha256 <path> — the SHA-256 of a file on the firewall (root, by the
# mothership's key, as opnsense-ensure-patches reaches it), or nothing.
_sat_fw_sha256() {
    ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
        "root@${OPNSENSE_HOST:-firewall.mgmt.internal}" "sha256 -q '$1'" 2>/dev/null
}

# sat_patch_current — rc 0 when the firewall carries this checkout's patch files.
sat_patch_current() {
    local f want have
    for f in ${SAT_PATCH_FILES}; do
        [[ -f "${SAT_PATCH_DIR}/${f%%:*}" ]] || return 1
        want="$(sha256sum < "${SAT_PATCH_DIR}/${f%%:*}" | awk '{print $1}')"
        have="$(_sat_fw_sha256 "${f#*:}")"
        [[ -n "${have}" && "${have}" == "${want}" ]] || return 1
    done
    return 0
}

# sat_patch_ensure — the InterfaceAssign patch on the firewall: current, or made
# current by opnsense-ensure-patches; rc 1 with the command to run when not.
sat_patch_ensure() {
    sat_patch_current && return 0
    info "  OPNsense: the InterfaceAssign patch is not current — running opnsense-ensure-patches"
    "${SAT_ENSURE_PATCHES_BIN:-opnsense-ensure-patches}" >/dev/null 2>&1 || true
    sat_patch_current && return 0
    error "OPNsense does not carry the current InterfaceAssign patch, which assigns the satellite's tunnel as an interface."
    error "  Run on the mothership: opnsense-ensure-patches"
    error "  then: module-manager module update ${INSTANCE:-<satellite>} (or add it again)"
    return 1
}

# _sat_gateway_replyto_ok — rc 0 when OPNsense offers this satellite's gateway
# as a filter rule's reply-to. A gateway created moments ago is not offered at
# once, and a forward's filter rule naming it is refused until it is.
_sat_gateway_replyto_ok() {
    _ow_api /api/firewall/filter/getRule \
        | jq -e --arg g "$(sat_tunnel_gw)" '(.rule.replyto // {}) | type == "object" and has($g)' >/dev/null 2>&1
}

# _sat_gateway_wait — wait, bounded (SAT_GW_WAIT seconds, default 180), until
# the gateway is offered as reply-to; every 30 s the interface is reloaded and
# the routing reconfigured again. rc 1 when it never is.
_sat_gateway_wait() {
    local ifname="$1" waited=0 limit="${SAT_GW_WAIT:-180}" step="${SAT_GW_STEP:-5}"
    while ! _sat_gateway_replyto_ok; do
        (( waited < limit )) || return 1
        if (( waited > 0 && waited % 30 == 0 )); then
            _ow_api -X POST "/api/interfaces/overview/reloadInterface/${ifname}" >/dev/null
            _ow_api -X POST /api/routing/settings/reconfigure >/dev/null
        fi
        sleep "${step}"; waited=$((waited + step))
    done
    return 0
}

# sat_mail_home <ensure|remove> — converge the tunnel's half at home. ensure:
# the WireGuard settings, the tunnel assigned as an interface, its gateway (the
# satellite's end; far gateway, not monitored), and the outbound NAT of TCP 25 to
# the tunnel's home address. remove takes them away in the reverse order — call
# it only once the relayed modules no longer use the interface or the gateway.
sat_mail_home() {
    local want="$1" ifname dev gw row uuid mode
    gw="$(sat_tunnel_gw)"
    if [[ "${want}" == ensure ]]; then
        # Nothing is written before the patch the assignment needs is in place.
        if [[ -z "$(sat_tunnel_ifname)" ]]; then sat_patch_ensure || return 1; fi
        [[ "$(_sat_wg_relay_set on)" == changed ]] \
            && info "  OPNsense: ${SAT_NAME}'s tunnel admits any source from the satellite (AllowedIPs 0.0.0.0/0, no routes installed)"
        ifname="$(sat_tunnel_ifname)"
        if [[ -z "${ifname}" ]]; then
            dev="$(sat_tunnel_device)"
            [[ -n "${dev}" ]] || { warn "  cannot tell the device of tappaas-edge-${SAT_NAME}"; return 1; }
            ifname="$(_ow_api -X POST -H 'Content-Type: application/json' \
                -d "{\"assign\":{\"device\":\"${dev}\",\"description\":\"$(sat_tunnel_ifdescr)\",\"enable\":true}}" \
                /api/interfaces/interface_assign/addItem | jq -r '.ifname // empty')"
            [[ -n "${ifname}" ]] || { warn "  OPNsense did not assign ${dev} as an interface"; return 1; }
            info "  OPNsense: ${dev} assigned as ${ifname} ($(sat_tunnel_ifdescr))"
        fi
        row="$(_sat_gateway_row)"
        if [[ -z "${row}" ]] || ! jq -e --arg i "${ifname}" --arg a "${SAT_SAT_ADDR}" \
                '.interface == $i and .gateway == $a' <<< "${row}" >/dev/null; then
            local item path=/api/routing/settings/addGateway
            [[ -n "${row}" ]] && path="/api/routing/settings/setGateway/$(jq -r .uuid <<< "${row}")"
            item="{\"gateway_item\":{\"disabled\":\"0\",\"name\":\"${gw}\",\"interface\":\"${ifname}\",\"ipprotocol\":\"inet\",\"gateway\":\"${SAT_SAT_ADDR}\",\"fargw\":\"1\",\"monitor_disable\":\"1\",\"defaultgw\":\"0\",\"descr\":\"TAPPaaS satellite ${SAT_NAME}: its tunnel end\"}}"
            [[ "$(_ow_api -X POST -H 'Content-Type: application/json' -d "${item}" "${path}" | jq -r '.result // empty')" == saved ]] \
                || { warn "  OPNsense did not take the gateway ${gw}"; return 1; }
            _ow_api -X POST /api/routing/settings/reconfigure >/dev/null
            info "  OPNsense: gateway ${gw} → ${SAT_SAT_ADDR} on ${ifname}"
        fi
        # The forwards' filter rules reply through it: not before OPNsense offers it.
        if ! _sat_gateway_wait "${ifname}"; then
            warn "  OPNsense does not offer the gateway ${gw} for replies yet — no forward is moved onto the tunnel; the next update retries"
            return 1
        fi
        mode="$(_sat_snat_mode)"
        case "${mode}" in
            hybrid|advanced) ;;
            automatic)
                _ow_api -X POST -H 'Content-Type: application/json' -d '{"filter":{"general":{"snat_mode":"hybrid"}}}' \
                    /api/firewall/source_nat/set >/dev/null
                info "  OPNsense: outbound NAT mode automatic → hybrid, so the mail rule is enforced (the automatic rules stay)" ;;
            *) warn "  outbound NAT mode is '${mode:-unreadable}' — the mail rule would not be enforced; set it to hybrid: network-manager snat mode --set hybrid"; return 1 ;;
        esac
        if [[ -z "$(_sat_snat_rule_uuid)" ]]; then
            _ow_api -X POST -H 'Content-Type: application/json' \
                -d "{\"rule\":{\"enabled\":\"1\",\"interface\":\"${ifname}\",\"ipprotocol\":\"inet\",\"protocol\":\"TCP\",\"source_net\":\"any\",\"destination_net\":\"any\",\"destination_port\":\"$(paste -sd, - <<< "${SAT_MAIL_OUT_PORTS// /$'\n'}")\",\"target\":\"${SAT_HOME_ADDR}\",\"description\":\"$(sat_mail_snat_desc)\"}}" \
                /api/firewall/source_nat/addRule >/dev/null
            _ow_api -X POST /api/firewall/source_nat/apply >/dev/null
            [[ -n "$(_sat_snat_rule_uuid)" ]] || { warn "  OPNsense did not take the outbound NAT $(sat_mail_snat_desc)"; return 1; }
            info "  OPNsense: outbound TCP ${SAT_MAIL_OUT_PORTS} on ${ifname} leaves as ${SAT_HOME_ADDR}"
        fi
        return 0
    fi
    uuid="$(_sat_snat_rule_uuid)"
    if [[ -n "${uuid}" ]]; then
        _ow_api -X POST "/api/firewall/source_nat/delRule/${uuid}" >/dev/null
        _ow_api -X POST /api/firewall/source_nat/apply >/dev/null
        info "  OPNsense: removed $(sat_mail_snat_desc)"
    fi
    row="$(_sat_gateway_row)"
    if [[ -n "${row}" ]]; then
        _ow_api -X POST "/api/routing/settings/delGateway/$(jq -r .uuid <<< "${row}")" >/dev/null
        _ow_api -X POST /api/routing/settings/reconfigure >/dev/null
        info "  OPNsense: removed the gateway ${gw}"
    fi
    ifname="$(sat_tunnel_ifname)"
    if [[ -n "${ifname}" ]]; then
        _ow_api -X POST "/api/interfaces/interface_assign/delItem/${ifname}" >/dev/null
        info "  OPNsense: ${ifname} ($(sat_tunnel_ifdescr)) unassigned"
    fi
    [[ "$(_sat_wg_relay_set off)" == changed ]] \
        && info "  OPNsense: ${SAT_NAME}'s tunnel admits the satellite's own address only again"
    return 0
}

# sat_relay_mark <module>... — natVia "satellite" on each module that has a
# config and does not say so yet: from then on its forwards arrive through a
# satellite or not at all — never on the WAN, also when this satellite goes.
# Written by module-manager's writer, so it is an operator's field the module's
# own updates keep; taking it back is the operator's (--set natVia=wan). rc 1
# when one cannot be marked.
sat_relay_mark() {
    local dir="${CONFIG_DIR:-/home/tappaas/config}" m rc=0 out
    for m in "$@"; do
        [[ -n "${m}" && -f "${dir}/${m}.json" ]] || continue
        [[ "$(jq -r '.natVia // .config["network:nat"].natVia // "wan"' "${dir}/${m}.json" 2>/dev/null)" == satellite ]] && continue
        if out="$("${TAPPAAS_SET_FIELD_BIN:-set-module-field.sh}" "${m}" --set natVia=satellite 2>&1)"; then
            info "  ${m}: natVia=satellite — its port forwards arrive through a satellite or not at all"
        else
            printf '%s\n' "${out}" >&2
            warn "  could not set natVia=satellite on ${m}: module-manager module modify ${m} --set natVia=satellite"
            rc=1
        fi
    done
    return "${rc}"
}

# sat_mail_tunnel_modules — the modules whose port forwards sit on this
# satellite's tunnel interface now, one per line (network:nat names them
# "TAPPaaS: <module> ...").
sat_mail_tunnel_modules() {
    local ifname; ifname="$(sat_tunnel_ifname)"
    [[ -n "${ifname}" ]] || return 0
    _ow_api /api/firewall/d_nat/searchRule \
        | jq -r --arg i "${ifname}" --arg d "$(sat_tunnel_ifdescr)" \
            '.rows[]? | select(.interface == $i or .interface == $d) | .descr // empty' \
        | sed -n 's/^TAPPaaS: \([^ ]*\) .*/\1/p' | sort -u
}

# sat_mail_modules_reconcile — re-derive, through their own services, the
# forwards (network:nat) and rules (network:rules) of every module this satellite
# relays or relayed: those it names, and those still forwarded on its tunnel. A
# module that is relayed lands on the tunnel; one no satellite carries any more
# is held — no forwards, no outbound SMTP — and goes to the WAN only once the
# operator sets its natVia to wan. TAPPAAS_RELAY_EXCLUDE (instances) makes them
# ignore a satellite that is being taken down.
sat_mail_modules_reconcile() {
    local dir="${CONFIG_DIR:-/home/tappaas/config}" svc="${SATELLITE_SRC}/../network/services" m rc=0
    while IFS= read -r m; do
        [[ -n "${m}" ]] || continue
        if [[ ! -f "${dir}/${m}.json" ]]; then
            warn "  ${m} is relayed by ${SAT_NAME} but has no config — its forwards are left as they are"
            continue
        fi
        if jq -e '(.dependsOn // []) | index("network:nat")' "${dir}/${m}.json" >/dev/null; then
            "${svc}/nat/update-service.sh" "${m}" || { warn "  ${m}: its port forwards could not be re-derived"; rc=1; }
        fi
        if jq -e '(.dependsOn // []) | index("network:rules")' "${dir}/${m}.json" >/dev/null; then
            "${svc}/rules/update-service.sh" "${m}" || { warn "  ${m}: its firewall rules could not be re-derived"; rc=1; }
        fi
    done < <({ sat_relay_modules "${SAT_CFG}"; sat_mail_tunnel_modules; } | sort -u)
    return "${rc}"
}
