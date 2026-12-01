#!/usr/bin/env bash
# test-installed-module-name.sh — an installed instance's catalog module is the
# last part of its moduleSource, not its config file name: `repository modify`
# refused forgejo.tappaas.org because it looked for 'subscriptions-tappaas' in a
# catalog that lists 'subscriptions'. No network, no cluster.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "${HERE}/../../lib/module-catalog-lib.sh"

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ✓ $1"; pass=$((pass+1)); else echo "  ✗ $1 (expected '$2', got '$3')"; fail=$((fail+1)); fi; }
d="$(mktemp -d)"; trap 'rm -rf "${d}"' EXIT

printf '{"moduleSource":"/home/tappaas/TAPPaaS/src/devops/forgejo"}\n' > "${d}/forgejo-tappaas.json"
printf '{"moduleSource":"/home/tappaas/subscriptions/src/devops/subscriptions/"}\n' > "${d}/subscriptions-tappaas.json"
printf '{"location":"/home/tappaas/TAPPaaS/src/apps/nextcloud"}\n' > "${d}/nextcloud.json"
printf '{"location":"tappaas1"}\n' > "${d}/odd.json"
printf '{}\n' > "${d}/bare.json"

ck "an instance named apart from its module gives the module" forgejo "$(installed_module_name "${d}/forgejo-tappaas.json")"
ck "a trailing slash on moduleSource is ignored" subscriptions "$(installed_module_name "${d}/subscriptions-tappaas.json")"
ck "the legacy location field works too" nextcloud "$(installed_module_name "${d}/nextcloud.json")"
ck "a location that is not a path falls back to the file name" odd "$(installed_module_name "${d}/odd.json")"
ck "no source at all falls back to the file name" bare "$(installed_module_name "${d}/bare.json")"

echo "Results: ${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
