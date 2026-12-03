#!/usr/bin/env bash
# 0032-platform-moves-to-forge.sh — a site on Codeberg main registers to move to the forge
#
# Introduced: 2.6.  Touches: nothing of config/ but config/platform-move.json,
#          which licence-manager writes; the site key in ~/secrets/licence/.
# Reversible: yes — licence-manager leave --confirm forgets the registration;
#          this step never moves the TAPPaaS repository.
#
# WHY. TAPPaaS main on Codeberg no longer changes: TAPPaaS is developed on its
# own forge. A site whose TAPPaaS repository follows codeberg.org/TAPPaaS/TAPPaaS
# branch main registers with TAPPaaS under its own site name the night this
# code arrives (licence-manager sync --nightly --no-switch). Once TAPPaaS
# approves it, a later nightly sync points the repository at the forge, and
# the update after that comes from there.
#
# The nightly sync does the same on every night, before the pull and before
# the migrations: a site whose update stops at an earlier migration still
# registers and moves.
#
# NEVER FAILS. A site on staging or stable, a fork, a site already on the forge:
# nothing to do. Pending, refused, a taken name, home out of reach, or
# licence-manager not built yet: said, written to config/platform-move.json for
# the Health page, and the update goes on.
#
# Usage: 0032-platform-moves-to-forge.sh [--check]
# Exit:  0 always (a usable site.json or not)

set -uo pipefail

CONFIG_DIR="${CONFIG_DIR:-${TAPPAAS_CONFIG_DIR:-/home/tappaas/config}}"
CHECK=0
[[ "${1:-}" == "--check" ]] && CHECK=1

say()  { echo -e "\033[32m[Info]\033[m   0032: $*"; }

SITE="${CONFIG_DIR}/site.json"
if [[ ! -f "${SITE}" ]] || ! jq empty "${SITE}" 2>/dev/null; then
    say "no readable config/site.json — nothing to do"
    exit 0
fi

url="$(jq -r '(.repositories // [])[] | select(.name == "TAPPaaS") | .url // empty' "${SITE}" 2>/dev/null | head -1)"
branch="$(jq -r '(.repositories // [])[] | select(.name == "TAPPaaS") | .branch // empty' "${SITE}" 2>/dev/null | head -1)"
bare="${url#*://}"; bare="${bare%/}"; bare="${bare%.git}"
host="${bare%%/*}"; bare="${host,,}/${bare#*/}"
if [[ "${bare}" != "codeberg.org/TAPPaaS/TAPPaaS" || "${branch}" != "main" ]]; then
    say "TAPPaaS follows ${url:-no repository} (${branch:-no branch}), not Codeberg main — nothing to do"
    exit 0
fi

name="$(jq -r '.name // empty' "${SITE}" | tr '[:upper:]' '[:lower:]')"
if [[ "${CHECK}" -eq 1 ]]; then
    say "would register this site with TAPPaaS as ${name:-(no name)}, to move it off Codeberg main"
    exit 0
fi

LM="${TAPPAAS_LICENCE_CMD:-${TAPPAAS_BIN:-/home/tappaas/bin}/licence-manager}"
if [[ ! -x "${LM}" ]]; then
    say "licence-manager is not built yet: the nightly update registers this site"
    exit 0
fi

say "TAPPaaS main on Codeberg no longer changes: registering this site with TAPPaaS as ${name}"
timeout 180 "${LM}" sync --nightly --no-switch 2>&1 | sed 's/^/  /' || true
state="$(jq -r '.state // empty' "${CONFIG_DIR}/platform-move.json" 2>/dev/null || true)"
say "move to the forge: ${state:-not started}; the nightly update carries on from here"
exit 0
