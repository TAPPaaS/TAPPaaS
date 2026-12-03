#!/usr/bin/env bash
#
# Unit tests for stack-credential.sh's write part, offline: ssh is a stub that
# plays forgejo-admin on the VM (STACK_CRED_SSH), Forgejo's API is a stub on
# loopback (FORGEJO_API). Checks that the write part appears only when the
# site names organisations for the manager, that the write account is put in
# each one's Owners team with a throwaway administrator's token, that the
# throwaway administrator is deleted afterwards (also when it fails), and that
# revoke deletes both accounts; and for repositories named
# (stackWriteRepositories), an admin collaborator on each, no owner, with
# write:repository, gone again when unlisted or revoked.
#
# Usage: ./test-stack-credential.sh   (exit 0 = all passed)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASSED=0; FAILED=0
ok() { echo "  ok: $1"; PASSED=$((PASSED + 1)); }
bad() { echo "  FAIL: $1"; FAILED=$((FAILED + 1)); }
for t in jq node curl; do command -v "$t" >/dev/null || { echo "skip: $t missing"; exit 0; }; done
T="$(mktemp -d)"; trap 'kill "${API_PID:-}" 2>/dev/null; rm -rf -- "${T}"' EXIT
mkdir -p "${T}/config" "${T}/bin"
export CONFIG_DIR="${T}/config" TAPPAAS_BIN="${T}/bin"
printf '{"vmname":"forgejo","zone0":"srv"}' > "${T}/config/forgejo.json"
# ssh: forgejo-admin on the VM, with its accounts kept in a file: a create of
# an account that exists fails, as Forgejo's does; a plain delete of an owner
# of an organisation (the API stub marks it) is refused, --purge deletes it.
cat > "${T}/ssh" <<'SH'
#!/usr/bin/env bash
PATH="${FULL_PATH}"
args="$*"; input=""; [[ "${args}" == *"bash -s"* ]] && input="$(cat)"
all="${args}
${input}"
printf '%s\n' "${all}" >> "${FAKE_LOG}"
acc="${FAKE_DIR}/accounts"; touch "${acc}"
while IFS= read -r line; do
  case "${line}" in
    *"admin user create --username "*)
      u="$(sed -E 's/.*--username ([^ ]+).*/\1/' <<<"${line}")"
      if grep -qx "${u}" "${acc}"; then echo "CreateUser: user already exists [name: ${u}]" >&2; exit 1; fi
      echo "${u}" >> "${acc}" ;;
    *"admin user delete "*)
      u="$(sed -E 's/.*--username ([^ >]+).*/\1/' <<<"${line}")"
      if grep -qx "${u}" "${FAKE_DIR}/owners" 2>/dev/null && { [[ "${line}" != *"--purge"* ]] || [[ -n "${FAKE_NO_PURGE:-}" ]]; }; then continue; fi
      grep -vx "${u}" "${acc}" > "${acc}.new" || true; mv "${acc}.new" "${acc}"
      grep -vx "${u}" "${FAKE_DIR}/owners" > "${FAKE_DIR}/owners.new" 2>/dev/null || true; mv "${FAKE_DIR}/owners.new" "${FAKE_DIR}/owners" 2>/dev/null || true
      grep -v " ${u} " "${FAKE_DIR}/collabs" > "${FAKE_DIR}/collabs.new" 2>/dev/null || true; mv "${FAKE_DIR}/collabs.new" "${FAKE_DIR}/collabs" 2>/dev/null || true ;;
    *"admin user list"*)
      if [[ "${line}" == *"grep -qx"* ]]; then
        u="$(sed -E "s/.*grep -qx '([^']+)'.*/\1/" <<<"${line}")"
        if grep -qx "${u}" "${acc}"; then echo "${u} could not be deleted" >&2; exit 1; fi
      fi ;;
    *"generate-access-token --username tappaas-tmp-"*) printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n' ;;
    *"generate-access-token --username stack-devops-manager-write"*) printf 'cccccccccccccccccccccccccccccccccccccccc\n' ;;
    *"generate-access-token --username stack-devops-manager "*) printf 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n' ;;
  esac
done <<<"$(printf '%s\n' "${all}" | tr ';' '\n' | sed 's/&&/\n/g')"
exit 0
SH
chmod +x "${T}/ssh"
printf '#!/usr/bin/env bash\necho "forgejo.srv.internal ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFAKEHOSTKEY"\n' > "${T}/keyscan"; chmod +x "${T}/keyscan"
export FULL_PATH="${PATH}" STACK_CRED_SSH="${T}/ssh" FAKE_LOG="${T}/ssh.log" FAKE_DIR="${T}" STACK_CRED_KEYSCAN="${T}/keyscan"
PORT=$(( 30000 + RANDOM % 20000 ))
node -e '
  const http = require("http"); const fs = require("fs"); const log = process.argv[1];
  http.createServer((req, res) => {
    fs.appendFileSync(log, `${req.method} ${req.url} ${req.headers.authorization}\n`);
    if (req.headers.authorization !== "token aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa") { res.statusCode = 401; return res.end("{}"); }
    if (req.method === "GET" && req.url.startsWith("/api/v1/orgs/tappaas/teams")) { res.setHeader("Content-Type", "application/json"); return res.end(JSON.stringify([{ id: 3, name: "ci" }, { id: 7, name: "Owners" }])); }
    if (req.method === "GET" && req.url.startsWith("/api/v1/orgs/")) { res.setHeader("Content-Type", "application/json"); return res.end("[]"); }
    const cm = req.url.match(/^\/api\/v1\/repos\/(tappaas\/(?:TAPPaaS|other))\/collaborators\/([^/]+)$/);
    if (req.method === "PUT" && cm) { let b = ""; req.on("data", (c) => (b += c)); return req.on("end", () => { fs.appendFileSync(process.argv[4], `${cm[1]} ${cm[2]} ${JSON.parse(b || "{}").permission}\n`); res.statusCode = 204; res.end(); }); }
    if (req.method === "PUT" && req.url === "/api/v1/teams/7/members/stack-devops-manager-write") { fs.appendFileSync(process.argv[2], "stack-devops-manager-write\n"); res.statusCode = 204; return res.end(); }
    res.statusCode = 404; res.end("{}");
  }).listen(Number(process.argv[3]), "127.0.0.1");
 ' "${T}/api.log" "${T}/owners" "${PORT}" "${T}/collabs" & API_PID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${PORT}/" && break; sleep 0.1; done
export FORGEJO_API="http://127.0.0.1:${PORT}/api/v1"
cd "${HERE}"
# The hook runs with only the commands a mothership has outside a dev shell.
. "${HERE}/../../foundation/tappaas-cicd/mothership-tools.sh"
MPATH="$(mothership_path "${T}/mpath")"
hook() { PATH="${MPATH}" ./stack-credential.sh "$@"; }
PATH="${MPATH}" command -v node >/dev/null && bad "the mothership PATH has node" \
  || ok "the hook runs with the mothership's commands only (no node, openssl, sqlite3)"

echo "== no organisations named: the read credential only =="
out="$(hook issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '"\(.value) \(.write // "none")"' <<<"${out}")" == "token bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb none" ]] && ok "issue: the read credential, no write part" || bad "issue without write (rc=${rc}): ${out}"
grep -q "user create --username stack-devops-manager-write\|tappaas-tmp" "${FAKE_LOG}" && bad "a write account or a throwaway administrator was made" || ok "…and no write account made, no throwaway administrator"

echo "== the token inventory part =="
inv="$(jq -c '.inventory | {kind, host, port, user, hostKey, contract, key: (.key | startswith("-----BEGIN OPENSSH PRIVATE KEY-----"))}' <<<"${out}")"
[[ "${inv}" == '{"kind":"ssh-user","host":"forgejo.srv.internal","port":22,"user":"stack-inventory","hostKey":"forgejo.srv.internal ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFAKEHOSTKEY","contract":"forgejo-token-inventory/1","key":true}' ]] \
  && ok "issue: an inventory part, the manager's private key and the VM's host key" || bad "inventory part: ${inv}"
grep -q "restrict,command=\"sudo -n /run/current-system/sw/bin/forgejo-token-inventory\" ssh-ed25519 .* stack-devops-manager-inventory" "${FAKE_LOG}" \
  && ok "…its key's line on stack-inventory forces the one inventory command, restricted" || bad "forced command: $(grep -A3 inventory "${FAKE_LOG}" | head -5)"
grep -q "grep -v ' stack-devops-manager-inventory" "${FAKE_LOG}" && ok "…replacing the manager's line, not adding another" || bad "line not replaced"
printf '#!/usr/bin/env bash\nexit 1\n' > "${T}/keyscan-down"; chmod +x "${T}/keyscan-down"
out2="$(STACK_CRED_KEYSCAN="${T}/keyscan-down" hook issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '"\(.value) \(.inventory // "none")"' <<<"$(grep '^{' <<<"${out2}")")" == "token bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb none" && "${out2}" == *"no token inventory for devops-manager"* ]] \
  && ok "a VM that cannot give an inventory: the read credential all the same, and it says so" || bad "no inventory (rc=${rc}): ${out2}"

echo "== organisations named for the manager =="
: > "${FAKE_LOG}"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteOrganisations":{"devops-manager":["tappaas"],"other-manager":["x"]}}' > "${T}/config/forgejo.json"
out="$(hook issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '"\(.value) \(.write.value) \(.write.account) \(.write.organisations | join(",")) \(.write.scopes | join(",")) \(.write.contract)"' <<<"${out}")" == "token bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb token cccccccccccccccccccccccccccccccccccccccc stack-devops-manager-write tappaas write:organization,write:repository,read:organization,read:repository,read:user forgejo-writer/1" ]] \
  && ok "issue: the write part, its account an owner of tappaas, write:organization, write:repository and reads" || bad "issue with write (rc=${rc}): ${out}"
grep -q "user create --username stack-devops-manager-write .*--must-change-password=false >/dev/null" "${FAKE_LOG}" && ! grep -q "username stack-devops-manager-write [^\n]*--admin" "${FAKE_LOG}" && ok "…the write account is no administrator" || bad "write account: $(grep write "${FAKE_LOG}")"
grep -q "PUT /api/v1/teams/7/members/stack-devops-manager-write" "${T}/api.log" && ok "…put in tappaas's Owners team, with the throwaway administrator's token" || bad "owners: $(cat "${T}/api.log")"
grep -q "admin user delete --username tappaas-tmp-" "${FAKE_LOG}" && ok "…and the throwaway administrator deleted, its token with it" || bad "tmp not deleted: $(cat "${FAKE_LOG}")"

echo "== an organisation without an Owners team: refused, nothing left behind =="
: > "${FAKE_LOG}"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteOrganisations":{"devops-manager":["nowhere"]}}' > "${T}/config/forgejo.json"
out="$(hook issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"nowhere has no Owners team"* ]] && ok "issue refused, and says why" || bad "no owners (rc=${rc}): ${out}"
grep -q "admin user delete --username tappaas-tmp-" "${FAKE_LOG}" && grep -q "user delete --purge --username stack-devops-manager-write" "${FAKE_LOG}" && ! grep -qx stack-devops-manager-write "${T}/accounts" && ok "…the throwaway administrator and the write account deleted again" || bad "cleanup: $(cat "${FAKE_LOG}")"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteOrganisations":{"devops-manager":["bad name"]}}' > "${T}/config/forgejo.json"
hook issue forgejo devops-manager >/dev/null 2>&1 && bad "a bad organisation name was taken" || ok "a bad organisation name is refused before anything is made"

echo "== a reissue: the write account, an owner, made again =="
printf '{"vmname":"forgejo","zone0":"srv","stackWriteOrganisations":{"devops-manager":["tappaas"]}}' > "${T}/config/forgejo.json"
hook issue forgejo devops-manager >/dev/null 2>&1
grep -qx stack-devops-manager-write "${T}/owners" && ok "the write account is an owner of tappaas" || bad "not an owner: $(cat "${T}/owners" 2>/dev/null)"
out="$(hook issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '.write.value' <<<"${out}")" == "token cccccccccccccccccccccccccccccccccccccccc" ]] && ok "a second issue: the owner deleted with --purge and made again" || bad "second issue (rc=${rc}): ${out}"
out="$(FAKE_NO_PURGE=1 hook issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"stack-devops-manager-write could not be deleted"* ]] && ok "a delete that does not happen fails loudly, nothing issued" || bad "no purge (rc=${rc}): ${out}"

echo "== revoke =="
: > "${FAKE_LOG}"
FAKE_NO_PURGE=1 hook revoke forgejo devops-manager >/dev/null 2>&1 && bad "revoke passed though the write account stayed" || ok "revoke fails loudly when the write account stays"
hook revoke forgejo devops-manager >/dev/null 2>&1; rc=$?
grep -q "grep -v ' stack-devops-manager-inventory" "${FAKE_LOG}" && ok "revoke removes the manager's inventory key" || bad "inventory key not removed on revoke"
[[ ${rc} -eq 0 ]] && ! grep -qx stack-devops-manager-write "${T}/accounts" && ! grep -qx stack-devops-manager "${T}/accounts" && grep -q "delete --purge --username stack-devops-manager-write" "${FAKE_LOG}" \
  && ok "revoke deletes the write account with --purge, and the read account" || bad "revoke (rc=${rc}): $(cat "${T}/accounts")"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteOrganisations":{"devops-manager":["tappaas"]}}' > "${T}/config/forgejo.json"
hook issue forgejo devops-manager >/dev/null 2>&1
printf '{"vmname":"forgejo","zone0":"srv"}' > "${T}/config/forgejo.json"
hook issue forgejo devops-manager >/dev/null 2>&1
! grep -qx stack-devops-manager-write "${T}/accounts" && ok "organisations no longer named: the next issue deletes the write account" || bad "left behind: $(cat "${T}/accounts")"

echo "== repositories named for the manager: an admin collaborator, no owner =="
: > "${FAKE_LOG}"; : > "${T}/api.log"; : > "${T}/collabs"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteRepositories":{"devops-manager":["tappaas/TAPPaaS"],"other-manager":["tappaas/other"]}}' > "${T}/config/forgejo.json"
out="$(hook issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -c '.write | {value, account, organisations, repositories, scopes, contract}' <<<"${out}")" == '{"value":"token cccccccccccccccccccccccccccccccccccccccc","account":"stack-devops-manager-write","organisations":[],"repositories":["tappaas/TAPPaaS"],"scopes":["write:repository","read:organization","read:repository","read:user"],"contract":"forgejo-writer/1"}' ]] \
  && ok "issue: the write part lists the repository; write:repository, no write:organization" || bad "issue with repositories (rc=${rc}): $(jq -c .write <<<"${out}" 2>/dev/null || echo "${out}")"
[[ "$(cat "${T}/collabs")" == "tappaas/TAPPaaS stack-devops-manager-write admin" ]] \
  && ok "…an admin collaborator on tappaas/TAPPaaS only (not on another manager's repository)" || bad "collaborators: $(cat "${T}/collabs")"
! grep -q "teams" "${T}/api.log" && ! grep -qx stack-devops-manager-write "${T}/owners" 2>/dev/null \
  && ok "…owner of no organisation" || bad "teams touched: $(cat "${T}/api.log")"
grep -q "generate-access-token --username tappaas-tmp-[0-9a-f]* --token-name tappaas-tmp-[0-9a-f]* --scopes write:organization,read:organization,write:repository --raw" "${FAKE_LOG}" \
  && grep -q "admin user delete --username tappaas-tmp-" "${FAKE_LOG}" \
  && ok "…through a throwaway administrator with write:repository, deleted afterwards" || bad "throwaway: $(grep tappaas-tmp "${FAKE_LOG}")"
grep -q "generate-access-token --username stack-devops-manager-write --token-name stack-devops-manager-write --scopes write:repository,read:organization,read:repository,read:user --raw" "${FAKE_LOG}" \
  && ok "…the token made with exactly those scopes" || bad "write token scopes: $(grep 'username stack-devops-manager-write --token' "${FAKE_LOG}")"
hook issue forgejo devops-manager >/dev/null 2>&1; rc=$?
[[ ${rc} -eq 0 && "$(cat "${T}/collabs")" == "tappaas/TAPPaaS stack-devops-manager-write admin" ]] \
  && ok "a reissue: the account made again, an admin collaborator once" || bad "reissue (rc=${rc}): $(cat "${T}/collabs")"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteRepositories":{"devops-manager":["tappaas/other"]}}' > "${T}/config/forgejo.json"
hook issue forgejo devops-manager >/dev/null 2>&1; rc=$?
[[ ${rc} -eq 0 && "$(cat "${T}/collabs")" == "tappaas/other stack-devops-manager-write admin" ]] \
  && ok "a repository no longer listed: no collaborator there after the next issue, the new one listed" || bad "unlisting (rc=${rc}): $(cat "${T}/collabs")"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteOrganisations":{"devops-manager":["tappaas"]},"stackWriteRepositories":{"devops-manager":["tappaas/TAPPaaS"]}}' > "${T}/config/forgejo.json"
out="$(hook issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -c '.write | [.organisations, .repositories, .scopes]' <<<"${out}")" == '[["tappaas"],["tappaas/TAPPaaS"],["write:organization","write:repository","read:organization","read:repository","read:user"]]' ]] \
  && ok "organisations and repositories: both listed, write:organization and write:repository" || bad "both (rc=${rc}): $(jq -c .write <<<"${out}" 2>/dev/null)"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteRepositories":{"devops-manager":["tappaas/missing"]}}' > "${T}/config/forgejo.json"
: > "${FAKE_LOG}"
out="$(hook issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"could not make stack-devops-manager-write an admin of tappaas/missing"* ]] \
  && grep -q "admin user delete --username tappaas-tmp-" "${FAKE_LOG}" && ! grep -qx stack-devops-manager-write "${T}/accounts" \
  && ok "a repository that is not there: refused, the throwaway administrator and the write account deleted" || bad "missing repo (rc=${rc}): ${out}"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteRepositories":{"devops-manager":["no-slash"]}}' > "${T}/config/forgejo.json"
hook issue forgejo devops-manager >/dev/null 2>&1; rc=$?
[[ ${rc} -eq 2 ]] && ok "a repository not written <owner>/<repository> is refused before anything is made" || bad "bad repo name: rc ${rc}"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteRepositories":{"devops-manager":["tappaas/TAPPaaS"]}}' > "${T}/config/forgejo.json"
hook issue forgejo devops-manager >/dev/null 2>&1
hook revoke forgejo devops-manager >/dev/null 2>&1; rc=$?
[[ ${rc} -eq 0 && ! -s "${T}/collabs" ]] && ! grep -qx stack-devops-manager-write "${T}/accounts" \
  && ok "revoke: the write account gone, and with it its collaborator access" || bad "revoke (rc=${rc}): $(cat "${T}/collabs")"
printf '{"vmname":"forgejo","zone0":"srv"}' > "${T}/config/forgejo.json"

echo ""
echo "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
