#!/usr/bin/env bash
#
# ready.sh — readiness probe for env-control.
#
# Exits 0 once the Environment's control plane can serve, non-zero while it is
# still starting. Polled by wait_for_module_ready() around an install and an
# update, so it is cheap, changes nothing and fails quickly.
#
# Why this exists: the module declares the console's port, and both the
# Environment CMDB and the console are delivered by the module's own install
# step, after the guest's first boot. A wait on the declared ports at that boot
# can only time out. So the probe asks for what the guest can run at that
# point: each of the two once it has been delivered, and until then only that
# the guest answers.
#
# Usage: ready.sh <module> <vm-ip>

set -euo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_NAME

# $1 is the module name, part of the hook contract but unused here.
VM_IP="${2:-}"

if [[ -z "${VM_IP}" ]]; then
    echo "Usage: ${SCRIPT_NAME} <module> <vm-ip>" >&2
    exit 2
fi

# One ssh round-trip, well under the 5 s poll interval.
ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR -o BatchMode=yes \
    "tappaas@${VM_IP}" '
        if [ -e /var/lib/env-cmdb/current/bin/cmdb-controller ]; then
            systemctl is-active --quiet env-cmdb || exit 1
        fi
        if [ -e /var/lib/tappaas/env-console/current/bin/console ] && [ -e /var/lib/tappaas/env-console/env ]; then
            curl -sf -o /dev/null --max-time 3 http://127.0.0.1:9097/ || exit 1
        fi
        exit 0
    ' >/dev/null 2>&1
