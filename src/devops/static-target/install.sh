#!/usr/bin/env bash
# TAPPaaS Module: static-target — Installation
#
# The VM (cluster:vm) and its NixOS configuration (templates:nixos) come from
# the dependencies. What is left is update.sh's: putting the follow and
# configure commands on the VM and checking the web server answers.
#
# Usage: ./install.sh [vmname]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

# shellcheck source=update.sh
. ./update.sh "$@"
