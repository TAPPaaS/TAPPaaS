#!/usr/bin/env bash
#
# Unit tests for stack-credential.sh, offline: ssh is a stub that runs the
# script meant for the VM here (sudo a pass-through); Artifact Keeper's API is
# a stub on loopback (AK_LOCAL_URL) that keeps service accounts, their admin
# flag and tokens, takes a token as an administrator's only when its account
# is one and it carries the admin scope (as Artifact Keeper 1.12 does), and
# counts sign-ins. Checks the credential, one sign-in per run, that no secret
# is on a command line or in any output, that a reissue puts the new token in
# before the old one goes, that a refused token keeps the old one, and that
# revoke deletes the account.
#
# Usage: ./test-stack-credential.sh   (exit 0 = all passed)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASSED=0; FAILED=0
ok() { echo "  ok: $1"; PASSED=$((PASSED + 1)); }
bad() { echo "  FAIL: $1"; FAILED=$((FAILED + 1)); }
is() { [[ "$2" == "$3" ]] && ok "$1" || bad "$1: got '$2', wanted '$3'"; }
for t in jq node curl; do command -v "$t" >/dev/null || { echo "skip: $t missing"; exit 0; }; done
T="$(mktemp -d)"; trap 'kill "${API_PID:-}" 2>/dev/null; rm -rf -- "${T}"' EXIT
mkdir -p "${T}/config" "${T}/bin" "${T}/vmbin"
export CONFIG_DIR="${T}/config" TAPPAAS_BIN="${T}/bin"
printf '{"vmname":"artifact-keeper","zone0":"srv"}' > "${T}/config/artifact-keeper.json"
PW="pw-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
printf '%s\n' "${PW}" > "${T}/admin"; chmod 0600 "${T}/admin"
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
export FULL_PATH="${PATH}" STACK_CRED_SSH="${T}/ssh" FAKE_ARGS="${T}/ssh.args" FAKE_REMOTE="${T}/remote.sh" FAKE_VMBIN="${T}/vmbin" \
  AK_ADMIN_SECRET="${T}/admin" FAKE_MODE="${T}/mode"
PORT=$(( 30000 + RANDOM % 20000 ))
node -e '
  const http = require("http"); const fs = require("fs"); const crypto = require("crypto");
  const [port, pw, modeFile] = process.argv.slice(1);
  const mode = () => { try { return fs.readFileSync(modeFile, "utf8").trim(); } catch { return ""; } };
  const users = { admin: { id: "u-admin", username: "admin", admin: true, svc: false } };
  const tokens = []; let logins = 0; let n = 0; const sessions = new Set();
  const uid = () => `00000000-0000-4000-8000-${String(++n).padStart(12, "0")}`;
  http.createServer((req, res) => {
    let b = ""; req.on("data", (c) => (b += c)); req.on("end", () => {
      const send = (s, d) => { res.statusCode = s; res.setHeader("Content-Type", "application/json"); res.end(d === undefined ? "" : JSON.stringify(d)); };
      const u = req.url.split("?")[0]; const m = req.method;
      if (u === "/_state") return send(200, { logins, users: Object.values(users), tokens: tokens.map(({ value, ...t }) => t) });
      if (m === "POST" && u === "/api/v1/auth/login") {
        logins++;
        if (mode() === "locked") return send(401, { error: "account locked" });
        const d = JSON.parse(b || "{}");
        if (d.username !== "admin" || d.password !== pw) return send(401, { error: "bad credentials" });
        const s = "jwt-" + crypto.randomBytes(8).toString("hex"); sessions.add(s); return send(200, { access_token: s });
      }
      const bearer = (req.headers.authorization || "").replace(/^Bearer /, "");
      let isAdmin = false;
      if (sessions.has(bearer)) isAdmin = true;
      else {
        const t = tokens.find((x) => x.value === bearer && !x.revoked);
        if (!t) return send(401, { error: "unauthorized" });
        const owner = Object.values(users).find((x) => x.id === t.user);
        isAdmin = !!(owner && owner.admin && t.scopes.includes("admin") && mode() !== "refuse-new");
      }
      if (!isAdmin) return send(403, { error: "admin only" });
      const svcs = () => Object.values(users).filter((x) => x.svc);
      let mm;
      if (m === "GET" && u === "/api/v1/service-accounts") return send(200, { items: svcs().map((x) => ({ id: x.id, username: x.username, is_active: true })) });
      if (m === "POST" && u === "/api/v1/service-accounts") {
        const d = JSON.parse(b); const name = "svc-" + d.name; if (users[name]) return send(409, {});
        users[name] = { id: uid(), username: name, admin: false, svc: true, description: d.description }; return send(200, { id: users[name].id, username: name });
      }
      if ((mm = u.match(/^\/api\/v1\/users\/([^/]+)$/)) && m === "PATCH") {
        const x = Object.values(users).find((y) => y.id === mm[1]); if (!x) return send(404, {});
        const d = JSON.parse(b); if (Object.keys(d).some((k) => !["is_admin", "is_active", "email", "display_name"].includes(k))) return send(400, {});
        if (d.is_admin !== undefined) x.admin = d.is_admin; return send(200, { id: x.id, is_admin: x.admin });
      }
      if ((mm = u.match(/^\/api\/v1\/service-accounts\/([^/]+)$/)) && m === "DELETE") {
        const k = Object.keys(users).find((y) => users[y].id === mm[1] && users[y].svc); if (!k) return send(404, {});
        for (const t of tokens) if (t.user === mm[1]) t.revoked = true; delete users[k]; return send(204);
      }
      if ((mm = u.match(/^\/api\/v1\/service-accounts\/([^/]+)\/tokens$/))) {
        if (!svcs().some((x) => x.id === mm[1])) return send(404, {});
        if (m === "GET") return send(200, { items: tokens.filter((t) => t.user === mm[1] && !t.revoked).map((t) => ({ id: t.id, name: t.name, scopes: t.scopes, expires_at: t.expires_at })) });
        const d = JSON.parse(b);
        if (Object.keys(d).some((k) => !["name", "scopes", "expires_in_days", "description", "repository_ids", "repo_selector", "token"].includes(k))) return send(400, {});
        const t = { id: uid(), user: mm[1], name: d.name, scopes: d.scopes, days: d.expires_in_days, value: crypto.randomBytes(4).toString("hex") + "_" + crypto.randomBytes(16).toString("hex"),
          expires_at: new Date(Date.now() + d.expires_in_days * 86400000).toISOString(), restricted: !!(d.repository_ids || d.repo_selector) };
        tokens.push(t); return send(200, { id: t.id, token: t.value, name: t.name, expires_at: t.expires_at });
      }
      if ((mm = u.match(/^\/api\/v1\/service-accounts\/([^/]+)\/tokens\/([^/]+)$/)) && m === "DELETE") {
        const t = tokens.find((x) => x.user === mm[1] && x.id === mm[2] && !x.revoked); if (!t) return send(404, {}); t.revoked = true; return send(204);
      }
      send(404, {});
    });
  }).listen(Number(port), "127.0.0.1");
' "${PORT}" "${PW}" "${T}/mode" & API_PID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${PORT}/_state" && break; sleep 0.1; done
export AK_LOCAL_URL="http://127.0.0.1:${PORT}"
cd "${HERE}" || exit 1
# The hook runs with only the commands a mothership has outside a dev shell.
. "${HERE}/../../foundation/tappaas-cicd/mothership-tools.sh"
MPATH="$(mothership_path "${T}/mpath")"
hook() { PATH="${MPATH}" ./stack-credential.sh "$@"; }
state() { curl -s "${AK_LOCAL_URL}/_state" | jq -c "$1"; }
admin_call() { curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $1" "${AK_LOCAL_URL}/api/v1/service-accounts"; }
live_tokens='[.tokens[] | select(.revoked != true)]'

echo "== issue =="
out="$(hook issue artifact-keeper devops-manager 2>"${T}/err")"; rc=$?
is "issue: exits 0, the credential for the manager" "${rc} $(jq -c '{credential, instance, module, kind, url, header, account, tokenName, scopes, contract}' <<<"${out}" 2>/dev/null)" \
  '0 {"credential":1,"instance":"artifact-keeper","module":"artifact-keeper","kind":"api-key","url":"http://artifact-keeper.srv.internal","header":"Authorization","account":"svc-stack-devops-manager","tokenName":"stack-devops-manager","scopes":["admin"],"contract":"artifact-keeper-admin/1"}'
tok1="$(jq -r '.value' <<<"${out}" | sed 's/^Bearer //')"
is "…its token is an administrator's" "$(admin_call "${tok1}")" "200"
is "…one sign-in of the built-in admin" "$(state .logins)" "1"
is "…a service account, an administrator" "$(state '[.users[] | select(.svc) | {username, admin}]')" '[{"username":"svc-stack-devops-manager","admin":true}]'
is "…one token named stack-<manager>, admin scope, 90 days, no repository limit" "$(state "${live_tokens} | map({name, scopes, days, restricted})")" \
  '[{"name":"stack-devops-manager","scopes":["admin"],"days":90,"restricted":false}]'
exp="$(jq -r '.expiresAt' <<<"${out}")"
[[ "${exp}" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}T ]] && ok "…its end date in the credential (${exp:0:10})" || bad "expiresAt: ${exp}"
grep -q "${PW}" "${T}/ssh.args" "${T}/remote.sh" && bad "the admin's password was on ssh's command line or in the script" || ok "…the admin's password is on no command line and not in the script"
grep -q "${tok1}" "${T}/ssh.args" "${T}/err" && bad "the token was on a command line or in stderr" || ok "…the token is on no command line and in no message"
grep -E 'curl .*-H "Authorization' "${T}/remote.sh" >/dev/null && bad "the VM script puts a bearer token on curl's command line" || ok "…on the VM, bearer values only go to curl as a header file"
[[ "$(jq -r 'keys | join(",")' <<<"${out}")" == *value* && "$(wc -l <<<"${out}")" -eq 1 ]] && ok "…the credential is all it prints" || bad "output: ${out}"

echo "== reissue: new first, then the old one goes =="
out="$(hook issue artifact-keeper devops-manager 2>/dev/null)"; rc=$?
tok2="$(jq -r '.value' <<<"${out}" | sed 's/^Bearer //')"
is "a reissue: one account, one live token, one sign-in more" "${rc} $(state '[.users[] | select(.svc)] | length') $(state "${live_tokens} | length") $(state .logins)" "0 1 1 2"
is "…the new token works, the old one is refused" "$(admin_call "${tok2}") $(admin_call "${tok1}")" "200 401"

echo "== a new token the store does not take as an administrator's =="
echo refuse-new > "${T}/mode"
out="$(hook issue artifact-keeper devops-manager 2>"${T}/err")"; rc=$?
: > "${T}/mode"
is "issue fails and prints nothing" "${rc} [${out}]" "1 []"
is "…the new token revoked again, the old one kept and working" "$(state "${live_tokens} | length") $(admin_call "${tok2}")" "1 200"
grep -q "did not take svc-stack-devops-manager's new token" "${T}/err" && ok "…and says why" || bad "message: $(cat "${T}/err")"

echo "== the admin's sign-in is refused =="
echo locked > "${T}/mode"; before="$(state .logins)"
out="$(hook issue artifact-keeper devops-manager 2>"${T}/err")"; rc=$?
: > "${T}/mode"
is "issue fails, prints nothing, signs in once only" "${rc} [${out}] $(( $(state .logins) - before ))" "1 [] 1"
grep -q "refused the admin's sign-in" "${T}/err" && ok "…and says so" || bad "message: $(cat "${T}/err")"

echo "== the VM cannot be reached =="
out="$(FAKE_SSH_DOWN=1 hook issue artifact-keeper devops-manager 2>"${T}/err")"; rc=$?
is "issue fails and prints nothing" "${rc} [${out}]" "1 []"

echo "== revoke =="
hook revoke artifact-keeper devops-manager 2>"${T}/err"; rc=$?
is "revoke: the account gone, its token refused, the built-in admin kept" "${rc} $(state '[.users[] | select(.svc)] | length') $(admin_call "${tok2}") $(state '[.users[] | select(.username == "admin")] | length')" "0 0 401 1"
hook revoke artifact-keeper devops-manager 2>/dev/null; is "…a second revoke does nothing and succeeds" "$?" "0"
FAKE_SSH_DOWN=1 hook revoke artifact-keeper devops-manager 2>/dev/null; is "…a revoke that cannot reach the VM fails" "$?" "1"
hook issue artifact-keeper 'Bad Name' >/dev/null 2>&1; is "a manager's name is checked" "$?" "2"
jq -e '.stackCredential | .kind == "api-key" and .port == 80 and .replaces == true and .contract == "artifact-keeper-admin/1"' "${HERE}/artifact-keeper.json" >/dev/null \
  && ok "the module offers the credential (stackCredential, replaces: a reissue does not revoke first)" || bad "artifact-keeper.json has no matching stackCredential"

echo ""
echo "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
