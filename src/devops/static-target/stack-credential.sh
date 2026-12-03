#!/usr/bin/env bash
# stack-credential.sh issue|revoke <instance> <manager> — a credential for one
# Stack manager (ADR-054 D5) on a static deploy target: an ssh key whose line
# on the VM's stack-target user forces one command,
# `sudo -n /var/lib/static-target/bin/configure` (configure.sh), which reads
# what to follow and its two tokens on standard input. The key never reaches a
# shell. `issue` prints the private key and the VM's host key as JSON for the
# manager's credentials/ on env-control; `revoke` removes the line. module-manager
# runs it on the mothership; nothing is kept here.
set -euo pipefail
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" >/dev/null 2>&1 || true

verb="${1:-}" inst="${2:-}" mgr="${3:-}"
[[ -n "${verb}" && -n "${inst}" && -n "${mgr}" ]] || { echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2; }
[[ "${mgr}" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || { echo "${mgr}: not a manager's name" >&2; exit 2; }
cfg="${CONFIG_DIR:-/home/tappaas/config}/${inst}.json"
[[ -f "${cfg}" ]] || { echo "no config for ${inst}" >&2; exit 1; }
vm="$(jq -r '.vmname // empty' "${cfg}")"; vm="${vm:-${inst}}"
zone="$(jq -r '.zone0 // "srv"' "${cfg}")"
host="${vm}.${zone}.internal"
on_vm() { ${STACK_CRED_SSH:-ssh} -o BatchMode=yes -o ConnectTimeout=20 "tappaas@${host}" "$@"; }
keys=/var/lib/stack-target/.ssh/authorized_keys
tag="stack-${mgr}-target"

case "${verb}" in
  issue)
    d="$(mktemp -d)"; trap 'rm -rf "${d}"' EXIT
    ssh-keygen -q -t ed25519 -N '' -C "${tag}" -f "${d}/k" >/dev/null 2>&1 || { echo "could not make a key" >&2; exit 1; }
    pub="$(cat "${d}/k.pub")"
    on_vm 'bash -s' <<EOSH >/dev/null || { echo "could not put ${mgr}'s key on ${host}" >&2; exit 1; }
set -euo pipefail
id stack-target >/dev/null 2>&1 || { echo "no stack-target user on ${host}" >&2; exit 1; }
sudo install -d -m 0700 -o stack-target -g stack-target /var/lib/stack-target/.ssh
f=${keys}
{ sudo grep -v ' ${tag}\$' "\$f" 2>/dev/null || true
  echo 'restrict,command="sudo -n /var/lib/static-target/bin/configure" ${pub}'; } | sudo tee "\$f.new" >/dev/null
sudo chown stack-target:stack-target "\$f.new"; sudo chmod 0600 "\$f.new"; sudo mv "\$f.new" "\$f"
EOSH
    hostkey="$(${STACK_CRED_KEYSCAN:-ssh-keyscan} -t ed25519 -T 10 "${host}" 2>/dev/null | grep -v '^#' | head -1)"
    [[ -n "${hostkey}" ]] || { echo "no host key from ${host}" >&2; exit 1; }
    jq -cn --arg i "${inst}" --rawfile k "${d}/k" --arg h "${host}" --arg hk "${hostkey}" \
      '{credential: 1, instance: $i, module: "static-target", kind: "ssh-user", host: $h, port: 22,
        user: "stack-target", key: $k, hostKey: $hk, siteUrl: ("http://" + $h + ":8080"), contract: "static-target-configure/1"}'
    ;;
  revoke)
    on_vm "f=${keys}; [ -f \"\$f\" ] || exit 0; sudo grep -v ' ${tag}\$' \"\$f\" | sudo tee \"\$f.new\" >/dev/null; sudo chown stack-target:stack-target \"\$f.new\"; sudo chmod 0600 \"\$f.new\"; sudo mv \"\$f.new\" \"\$f\"" \
      || { echo "could not remove ${mgr}'s key on ${host}" >&2; exit 1; }
    ;;
  *) echo "usage: stack-credential.sh issue|revoke <instance> <manager>" >&2; exit 2 ;;
esac
