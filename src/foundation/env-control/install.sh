#!/usr/bin/env bash
# install.sh — env-control: the VM is made by cluster:vm and templates:nixos;
# what is left is the same check update.sh makes.
set -euo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
. ./update.sh "$@"
