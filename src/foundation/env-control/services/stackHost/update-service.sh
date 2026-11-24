#!/usr/bin/env bash
# update-service.sh <consumer> — converge: the same directories as install.
exec "$(dirname "${BASH_SOURCE[0]}")/install-service.sh" "$@"
