#!/usr/bin/env bash
#
# Unit tests for stack-credential.sh, offline: ssh is a stub that runs the
# script meant for the VM here (sudo a pass-through), against a real SQLite
# database with Woodpecker's users table (WOODPECKER_DB); Woodpecker's API is a
# stub on loopback (WOODPECKER_URL) that takes a token only when it is signed
# with the hash of the user it names, as Woodpecker does. Checks the user row,
# that the token is taken, that the hash is on no command line and in no
# output, that a reissue makes the old token useless, that a refused token
# leaves no user behind, that revoke removes the user, and the write part
# for a manager the site names in stackWriteManagers (and only for it).
#
# Usage: ./test-stack-credential.sh   (exit 0 = all passed)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASSED=0; FAILED=0
ok() { echo "  ok: $1"; PASSED=$((PASSED + 1)); }
bad() { echo "  FAIL: $1"; FAILED=$((FAILED + 1)); }
is() { [[ "$2" == "$3" ]] && ok "$1" || bad "$1: got '$2', wanted '$3'"; }
for t in jq node curl sqlite3; do command -v "$t" >/dev/null || { echo "skip: $t missing"; exit 0; }; done
T="$(mktemp -d)"; trap 'kill "${API_PID:-}" 2>/dev/null; rm -rf -- "${T}"' EXIT
mkdir -p "${T}/config" "${T}/bin" "${T}/vmbin"
export CONFIG_DIR="${T}/config" TAPPAAS_BIN="${T}/bin"
printf '{"vmname":"woodpecker","zone0":"srv"}' > "${T}/config/woodpecker.json"
DB="${T}/woodpecker.sqlite"
sqlite3 "${DB}" <<'SQL'
CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, forge_id INTEGER, forge_remote_id TEXT, login TEXT, access_token TEXT, refresh_token TEXT, expiry INTEGER, email TEXT, avatar TEXT, admin INTEGER, hash TEXT, org_id INTEGER);
CREATE UNIQUE INDEX UQE_users_forge_id_login ON users (forge_id, login);
CREATE UNIQUE INDEX UQE_users_hash ON users (hash);
CREATE UNIQUE INDEX UQE_users_forge_remote_id ON users (forge_id, forge_remote_id);
INSERT INTO users (forge_id, forge_remote_id, login, access_token, refresh_token, expiry, email, avatar, admin, hash, org_id)
  VALUES (2, '1', 'anna', 'x', 'y', 0, 'anna@example.org', '', 1, 'ANNAHASH', 1);
SQL
# ssh: the VM's script run here; its command line logged apart from its stdin.
printf '#!/usr/bin/env bash\nexec "$@"\n' > "${T}/vmbin/sudo"; chmod +x "${T}/vmbin/sudo"
cat > "${T}/ssh" <<'SH'
#!/usr/bin/env bash
PATH="${FULL_PATH}"
printf '%s\n' "$*" >> "${FAKE_ARGS}"
[[ -n "${FAKE_SSH_DOWN:-}" ]] && { echo "ssh: connect to host: Connection refused" >&2; exit 255; }
[[ "$*" == *"bash -s"* ]] || exit 0
in="$(cat)"; printf '%s\n' "${in}" >> "${FAKE_REMOTE}"
PATH="${FAKE_VMBIN}:${PATH}" bash -s <<<"${in}"
SH
chmod +x "${T}/ssh"
export FAKE_REFUSE_WRITE="${T}/refuse-write"
export FULL_PATH="${PATH}" STACK_CRED_SSH="${T}/ssh" FAKE_ARGS="${T}/ssh.args" FAKE_REMOTE="${T}/remote.sh" FAKE_VMBIN="${T}/vmbin" WOODPECKER_DB="${DB}"
PORT=$(( 30000 + RANDOM % 20000 ))
node -e '
  const http = require("http"); const crypto = require("crypto"); const { execFileSync } = require("child_process");
  const [db, port] = process.argv.slice(1);
  http.createServer((req, res) => {
    const send = (s, d) => { res.statusCode = s; res.setHeader("Content-Type", "application/json"); res.end(JSON.stringify(d)); };
    if (process.env.FAKE_REFUSE) return send(401, { message: "token is unverifiable" });
    const tok = (req.headers.authorization || "").replace(/^Bearer /, "");
    const [h, p, sig] = tok.split(".");
    if (!sig || req.url !== "/api/user") return send(401, {});
    const claims = JSON.parse(Buffer.from(p, "base64url").toString());
    if (JSON.parse(Buffer.from(h, "base64url").toString()).alg !== "HS256" || claims.type !== "user") return send(401, {});
    const row = execFileSync("sqlite3", ["-json", db, `SELECT login, admin, hash FROM users WHERE id = ${Number(claims["user-id"])}`]).toString().trim();
    const u = row ? JSON.parse(row)[0] : null;
    if (!u || crypto.createHmac("sha256", u.hash).update(`${h}.${p}`).digest("base64url") !== sig) return send(401, {});
    if (require("fs").existsSync(process.env.FAKE_REFUSE_WRITE) && u.login.endsWith("-write")) return send(401, {});
    send(200, { login: u.login, admin: u.admin === 1 });
  }).listen(Number(port), "127.0.0.1");
' "${DB}" "${PORT}" & API_PID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${PORT}/" && break; sleep 0.1; done
export WOODPECKER_URL="http://127.0.0.1:${PORT}"
cd "${HERE}"
# The hook runs with only the commands a mothership has outside a dev shell.
. "${HERE}/../../foundation/tappaas-cicd/mothership-tools.sh"
MPATH="$(mothership_path "${T}/mpath")"
hook() { PATH="${MPATH}" ./stack-credential.sh "$@"; }
PATH="${MPATH}" command -v node >/dev/null && bad "the mothership PATH has node" \
  || ok "the hook runs with the mothership's commands only (no node, openssl, sqlite3)"
row() { sqlite3 "${DB}" "SELECT $1 FROM users WHERE login = 'stack-devops-manager'"; }
user() { curl -s -H "Authorization: Bearer $1" "${WOODPECKER_URL}/api/user" | jq -r '.login // "refused"'; }

echo "== issue =="
out="$(hook issue woodpecker devops-manager 2>"${T}/err")"; rc=$?
is "issue: exits 0, the credential for the manager" "${rc} $(jq -c '{credential, instance, module, kind, url, header, account, contract}' <<<"${out}" 2>/dev/null)" \
  '0 {"credential":1,"instance":"woodpecker","module":"woodpecker","kind":"api-key","url":"http://woodpecker.srv.internal:8000","header":"Authorization","account":"stack-devops-manager","contract":"woodpecker-reader/1"}'
tok1="$(jq -r '.value' <<<"${out}" | sed 's/^Bearer //')"
is "…its token is taken by Woodpecker as the manager's user" "$(user "${tok1}")" "stack-devops-manager"
is "…the user: an administrator, the forge's id beside the people's, a remote id no forge account has" "$(row "admin, forge_id, forge_remote_id, expiry, org_id" | tr '|' ' ')" "1 2 tappaas-stack-devops-manager 4102444800 0"
hash1="$(row hash)"
[[ "${hash1}" =~ ^[0-9a-f]{64}$ ]] && ok "…a random hash of its own" || bad "hash: ${hash1}"
grep -q "${hash1}" "${T}/ssh.args" && bad "the hash was on ssh's command line" || ok "…the hash is on no command line"
[[ "${out}$(cat "${T}/err")" != *"${hash1}"* ]] && ok "…and in no output" || bad "the hash was printed"
# On the VM the database is under /var/lib/private, which only root may enter.
grep -E '"\$(db|f)"' "${T}/remote.sh" | grep -vE '^db=' | grep -vE 'sudo (test|sqlite3|chown)' >/dev/null \
  && bad "the VM script looks at the database without sudo: $(grep -E '"\$(db|f)"' "${T}/remote.sh" | grep -vE 'sudo (test|sqlite3|chown)|^db=' | head -2)" \
  || ok "…every look at the database on the VM is through sudo (its folder is root's only)"
is "…anna, who signed in through the forge, untouched" "$(sqlite3 "${DB}" "SELECT login || ':' || hash FROM users WHERE login = 'anna'")" "anna:ANNAHASH"

echo "== reissue =="
out="$(hook issue woodpecker devops-manager 2>/dev/null)"; rc=$?
tok2="$(jq -r '.value' <<<"${out}" | sed 's/^Bearer //')"
is "a reissue: one user still, a new hash" "${rc} $(row "count(*)") $([[ "$(row hash)" != "${hash1}" ]] && echo new)" "0 1 new"
is "…the new token taken, the old one refused" "$(user "${tok2}") $(user "${tok1}")" "stack-devops-manager refused"

echo "== a write part, where the site names the manager =="
printf '{"vmname":"woodpecker","zone0":"srv","stackWriteManagers":["devops-manager"]}' > "${T}/config/woodpecker.json"
wrow() { sqlite3 "${DB}" "SELECT $1 FROM users WHERE login = 'stack-devops-manager-write'"; }
out="$(hook issue woodpecker devops-manager 2>"${T}/err")"; rc=$?
is "issue: exits 0, the reader as before, with a write part" "${rc} $(jq -c '{account, contract, purpose}' <<<"${out}" 2>/dev/null)" \
  '0 {"account":"stack-devops-manager","contract":"woodpecker-reader/1","purpose":null}'
is "…the write part: a credential of its own for credentials/woodpecker-write.json" "$(jq -c '.parts.write | {credential, instance, module, purpose, kind, url, header, account, tokenName, contract}' <<<"${out}" 2>/dev/null)" \
  '{"credential":1,"instance":"woodpecker","module":"woodpecker","purpose":"write","kind":"api-key","url":"http://woodpecker.srv.internal:8000","header":"Authorization","account":"stack-devops-manager-write","tokenName":"stack-devops-manager-write","contract":"woodpecker-writer/1"}'
rtok="$(jq -r '.value' <<<"${out}" | sed 's/^Bearer //')"; wtok1="$(jq -r '.parts.write.value' <<<"${out}" | sed 's/^Bearer //')"
is "…each token taken as its own user" "$(user "${rtok}") $(user "${wtok1}")" "stack-devops-manager stack-devops-manager-write"
is "…the write user: an administrator with a hash of its own" "$(wrow "admin, forge_remote_id" | tr '|' ' ') $([[ "$(wrow hash)" =~ ^[0-9a-f]{64}$ && "$(wrow hash)" != "$(row hash)" ]] && echo own)" \
  "1 tappaas-stack-devops-manager-write own"
grep -q "$(wrow hash)" "${T}/ssh.args" && bad "the write user's hash was on ssh's command line" || ok "…its hash on no command line"
[[ "${out}$(cat "${T}/err")" != *"$(wrow hash)"* ]] && ok "…and in no output" || bad "the write user's hash was printed"
out="$(hook issue woodpecker devops-manager 2>/dev/null)"
wtok2="$(jq -r '.parts.write.value' <<<"${out}" | sed 's/^Bearer //')"
is "a reissue: one write user, the new write token taken, the old one refused" "$(wrow "count(*)") $(user "${wtok2}") $(user "${wtok1}")" "1 stack-devops-manager-write refused"
touch "${T}/refuse-write"
out="$(hook issue woodpecker devops-manager 2>"${T}/err")"; rc=$?
rm -f "${T}/refuse-write"
is "a write token Woodpecker refuses: issue fails, prints nothing, leaves neither user" "${rc} [${out}] $(row "count(*)") $(wrow "count(*)")" "1 [] 0 0"
printf '{"vmname":"woodpecker","zone0":"srv","stackWriteManagers":["other-manager"]}' > "${T}/config/woodpecker.json"
hook issue woodpecker devops-manager >/dev/null 2>&1
printf '{"vmname":"woodpecker","zone0":"srv","stackWriteManagers":["devops-manager"]}' > "${T}/config/woodpecker.json"
hook issue woodpecker devops-manager >/dev/null 2>&1
printf '{"vmname":"woodpecker","zone0":"srv","stackWriteManagers":["other-manager"]}' > "${T}/config/woodpecker.json"
out="$(hook issue woodpecker devops-manager 2>/dev/null)"; rc=$?
is "a manager no longer named: no write part, its write user removed, the reader kept" "${rc} $(jq -c '.parts' <<<"${out}") $(wrow "count(*)") $(row "count(*)")" "0 null 0 1"
printf '{"vmname":"woodpecker","zone0":"srv","stackWriteManagers":["devops-manager"]}' > "${T}/config/woodpecker.json"
hook issue woodpecker devops-manager >/dev/null 2>&1
hook revoke woodpecker devops-manager 2>/dev/null; rc=$?
is "revoke removes the reader and the write user, anna kept" "${rc} $(row "count(*)") $(wrow "count(*)") $(sqlite3 "${DB}" "SELECT count(*) FROM users")" "0 0 0 1"
printf '{"vmname":"woodpecker","zone0":"srv"}' > "${T}/config/woodpecker.json"

echo "== a token Woodpecker refuses =="
kill "${API_PID}"; wait "${API_PID}" 2>/dev/null
node -e 'require("http").createServer((q, r) => { r.statusCode = 401; r.end("{}"); }).listen(Number(process.argv[1]), "127.0.0.1")' "${PORT}" & API_PID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${PORT}/" && break; sleep 0.1; done
out="$(hook issue woodpecker devops-manager 2>"${T}/err")"; rc=$?
is "issue fails, prints no credential, leaves no user" "${rc} [${out}] $(row "count(*)")" "1 [] 0"
grep -q "did not take stack-devops-manager's token" "${T}/err" && ok "…and says why" || bad "message: $(cat "${T}/err")"

echo "== the VM cannot be reached =="
out="$(FAKE_SSH_DOWN=1 hook issue woodpecker devops-manager 2>"${T}/err")"; rc=$?
is "issue fails and prints nothing" "${rc} [${out}]" "1 []"
grep -q "could not make stack-devops-manager in Woodpecker" "${T}/err" && ok "…and says so" || bad "message: $(cat "${T}/err")"

echo "== revoke =="
sqlite3 "${DB}" "INSERT INTO users (forge_id, forge_remote_id, login, admin, hash, org_id) VALUES (2, 'tappaas-stack-devops-manager', 'stack-devops-manager', 1, 'H2', 0)"
hook revoke woodpecker devops-manager 2>"${T}/err"; rc=$?
is "revoke: the user removed, anna kept" "${rc} $(row "count(*)") $(sqlite3 "${DB}" "SELECT count(*) FROM users")" "0 0 1"
hook revoke woodpecker devops-manager 2>/dev/null; is "…a second revoke does nothing and succeeds" "$?" "0"
hook issue woodpecker 'Bad Name' >/dev/null 2>&1; is "a manager's name is checked" "$?" "2"

echo ""
echo "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
