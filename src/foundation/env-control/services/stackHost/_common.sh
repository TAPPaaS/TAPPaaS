#!/usr/bin/env bash
# _common.sh — env-control:stackHost, shared by its lifecycle scripts.
#
# The consumer is a Stack manager: an application module (ADR-054 D2) whose
# node is this Environment's env-control instance. Sourced with the consumer as
# $1; sets CONSUMER, COMPONENT, STACK, HOSTVM, HOST and vm().
set -euo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

CONSUMER="" DRY_RUN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --force) shift ;;
        -*) die "unknown option: $1" ;;
        *) [[ -z "${CONSUMER}" ]] || die "unexpected argument: $1"; CONSUMER="$1"; shift ;;
    esac
done
[[ -n "${CONSUMER}" ]] || die "Usage: $0 <consumer-module> [--dry-run]"

_cfg="$(read_module_config "${CONSUMER}")" || die "env-control:stackHost: ${CONSUMER} has no config"
[[ "$(jq -r '.kind // ""' <<<"${_cfg}")" == "application" ]] \
    || die "env-control:stackHost: ${CONSUMER} is not an application module — only a Stack manager runs on env-control"

# The component's name on the host: its stackManager.component, as the
# delivery (stack-deploy.sh) names its folder; else the module's own name,
# without the environment's suffix (one instance per environment).
COMPONENT="$(jq -r '.stackManager.component // ""' <<<"${_cfg}")"
[[ -n "${COMPONENT}" ]] || COMPONENT="$(jq -r '(.moduleSource // .location // "") | rtrimstr("/") | split("/") | last // ""' <<<"${_cfg}")"
[[ -n "${COMPONENT}" ]] || COMPONENT="${CONSUMER}"
[[ "${COMPONENT}" =~ ^[a-z][a-z0-9-]{0,31}$ ]] \
    || die "env-control:stackHost: '${COMPONENT}' cannot be a user name on env-control (lowercase, at most 32 characters)"
STACK="$(jq -r '.stack // ""' <<<"${_cfg}")"
# The foundation's managers run on the mothership; its one Stack manager on
# env-control is the foundation-manager, which reaches them through the
# foundation peer (ADR-054 D14).
[[ -n "${STACK}" && ( "${STACK}" != "foundation" || "${COMPONENT}" == "foundation-manager" ) ]] \
    || die "env-control:stackHost: ${CONSUMER} names no Stack (or the foundation, which has its managers on the mothership; only the foundation-manager runs here)"

# The host is the consumer's node, which install pointed at this Environment's
# instance; it must be in the consumer's own Environment (ADR-054 D4).
HOSTVM="$(jq -r '.node // ""' <<<"${_cfg}")"
_env="$(jq -r '.environment // ""' <<<"${_cfg}")"
_hcfg="$(read_module_config "${HOSTVM}" 2>/dev/null)" || die "env-control:stackHost: ${CONSUMER} runs on '${HOSTVM}', which is not installed"
[[ "$(jq -r '.environment // ""' <<<"${_hcfg}")" == "${_env}" ]] \
    || die "env-control:stackHost: ${CONSUMER} is in '${_env}' but '${HOSTVM}' is in '$(jq -r '.environment // ""' <<<"${_hcfg}")' — a Stack manager runs only on its own Environment's control plane"
HOST="${HOSTVM}.$(jq -r '.zone0 // "srv"' <<<"${_hcfg}").internal"

# Each manager runs as its own user, never as tappaas (which has sudo): its
# credentials are readable by it alone (ADR-054 D5). A Stack's managers share
# ~tappaas/config/<stack>/ through the group stack-<stack>.
MGR_USER="${COMPONENT}"
STACK_GROUP="stack-${STACK}"

SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 -o BatchMode=yes)
vm() { ssh "${SSH_OPTS[@]}" "tappaas@${HOST}" "$@"; }

# The foundation-manager's way to the foundation peer (ADR-054 D14): env-control's
# client certificate from the site's internal CA, 30 days, renewed and put here
# again by ca-manager's renewal on every mothership update. In peer/, readable
# by the manager's group only (ca-manager's delivery makes it root:<group> 0750).
PEER_CERT="${HOSTVM}"
PEER_DIR="/var/lib/tappaas/stack/${COMPONENT}/peer"
