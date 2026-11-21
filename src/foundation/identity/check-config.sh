#!/usr/bin/env bash
#
# identity check-config — what identity's config may not say.
#
# module-manager runs a module's check-config.sh on the config it is about to
# install (`module add`) or write (`module modify --set`), before anything is
# provisioned or written, and refuses the change when it exits non-zero; what it
# prints is the reason.
#
# appPasswordMaxAge is how long a person's app password lasts before the daily
# prune on the mothership revokes it: whole days, 1d to 3650d.
#
# Usage: check-config.sh <config.json>   (flat, or with the field under .config)
set -euo pipefail

cfg="${1:?usage: check-config.sh <config.json>}"
age="$(jq -r '(.appPasswordMaxAge // .config.appPasswordMaxAge // "") | tostring' "${cfg}" 2>/dev/null)" \
    || { echo "identity: cannot read the config ${cfg}" >&2; exit 2; }

if [[ -n "${age}" ]]; then
    if [[ ! "${age}" =~ ^([0-9]+)d$ ]] || (( 10#${BASH_REMATCH[1]} < 1 || 10#${BASH_REMATCH[1]} > 3650 )); then
        echo "identity: appPasswordMaxAge '${age}' — give whole days between 1d and 3650d, e.g. 180d" >&2
        exit 1
    fi
fi
exit 0
