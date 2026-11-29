#!/usr/bin/env bash
# TAPPaaS Module: woodpecker-tester — Update
#
# The NixOS configuration is built and applied by templates:nixos (update-os.sh)
# before this runs. This connects the test runner to its Woodpecker server: it
# copies the server's agent secret and address into agent.env, lists what the
# containers may reach on the site's networks (egress.env: the forge, to
# clone), and waits for the agent.
#
# Sourced by install.sh. Usage: ./update.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

VMNAME="$(get_config_value 'vmname' "${1:-woodpecker-tester}")"
ZONE0NAME="$(get_config_value 'zone0' 'srv')"
HOST="${VMNAME}.${ZONE0NAME}.internal"
SERVER_MOD="$(get_config_value 'woodpeckerTesterServer' 'woodpecker')"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 -o BatchMode=yes)
vm() { ssh "${SSH_OPTS[@]}" "tappaas@${HOST}" "$@"; }

# modval <module> <jq on the flattened config> — a value from another module's config.
modval() {
    local f="${CONFIG_DIR}/$1.json"
    [[ -f "${f}" ]] || return 0
    normalize_module_config < "${f}" | jq -r "$2 // empty" 2>/dev/null || true
}

# 1. The server: its address and agent secret.
SRV_VM="$(modval "${SERVER_MOD}" '.vmname')"; SRV_ZONE="$(modval "${SERVER_MOD}" '.zone0')"
if [[ -z "${SRV_VM}" ]]; then
    warn "  the Woodpecker server ${SERVER_MOD} is not installed here (woodpeckerTesterServer): the agent stays off"
    exit 0
fi
[[ "$(modval "${SERVER_MOD}" '.woodpeckerRemoteAgents')" == true ]] \
    || warn "  ${SERVER_MOD} does not accept agents from other VMs: set woodpeckerRemoteAgents=true on it and update it"
SRV_HOST="${SRV_VM}.${SRV_ZONE:-srv}.internal"
srv() { ssh "${SSH_OPTS[@]}" "tappaas@${SRV_HOST}" "$@"; }
secret="$(srv "sudo cat /var/lib/woodpecker-secrets/agent-secret" 2>/dev/null || true)"
forge="$(srv "sudo sed -n 's/^FORGEJO_URL=//p' /etc/secrets/forgejo-oauth.env" 2>/dev/null | tail -1 || true)"
if [[ -z "${secret}" ]]; then
    warn "  could not read the agent secret of ${SRV_HOST}: the agent is not (re)connected"
    exit 0
fi

# 2. What the containers may reach on the site's networks: the forge, for the
#    clone (the agent talks to its server from the VM, outside the fence).
allow=""
if [[ -n "${forge}" ]]; then
    fh="${forge#*://}"; fh="${fh%%/*}"
    case "${forge}" in https://*) fp=443 ;; *) fp=80 ;; esac
    [[ "${fh}" == *:* ]] && { fp="${fh##*:}"; fh="${fh%%:*}"; }
    allow="${fh}:${fp}"
fi

# 3. Write both files on the test runner; restart what changed.
want_agent="$(printf 'WOODPECKER_SERVER=%s:9000\nWOODPECKER_AGENT_SECRET=%s\n' "${SRV_HOST}" "${secret}")"
want_egress="$(printf 'ALLOW=%s\n' "${allow}")"
# The script goes as the command, the contents (the secret) on stdin, so the
# secret is on no command line.
# shellcheck disable=SC2016  # expanded on the test runner
write_script='set -euo pipefail
d=/var/lib/woodpecker-tester
in="$(cat)"; agent="${in%%$'"'"'\n--\n'"'"'*}"; egress="${in#*$'"'"'\n--\n'"'"'}"
umask 077
if [ "$(cat "$d/egress.env" 2>/dev/null)" != "$egress" ]; then
  printf "%s\n" "$egress" > "$d/egress.env.new" && chmod 0644 "$d/egress.env.new" && mv "$d/egress.env.new" "$d/egress.env"
  if systemctl restart woodpecker-tester-egress.service; then echo egress-ok; else echo egress-failed; fi
fi
if [ "$(cat "$d/agent.env" 2>/dev/null)" != "$agent" ]; then
  printf "%s\n" "$agent" > "$d/agent.env.new" && mv "$d/agent.env.new" "$d/agent.env"
  systemctl restart woodpecker-agent-tester.service && echo agent-restarted
fi'
_out="$(printf '%s\n--\n%s' "${want_agent}" "${want_egress}" | vm "sudo bash -c $(printf '%q' "${write_script}")" 2>/dev/null || true)"
[[ "${_out}" == *egress-failed* ]] && warn "  the test runner's egress fence did not apply: journalctl -u woodpecker-tester-egress on ${HOST}"
[[ "${_out}" == *egress-ok* ]] && info "  ${GN}✓${CL} Test containers reach, on the site's networks: ${allow:-only DNS}"

# 4. The agent answers and is connected.
for _i in $(seq 1 24); do
    vm "curl -sf --max-time 5 -o /dev/null http://127.0.0.1:3000/healthz" 2>/dev/null && break
    [[ ${_i} -eq 24 ]] && { warn "  the test runner's agent did not answer within 2 minutes: journalctl -u woodpecker-agent-tester on ${HOST}"; exit 0; }
    sleep 5
done
info "  ${GN}✓${CL} The test runner is an agent of ${SRV_HOST} for $(get_config_value 'woodpeckerTesterRepo' 'tappaas/TAPPaaS')'s test pipelines"
