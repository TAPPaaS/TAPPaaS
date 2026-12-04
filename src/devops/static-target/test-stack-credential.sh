#!/usr/bin/env bash
# test-stack-credential.sh — stack-credential.sh, offline: ssh is a stub that
# keeps the VM's stack-target authorized_keys in a file. Checks that issue puts
# one line that forces bin/configure, prints the key and host key as the
# credential, replaces the manager's old line on a reissue and leaves another
# manager's, and that revoke removes only the manager's line.
# Usage: ./test-stack-credential.sh   (exit 0 = all passed)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASSED=0; FAILED=0
ok() { echo "  ok: $1"; PASSED=$((PASSED + 1)); }
bad() { echo "  FAIL: $1"; FAILED=$((FAILED + 1)); }
for t in jq ssh-keygen; do command -v "$t" >/dev/null || { echo "skip: $t missing"; exit 0; }; done
T="$(mktemp -d)"; trap 'rm -rf -- "${T}"' EXIT
mkdir -p "${T}/config" "${T}/bin"
export CONFIG_DIR="${T}/config" TAPPAAS_BIN="${T}/bin"
printf '{"vmname":"dev-app-staging","zone0":"dev"}' > "${T}/config/dev-app-staging.json"
echo "restrict,command=\"x\" ssh-ed25519 AAAAOTHER stack-other-manager-target" > "${T}/keys"
# ssh: runs the script on "the VM" with sudo, id and the key file mapped to the temp dir.
cat > "${T}/ssh" <<SH
#!/usr/bin/env bash
echo "\$*" >> "${T}/ssh.log"
args="\$*"; script=""
[[ "\${args}" == *"bash -s"* ]] && script="\$(cat)" || script="\${args##*tappaas@dev-app-staging.dev.internal }"
script="\${script//\/var\/lib\/stack-target\/.ssh\/authorized_keys/${T}/keys}"
sudo() { while [[ "\$1" == -* ]]; do shift; done; [[ "\$1" == install || "\$1" == chown ]] && return 0; "\$@"; }
id() { return 0; }
export -f sudo id
bash -c "\${script}"
SH
chmod +x "${T}/ssh"
printf '#!/usr/bin/env bash\necho "dev-app-staging.dev.internal ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFAKEHOSTKEY"\n' > "${T}/keyscan"; chmod +x "${T}/keyscan"
# The hook runs with only the commands a mothership has outside a dev shell.
. "${HERE}/../../foundation/tappaas-cicd/mothership-tools.sh"
MPATH="$(mothership_path "${T}/mpath")"
BASH_BIN="$(command -v bash)"
hook() { PATH="${MPATH}" STACK_CRED_SSH="${T}/ssh" STACK_CRED_KEYSCAN="${T}/keyscan" "${BASH_BIN}" "${HERE}/stack-credential.sh" "$@"; }

out="$(hook issue dev-app-staging devops-manager 2>"${T}/err")"; rc=$?
[[ ${rc} -eq 0 ]] && ok "issue succeeds" || bad "issue: ${rc} $(cat "${T}/err")"
jq -e '.credential == 1 and .kind == "ssh-user" and .user == "stack-target" and .host == "dev-app-staging.dev.internal" and .contract == "static-target-configure/1" and (.key | startswith("-----BEGIN OPENSSH PRIVATE KEY")) and (.hostKey | contains("FAKEHOSTKEY")) and .siteUrl == "http://dev-app-staging.dev.internal:8080"' >/dev/null <<<"${out}" \
  && ok "the credential: the private key, the host key, the user, the site" || bad "credential: ${out:0:300}"
[[ "$(grep -c 'stack-devops-manager-target$' "${T}/keys")" == 1 && "$(grep 'stack-devops-manager-target$' "${T}/keys")" == 'restrict,command="sudo -n /var/lib/static-target/bin/configure" ssh-ed25519 '* ]] \
  && ok "one line on stack-target, forcing bin/configure, restricted" || bad "keys: $(cat "${T}/keys")"
first="$(grep 'stack-devops-manager-target$' "${T}/keys")"
hook issue dev-app-staging devops-manager >/dev/null 2>&1
[[ "$(grep -c 'stack-devops-manager-target$' "${T}/keys")" == 1 && "$(grep 'stack-devops-manager-target$' "${T}/keys")" != "${first}" && "$(grep -c 'stack-other-manager-target$' "${T}/keys")" == 1 ]] \
  && ok "a reissue replaces the manager's line and leaves another manager's" || bad "reissue: $(cat "${T}/keys")"
hook revoke dev-app-staging devops-manager >/dev/null 2>&1
[[ "$(grep -c 'stack-devops-manager-target$' "${T}/keys")" == 0 && "$(grep -c 'stack-other-manager-target$' "${T}/keys")" == 1 ]] \
  && ok "revoke removes only the manager's line" || bad "revoke: $(cat "${T}/keys")"
hook issue nothing devops-manager >/dev/null 2>&1; [[ $? -ne 0 ]] && ok "an instance with no config is refused" || bad "no config accepted"
hook issue dev-app-staging 'Bad;name' >/dev/null 2>&1; [[ $? -eq 2 ]] && ok "a manager's name that is not one is refused" || bad "bad manager name"

echo "static-target stack-credential: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
