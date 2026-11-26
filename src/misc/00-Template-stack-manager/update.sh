#!/usr/bin/env bash
# update.sh — the same as install: a new build replaces the old on env-control.
exec "$(dirname "${BASH_SOURCE[0]}")/install.sh" "$@"
