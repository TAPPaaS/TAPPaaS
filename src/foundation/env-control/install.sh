#!/usr/bin/env bash
# install.sh — env-control: the VM is made by cluster:vm and templates:nixos;
# what is left is the same check update.sh makes. When the control plane is
# rebuilt under Stack managers that are still installed, they get their
# modules' credentials again (ADR-054 D5: the mothership keeps no copy).
set -euo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
. ./update.sh "$@"
if jq -se --arg h "${VMNAME}" 'map(select((.node // "") == $h and (.stackManager | type) == "object")) | length > 0' \
        "${CONFIG_DIR:-/home/tappaas/config}"/*.json >/dev/null 2>&1; then
    info "  Stack managers are installed on ${VMNAME}: handing them their credentials again"
    "${TAPPAAS_BIN:-/home/tappaas/bin}/stack-credentials.sh" reissue "${VMNAME}" \
        || warn "  some credentials were not handed over — retry: stack-credentials.sh reissue ${VMNAME}"
fi
