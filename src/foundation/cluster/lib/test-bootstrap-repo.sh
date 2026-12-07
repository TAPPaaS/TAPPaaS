#!/usr/bin/env bash
#
# test-bootstrap-repo.sh — the repository an install comes from.
#
# bootstrap-tappaas.sh --repo (or TAPPAAS_REPO) names a Forgejo/Codeberg
# repository; raw_base turns it into the address files are fetched from.
# install-platform.sh hands cicd the matching git address, and create-site.sh
# records where the checkout came from.
#
# Usage: ./test-bootstrap-repo.sh   (exit 0 = all passed)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BS="${SCRIPT_DIR}/../bootstrap-tappaas.sh"
IP="${SCRIPT_DIR}/../install-platform.sh"
CS="${SCRIPT_DIR}/../../tappaas-cicd/manager/site-manager/create-site.sh"

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

FN="$(sed -n '/^raw_base() {/,/^}/p' "${BS}")"
[[ -n "${FN}" ]] || { echo "FAIL: raw_base not found in ${BS}"; exit 1; }
eval "${FN}"

D=https://codeberg.org/TAPPaaS/TAPPaaS/raw/branch/
ck "default repository" "$D" "$(raw_base https://codeberg.org/TAPPaaS/TAPPaaS)"
ck "trailing slash" "$D" "$(raw_base https://codeberg.org/TAPPaaS/TAPPaaS/)"
ck ".git address" "$D" "$(raw_base https://codeberg.org/TAPPaaS/TAPPaaS.git)"
ck "raw base given" "$D" "$(raw_base "$D")"
ck "a fork on another forge" "https://forge.example.org:3000/me/tappaas-fork/raw/branch/" \
   "$(raw_base https://forge.example.org:3000/me/tappaas-fork)"
raw_base http://codeberg.org/TAPPaaS/TAPPaaS >/dev/null; ck "plain http refused" 1 "$?"
raw_base "https://codeberg.org/TAPPaaS" >/dev/null; ck "owner without repository refused" 1 "$?"
raw_base "https://codeberg.org/a/b'; rm -rf /" >/dev/null; ck "quotes refused" 1 "$?"

# The option and the variable both reach INSTALL_REPO.
grep -q -- '--repo)          REPO_URL=' "${BS}"; ck "--repo parsed" 0 "$?"
grep -q 'REPO_URL="${TAPPAAS_REPO:-}"' "${BS}"; ck "TAPPAAS_REPO read" 0 "$?"

# install-platform.sh: the clone follows REPO.
CL="$(sed -n '/^CLONE_URL=/p' "${IP}")"
REPO="$D"; eval "${CL}"; ck "clone address, default" "https://codeberg.org/TAPPaaS/TAPPaaS.git" "${CLONE_URL}"
REPO="https://forge.example.org/me/fork/raw/branch/"; eval "${CL}"; ck "clone address, fork" "https://forge.example.org/me/fork.git" "${CLONE_URL}"
grep -q "codeberg.org/TAPPaaS/TAPPaaS.git" "${IP}"; ck "no hardcoded clone address left" 1 "$?"

# create-site.sh: the recorded repository is the checkout's origin.
T="$(mktemp -d "${TMPDIR:-/tmp}/bsrepo.XXXXXX")"; trap 'rm -rf "${T}"' EXIT INT TERM
UP="$(sed -n '/^# Default: where the checkout was cloned from/,/^\[\[ "\$UPSTREAM_GIT"/p' "${CS}" | sed "s#/home/tappaas/TAPPaaS#${T}/co#")"
git init -q "${T}/co"
git -C "${T}/co" remote add origin https://forge.example.org/me/fork.git
eval "${UP}"; ck "site records the fork" "forge.example.org/me/fork" "${UPSTREAM_GIT}"
git -C "${T}/co" remote set-url origin "git@host:x/y"
eval "${UP}"; ck "an ssh origin falls back to Codeberg" "codeberg.org/TAPPaaS/TAPPaaS" "${UPSTREAM_GIT}"
rm -rf "${T}/co"
eval "${UP}"; ck "no checkout falls back to Codeberg" "codeberg.org/TAPPaaS/TAPPaaS" "${UPSTREAM_GIT}"

# The join's QDevice step runs qdevice.sh from the checkout (it is not on PATH).
Q="$(sed -n 's/^QDEVICE_SH=//p' "${BS}")"
ck "qdevice.sh path is the checkout's" "/home/tappaas/TAPPaaS/src/foundation/cluster/qdevice.sh" "${Q}"
[[ -f "${SCRIPT_DIR}/../qdevice.sh" ]]; ck "qdevice.sh is in the repository there" 0 "$?"
grep -q "/home/tappaas/bin/qdevice.sh" "${BS}"; ck "no call to a qdevice.sh on PATH" 1 "$?"

echo "  ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
