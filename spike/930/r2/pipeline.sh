# Run on spike-ak-test: steps of a CI pipeline, each in its own container, pushing with a scoped token.
set -u
H=spike-ak-test.test.internal; L=localhost
CP='Spike930-ci-Passw0rd!'
ST=$(curl -s -H 'content-type: application/json' -d "{\"username\":\"ci\",\"password\":\"$CP\"}" $L/api/v1/auth/login | jq -r .access_token)
TOK=$(curl -s -H "Authorization: Bearer $ST" -H 'content-type: application/json' -X POST $L/api/v1/users/me/tokens -d '{"name":"woodpecker","expires_in_days":7,"scopes":["read:artifacts","write:artifacts","read:repositories"]}' | jq -r .token)
echo "ci token: ${TOK:0:8}…"
AP=$(sudo cat /var/lib/ak/secrets/admin); AT=$(curl -s -H 'content-type: application/json' -d "{\"username\":\"admin\",\"password\":\"$AP\"}" $L/api/v1/auth/login | jq -r .access_token)
curl -s -H "Authorization: Bearer $AT" -H 'content-type: application/json' -X POST $L/api/v1/repositories -d '{"key":"oci-other","name":"no grant","format":"docker","repo_type":"local","is_public":false}' >/dev/null
D="sudo docker run --rm --network host"
# 1. a Python package: built and uploaded with twine, the base image itself pulled through AK's Docker Hub remote
echo "W1 python step (image via AK, twine upload):"
$D -e TOK="$TOK" localhost/dockerhub/library/python:3.13-slim sh -c '
  set -e; pip -q install --root-user-action=ignore build twine >/dev/null 2>&1
  mkdir -p /w/spike930_demo && cd /w && echo "" > spike930_demo/__init__.py
  printf "[project]\nname=\"spike930-demo\"\nversion=\"0.1.0\"\n[build-system]\nrequires=[\"setuptools\"]\nbuild-backend=\"setuptools.build_meta\"\n" > pyproject.toml
  python -m build -q -w >/dev/null 2>&1
  twine upload --non-interactive --repository-url http://localhost/pypi/pypi-local/ -u ci -p "$TOK" dist/* 2>&1 | tail -1' ; echo "   rc=$?"
# 2. an image: copied into oci-private with skopeo, from a container
echo "W2 skopeo step to oci-private: $($D localhost/dockerhub/library/alpine:3.20 true >/dev/null 2>&1; $D quay.io/skopeo/stable:v1.20.0 --insecure-policy copy --src-tls-verify=false --dest-tls-verify=false --dest-creds "ci:$TOK" docker://localhost/dockerhub/library/alpine:3.20 docker://localhost/oci-private/ci/alpine:build-1 >/dev/null 2>&1; echo rc=$?)"
echo "W3 same token to a repo without a grant: $($D quay.io/skopeo/stable:v1.20.0 --insecure-policy copy --src-tls-verify=false --dest-tls-verify=false --dest-creds "ci:$TOK" docker://localhost/dockerhub/library/alpine:3.20 docker://localhost/oci-other/alpine:x >/dev/null 2>&1; echo rc=$?)"
# 3. a build output to the generic repo
echo "W4 curl step, generic: $(echo build-1 > /tmp/out.txt; $D -v /tmp/out.txt:/out.txt:ro localhost/dockerhub/curlimages/curl:8.11.1 -s -o /dev/null -w %{http_code} -T /out.txt -u "ci:$TOK" http://localhost/api/v1/repositories/files/artifacts/ci/build-1/out.txt)"
echo "W5 reads back: pypi $(curl -s -o /dev/null -w %{http_code} -u "ci:$TOK" $L/pypi/pypi-local/simple/spike930-demo/), image $(skopeo --insecure-policy inspect --tls-verify=false --creds "ci:$TOK" docker://$L/oci-private/ci/alpine:build-1 >/dev/null 2>&1 && echo ok || echo FAIL), file $(curl -s $L/general/files/ci/build-1/out.txt)"
