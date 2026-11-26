#!/usr/bin/env bash
# install.sh — build the Stack manager on the mothership and put it on its
# Environment's env-control (stack-deploy.sh). env-control:stackHost has made
# its user and folder already (a dependency's install runs first).
set -euo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
. "${TAPPAAS_BIN:-/home/tappaas/bin}/component-install-lib.sh"
. "${TAPPAAS_BIN:-/home/tappaas/bin}/stack-deploy.sh"
stack_component_deploy "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" "${1:?usage: install.sh <instance>}"
