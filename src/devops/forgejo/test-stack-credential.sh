#!/usr/bin/env bash
#
# Unit tests for stack-credential.sh's write part, offline: ssh is a stub that
# plays forgejo-admin on the VM (STACK_CRED_SSH), Forgejo's API is a stub on
# loopback (FORGEJO_API). Checks that the write part appears only when the
# site names organisations for the manager, that the write account is put in
# each one's Owners team with a throwaway administrator's token, that the
# throwaway administrator is deleted afterwards (also when it fails), and that
# revoke deletes both accounts.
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
# ssh: what forgejo-admin would do, logged; tokens by account.
cat > "${T}/ssh" <<'SH'
#!/usr/bin/env bash
args="$*"; input=""; [[ "${args}" == *"bash -s"* ]] && input="$(cat)"
all="${args} ${input}"
printf '%s\n' "${all}" >> "${FAKE_LOG}"
case "${all}" in
  *"generate-access-token --username tappaas-tmp-"*) printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n' ;;
  *"generate-access-token --username stack-devops-manager-write"*) printf 'cccccccccccccccccccccccccccccccccccccccc\n' ;;
  *"generate-access-token --username stack-devops-manager "*) printf 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n' ;;
esac
SH
chmod +x "${T}/ssh"
export STACK_CRED_SSH="${T}/ssh" FAKE_LOG="${T}/ssh.log"
PORT=$(( 30000 + RANDOM % 20000 ))
node -e '
  const http = require("http"); const fs = require("fs"); const log = process.argv[1];
  http.createServer((req, res) => {
    fs.appendFileSync(log, `${req.method} ${req.url} ${req.headers.authorization}\n`);
    if (req.headers.authorization !== "token aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa") { res.statusCode = 401; return res.end("{}"); }
    if (req.method === "GET" && req.url.startsWith("/api/v1/orgs/tappaas/teams")) { res.setHeader("Content-Type", "application/json"); return res.end(JSON.stringify([{ id: 3, name: "ci" }, { id: 7, name: "Owners" }])); }
    if (req.method === "GET" && req.url.startsWith("/api/v1/orgs/")) { res.setHeader("Content-Type", "application/json"); return res.end("[]"); }
    if (req.method === "PUT" && req.url === "/api/v1/teams/7/members/stack-devops-manager-write") { res.statusCode = 204; return res.end(); }
    res.statusCode = 404; res.end("{}");
  }).listen(Number(process.argv[2]), "127.0.0.1");
' "${T}/api.log" "${PORT}" & API_PID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${PORT}/" && break; sleep 0.1; done
export FORGEJO_API="http://127.0.0.1:${PORT}/api/v1"
cd "${HERE}"

echo "== no organisations named: the read credential only =="
out="$(./stack-credential.sh issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '"\(.value) \(.write // "none")"' <<<"${out}")" == "token bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb none" ]] && ok "issue: the read credential, no write part" || bad "issue without write (rc=${rc}): ${out}"
grep -q "stack-devops-manager-write\|tappaas-tmp" "${FAKE_LOG}" && bad "a write account or a throwaway administrator was made" || ok "…and no write account, no throwaway administrator"

echo "== organisations named for the manager =="
: > "${FAKE_LOG}"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteOrganisations":{"devops-manager":["tappaas"],"other-manager":["x"]}}' > "${T}/config/forgejo.json"
out="$(./stack-credential.sh issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '"\(.value) \(.write.value) \(.write.account) \(.write.organisations | join(",")) \(.write.scopes | join(",")) \(.write.contract)"' <<<"${out}")" == "token bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb token cccccccccccccccccccccccccccccccccccccccc stack-devops-manager-write tappaas write:organization,read:organization,read:repository,read:user forgejo-writer/1" ]] \
  && ok "issue: the write part, its account an owner of tappaas, write:organization and reads" || bad "issue with write (rc=${rc}): ${out}"
grep -q "user create --username stack-devops-manager-write .*--must-change-password=false >/dev/null" "${FAKE_LOG}" && ! grep -q "username stack-devops-manager-write [^\n]*--admin" "${FAKE_LOG}" && ok "…the write account is no administrator" || bad "write account: $(grep write "${FAKE_LOG}")"
grep -q "PUT /api/v1/teams/7/members/stack-devops-manager-write" "${T}/api.log" && ok "…put in tappaas's Owners team, with the throwaway administrator's token" || bad "owners: $(cat "${T}/api.log")"
grep -q "admin user delete --username tappaas-tmp-" "${FAKE_LOG}" && ok "…and the throwaway administrator deleted, its token with it" || bad "tmp not deleted: $(cat "${FAKE_LOG}")"

echo "== an organisation without an Owners team: refused, nothing left behind =="
: > "${FAKE_LOG}"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteOrganisations":{"devops-manager":["nowhere"]}}' > "${T}/config/forgejo.json"
out="$(./stack-credential.sh issue forgejo devops-manager 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"nowhere has no Owners team"* ]] && ok "issue refused, and says why" || bad "no owners (rc=${rc}): ${out}"
grep -q "admin user delete --username tappaas-tmp-" "${FAKE_LOG}" && grep -q "user delete --username stack-devops-manager-write" "${FAKE_LOG}" && ok "…the throwaway administrator and the write account deleted again" || bad "cleanup: $(cat "${FAKE_LOG}")"
printf '{"vmname":"forgejo","zone0":"srv","stackWriteOrganisations":{"devops-manager":["bad name"]}}' > "${T}/config/forgejo.json"
./stack-credential.sh issue forgejo devops-manager >/dev/null 2>&1 && bad "a bad organisation name was taken" || ok "a bad organisation name is refused before anything is made"

echo "== revoke =="
: > "${FAKE_LOG}"
./stack-credential.sh revoke forgejo devops-manager >/dev/null 2>&1
grep -q "user delete --username stack-devops-manager " "${FAKE_LOG}" && grep -q "user delete --username stack-devops-manager-write" "${FAKE_LOG}" && ok "revoke deletes the read and the write account" || bad "revoke: $(cat "${FAKE_LOG}")"

echo ""
echo "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
