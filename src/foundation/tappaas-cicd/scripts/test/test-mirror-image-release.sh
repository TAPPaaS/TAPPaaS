#!/usr/bin/env bash
#
# test-mirror-image-release.sh — release/mirror-image-release.sh copies a VM
# image release into the artifact repository: every file SHA256SUMS lists is
# checked before it is uploaded, SHA256SUMS and its signature follow, and each
# is read back through the public download path. A file that does not match is
# never uploaded; a missing token, a bad tag, a refused upload stop the run.
#
# Tabletop: the release is a file:// directory; Artifact Keeper is a stub HTTP
# server (uploads under /api/v1/repositories/<repo>/artifacts/, downloads under
# /general/<repo>/, a token required for uploads). No network.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../../../../.." && pwd)"
MIRROR="${ROOT}/release/mirror-image-release.sh"
[[ -f "${MIRROR}" ]] || { echo "mirror-image-release.sh not found — cannot run here."; exit 77; }
for _c in curl python3 awk; do command -v "${_c}" >/dev/null 2>&1 || { echo "${_c} not found — cannot run here."; exit 77; }; done

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
ck()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/mirror.XXXXXX")"
SPID=""
trap '[[ -n "${SPID}" ]] && kill "${SPID}" 2>/dev/null; rm -rf "${T}"' EXIT
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi; }

cat >"${T}/ak.py" <<'PY'
import http.server, os, sys
root, token = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_PUT(self):
        p = "/api/v1/repositories/"
        if not self.path.startswith(p) or "/artifacts/" not in self.path:
            self.send_response(404); self.end_headers(); return
        if self.headers.get("Authorization") != "Bearer " + token:
            self.send_response(401); self.end_headers(); self.wfile.write(b"no"); return
        repo, rest = self.path[len(p):].split("/artifacts/", 1)
        if repo == "refuse":
            self.send_response(403); self.end_headers(); self.wfile.write(b"refused"); return
        f = os.path.join(root, repo, rest); os.makedirs(os.path.dirname(f), exist_ok=True)
        with open(f, "wb") as o: o.write(self.rfile.read(int(self.headers["Content-Length"])))
        self.send_response(201); self.end_headers()
    def do_GET(self):
        if not self.path.startswith("/general/") or self.path.startswith("/general/hidden/"):
            self.send_response(403); self.end_headers(); return
        f = os.path.join(root, self.path[len("/general/"):])
        if not os.path.isfile(f):
            self.send_response(404); self.end_headers(); return
        b = open(f, "rb").read()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
http.server.HTTPServer(("127.0.0.1", int(sys.argv[3])), H).serve_forever()
PY
PORT=18590
python3 "${T}/ak.py" "${T}/store" s3cret "${PORT}" & SPID=$!
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:${PORT}/general/x" && break; sleep 0.1; done

REL="${T}/rel"; TAG=nixos-template-v9.9
mkdir -p "${REL}/${TAG}"
printf 'a disk image\n' >"${REL}/${TAG}/tappaas-nixos.qcow2.zst"
( cd "${REL}/${TAG}" && printf '%s  %s\n' "$(sha tappaas-nixos.qcow2.zst)" tappaas-nixos.qcow2.zst >SHA256SUMS )
printf 'sig\n' >"${REL}/${TAG}/SHA256SUMS.sig"
mirror() { ( AK_URL="http://127.0.0.1:${PORT}" TAPPAAS_IMAGE_RELEASE_BASE="file://${REL}" AK_REPO="${REPO:-tappaas-images}" \
             AK_TOKEN="${TOK-s3cret}" "${MIRROR}" "$@" ) 2>&1; }

echo "── a release is copied, checked and read back ──"
out="$(mirror "${TAG}")"; rc=$?
ck "the mirror succeeds" "0" "${rc}"
ck "the image is in the repository under its tag" "$(sha "${REL}/${TAG}/tappaas-nixos.qcow2.zst")" \
   "$(sha "${T}/store/tappaas-images/${TAG}/tappaas-nixos.qcow2.zst" 2>/dev/null)"
cmp -s "${REL}/${TAG}/SHA256SUMS" "${T}/store/tappaas-images/${TAG}/SHA256SUMS" && ok "SHA256SUMS is copied" || bad "SHA256SUMS missing or different"
cmp -s "${REL}/${TAG}/SHA256SUMS.sig" "${T}/store/tappaas-images/${TAG}/SHA256SUMS.sig" && ok "its signature is copied" || bad "SHA256SUMS.sig missing"
[[ "${out}" == *"--nixos 9.9"* ]] && ok "it names the bump that follows" || bad "output: ${out}"

echo "── refusals ──"
TAG2=opnsense-firewall-v9.8; mkdir -p "${REL}/${TAG2}"
printf 'firewall\n' >"${REL}/${TAG2}/tappaas-firewall.qcow2.zst"
printf '%s  tappaas-firewall.qcow2.zst\n' "$(printf x | { sha256sum 2>/dev/null || shasum -a 256; } | awk '{print $1}')" >"${REL}/${TAG2}/SHA256SUMS"
out="$(mirror "${TAG2}")"; rc=$?
ck "a file that does not match SHA256SUMS stops the run" "1" "${rc}"
[[ ! -e "${T}/store/tappaas-images/${TAG2}/tappaas-firewall.qcow2.zst" ]] && ok "… and is not uploaded" || bad "the mismatching file was uploaded"
[[ "${out}" == *"does not match SHA256SUMS"* ]] && ok "… saying so" || bad "output: ${out}"
out="$(TOK="" mirror "${TAG}")"; rc=$?
ck "no token: refused" "1" "${rc}"
out="$(TOK=wrong mirror "${TAG}")"; rc=$?
ck "a token the repository refuses stops the run" "1" "${rc}"
[[ "${out}" == *"HTTP 401"* ]] && ok "… with the answer" || bad "output: ${out}"
out="$(REPO=refuse mirror "${TAG}")"; rc=$?
ck "a refused upload stops the run" "1" "${rc}"
out="$(mirror "v2.5")"; rc=$?
ck "a tag that is not an image tag is refused" "1" "${rc}"
out="$(mirror "nixos-template-v7.7")"; rc=$?
ck "a release without SHA256SUMS is refused" "1" "${rc}"
out="$(REPO=hidden mirror "${TAG}")"; rc=$?
ck "a repository that does not serve the files anonymously fails the read-back" "1" "${rc}"
[[ "${out}" == *"is the repository public?"* ]] && ok "… asking whether it is public" || bad "output: ${out}"

echo ""
echo "mirror image release: ${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
