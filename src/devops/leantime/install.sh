#!/usr/bin/env bash
# TAPPaaS Module: leantime — Installation (Experimental: the ADR-053 D12 trial)
#
# The VM (cluster:vm), its NixOS configuration (templates:nixos), the route
# (network:proxy), the firewall rules (network:rules), the backups (backup:vm),
# the Authentik sign-in (identity:identity) and the token for the sync from
# Vikunja (vikunja:tasks, when the site has Vikunja) come from the
# dependencies and services. What is left is update.sh's: waiting for Leantime
# and saying where it is.
#
# Usage: ./install.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

# shellcheck source=update.sh
. ./update.sh "$@"
