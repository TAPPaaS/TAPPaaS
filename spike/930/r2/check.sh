# Run on spike-ak-test: what must survive (upgrade, restore). Arg: expected marker sha.
set -u
H=localhost; AP=$(sudo cat /var/lib/ak/secrets/admin); EXP=${1:-}
for i in $(seq 1 30); do [ "$(curl -s $H/health | jq -r .status 2>/dev/null)" = healthy ] && break; sleep 5; done
echo "health: $(curl -s $H/health | jq -c '{status,version}')"
T=$(curl -s -H 'content-type: application/json' -d "{\"username\":\"admin\",\"password\":\"$AP\"}" $H/api/v1/auth/login | jq -r .access_token)
echo "repos: $(curl -s -H "Authorization: Bearer $T" $H/api/v1/repositories | jq -r '[.items[].key] | sort | join(",")')"
echo "grants: $(curl -s -H "Authorization: Bearer $T" $H/api/v1/permissions | jq -r '[.items[] | "\(.principal_name)->\(.target_name)"] | sort | join(",")')"
S=$(curl -s $H/general/files/seed/marker.bin | sha256sum | cut -d' ' -f1); echo "marker: ${S:0:16} $([ -n "$EXP" ] && { [ "$S" = "$EXP" ] && echo SAME || echo DIFFERENT; })"
echo "cached alpine: $(skopeo --insecure-policy inspect --tls-verify=false docker://$H/dockerhub/library/alpine:3.20 2>/dev/null | jq -r .Digest | cut -c1-20)"
echo "pypi pkg: $(curl -s -o /dev/null -w %{http_code} -u 'ci:Spike930-ci-Passw0rd!' $H/pypi/pypi-local/simple/spike930-demo/)"
