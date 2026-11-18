#!/usr/bin/env bash
# TAPPaaS Module: vikunja — Installation
#
# The VM (cluster:vm), its NixOS configuration (templates:nixos), the proxy
# route (network:proxy), the firewall rules (network:rules) and the Authentik
# sign-in (identity:identity) come from the dependencies. What is left is
# update.sh's: waiting for Vikunja to answer.
#
# No local account is created: people sign in with Authentik, and an account is
# made at the first sign-in. INSTALL.md §Local account says how to make one
# when Authentik cannot be used.
#
# Usage: ./install.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

# shellcheck source=update.sh
. ./update.sh "$@"
