#!/usr/bin/env bash
#
# TAPPaaS Vikunja Tasks Service — Update
#
# The install is a reconcile (the reader's team, the consumer's file), safe on
# every update.
#
# Usage: update-service.sh <consuming-module-name> [--dry-run]

set -euo pipefail
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-service.sh" "$@"
