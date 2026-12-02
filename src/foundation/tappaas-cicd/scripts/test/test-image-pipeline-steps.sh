#!/usr/bin/env bash
#
# test-image-pipeline-steps.sh — .woodpecker/image-steps.sh, the image
# pipelines' steps: a tag builds and publishes that release; a manual run is
# always a test (IMAGE_VERSION, the test repository only, no GitHub, removed at
# the end); a tag of the other image, or a manual run without a version, is
# refused; the pipelines run only on the image builder.
#
# Tabletop: a workspace with stub build and publish scripts that log their call.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../../../../.." && pwd)"
STEPS="${ROOT}/.woodpecker/image-steps.sh"
[[ -f "${STEPS}" ]] || { echo "image-steps.sh not found — cannot run here."; exit 77; }

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
ck()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/imgsteps.XXXXXX")"; trap 'rm -rf "${T}"' EXIT
W="${T}/ws"; mkdir -p "${W}/.woodpecker" "${W}/release" "${W}/src/foundation/templates" "${W}/src/foundation/network"
cp "${STEPS}" "${W}/.woodpecker/"
for s in src/foundation/templates/build-image.sh src/foundation/network/build-image.sh release/publish-image-release.sh; do
    printf '#!/usr/bin/env bash\necho "%s AK_REPO=${AK_REPO:-} $*" >> "%s/calls"\n' "${s}" "${T}" > "${W}/${s}"
done
run() { : > "${T}/calls"; ( cd "${W}" && CI_WORKSPACE="${W}" bash .woodpecker/image-steps.sh "$@" ) >/dev/null 2>&1; echo $?; }
calls() { sed "s#${W}#WS#g" "${T}/calls"; }

echo "── a tag publishes its release ──"
export CI_PIPELINE_EVENT=tag CI_COMMIT_TAG=nixos-template-v1.5
ck "build runs the NixOS build with the tag's version" "0|src/foundation/templates/build-image.sh AK_REPO= 1.5 WS/image-out" "$(run build nixos)|$(calls)"
ck "publish goes to the real repository, published" "0|release/publish-image-release.sh AK_REPO= nixos-template-v1.5 WS/image-out" "$(run publish nixos)|$(calls)"
ck "remove does nothing for a release" "0|" "$(run remove nixos)|$(calls)"
ck "a NixOS tag is refused by the OPNsense pipeline" "1" "$(run build opnsense)"
export CI_COMMIT_TAG=opnsense-firewall-v1.2
ck "an OPNsense tag runs the OPNsense build" "0|src/foundation/network/build-image.sh AK_REPO= 1.2 WS/image-out" "$(run build opnsense)|$(calls)"

echo "── a manual run is a test ──"
export CI_PIPELINE_EVENT=manual; unset CI_COMMIT_TAG
ck "without IMAGE_VERSION it is refused" "1" "$(run build nixos)"
export IMAGE_VERSION=0.0-e2e1
ck "publish goes to the test repository only, not GitHub" "0|release/publish-image-release.sh AK_REPO=tappaas-images-test nixos-template-v0.0-e2e1 WS/image-out --ak-only" "$(run publish nixos)|$(calls)"
ck "remove takes the test release away" "0|release/publish-image-release.sh AK_REPO=tappaas-images-test --remove opnsense-firewall-v0.0-e2e1 --ak-only" "$(run remove opnsense)|$(calls)"
ck "an unknown image is refused" "1" "$(run build windows)"

echo "── the pipelines ──"
for f in image-nixos image-opnsense image-builder-check; do
    y="${ROOT}/.woodpecker/${f}.yml"
    grep -q '^labels:' "${y}" && grep -q '^  image-builder: "true"' "${y}" && ok "${f} runs only on the image builder" || bad "${f} lacks the image-builder label"
    grep -q 'CI_FORGE_URL != "https://codeberg.org"' "${y}" && ok "${f} never runs on Codeberg's CI" || bad "${f} has no forge guard"
done
# Which step may name which secret: the release secrets only in a step that runs
# on a tag, the test token only in steps that run on manual, nothing in build.
for f in image-nixos image-opnsense; do
    y="${ROOT}/.woodpecker/${f}.yml"
    got="$(python3 - "${y}" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
for s in d["steps"]:
    ev = sorted({w.get("event") for w in (s.get("when") or [{}])} - {None}) or ["any"]
    sec = sorted(v["from_secret"] for v in (s.get("environment") or {}).values() if isinstance(v, dict))
    print(f"{s['name']}:{','.join(ev)}:{','.join(sec)}")
PY
)"
    want="build:any:
publish:tag:ak_image_token,github_release_token
publish-test:manual:ak_image_test_token
remove-test-release:manual:ak_image_test_token"
    [[ "${got}" == "${want}" ]] && ok "${f}: release secrets only on tag, the test token only on manual, none in build" \
        || bad "${f}: steps and secrets are $(tr '\n' ' ' <<<"${got}")"
done
# A workflow that takes every manual run fails every manual run unless its
# secrets allow manual: none of those may take a bare manual run.
for f in "${ROOT}"/.woodpecker/*.yml; do
    python3 - "${f}" <<'PY' && ok "${f##*/}: no bare manual trigger" || bad "${f##*/} takes every manual run"
import sys, yaml
d = yaml.safe_load(open(sys.argv[1])) or {}
w = d.get("when") or []
w = w if isinstance(w, list) else [w]
# Manual is fine when it asks for a variable of its own beyond the Codeberg guard.
guard = 'CI_FORGE_URL != "https://codeberg.org"'
rest = lambda c: (c.get("evaluate") or "").replace(guard, "").replace("&&", "").strip()
bare = [c for c in w if c.get("event") == "manual" and not rest(c)]
sys.exit(1 if bare else 0)
PY
done
for f in "${ROOT}"/.woodpecker/*.yml; do
    case "${f##*/}" in image-*) continue ;; esac
    grep -q 'image-builder' "${f}" && bad "${f##*/} asks for the image builder" || ok "${f##*/} stays off the image builder"
done

echo ""
echo "image pipeline steps: ${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
