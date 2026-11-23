#!/usr/bin/env bash
#
# test-pin-preview.sh — pin-preview.py: the last release against "if released now"
# (#788). Offline: a fixture inventory and scan (what runs), fixture closures for
# both sides (the NixOS modules evaluated), fixture image pins for both sides, and
# fake scanners that answer by package and by image reference.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PP="${HERE}/../pin-preview.py"
PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }
command -v python3 >/dev/null && command -v jq >/dev/null || { echo "python3/jq missing — skipped."; exit 77; }
T="$(mktemp -d "${TMPDIR:-/tmp}/pinprev.XXXXXX")"; trap 'rm -rf "${T}"' EXIT
H=$(printf 'a%.0s' {1..32})
drvs() { local f="$1"; shift; : > "${f}"; for n in "$@"; do echo "/nix/store/${H}-${n}.drv" >> "${f}"; done; }

# What runs: logging (grafana, openssl); the mothership; a Debian node; the firewall.
cat > "${T}/site.cdx.json" <<'EOF'
{"components":[
 {"name":"logging","properties":[{"name":"tappaas:layer","value":"nix"}],"components":[
   {"name":"grafana","version":"13.0.9"},{"name":"openssl","version":"3.5.1"},
   {"name":"abseil-cpp","version":"20260107.1"},{"name":"less","version":"692"},{"name":"xgcc","version":"15.3.0"},{"name":"protobuf","version":"34.1"}]},
 {"name":"tappaas-cicd (mothership)","properties":[{"name":"tappaas:layer","value":"nix"}],"components":[{"name":"openssl","version":"3.5.1"}]}
]}
EOF
cat > "${T}/cve-status.json" <<'EOF'
{"targets":[
 {"name":"logging","layer":"nix","critical":1,"high":1},
 {"name":"tappaas-cicd (mothership)","layer":"nix","critical":8,"high":57},
 {"name":"tappaas1 (node)","module":"pvehost","layer":"debian","critical":1,"high":2,"critHighKeys":["CVE-N1 libc6","CVE-N2 libc6","CVE-N3 sudo"],"critHighRisk":["CVE-N3"],"riskLevel":"low","critHighVex":["CVE-V1"]},
 {"name":"tappaas2 (node)","module":"pvehost","layer":"debian","critical":1,"high":1,"critHighKeys":["CVE-N1 libc6","CVE-N2 libc6"],"apt":["backup"]},
 {"name":"vllm-amd","module":"vllm-amd","layer":"debian","host":"tappaas3:ct312","critical":2,"high":3,"critHighKeys":["CVE-L1 libc6"]},
 {"name":"network (firewall)","layer":"opnsense","critical":0,"high":0}
]}
EOF
mkdir -p "${T}/base" "${T}/now"
# v2.1: logging on grafana 13; deconz did not exist.
drvs "${T}/base/logging.txt" grafana-13.0.9 openssl-3.5.1 gcc-15.1.0 abseil-cpp-20260107.1 less-692 xgcc-15.3.0 protobuf-34.1 openssl-3.5.1.tar.gz
# now: grafana 14 (a major), openssl 3.5.2; deconz is new and runs nowhere here.
drvs "${T}/now/logging.txt" grafana-14.0.1 openssl-3.5.2 gcc-16.2.0 abseil-cpp-20260817.0 less-710 xgcc-16.2.0 protobuf-33.6 polkit-1.pam
drvs "${T}/now/deconz.txt" openssl-3.5.2 cmake-4.1.0
# A module may run several images (karakeep: its web app and meilisearch); openwebui
# keeps the older one-string form, still read.
echo '{"openwebui":"ow:0.10.2","litellm":["lit:1.85.0"],"karakeep":["kk:1.0","meili:1.0"]}' > "${T}/base-images.json"
echo '{"openwebui":"ow:0.10.2","litellm":["lit:1.103.3"],"karakeep":["kk:1.1","meili:1.0"]}' > "${T}/now-images.json"
echo '{"packages":{"xgcc":"GCC runtime libraries"}}' > "${T}/ignore.json"

# The scanners answer from fixed tables: by name@version, and by image reference.
cat > "${T}/nix" <<'EOF'
#!/usr/bin/env python3
import json, sys
db = {"grafana@13.0.9": [("CVE-OLD", "High")], "openssl@3.5.1": [("CVE-1", "Critical")],
      "openssl@3.5.2": [("CVE-1", "Critical"), ("CVE-LOW", "Low")], "grafana@14.0.1": [("CVE-2", "High")],
      "brotli@1.2.0": [("CVE-BR", "Critical")]}
import os
comps = json.load(open(sys.argv[sys.argv.index("--components") + 1]))
vexed = set(os.environ.get("VEXED", "").split())
fs = [{"id": i, "severity": s, "pkg": c["name"], "installed": c["version"], "fixed": ""}
      for c in comps for i, s in db.get(f"{c['name']}@{c['version']}", [])]
# A token is a CVE id (any version) or id@version (a versioned statement), and
# id:module a statement in that module's VEX file (vexModules), not templates'.
def by(f):
    out = []
    for t in vexed:
        i, _, mod = t.partition(":")
        if i == f["id"] or i == f"{f['id']}@{f['installed']}":
            out.append(mod)
    return out
# TRIAGED: id:module:risk — an `exploitable` statement: kept, carrying who analysed it.
for t in os.environ.get("TRIAGED", "").split():
    i, mod, risk = t.split(":")
    for f in fs:
        if f["id"] == i:
            f.setdefault("triage", []).append({"module": mod, "state": "exploitable", "risk": risk})
json.dump({"findings": [f for f in fs if not by(f)],
           "suppressed": [dict(f, vexModules=sorted(set(by(f)))) for f in fs if by(f)], "error": ""}, sys.stdout)
EOF
cat > "${T}/img" <<'EOF'
#!/usr/bin/env python3
import json, sys
db = {"ow:0.10.2": [("CVE-W1", "Critical", "perl"), ("CVE-W2", "High", "libssl3"), ("CVE-W2", "High", "openssl")], "lit:1.85.0": [("CVE-L1", "High", "PyJWT"), ("CVE-L2", "High", "tar")],
      "lit:1.103.3": [("CVE-L2", "High", "tar")], "kk:1.0": [("CVE-K1", "High", "next")], "meili:1.0": [("CVE-M1", "High", "heed")]}
refs = json.load(open(sys.argv[sys.argv.index("--refs") + 1]))
json.dump({r: {"findings": [{"id": i, "severity": s, "pkg": p, "installed": "x", "fixed": "y" if p == "openssl" else ""} for i, s, p in db.get(r, [])], "suppressed": [], "error": ""}
           for r in refs}, sys.stdout)
EOF
chmod +x "${T}/nix" "${T}/img"

run() {  # $@ = extra overrides (e.g. a different nix scanner)
    OUT="$(python3 "${PP}" --inventory "${T}/site.cdx.json" --status "${T}/cve-status.json" \
        --base-label v2.1 --base-closures "${T}/base" --base-images "${T}/base-images.json" --base-nix-scanner "${NIXSCAN:-${T}/nix} --components {file}" \
        --now-closures "${T}/now" --now-images "${T}/now-images.json" --now-nix-scanner "${NIXSCAN:-${T}/nix} --components {file}" \
        --image-scanner "${T}/img --refs {file}" --from aaaaaaaaaaaa --to bbbbbbbbbbbb --out "${T}/p.json" --ignore "${T}/ignore.json" --details "${T}/d.json" 2>&1)"; RC=$?
}
row() { jq -r --arg m "$1" '.modules[] | select(.module == $m) | "\(.now) \(.base) \(.fixed) \(.new) \(.same)"' "${T}/p.json"; }

run
ck "runs" "0" "${RC}"
ck "logging: now 2 | v2.1 2, fixed 1, new 1, same 1" "2 2 1 1 1" "$(row logging)"
ck "an image module counts like a NixOS one: litellm 1 | 2, fixed 1" "1 2 1 0 1" "$(row litellm)"
ck "an unchanged image: openwebui 2 | 2, same 2" "2 2 0 0 2" "$(row openwebui)"
ck "a module with two images counts both: karakeep 1 | 2, fixed 1 (web), same 1 (meilisearch)" "1 2 1 0 1" "$(row karakeep)"
ck "…and its row names both images" "kk:1.1 meili:1.0" "$(jq -r '.modules[] | select(.module=="karakeep") | .images | join(" ")' "${T}/p.json")"
ck "one CVE in two packages counts once, as in the nightly scan (CVE-W2: libssl3 + openssl)" "2" "$(jq '.modules[] | select(.module=="openwebui") | .now' "${T}/p.json")"
ck "a module new since the release: deconz, no release column" "1 null 0 1 0" "$(row deconz)"
ck "…counted though it runs nowhere, marked approximate" "true" "$(jq '.modules[] | select(.module=="deconz") | .approximate' "${T}/p.json")"
ck "…from runtime package names only — no build tool" "1" "$(jq '.modules[] | select(.module=="deconz") | .now' "${T}/p.json")"
ck "the modules total: now 7 | v2.1 8" "7 8" "$(jq -r '"\(.total.now) \(.total.base)"' "${T}/p.json")"
ck "the platform has only a now: firewall 0" "0" "$(jq -r '.platform[] | select(.module == "network") | .now' "${T}/p.json")"
ck "the site's nodes are ONE pvehost row, its CVEs counted once by id (3, not 3+2)" "pvehost ×2 3 tappaas1 3 · tappaas2 2" \
   "$(jq -r '.platform[] | select(.module == "pvehost") | "\(.target) \(.now) \(.note)"' "${T}/p.json")"
ck "a Debian LXC running a module's image is \"Debian LXC\", used by that module" "Debian LXC 1 used by vllm-amd" \
   "$(jq -r '.platform[] | select(.target == "Debian LXC") | "\(.target) \(.now) \(.note)"' "${T}/p.json")"
ck "a platform row splits NOW as the scan saw it: OPEN, RISK (with its risk), VEX" "2 1 low 1" \
   "$(jq -r '.platform[] | select(.module == "pvehost") | "\(.open) \(.risk) \(.riskLevel) \(.vex)"' "${T}/p.json")"
ck "a module installed on a node as packages has its own row, said uncovered" "backup (on tappaas2) null" \
   "$(jq -r '.platform[] | select(.module == "backup") | "\(.target) \(.now)"' "${T}/p.json")"
ck "the mothership is not dropped: now only, not compared" "65" "$(jq '.platform[] | select(.layer == "nix, not compared") | .now' "${T}/p.json")"
ck "a real major since the release: grafana 13 -> 14" "true" "$(jq '[.majors[].pkg] | index("grafana") != null' "${T}/p.json")"
ck "date and sequence versions are not majors" "false" "$(jq '[.majors[].pkg] | (index("abseil-cpp") != null or index("less") != null)' "${T}/p.json")"
ck "an ignored package is not gated" "false" "$(jq '[.majors[].pkg] | index("xgcc") != null' "${T}/p.json")"
ck "a downgrade is labelled" "true" "$(jq '.majors[] | select(.pkg=="protobuf") | .downgrade' "${T}/p.json")"
ck "low severity is never counted" "false" "$(jq '[.introduced[].key] | any(contains("CVE-LOW"))' "${T}/p.json")"
ck "the gate: majors and what is new against the release" \
   '["cve deconz CVE-1","cve logging CVE-2","major grafana 13->14","major protobuf 34->33"]' "$(jq -c '.gate' "${T}/p.json")"
ck "the table: NOW first, then the release's columns — no SAME (it is NOW minus NEW)" "yes" \
   "$([[ "${OUT}" == *"MODULE"*"NOW"*"│"*"V2.1"*"FIXED"*"NEW"*"│"*"VEX"* && "$(grep -m1 'MODULE' <<<"${OUT}")" != *SAME* ]] && echo yes || echo no)"
ck "…with the approximate row said" "yes" "$([[ "${OUT}" == *"deconz"*"≈ approximate"* ]] && echo yes || echo no)"
ck "…and a grand TOTAL with the platform" "yes" "$(grep -qE '^ +TOTAL +76 ' <<<"${OUT}" && echo yes || echo no)"
# ── the details file: per module, each CVE with what it is (#788) ──
D="${T}/d.json"
ck "details: logging's NEW lists the CVE, package, version and where it comes from" "CVE-2 grafana 14.0.1 High nixos" \
   "$(jq -r '.modules.logging.cves.new[] | "\(.id) \(.packages[0].pkg) \(.packages[0].version) \(.severity) \(.packages[0].from)"' "${D}")"
ck "…FIXED what the release had" "CVE-OLD grafana 13.0.9" "$(jq -r '.modules.logging.cves.fixed[] | "\(.id) \(.packages[0].pkg) \(.packages[0].version)"' "${D}")"
ck "…SAME what stays" "CVE-1 openssl" "$(jq -r '.modules.logging.cves.same[] | "\(.id) \(.packages[0].pkg)"' "${D}")"
ck "one CVE, every package it hits, with the version that fixes it" "CVE-W2 libssl3,openssl y" \
   "$(jq -r '.modules.openwebui.cves.same[] | select(.id=="CVE-W2") | "\(.id) \([.packages[].pkg] | join(",")) \([.packages[].fixed | select(. != "")] | join(","))"' "${D}")"
ck "…and the packages that change" "true" "$(jq '[.modules.logging.packages[] | select(.pkg=="grafana" and .base=="13.0.9" and .now=="14.0.1")] | length == 1' "${D}")"
ck "an image module: both references, and its CVEs marked image" "lit:1.85.0 lit:1.103.3 image" \
   "$(jq -r '.modules.litellm | "\(.image.base | join(" ")) \(.image.now | join(" ")) \(.cves.fixed[0].packages[0].from)"' "${D}")"
ck "two images: both sides list both, each CVE names the image it is in" "kk:1.0,meili:1.0 kk:1.1,meili:1.0 CVE-K1@kk:1.0 CVE-M1@meili:1.0" \
   "$(jq -r '.modules.karakeep | "\(.image.base | join(",")) \(.image.now | join(",")) \(.cves.fixed[0].id)@\(.cves.fixed[0].packages[0].image) \(.cves.same[0].id)@\(.cves.same[0].packages[0].image)"' "${D}")"
SHOW="$(python3 "${PP}" --show karakeep --details "${D}" 2>&1)"
ck "--show lists each image, matched by name with the release's" "yes" \
   "$([[ "${SHOW}" == *"image: kk:1.1   (v2.1: kk:1.0)"* && "${SHOW}" == *"image: meili:1.0   (unchanged)"* ]] && echo yes || echo no)"
jq '.modules.litellm.image = {"base":"lit:1.85.0","now":"lit:1.103.3"}' "${D}" > "${T}/d1.json"
SHOW="$(python3 "${PP}" --show litellm --details "${T}/d1.json" 2>&1)"
ck "…and an older details file's one-string image" "yes" "$([[ "${SHOW}" == *"image: lit:1.103.3   (v2.1: lit:1.85.0)"* ]] && echo yes || echo no)"
SHOW="$(python3 "${PP}" --show logging --details "${D}" 2>&1)"; RC=$?
ck "--show prints one module: NEW, FIXED and SAME, each CVE on its line" "yes" \
   "$([[ ${RC} -eq 0 && "${SHOW}" == *"NEW"*"CVE-2"*"FIXED"*"CVE-OLD"*"SAME"*"CVE-1"* && "${SHOW}" == *"grafana"*"13.0.9 -> 14.0.1"* ]] && echo yes || echo no)"
jq '.modules.logging.packages += [{"pkg":"perl-CGI","base":"4.59","now":null},{"pkg":"newlib","base":null,"now":"1.0"}]' "${D}" > "${T}/d2.json"
SHOW="$(python3 "${PP}" --show logging --details "${T}/d2.json" 2>&1)"
ck "packages only removed or only added are one line each" "yes" \
   "$([[ "${SHOW}" == *"no longer shipped (1): perl-CGI"* && "${SHOW}" == *"newly shipped (1): newlib"* && "${SHOW}" != *"perl-CGI    "* ]] && echo yes || echo no)"
SHOW="$(python3 "${PP}" --show nosuch --details "${D}" 2>&1)"; RC=$?
ck "an unknown module: rc 1, and the modules there are named" "1 yes" "${RC} $([[ "${SHOW}" == *"logging"* ]] && echo yes || echo no)"

# --check-scan: modules that run here, against the nightly scan's CVE ids.
jq '.targets[0].critHighKeys = ["CVE-1 openssl","CVE-2 grafana"]' "${T}/cve-status.json" > "${T}/cs.json" && cp "${T}/cve-status.json" "${T}/cs.bak" && mv "${T}/cs.json" "${T}/cve-status.json"
OUT="$(python3 "${PP}" --inventory "${T}/site.cdx.json" --status "${T}/cve-status.json" \
    --base-label v2.1 --base-closures "${T}/base" --base-images "${T}/base-images.json" --base-nix-scanner "${T}/nix --components {file}" \
    --now-closures "${T}/now" --now-images "${T}/now-images.json" --now-nix-scanner "${T}/nix --components {file}" \
    --image-scanner "${T}/img --refs {file}" --from a --to b --out "${T}/p.json" --ignore "${T}/ignore.json" --check-scan 2>&1)"
ck "--check-scan: a module that counts what the nightly scan counted agrees" "logging 2 2 0 0" \
   "$(jq -r '.scanCheck[] | "\(.module) \(.preview) \(.scan) \(.previewOnly|length) \(.scanOnly|length)"' "${T}/p.json")"
ck "…and says so" "yes" "$([[ "${OUT}" == *"1 of 1 module(s) that run here agree"* ]] && echo yes || echo no)"
jq '.targets[0].critHighKeys = ["CVE-1 openssl","CVE-9 libfoo"]' "${T}/cs.bak" > "${T}/cve-status.json"
OUT="$(python3 "${PP}" --inventory "${T}/site.cdx.json" --status "${T}/cve-status.json" \
    --base-label v2.1 --base-closures "${T}/base" --base-images "${T}/base-images.json" --base-nix-scanner "${T}/nix --components {file}" \
    --now-closures "${T}/now" --now-images "${T}/now-images.json" --now-nix-scanner "${T}/nix --components {file}" \
    --image-scanner "${T}/img --refs {file}" --from a --to b --out "${T}/p.json" --ignore "${T}/ignore.json" --check-scan 2>&1)"
ck "…and a difference is named, CVE by CVE" "yes" "$([[ "${OUT}" == *"differ: logging 2 vs 2 (preview only CVE-2, scan only CVE-9)"* ]] && echo yes || echo no)"
mv "${T}/cs.bak" "${T}/cve-status.json"

d1="$(jq -r .digest "${T}/p.json")"; run
ck "the same findings, the same digest" "${d1}" "$(jq -r .digest "${T}/p.json")"

# VEX: what a recorded statement decided is not in NOW, and is counted apart.
VEXED="CVE-1" run
ck "a VEX-decided CVE leaves NOW: logging 1 | v2.1 1" "1 1" "$(jq -r '.modules[] | select(.module=="logging") | "\(.now) \(.base)"' "${T}/p.json")"
ck "…and is counted in the VEX column, on its own" "1" "$(jq '.modules[] | select(.module=="logging") | .vex' "${T}/p.json")"
ck "…listed under VEX in the details" "CVE-1" "$(jq -r '.modules.logging.cves.vex[].id' "${T}/d.json")"
ck "…not gated: a decided CVE needs no ack" "false" "$(jq '.gate | index("cve CVE-1") != null' "${T}/p.json")"
VEXED="CVE-1:deconz" run
ck "a statement in deconz's VEX decides for deconz, not for logging" "0 1 1" \
   "$(jq -r '[(.modules[] | select(.module=="deconz") | .now, .vex), (.modules[] | select(.module=="logging") | .same)] | join(" ")' "${T}/p.json")"
VEXED="CVE-1@3.5.2" run
ck "a statement on the new version only: the release had it, now it is decided — VEX, not FIXED" "1 1 CVE-OLD" \
   "$(jq -r '.modules[] | select(.module=="logging") | "\(.fixed) \(.vex)"' "${T}/p.json") $(jq -r '[.modules.logging.cves.fixed[].id] | join(",")' "${T}/d.json")"
run

printf '#!/usr/bin/env bash\necho "{\\"findings\\":[],\\"error\\":\\"grype failed: no db\\"}"; exit 1\n' > "${T}/bad"; chmod +x "${T}/bad"
NIXSCAN="${T}/bad" run
ck "a failed match is no clean result: gated" "true" "$(jq '.gate | index("cve-match-failed") != null' "${T}/p.json")"
ck "…and said" "yes" "$([[ "${OUT}" == *"CVE match FAILED"* ]] && echo yes || echo no)"

# ── the baseline row, OPEN / RISK / ACK, ack per module ──
# Two NixOS modules that both run: what they share is the baseline (openssl here).
cat > "${T}/site2.cdx.json" <<'EOF'
{"components":[
 {"name":"logging","properties":[{"name":"tappaas:layer","value":"nix"}],"components":[{"name":"grafana","version":"13.0.9"},{"name":"openssl","version":"3.5.1"}]},
 {"name":"coturn","properties":[{"name":"tappaas:layer","value":"nix"}],"components":[{"name":"openssl","version":"3.5.1"}]},
 {"name":"tappaas-cicd (mothership)","properties":[{"name":"tappaas:layer","value":"nix"}],"components":[{"name":"openssl","version":"3.5.1"}]}
]}
EOF
mkdir -p "${T}/b2" "${T}/n2"
drvs "${T}/b2/logging.txt" grafana-13.0.9 openssl-3.5.1; drvs "${T}/b2/coturn.txt" openssl-3.5.1; drvs "${T}/b2/tappaas-cicd.txt" openssl-3.5.1
drvs "${T}/n2/logging.txt" grafana-14.0.1 openssl-3.5.2; drvs "${T}/n2/coturn.txt" openssl-3.5.2; drvs "${T}/n2/tappaas-cicd.txt" openssl-3.5.2
echo '{}' > "${T}/noimg.json"
run2() {
    OUT="$(python3 "${PP}" --inventory "${T}/site2.cdx.json" --status "${T}/cve-status.json" \
        --base-label v2.1 --base-closures "${T}/b2" --base-images "${T}/noimg.json" --base-nix-scanner "${T}/nix --components {file}" \
        --now-closures "${T}/n2" --now-images "${T}/noimg.json" --now-nix-scanner "${T}/nix --components {file}" \
        --image-scanner "${T}/img --refs {file}" --from a --to b --out "${T}/p2.json" --details "${T}/d2.json" \
        --ignore "${T}/ignore.json" "$@" 2>&1)"
}
r2() { jq -r --arg m "$1" '.modules[] | select(.module==$m) | "\(.open) \(.risk) \(.ack) \(.now) | \(.base) \(.fixed) \(.new) \(.same)"' "${T}/p2.json"; }
run2
ck "the shared baseline is one row: openssl's CVE-1, same in both" "1 0 0 1 | 1 0 0 1" "$(r2 baseline)"
ck "…and not in each module's: logging adds grafana's CVE-2, fixed CVE-OLD" "1 0 0 1 | 1 1 1 0" "$(r2 logging)"
ck "…coturn adds nothing" "0 0 0 0 | 0 0 0 0" "$(r2 coturn)"
ck "the mothership is a module, compared like the others" "0 0 0 0 | 0 0 0 0" "$(r2 tappaas-cicd)"
ck "the total counts the baseline once" "2" "$(jq '.total.now' "${T}/p2.json")"
ck "the details keep a module's whole picture, the baseline marked" "CVE-1 baseline" \
   "$(jq -r '.modules.logging.cves.same[] | "\(.id) \(.status)"' "${T}/d2.json")"
ck "the table: OPEN RISK ACK NOW, the baseline first" "yes" \
   "$([[ "${OUT}" == *"OPEN"*"RISK"*"ACK"*"NOW"*"NixOS baseline"*"logging"* ]] && echo yes || echo no)"
TRIAGED="CVE-2:logging:low" run2
ck "an exploitable statement moves a CVE from OPEN to RISK, with its risk here" "0 1 0 1 low" \
   "$(jq -r '.modules[] | select(.module=="logging") | "\(.open) \(.risk) \(.ack) \(.now) \(.riskLevel)"' "${T}/p2.json")"
TRIAGED="CVE-2:coturn:low" run2
ck "…another module's analysis is not this one's" "1 0" "$(jq -r '.modules[] | select(.module=="logging") | "\(.open) \(.risk)"' "${T}/p2.json")"
ck "a new CVE is gated per module" '["cve logging CVE-2","major grafana 13->14"]' "$(jq -c '.gate' "${T}/p2.json")"
echo '{"ack":{"gate":["cve logging CVE-2"]}}' > "${T}/state.json"
TRIAGED="CVE-2:logging:high" run2 --acked "${T}/state.json"
ck "an acknowledged CVE is in ACK, not RISK" "0 0 1 1" "$(jq -r '.modules[] | select(.module=="logging") | "\(.open) \(.risk) \(.ack) \(.now)"' "${T}/p2.json")"
ck "…what is left to acknowledge is said per module" "yes" \
   "$([[ "${OUT}" == *"to acknowledge: 1 of 2 item(s)"*"1 acknowledged"*"by module: logging 1"* ]] && echo yes || echo no)"
SHOW="$(python3 "${PP}" --show logging --details "${T}/d2.json" 2>&1)"
ck "--show tags each CVE: ACK, baseline" "yes" "$([[ "${SHOW}" == *"CVE-2"*"ACK"* && "${SHOW}" == *"CVE-1"*"baseline"* ]] && echo yes || echo no)"

# The baseline from its own evaluation: a module on another version of a baseline
# package carries that version's CVEs itself — it does not empty the baseline.
drvs "${T}/n2/_baseline.txt" openssl-3.5.2; drvs "${T}/b2/_baseline.txt" openssl-3.5.1
drvs "${T}/n2/coturn.txt" openssl-3.5.1
run2
ck "with _baseline evaluated, it is no module" "false" "$(jq '[.modules[].module] | index("_baseline") != null' "${T}/p2.json")"
ck "…coturn on the release's openssl keeps CVE-1 as its own; the baseline still has it" "1 1" \
   "$(jq -r '[(.modules[] | select(.module=="coturn") | .now), (.modules[] | select(.module=="baseline") | .now)] | join(" ")' "${T}/p2.json")"

# A module that runs nowhere, whose system the train could BUILD on both sides: its
# closure files are runtime closures (<module>.built) — exact, no "runs elsewhere" filter.
mkdir -p "${T}/n3" "${T}/b3"
drvs "${T}/n3/deconz.txt" openssl-3.5.2 grafana-14.0.1; : > "${T}/n3/deconz.built"
drvs "${T}/b3/deconz.txt" openssl-3.5.1; : > "${T}/b3/deconz.built"
python3 "${PP}" --inventory "${T}/site.cdx.json" --status "${T}/cve-status.json" \
    --base-label v2.1 --base-closures "${T}/b3" --base-images "${T}/noimg.json" --base-nix-scanner "${T}/nix --components {file}" \
    --now-closures "${T}/n3" --now-images "${T}/noimg.json" --now-nix-scanner "${T}/nix --components {file}" \
    --image-scanner "${T}/img --refs {file}" --from a --to b --out "${T}/p3.json" --ignore "${T}/ignore.json" >/dev/null 2>&1
ck "a module built on both sides is exact: no ≈, its runtime packages counted" "false 2" \
   "$(jq -r '.modules[] | select(.module=="deconz") | "\(.approximate) \(.now)"' "${T}/p3.json")"
# An instance runs its module: deconz-test (deconz in the test environment) runs, so
# deconz is no longer approximate and counts what the instance runs.
cat > "${T}/site4.cdx.json" <<'EOF'
{"components":[{"name":"deconz-test","properties":[{"name":"tappaas:layer","value":"nix"}],"components":[{"name":"openssl","version":"3.5.2"}]}]}
EOF
echo '{"targets":[{"name":"deconz-test","module":"deconz","layer":"nix","critical":1,"high":0}]}' > "${T}/cs4.json"
python3 "${PP}" --inventory "${T}/site4.cdx.json" --status "${T}/cs4.json" \
    --base-label v2.1 --base-closures "${T}/base" --base-images "${T}/noimg.json" --base-nix-scanner "${T}/nix --components {file}" \
    --now-closures "${T}/now" --now-images "${T}/noimg.json" --now-nix-scanner "${T}/nix --components {file}" \
    --image-scanner "${T}/img --refs {file}" --from a --to b --out "${T}/p4.json" --ignore "${T}/ignore.json" >/dev/null 2>&1
ck "a running instance (deconz-test) makes its module (deconz) run: not approximate" "false" \
   "$(jq -r '.modules[] | select(.module=="deconz") | .approximate' "${T}/p4.json")"
# replaceDependencies (immich swaps brotli 1.2.0 for 1.2.1): the .drv closure holds
# both, the built system only the new. With the pairs the train read from the
# evaluated config (<module>.replace), the replaced package counts at its new
# version — even when the last scan still saw the old one running.
mkdir -p "${T}/n5" "${T}/b5"
drvs "${T}/n5/immich.txt" brotli-1.2.0 brotli-1.2.1 openssl-3.5.2 nodejs-22.1.0
echo "/nix/store/${H}-brotli-1.2.0-lib" >> "${T}/n5/immich.txt"   # the original's output, read by the replacement step
drvs "${T}/b5/immich.txt" brotli-1.2.0 openssl-3.5.2 nodejs-22.1.0
cat > "${T}/site5.cdx.json" <<'EOF'
{"components":[{"name":"immich","properties":[{"name":"tappaas:layer","value":"nix"}],"components":[{"name":"brotli","version":"1.2.0"},{"name":"openssl","version":"3.5.2"}]}]}
EOF
echo '{"targets":[{"name":"immich","layer":"nix","critical":2,"high":0}]}' > "${T}/cs5.json"
pp5() { python3 "${PP}" --inventory "${T}/site5.cdx.json" --status "${T}/cs5.json" \
    --base-label v2.1 --base-closures "${T}/b5" --base-images "${T}/noimg.json" --base-nix-scanner "${T}/nix --components {file}" \
    --now-closures "${T}/n5" --now-images "${T}/noimg.json" --now-nix-scanner "${T}/nix --components {file}" \
    --image-scanner "${T}/img --refs {file}" --from a --to b --out "${T}/p5.json" --details "${T}/d5.json" --ignore "${T}/ignore.json" >/dev/null 2>&1; }
pp5
ck "without the pairs the old brotli still counts (what the 2.4 preview reported)" "2" \
   "$(jq -r '.modules[] | select(.module=="immich") | .now' "${T}/p5.json")"
printf '%s\n' "/nix/store/${H}-brotli-1.2.0.drv /nix/store/${H}-brotli-1.2.1.drv" \
    "/nix/store/${H}-brotli-1.2.0-lib /nix/store/${H}-brotli-1.2.1-lib" > "${T}/n5/immich.replace"
pp5
ck "with them brotli counts at 1.2.1: its CVE is fixed, not carried" "1 CVE-BR" \
   "$(jq -r '.modules[] | select(.module=="immich") | .now' "${T}/p5.json") $(jq -r '[.modules.immich.cves.fixed[].id] | join(",")' "${T}/d5.json")"
ck "…and the package list says 1.2.0 → 1.2.1" "1.2.0 1.2.1" \
   "$(jq -r '.modules.immich.packages[] | select(.pkg=="brotli") | "\(.base) \(.now)"' "${T}/d5.json")"
# A pair whose new derivation the closure lacks still adds it.
drvs "${T}/n5/immich.txt" brotli-1.2.0 openssl-3.5.2 nodejs-22.1.0
pp5
ck "…also when only the old one is in the closure" "1.2.1" \
   "$(jq -r '.modules.immich.packages[] | select(.pkg=="brotli") | .now' "${T}/d5.json")"

# The row adds up: NOW = V2.1 − FIXED − DECIDED + NEW. A CVE the release had that a
# VEX statement now settles at the new version is DECIDED, not FIXED and not in NOW.
VEXED="CVE-1@3.5.2" run
ck "a CVE the release had, still shipped but decided now, is DECIDED (logging: 2 − 1 − 1 + 1 = 1)" "2 1 1 1 1" \
   "$(jq -r '.modules[] | select(.module=="logging") | "\(.base) \(.fixed) \(.decided) \(.new) \(.now)"' "${T}/p.json")"
ck "…and every row adds up" "true" "$(jq '[.modules[] | select(.base != null and .now != null) | .base - .fixed - .decided + .new == .now] | all' "${T}/p.json")"
# A running instance of a compared module is in that module's row, not a second one.
jq '.targets += [{"name":"deconz-test","module":"deconz","layer":"nix","critical":1,"high":1}]' "${T}/cve-status.json" > "${T}/cs5.json" && cp "${T}/cve-status.json" "${T}/cs5.bak" && mv "${T}/cs5.json" "${T}/cve-status.json"
run
ck "deconz-test (deconz in the test environment) is no separate 'not compared' row" "0" "$(jq '[.platform[] | select(.target == "deconz-test")] | length' "${T}/p.json")"
mv "${T}/cs5.bak" "${T}/cve-status.json"

# ── ADR-045: VEX statements live / carried / gone, carried items, the score ──
V="${T}/vexroot"; mkdir -p "${V}/src/home/karakeep" "${V}/src/obs/logging" "${V}/src/foundation/templates" "${V}/src/foundation/pvehost" "${V}/src/home/deconz" "${V}/src/test-repository/x"
vexf() { local f="$1"; shift; printf '{"bomFormat":"CycloneDX","specVersion":"1.5","vulnerabilities":[%s]}\n' "$(IFS=,; echo "$*")" > "${f}"; }
st() { printf '{"id":"%s","analysis":{"state":"%s","detail":"%s"%s},"affects":[%s]%s}' "$1" "$2" "$3" "${4:+,\"justification\":\"$4\"}" "$5" "${6:-}"; }
refs() { local o=""; for r in "$@"; do o+="${o:+,}{\"ref\":\"${r}\"}"; done; echo "${o}"; }
vexf "${V}/src/obs/logging/logging-vex.json" \
  "$(st CVE-2 not_affected 'grafana 14: the plugin is off' code_not_reachable "$(refs pkg:nix/grafana@14.0.1 pkg:nix/grafana@13.9.0)")" \
  "$(st CVE-OLD not_affected 'the release still ships it' code_not_present "$(refs pkg:nix/grafana@13.0.9)")" \
  "$(st CVE-1 not_affected 'openssl 3.5.0: no TLS server here' code_not_reachable "$(refs pkg:nix/openssl@3.5.0)")" \
  "$(st CVE-GONE not_affected 'libfoo is gone' code_not_present "$(refs pkg:nix/libfoo@1.0)")" \
  "$(st CVE-NOREF false_positive 'nothing has it' '' '')"
vexf "${V}/src/foundation/templates/templates-vex.json" \
  "$(st CVE-TG not_affected 'old glibc' requires_environment "$(refs pkg:nix/glibc@2.40)")" \
  "$(st CVE-TD not_affected 'a node package' requires_environment "$(refs pkg:deb/debian/libc6@2.41)")"
vexf "${V}/src/foundation/pvehost/pvehost-vex.json" "$(st CVE-P not_affected 'no ceph' code_not_reachable "$(refs pkg:deb/debian/librados2@19)")"
# karakeep: one statement on each image — the second one's (meilisearch) is matched too.
vexf "${V}/src/home/karakeep/karakeep-vex.json" \
  "$(st CVE-K1 not_affected 'web: the release still ships it' code_not_reachable "$(refs pkg:generic/next@x)")" \
  "$(st CVE-M1 not_affected 'meilisearch: no LMDB from outside' code_not_reachable "$(refs pkg:generic/heed@x)")" \
  "$(st CVE-M1 not_affected 'meilisearch, an older heed' code_not_reachable "$(refs pkg:generic/heed@0.9)")"
vexf "${V}/src/home/deconz/deconz-vex.json" "$(st CVE-DZ not_affected 'x' code_not_reachable "$(refs pkg:nix/zz@1)")"
vexf "${V}/src/test-repository/x/x-vex.json" "$(st CVE-T not_affected 'fixture' code_not_reachable "$(refs pkg:nix/a@1)")"
cat > "${T}/scorer" <<'PYEOF'
#!/usr/bin/env python3
import json, sys
d = json.load(open(sys.argv[sys.argv.index("--details") + 1]))
json.dump({"release": {"score": 20, "level": "high", "setBy": {"module": "logging"}},
           "modules": {m: {"score": 20 if m == "logging" else 0, "level": "high" if m == "logging" else "ok"}
                       for m in d["modules"]},
           "model": {"weights": {}}}, sys.stdout)
PYEOF
chmod +x "${T}/scorer"
runv() {
    OUT="$(python3 "${PP}" --inventory "${T}/site.cdx.json" --status "${T}/cve-status.json" \
        --base-label v2.1 --base-closures "${T}/base" --base-images "${T}/base-images.json" --base-nix-scanner "${NIXSCAN:-${T}/nix} --components {file}" \
        --now-closures "${T}/now" --now-images "${T}/now-images.json" --now-nix-scanner "${NIXSCAN:-${T}/nix} --components {file}" \
        --image-scanner "${T}/img --refs {file}" --from aaaaaaaaaaaa --to bbbbbbbbbbbb --out "${T}/p.json" --ignore "${T}/ignore.json" \
        --details "${T}/d.json" --vex-root "${VROOT:-${V}}" --scorer "${SCORER:-${T}/scorer} --details {file} --json" "$@" 2>&1)"; RC=$?
}
vcls() { jq -r --arg i "$1" '[.vexStatements[] | select(.id == $i) | .class] | join(",")' "${T}/p.json"; }
VEXED="CVE-2@14.0.1:logging" runv
ck "ADR-045 preview runs with --vex-root and --scorer" "0" "${RC}"
ck "a statement matching the candidate is LIVE" "live" "$(vcls CVE-2)"
ck "…and its ref no channel ships is listed for pruning" "pkg:nix/grafana@13.9.0" "$(jq -r '.vexStatements[] | select(.id=="CVE-2") | .deadRefs | join(",")' "${T}/p.json")"
ck "a statement only the release (the new stable) still matches is LIVE: production needs it" "live" "$(vcls CVE-OLD)"
ck "a statement whose CVE is on another version of the package now is CARRIED" "carried" "$(vcls CVE-1)"
ck "a statement nothing ships is GONE" "gone" "$(vcls CVE-GONE)"
ck "a statement with no refs whose CVE nothing has is GONE" "gone" "$(vcls CVE-NOREF)"
ck "a baseline statement on a NixOS package nothing ships is GONE" "gone" "$(vcls CVE-TG)"
ck "a baseline statement on a Debian package (a node's) is never judged" "unjudged" "$(vcls CVE-TD)"
ck "the platform's statements are not judged (not in the preview)" "unjudged" "$(vcls CVE-P)"
ck "an approximate module's statements are not judged" "unjudged" "$(vcls CVE-DZ)"
ck "test trees are not read" "" "$(vcls CVE-T)"
ck "a two-image module: a statement on its second image is LIVE, one on the first the release ships LIVE" "live live,carried" \
   "$(vcls CVE-K1) $(vcls CVE-M1)"
ck "the row counts them: logging LIVE 2, CARRIED 1, GONE 2, one dead ref" "2 1 2 1" \
   "$(jq -r '.modules[] | select(.module=="logging") | "\(.vexLive) \(.vexCarried) \(.vexGone) \(.vexDeadRefs)"' "${T}/p.json")"
ck "a carried CVE is CARRIED, not OPEN, in the row" "0 1" "$(jq -r '.modules[] | select(.module=="logging") | "\(.open) \(.carried)"' "${T}/p.json")"
ck "…with the old analysis attached in the details" "carried 3.5.0 not_affected code_not_reachable openssl 3.5.0: no TLS server here" \
   "$(jq -r '.modules.logging.cves.same[] | select(.id=="CVE-1") | "\(.status) \(.carried.from | join(",")) \(.carried.state) \(.carried.justification) \(.carried.detail)"' "${T}/d.json")"
SHOW="$(python3 "${PP}" --show logging --details "${T}/d.json" 2>&1)"
ck "--show prints a carried item with the analysis it had" "yes" \
   "$([[ "${SHOW}" == *"CVE-1"*"CARRIED"*"analysed for 3.5.0: not_affected (code_not_reachable)"*"no TLS server here"* ]] && echo yes || echo no)"
ck "the table has the score and the VEX columns" "yes" \
   "$([[ "$(grep -m1 MODULE <<<"${OUT}")" == *"CARRIED"*"SCORE"*"LEVEL"*"│"*"VEX"*"LIVE"*"CARRIED"*"GONE"* ]] && echo yes || echo no)"
ck "…each module's score from the scorer, never computed in Python" "20 high" "$(jq -r '.modules[] | select(.module=="logging") | "\(.score) \(.level)"' "${T}/p.json")"
ck "…and the release's score" "20 high logging" "$(jq -r '"\(.release.score) \(.release.level) \(.release.setBy.module)"' "${T}/p.json")"
ck "…said on the MODULES line" "yes" "$([[ "${OUT}" == *"MODULES"*"release score 20 high, set by logging"* ]] && echo yes || echo no)"
ck "the GONE statements are counted per module in the text" "yes" "$([[ "${OUT}" == *"    gone: logging 2, templates 1"* && "${OUT}" != *"CVE-GONE"* ]] && echo yes || echo no)"
SCORER=false runv
ck "a failed scorer is said, and the preview still runs" "0 yes" "${RC} $([[ "${OUT}" == *"no score: health-manager score failed"* ]] && echo yes || echo no)"
NIXSCAN="${T}/bad" runv
ck "after a failed match nothing is GONE: every statement unjudged" "0" "$(jq '[.vexStatements[] | select(.class != "unjudged")] | length' "${T}/p.json")"
# The gate policy: a new item analysed at risk low/medium passes without an ack;
# high or critical, open, and carried ones need one.
TRIAGED="CVE-2:logging:medium" runv
ck "a new item analysed at risk medium passes without an ack" "false true" \
   "$(jq -r '[(.gate | index("cve logging CVE-2") != null), (.passedAnalysed | index("cve logging CVE-2") != null)] | join(" ")' "${T}/p.json")"
TRIAGED="CVE-2:logging:high" runv
ck "…one analysed at risk high is still gated" "true" "$(jq '.gate | index("cve logging CVE-2") != null' "${T}/p.json")"
ck "each gate item has a fingerprint: severity and packages at their versions" "High grafana@14.0.1" \
   "$(jq -r '.gateItems["cve logging CVE-2"]' "${T}/p.json")"
ck "…and a major its versions" "13.0.9->14.0.1" "$(jq -r '.gateItems["major grafana 13->14"]' "${T}/p.json")"
# Both sides of the policy, item by item: what passes, what needs an ack and why.
gw() { jq -r --arg k "cve logging CVE-2" '[(.gate | index($k) != null), ((.passedAnalysed // []) | index($k) != null), (.gateWhy[$k] // "-")] | join(" ")' "${T}/p.json"; }
TRIAGED="CVE-2:logging:low" runv
ck "risk low: passes without an ack" "false true -" "$(gw)"
ck "…and still counts: the scorer gets it as a risk item, rated low" "risk low" \
   "$(jq -r '.modules.logging.cves.new[] | select(.id=="CVE-2") | "\(.state) \(.risk)"' "${T}/d.json")"
ck "…it is not in the gate, so not in its digest: logging has only its majors" '["major grafana 13->14","major protobuf 34->33"]' \
   "$(jq -c '[.gate[] as $g | select((.gateModules[$g] // []) | index("logging")) | $g]' "${T}/p.json")"
ck "…and the text says it passed" "yes" "$([[ "${OUT}" == *"pass without an ack: 1 (cve logging CVE-2)"* ]] && echo yes || echo no)"
TRIAGED="CVE-2:logging:critical" runv
ck "risk critical: needs an ack" "true false risk critical" "$(gw)"
TRIAGED="CVE-2:logging:" runv
ck "an exploitable statement with no rating: needs an ack" "true false risk unrated" "$(gw)"
TRIAGED="CVE-2:logging:none" runv
ck "a rating outside low…critical counts as none: needs an ack" "true false risk unrated" "$(gw)"
TRIAGED="CVE-2:logging:low CVE-2::high" runv
ck "rated low here and high in the baseline's VEX: the worst rating gates it" "true false risk high" "$(gw)"
runv
ck "open (nobody has analysed it): needs an ack" "true false open" "$(gw)"
ck "a major's reason is major" "major" "$(jq -r '.gateWhy["major grafana 13->14"]' "${T}/p.json")"
ck "the text counts what is left by reason" "yes" "$([[ "${OUT}" == *"why: major 2, open 2   (open: triage"* ]] && echo yes || echo no)"
V2="${T}/vexroot2"; mkdir -p "${V2}/src/obs/logging"
vexf "${V2}/src/obs/logging/logging-vex.json" "$(st CVE-2 not_affected 'grafana 13.9: the plugin is off' code_not_reachable "$(refs pkg:nix/grafana@13.9.0)")"
VROOT="${V2}" runv
ck "carried (analysed for grafana 13.9.0, 14.0.1 ships): needs an ack" "true false carried" "$(gw)"
TRIAGED="CVE-1:logging:low" runv
ck "an item in the release too is not new: never gated, whatever its state" "false" \
   "$(jq '.gate | index("cve logging CVE-1") != null' "${T}/p.json")"
NIXSCAN="${T}/bad" runv
ck "a failed match: needs an ack, reason match failed" "match failed" "$(jq -r '.gateWhy["cve-match-failed"]' "${T}/p.json")"
VEXED="CVE-OLD@13.0.9:logging" runv
ck "a CVE the release had that VEX now settles is named per module (decidedIds)" '[]' \
   "$(jq -c '.modules[] | select(.module=="logging") | .decidedIds' "${T}/p.json")"
VEXED="CVE-1@3.5.2" run
ck "…a decided one is listed by id" '["CVE-1"]' "$(jq -c '.modules[] | select(.module=="logging") | .decidedIds' "${T}/p.json")"
# Stale acks: acknowledged, no longer in the gate.
echo '{"ack":{"gate":["cve logging CVE-2","cve logging CVE-GONE-NOW"]}}' > "${T}/state.json"
TRIAGED="CVE-2:logging:high" runv --acked "${T}/state.json"
ck "an ack no longer in the gate is listed as stale" '["cve logging CVE-GONE-NOW"]' "$(jq -c '.staleAcks' "${T}/p.json")"
ck "…and said" "yes" "$([[ "${OUT}" == *"stale acks"*"CVE-GONE-NOW"* ]] && echo yes || echo no)"
ck "an acked item keeps its state for the score" "ack risk" "$(jq -r '.modules.logging.cves.new[] | select(.id=="CVE-2") | "\(.status) \(.state)"' "${T}/d.json")"
# The real scorer, when this machine has it (the mothership).
if command -v health-manager >/dev/null 2>&1; then
    SCORER="health-manager score" runv
    ck "with health-manager: logging's carried critical counts as open — 20, high" "20 high" "$(jq -r '.modules[] | select(.module=="logging") | "\(.score) \(.level)"' "${T}/p.json")"
    ck "…the release is its highest module (a tie: the first by name, deconz)" "20 high deconz" "$(jq -r '"\(.release.score) \(.release.level) \(.release.setBy.module)"' "${T}/p.json")"
else
    echo "  (health-manager not on PATH: the real scorer is covered by its unit tests and test-train-status)"
fi

# Component records: an ended deferral is a gate item again; a generated VEX
# file beside the records is never classified or cleaned.
V3="${T}/vexroot3"; mkdir -p "${V3}/src/obs/logging"
cat > "${V3}/src/obs/logging/logging-components.json" <<'JEOF'
{"schema":1,"components":{"logging/nix:openssl":{"use":"","reason":"other","versions":"*","author":"t","decided":"2020-01-01","reviewBy":"2020-01-15","deferralsOnly":true,
 "cves":{"CVE-1":{"deferred":{"until":"2020-01-15","note":"fix in the next release"}}}}}}
JEOF
vexf "${V3}/src/obs/logging/logging-vex.json" "$(st CVE-2 not_affected 'generated' code_not_reachable "$(refs pkg:nix/grafana@13.9.0)")"
VROOT="${V3}" runv
ck "a CVE whose deferral ended is in the gate again, though it is not new" "deferral ended" "$(jq -r '.gateWhy["cve logging CVE-1"] // "-"' "${T}/p.json")"
ck "…with its old note as the fingerprint" "yes" "$(jq -r '.gateItems["cve logging CVE-1"]' "${T}/p.json" | grep -c 'fix in the next release' >/dev/null && echo yes || echo no)"
ck "a VEX file generated from records is not classified" "0" "$(jq '[.vexStatements[] | select(.file | test("logging"))] | length' "${T}/p.json")"

echo
echo "── ${PASS} passed, ${FAIL} failed ──"
[[ "${FAIL}" -eq 0 ]]
