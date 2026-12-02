#!/usr/bin/env bash
#
# test-publish-image-release.sh — release/publish-image-release.sh puts a built
# image release in both places and proves it:
#
#   - every file SHA256SUMS lists is checked before anything is uploaded;
#   - the files and SHA256SUMS (and a signature, when there is one) go to the
#     artifact repository and to a GitHub release of that tag, which is made
#     when missing and reused when it exists (an asset of the same name is
#     replaced);
#   - both are read back — the repository anonymously, a published GitHub
#     release from its download URL, a draft through the API — and checked;
#   - a refusal on either host, a token missing, a file that does not match,
#     stops it; --remove takes a test release away, and only a test release.
#
# Tabletop: one stub HTTP server plays Artifact Keeper and the GitHub API.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../../../../.." && pwd)"
PUB="${ROOT}/release/publish-image-release.sh"
[[ -f "${PUB}" ]] || { echo "publish-image-release.sh not found — cannot run here."; exit 77; }
for _c in curl python3 jq; do command -v "${_c}" >/dev/null 2>&1 || { echo "${_c} not found — cannot run here."; exit 77; }; done

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
ck()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/publish.XXXXXX")"
SPID=""
trap '[[ -n "${SPID}" ]] && kill "${SPID}" 2>/dev/null; rm -rf "${T}"' EXIT
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi; }

cat >"${T}/stub.py" <<'PY'
import http.server, json, os, sys, urllib.parse
root, aktok, ghtok, port = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
rel = {}; nid = [100]
def save(): json.dump(rel, open(os.path.join(root, "releases.json"), "w"))
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, code, body=b"", ctype="application/json"):
        if isinstance(body, (dict, list)): body = json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(body))); self.send_header("Content-Type", ctype); self.end_headers(); self.wfile.write(body)
    def auth(self, t): return self.headers.get("Authorization") == "Bearer " + t
    def body(self): n = int(self.headers.get("Content-Length") or 0); return self.rfile.read(n)
    def relj(self, r):
        return {"id": r["id"], "tag_name": r["tag"], "draft": r["draft"], "upload_url": "x",
                "assets": [{"id": a["id"], "name": n} for n, a in r["assets"].items()]}
    def do_PUT(self):
        p = self.path
        if p.startswith("/api/v1/repositories/"):
            if not self.auth(aktok): return self.out(401, b"no")
            repo, rest = p[len("/api/v1/repositories/"):].split("/artifacts/", 1)
            if repo == "refuse": return self.out(403, b"refused")
            f = os.path.join(root, "ak", repo, rest); os.makedirs(os.path.dirname(f), exist_ok=True)
            open(f, "wb").write(self.body()); return self.out(201, b"{}")
        self.out(404)
    def do_DELETE(self):
        p = self.path
        if p.startswith("/api/v1/repositories/"):
            if not self.auth(aktok): return self.out(401)
            repo, rest = p[len("/api/v1/repositories/"):].split("/artifacts/", 1)
            f = os.path.join(root, "ak", repo, rest)
            if os.path.exists(f): os.remove(f); return self.out(204)
            return self.out(404)
        if not self.auth(ghtok): return self.out(401)
        parts = p.split("/")
        if "/releases/assets/" in p:
            aid = int(parts[-1])
            for r in rel.values():
                for n, a in list(r["assets"].items()):
                    if a["id"] == aid: del r["assets"][n]; save(); return self.out(204)
            return self.out(404)
        rid = parts[-1]
        if rid in rel: del rel[rid]; save(); return self.out(204)
        self.out(404)
    def do_POST(self):
        u = urllib.parse.urlparse(self.path)
        if not self.auth(ghtok): return self.out(401, {"message": "Bad credentials"})
        if u.path.startswith("/up/"):
            rid = u.path.split("/")[-2]; name = urllib.parse.parse_qs(u.query)["name"][0]
            if os.path.exists(os.path.join(root, "refuse-upload")): return self.out(422, {"message": "refused"})
            nid[0] += 1; d = self.body()
            rel[rid]["assets"][name] = {"id": nid[0], "data": d.decode("latin1")}; save()
            return self.out(201, {"id": nid[0]})
        if u.path.endswith("/releases"):
            b = json.loads(self.body()); nid[0] += 1; rid = str(nid[0])
            rel[rid] = {"id": nid[0], "tag": b["tag_name"], "draft": b["draft"], "name": b["name"], "body": b["body"], "assets": {}}; save()
            return self.out(201, self.relj(rel[rid]))
        self.out(404)
    def do_GET(self):
        u = urllib.parse.urlparse(self.path); p = u.path
        if p.startswith("/general/"):
            f = os.path.join(root, "ak", p[len("/general/"):])
            if p.startswith("/general/hidden/") or not os.path.isfile(f): return self.out(404)
            return self.out(200, open(f, "rb").read(), "application/octet-stream")
        if p.startswith("/dl/"):    # /dl/<o>/<r>/releases/download/<tag>/<name>
            tag, name = p.split("/")[-2:]
            for r in rel.values():
                if r["tag"] == tag and not r["draft"] and name in r["assets"]:
                    return self.out(200, r["assets"][name]["data"].encode("latin1"), "application/octet-stream")
            return self.out(404)
        if not self.auth(ghtok): return self.out(401, {"message": "Bad credentials"})
        if "/releases/tags/" in p:
            tag = p.split("/")[-1]
            for r in rel.values():
                if r["tag"] == tag and not r["draft"]: return self.out(200, self.relj(r))
            return self.out(404, {"message": "Not Found"})
        if "/releases/assets/" in p:
            aid = int(p.split("/")[-1])
            for r in rel.values():
                for a in r["assets"].values():
                    if a["id"] == aid: return self.out(200, a["data"].encode("latin1"), "application/octet-stream")
            return self.out(404)
        if p.endswith("/releases"): return self.out(200, [self.relj(r) for r in rel.values()])
        rid = p.split("/")[-1]
        if rid in rel: return self.out(200, self.relj(rel[rid]))
        self.out(404)
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
PORT=18690
python3 "${T}/stub.py" "${T}" aktok ghtok "${PORT}" & SPID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${PORT}/general/x" && break; sleep 0.1; done
B="http://127.0.0.1:${PORT}"

D="${T}/build"; mkdir -p "${D}"
printf 'a disk image\n' > "${D}/tappaas-nixos.qcow2.zst"
( cd "${D}" && sha256sum tappaas-nixos.qcow2.zst > SHA256SUMS 2>/dev/null || shasum -a 256 tappaas-nixos.qcow2.zst > SHA256SUMS )
printf '## tappaas-nixos 9.9\n' > "${D}/release-notes.md"
pub() { ( AK_URL="${B}" AK_REPO="${REPO:-tappaas-images}" AK_TOKEN="${AKT-aktok}" GITHUB_REPO=o/images \
          GITHUB_TOKEN="${GHT-ghtok}" GITHUB_API="${B}" GITHUB_UPLOADS="${B}/up" GITHUB_DOWNLOAD="${B}/dl" \
          "${PUB}" "$@" ) 2>&1; }
gh_rel() { jq -r --arg t "$1" "[.[] | select(.tag == \$t)][0]${2}" "${T}/releases.json"; }

echo "── a release goes to both places and is read back ──"
out="$(pub nixos-template-v9.9 "${D}")"; rc=$?
ck "publishing succeeds" "0" "${rc}"
ck "the image is in the repository under its tag" "$(sha "${D}/tappaas-nixos.qcow2.zst")" "$(sha "${T}/ak/tappaas-images/nixos-template-v9.9/tappaas-nixos.qcow2.zst" 2>/dev/null)"
cmp -s "${D}/SHA256SUMS" "${T}/ak/tappaas-images/nixos-template-v9.9/SHA256SUMS" && ok "… with SHA256SUMS" || bad "SHA256SUMS missing in the repository"
ck "a published GitHub release of the tag holds both" "false SHA256SUMS,tappaas-nixos.qcow2.zst" \
   "$(gh_rel nixos-template-v9.9 '.draft') $(gh_rel nixos-template-v9.9 '.assets | keys | sort | join(",")')"
ck "the release is titled and has the notes" "NixOS template 9.9|## tappaas-nixos 9.9" \
   "$(gh_rel nixos-template-v9.9 '.name')|$(gh_rel nixos-template-v9.9 '.body' | head -1)"
[[ "${out}" == *"${B}/dl/o/images/releases/download/nixos-template-v9.9/"* ]] && ok "it names both download locations" || bad "output: ${out}"
[[ "${out}" == *"sign-image-release.sh nixos-template-v9.9"*"--nixos 9.9"* ]] && ok "… and the signing and bump that follow" || bad "output: ${out}"

printf 'sig\n' > "${D}/SHA256SUMS.sig"
out="$(pub nixos-template-v9.9 "${D}")"; rc=$?
ck "publishing again reuses the release" "0" "${rc}"
ck "… one release for the tag" "1" "$(jq --arg t nixos-template-v9.9 '[.[] | select(.tag == $t)] | length' "${T}/releases.json")"
ck "… and a signature present is published too" "SHA256SUMS,SHA256SUMS.sig,tappaas-nixos.qcow2.zst" "$(gh_rel nixos-template-v9.9 '.assets | keys | sort | join(",")')"
rm -f "${D}/SHA256SUMS.sig"

echo "── refusals ──"
cp -r "${D}" "${T}/bad"; printf 'tampered\n' > "${T}/bad/tappaas-nixos.qcow2.zst"
rm -rf "${T}/ak/tappaas-images/nixos-template-v9.8"
out="$(pub nixos-template-v9.8 "${T}/bad")"; rc=$?
ck "a file that does not match SHA256SUMS is not published" "1" "${rc}"
[[ ! -d "${T}/ak/tappaas-images/nixos-template-v9.8" ]] && ok "… nothing reaches the repository" || bad "something was uploaded"
out="$(AKT="" pub nixos-template-v9.8 "${D}")"; rc=$?
ck "no Artifact Keeper token: refused" "1" "${rc}"
out="$(REPO=refuse pub nixos-template-v9.8 "${D}")"; rc=$?
ck "a refused upload to the repository stops it" "1" "${rc}"
[[ "${out}" == *"HTTP 403"* ]] && ok "… with the answer" || bad "output: ${out}"
out="$(GHT=wrong pub nixos-template-v9.7 "${D}")"; rc=$?
ck "a GitHub token GitHub refuses stops it" "1" "${rc}"
touch "${T}/refuse-upload"; out="$(pub nixos-template-v9.6 "${D}")"; rc=$?; rm -f "${T}/refuse-upload"
ck "a refused GitHub upload stops it" "1" "${rc}"
out="$(REPO=hidden pub nixos-template-v9.5 "${D}")"; rc=$?
ck "a repository that does not serve the files anonymously fails the read-back" "1" "${rc}"
out="$(pub v2.6 "${D}")"; rc=$?
ck "a tag that is not an image tag is refused" "1" "${rc}"

echo "── the end-to-end test: a draft, then --remove ──"
out="$(REPO=tappaas-images-test pub opnsense-firewall-v0.0-e2e1 "${D}" --draft)"; rc=$?
ck "a draft publish succeeds (read back through the API)" "0" "${rc}"
ck "the GitHub release is a draft" "true" "$(gh_rel opnsense-firewall-v0.0-e2e1 '.draft')"
[[ -f "${T}/ak/tappaas-images-test/opnsense-firewall-v0.0-e2e1/tappaas-nixos.qcow2.zst" ]] && ok "the files are in the test repository" || bad "not in the test repository"
out="$(REPO=tappaas-images pub --remove nixos-template-v9.9)"; rc=$?
ck "--remove refuses a repository that is not a test one" "1" "${rc}"
[[ -f "${T}/ak/tappaas-images/nixos-template-v9.9/SHA256SUMS" ]] && ok "… and removes nothing" || bad "a real release was touched"
out="$(REPO=tappaas-images-test pub --remove nixos-template-v9.9)"; rc=$?
ck "--remove refuses a published GitHub release" "1" "${rc}"
ck "… which stays" "false" "$(gh_rel nixos-template-v9.9 '.draft')"
out="$(REPO=tappaas-images-test pub --remove opnsense-firewall-v0.0-e2e1)"; rc=$?
ck "--remove takes the test release away" "0" "${rc}"
ck "… the draft is gone" "null" "$(gh_rel opnsense-firewall-v0.0-e2e1 '.id')"
[[ -z "$(ls -A "${T}/ak/tappaas-images-test/opnsense-firewall-v0.0-e2e1" 2>/dev/null)" ]] && ok "… and so are its files" || bad "left: $(ls "${T}/ak/tappaas-images-test/opnsense-firewall-v0.0-e2e1")"

echo "── the pipelines' test run: --ak-only, without a GitHub token ──"
out="$(REPO=tappaas-images pub nixos-template-v9.8 "${D}" --ak-only)"; rc=$?
ck "--ak-only refuses a repository that is not a test one" "1" "${rc}"
[[ ! -e "${T}/ak/tappaas-images/nixos-template-v9.8" ]] && ok "… and uploads nothing" || bad "uploaded to the real repository"
out="$(REPO=tappaas-images-test pub nixos-template-v0.0-e2e2 "${D}" --ak-only --draft)"; rc=$?
ck "--ak-only with --draft is refused" "1" "${rc}"
n0="$(jq length "${T}/releases.json")"
out="$(GHT= REPO=tappaas-images-test pub nixos-template-v0.0-e2e2 "${D}" --ak-only)"; rc=$?
ck "an --ak-only publish succeeds with no GitHub token" "0" "${rc}"
ck "… the image is in the test repository" "$(sha "${D}/tappaas-nixos.qcow2.zst")" "$(sha "${T}/ak/tappaas-images-test/nixos-template-v0.0-e2e2/tappaas-nixos.qcow2.zst" 2>/dev/null)"
ck "… and nothing went to GitHub" "${n0}" "$(jq length "${T}/releases.json")"
[[ "${out}" == *"not on GitHub"* ]] && ok "… and it says so" || bad "no 'not on GitHub' line: ${out}"
out="$(GHT= REPO=tappaas-images-test pub --remove nixos-template-v0.0-e2e2 --ak-only)"; rc=$?
ck "--remove --ak-only takes it away with no GitHub token" "0" "${rc}"
[[ -z "$(ls -A "${T}/ak/tappaas-images-test/nixos-template-v0.0-e2e2" 2>/dev/null)" ]] && ok "… every file its SHA256SUMS listed" || bad "left: $(ls "${T}/ak/tappaas-images-test/nixos-template-v0.0-e2e2")"
out="$(GHT= REPO=tappaas-images-test pub --remove nixos-template-v0.0-e2e2 --ak-only)"; rc=$?
ck "… and again, when it is gone already, without an error" "0" "${rc}"
out="$(GHT= REPO=tappaas-images pub --remove nixos-template-v9.9 --ak-only)"; rc=$?
ck "--remove --ak-only refuses a repository that is not a test one" "1" "${rc}"
[[ -f "${T}/ak/tappaas-images/nixos-template-v9.9/SHA256SUMS" ]] && ok "… and removes nothing" || bad "a real release was touched"

echo ""
echo "publish image release: ${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
