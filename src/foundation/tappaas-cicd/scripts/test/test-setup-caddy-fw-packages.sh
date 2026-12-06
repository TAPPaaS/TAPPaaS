#!/usr/bin/env bash
# test-setup-caddy-fw-packages.sh — setup-caddy.sh brings the firewall's packages
# current before any plugin install, restarts Unbound and insists it answers.
# A plugin install on an older image otherwise moves the core to a newer Python
# while Unbound stays on the old one, and DNS goes down. Stubbed ssh; no firewall.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/../setup-caddy.sh"

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ✓ $1"; pass=$((pass+1)); else echo "  ✗ $1 (expected '$2', got '$3')"; fail=$((fail+1)); fi; }

FN="$(sed -n '/^fw_packages_current() {/,/^}/p' "${SCRIPT}")"
[[ -n "${FN}" ]] || { echo "  ✗ fw_packages_current not found in ${SCRIPT}"; exit 1; }
eval "${FN}"

d="$(mktemp -d)"; trap 'rm -rf "${d}"' EXIT
FIREWALL_FQDN=fw GN="" CL=""
info() { :; }
die() { echo "DIE: $*" >>"${d}/calls"; return 9; }
sleep() { :; }
# INSTALLED: plugins present; DNS_OK: drill answers
ssh() {
  local cmd="${*: -1}"; echo "$cmd" >>"${d}/calls"
  case "$cmd" in
    *"pkg info "*) [[ "$INSTALLED" == yes ]] ;;
    *drill*) [[ "$DNS_OK" == yes ]] && echo ";; ANSWER SECTION:" ;;
    *) return 0 ;;
  esac
}
calls() { cat "${d}/calls" 2>/dev/null; }
pos() { grep -n -- "$1" "${d}/calls" | head -1 | cut -d: -f1; }

: >"${d}/calls"; INSTALLED=yes DNS_OK=yes; fw_packages_current >/dev/null 2>&1
ck "plugins present: no package update" 0 "$(grep -c 'opnsense-update' "${d}/calls")"

: >"${d}/calls"; INSTALLED=no DNS_OK=yes; fw_packages_current >/dev/null 2>&1; rc=$?
ck "fresh firewall: packages updated" 1 "$(grep -c 'opnsense-update -p' "${d}/calls")"
ck "fresh firewall: Unbound restarted after the update" 1 "$(( $(pos 'configctl unbound restart') > $(pos 'opnsense-update') ))"
ck "fresh firewall: DNS checked" 1 "$(( $(grep -c drill "${d}/calls") >= 1 ))"
ck "fresh firewall: succeeds" 0 "$rc"

: >"${d}/calls"; INSTALLED=no DNS_OK=no; fw_packages_current >/dev/null 2>&1; rc=$?
ck "DNS down after update: stops" 1 "$(grep -c '^DIE' "${d}/calls")"

# The step runs before the first plugin install in the script itself.
first_call="$(grep -n '^fw_packages_current$' "${SCRIPT}" | cut -d: -f1)"
first_install="$(grep -n "pkg install -y" "${SCRIPT}" | head -1 | cut -d: -f1)"
ck "called before the first pkg install" 1 "$(( first_call < first_install ))"

echo "setup-caddy fw packages: ${pass} passed, ${fail} failed"
(( fail == 0 ))
