#!/usr/bin/env bash
#
# TAPPaaS Forgejo Issues Service — Update
#
# The install is a reconcile (organisations, webhooks, the consumer's file),
# safe on every update.
#
# Usage: update-service.sh <consuming-module-name> [--dry-run]

set -euo pipefail
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-service.sh" "$@"
