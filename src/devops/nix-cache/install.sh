#!/usr/bin/env bash
# TAPPaaS Module: nix-cache — Installation
#
# The VM (cluster:vm), its NixOS configuration (templates:nixos), the route
# (network:proxy), the firewall rules (network:rules) and the backups
# (backup:vm) come from the dependencies. What is left is update.sh's: waiting
# for both caches.
#
# Usage: ./install.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

# shellcheck source=update.sh
. ./update.sh "$@"
