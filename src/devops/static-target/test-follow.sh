#!/usr/bin/env bash
# test-follow.sh — follow.sh and configure.sh, offline: Artifact Keeper and
# the forge are one stub on loopback; the state directory is a temp dir.
# Checks configure (set, refusals, show without tokens, install), then follow:
# nothing to install, a build installed and tested with its status on the
# commit, a failing test reported as failure, a held build waiting for an
# operator and installed after its word, the previous build kept, an older one
# removed; a build without its checksum, or not matching it, refused; no token
# ever on curl's command line; plain http refused. Usage: ./test-follow.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASSED=0; FAILED=0
ok() { echo "  ok: $1"; PASSED=$((PASSED + 1)); }
bad() { echo "  FAIL: $1"; FAILED=$((FAILED + 1)); }
for t in jq node curl tar openssl sha256sum; do command -v "$t" >/dev/null || { echo "skip: $t missing"; exit 0; }; done
T="$(mktemp -d)"; trap 'kill "${PID:-}" 2>/dev/null; rm -rf -- "${T}"' EXIT
mkdir -p "${T}/state/releases" "${T}/ak" "${T}/bin"
# The stub answers over https with a certificate made here; curl trusts it through CURL_CA_BUNDLE.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 \
  -keyout "${T}/key.pem" -out "${T}/cert.pem" >/dev/null 2>&1 || { echo "skip: openssl cannot make a certificate"; exit 0; }
export CURL_CA_BUNDLE="${T}/cert.pem"
# curl as follow.sh calls it, its arguments written down: no token may be among them.
REAL_CURL="$(command -v curl)"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/curl.args"\nexec "%s" "$@"\n' "${T}" "${REAL_CURL}" > "${T}/bin/curl"; chmod +x "${T}/bin/curl"
export PATH="${T}/bin:${PATH}"
cat > "${T}/stub.js" <<'JS'
const https = require("https"), fs = require("fs"), path = require("path");
const [dir, portFile] = process.argv.slice(2);
https.createServer({ key: fs.readFileSync(path.join(dir, "key.pem")), cert: fs.readFileSync(path.join(dir, "cert.pem")) }, (req, res) => {
  let body = ""; req.on("data", (c) => (body += c)); req.on("end", () => {
    fs.appendFileSync(path.join(dir, "calls.log"), `${req.method} ${req.url} ${req.headers.authorization || "-"} ${body}\n`);
    const g = req.url.match(/^\/general\/([^/]+)\/(.+)$/);
    if (req.method === "GET" && g) {
      if (req.headers.authorization !== "Bearer ak-read-token-1") { res.writeHead(401); return res.end(); }
      const f = path.join(dir, "ak", g[1], g[2]);
      if (!fs.existsSync(f)) { res.writeHead(404); return res.end(); }
      res.writeHead(200); return res.end(fs.readFileSync(f));
    }
    if (req.method === "POST" && /^\/api\/v1\/repos\/[^/]+\/[^/]+\/statuses\/[0-9a-f]+$/.test(req.url)) {
      res.writeHead(req.headers.authorization === "token forge-status-token-1" ? 201 : 401); return res.end("{}");
    }
    res.writeHead(404); res.end();
  });
}).listen(0, "127.0.0.1", function () { fs.writeFileSync(portFile, String(this.address().port)); });
JS
node "${T}/stub.js" "${T}" "${T}/port" & PID=$!
for _ in $(seq 1 50); do [[ -s "${T}/port" ]] && break; sleep 0.1; done
URL="https://127.0.0.1:$(cat "${T}/port")"
export STATIC_TARGET_STATE="${T}/state" STATIC_TARGET_NO_SYSTEMCTL=1 STATIC_TARGET_TEST_USER=-
CONF() { bash "${HERE}/configure.sh"; }
FOLLOW() { bash "${HERE}/follow.sh" > "${T}/follow.out" 2>&1; }
statuses() { grep -c "^POST /api/v1/repos/acme/app/statuses/$1 token forge-status-token-1 .*\"state\":\"$2\"" "${T}/calls.log" 2>/dev/null || true; }
build() { # build <commit> <test: pass|fail|none>
  local d="${T}/b/$1"; mkdir -p "${d}/test"; echo "<h1>$1</h1>" > "${d}/index.html"
  case "$2" in pass) printf '#!/bin/sh\ntest -n "$SITE_URL"\n' > "${d}/test/staging" ;; fail) printf '#!/bin/sh\necho broken; exit 1\n' > "${d}/test/staging" ;; none) rmdir "${d}/test" ;; esac
  mkdir -p "${T}/ak/app-builds/staging"; tar -czf "${T}/ak/app-builds/staging/$1.tar.gz" -C "${d}" .
  (cd "${T}/ak/app-builds/staging" && sha256sum "$1.tar.gz" > "$1.sha256")
  echo "$1" > "${T}/ak/app-builds/staging/latest"
}

# ── configure ──
FOLLOW; [[ "$(cat "${T}/follow.out")" == *"not configured yet"* ]] && ok "unconfigured, a pass says so and does nothing" || bad "unconfigured: $(cat "${T}/follow.out")"
set_doc() { jq -cn --arg u "${URL}" --argjson h "$1" '{action: "set", repository: "acme/app", line: "staging", store: "app-builds", artifactUrl: $u, artifactToken: "ak-read-token-1", forgeUrl: $u, forgeToken: "forge-status-token-1", hold: $h}'; }
out="$(jq -c '.repository = "no slash"' <<<"$(set_doc false)" | CONF 2>&1)"; rc=$?
[[ ${rc} -eq 2 && ! -f "${T}/state/settings.json" ]] && ok "configure refuses a malformed set" || bad "malformed set: ${rc} ${out}"
echo 'not json' | CONF >/dev/null 2>&1; [[ $? -eq 2 ]] && ok "configure refuses what is not JSON" || bad "not json accepted"
for bad_doc in '.artifactUrl = "http://127.0.0.1:1"' '.repository = "acme/.."' '.repository = "acme/a..b"' '.siteUrl = "javascript:alert(1)"' '.siteUrl = "http://x y"'; do
  out="$(jq -c "${bad_doc}" <<<"$(set_doc false)" | CONF 2>&1)"; rc=$?
  [[ ${rc} -eq 2 && ! -f "${T}/state/settings.json" ]] && ok "configure refuses ${bad_doc}" || bad "accepted ${bad_doc}: ${rc} ${out}"
done
out="$(set_doc false | CONF 2>&1)"
[[ "${out}" == "following acme/app staging" && "$(stat -c '%a' "${T}/state/settings.json" 2>/dev/null || stat -f '%Lp' "${T}/state/settings.json")" == 600 ]] && ok "configure set writes the settings 0600" || bad "set: ${out}"
show="$(echo '{"action":"show"}' | CONF)"
[[ "$(jq -r '.repository' <<<"${show}")" == acme/app && "${show}" != *token-1* ]] && ok "show says what it follows and prints no token" || bad "show: ${show}"

# ── follow ──
FOLLOW; [[ "$(cat "${T}/follow.out")" == *"no build of staging"* && "$(jq -r .note "${T}/state/state.json")" == *"no build"* ]] && ok "no build yet: said, nothing installed" || bad "no build: $(cat "${T}/follow.out")"
build aaaaaaa1 pass
FOLLOW; rc=$?
[[ ${rc} -eq 0 && "$(readlink "${T}/state/current")" == releases/aaaaaaa1 && -f "${T}/state/current/index.html" ]] && ok "the newest build is installed and the site points at it" || bad "install: rc=${rc} $(cat "${T}/follow.out")"
[[ "$(statuses aaaaaaa1 pending)" == 1 && "$(statuses aaaaaaa1 success)" == 1 ]] && ok "its status on the commit: pending, then success" || bad "statuses: $(cat "${T}/calls.log")"
[[ "$(jq -r '.running + " " + .result' "${T}/state/state.json")" == "aaaaaaa1 success" ]] && ok "state.json: what runs and how its test went" || bad "state: $(cat "${T}/state/state.json")"
n="$(grep -c . "${T}/calls.log")"; FOLLOW
[[ "$(grep -c '^POST' "${T}/calls.log")" == 2 && "$(grep -c . "${T}/calls.log")" == $((n + 1)) ]] && ok "the same build again: one read of latest, nothing else" || bad "repeat pass did more"
build bbbbbbb2 fail
FOLLOW; rc=$?
[[ ${rc} -ne 0 && "$(statuses bbbbbbb2 failure)" == 1 && "$(readlink "${T}/state/current")" == releases/bbbbbbb2 ]] && ok "a failing test: installed, failure on the commit" || bad "failing: rc=${rc} $(cat "${T}/follow.out")"
[[ "$(cat "${T}/follow.out")" == *"test: broken"* ]] && ok "the test's output is in the pass's log" || bad "no test output"
[[ "$(cat "${T}/state/previous-commit")" == aaaaaaa1 && -d "${T}/state/releases/aaaaaaa1" ]] && ok "the one before is kept, to go back to" || bad "previous not kept"

# ── hold ──
set_doc true | CONF >/dev/null
build ccccccc3 none
FOLLOW
[[ "$(readlink "${T}/state/current")" == releases/bbbbbbb2 && "$(jq -r .waiting "${T}/state/state.json")" == true && "$(jq -r .newest "${T}/state/state.json")" == ccccccc3 ]] && ok "with hold, a newer build waits for an operator" || bad "hold: $(cat "${T}/state/state.json")"
echo '{"action":"install","commit":"zz"}' | CONF >/dev/null 2>&1; [[ $? -eq 2 ]] && ok "install refuses what is not a commit" || bad "install accepted junk"
echo '{"action":"install","commit":"ccccccc3"}' | CONF >/dev/null
FOLLOW
[[ "$(readlink "${T}/state/current")" == releases/ccccccc3 && "$(statuses ccccccc3 success)" == 1 ]] && ok "after the operator's word it is installed; no test/staging is said, not failed" || bad "after install: $(cat "${T}/follow.out")"
[[ ! -d "${T}/state/releases/aaaaaaa1" && -d "${T}/state/releases/bbbbbbb2" ]] && ok "older builds than the one before are removed" || bad "pruning: $(ls "${T}/state/releases")"
grep -q 'forge-status-token-1\|ak-read-token-1' "${T}/follow.out" && bad "a token in the log" || ok "no token in the pass's log"
[[ -s "${T}/curl.args" ]] && ! grep -q 'token-1' "${T}/curl.args" && grep -q -- '-H @' "${T}/curl.args" && ok "no token on curl's command line: the headers come from files" || bad "curl argv: $(grep token-1 "${T}/curl.args" | head -2)"
[[ -z "$(ls -d "${T}"/state/hdr.* "${T}"/state/tmp.* 2>/dev/null)" ]] && ok "the header files are gone after the pass" || bad "left: $(ls "${T}/state")"

# ── checksum ──
set_doc false | CONF >/dev/null
build ddddddd4 none; rm "${T}/ak/app-builds/staging/ddddddd4.sha256"
FOLLOW; rc=$?
[[ ${rc} -ne 0 && "$(readlink "${T}/state/current")" == releases/ccccccc3 && "$(statuses ddddddd4 error)" == 1 && ! -d "${T}/state/releases/ddddddd4" ]] && ok "a build without its checksum is not installed, and the commit says so" || bad "no checksum: rc=${rc} $(cat "${T}/follow.out")"
build eeeeeee5 none; echo "0000000000000000000000000000000000000000000000000000000000000000  eeeeeee5.tar.gz" > "${T}/ak/app-builds/staging/eeeeeee5.sha256"
FOLLOW; rc=$?
[[ ${rc} -ne 0 && "$(readlink "${T}/state/current")" == releases/ccccccc3 && "$(jq -r .note "${T}/state/state.json")" == *"does not match its checksum"* ]] && ok "a build that does not match its checksum is not installed" || bad "bad checksum: rc=${rc} $(cat "${T}/follow.out")"
# A settings file written before https was asked (by hand, say): nothing is fetched.
jq '.artifactUrl = "http://127.0.0.1:1"' "${T}/state/settings.json" > "${T}/x" && cat "${T}/x" > "${T}/state/settings.json"
n="$(wc -l < "${T}/curl.args")"; FOLLOW; rc=$?
[[ ${rc} -ne 0 && "$(cat "${T}/follow.out")" == *"not https"* && "$(wc -l < "${T}/curl.args")" == "${n}" ]] && ok "plain http to the builds repository: nothing fetched" || bad "http: rc=${rc} $(cat "${T}/follow.out")"

echo "static-target follow: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
