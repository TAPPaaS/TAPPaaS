#!/usr/bin/env bash
# TAPPaaS Module: woodpecker-builder — Installation
#
# The VM (cluster:vm, cputype host for KVM) and its NixOS configuration
# (templates:nixos) come from the dependencies. What is left is update.sh's:
# connecting the agent to its Woodpecker server and fencing what it reaches.
#
# Usage: ./install.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

# shellcheck source=update.sh
. ./update.sh "$@"
