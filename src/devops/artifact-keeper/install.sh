#!/usr/bin/env bash
# TAPPaaS Module: artifact-keeper — Installation
#
# The VM (cluster:vm), its NixOS configuration (templates:nixos), the route
# (network:proxy), the firewall rules (network:rules), the backups (backup:vm)
# and the Authentik sign-in (identity:identity) come from the dependencies.
# What is left is update.sh's: waiting for Artifact Keeper and naming its
# administrators.
#
# Usage: ./install.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

# shellcheck source=update.sh
. ./update.sh "$@"
