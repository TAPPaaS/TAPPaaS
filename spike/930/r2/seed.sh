# Run on spike-ak-test: seed AK with data that the upgrade and the restore must keep.
set -u
H=localhost; AP=$(sudo cat /var/lib/ak/secrets/admin)
T=$(curl -s -H 'content-type: application/json' -d "{\"username\":\"admin\",\"password\":\"$AP\"}" $H/api/v1/auth/login | jq -r .access_token)
c() { curl -s -H "Authorization: Bearer $T" -H 'content-type: application/json' "$@"; }
for b in '{"key":"dockerhub","name":"Docker Hub","format":"docker","repo_type":"remote","upstream_url":"https://registry-1.docker.io","is_public":true}' \
         '{"key":"oci-private","name":"private images","format":"docker","repo_type":"local","is_public":false}' \
         '{"key":"pypi-local","name":"own packages","format":"pypi","repo_type":"local","is_public":false}' \
         '{"key":"files","name":"files","format":"generic","repo_type":"local","is_public":true}'; do
  c -X POST $H/api/v1/repositories -d "$b" | jq -r '.key // .message'
done
c -X POST $H/api/v1/users -d '{"username":"ci","email":"ci@example.invalid","password":"Spike930-ci-Passw0rd!"}' | jq -r '.user.username // .message'
CI=$(c $H/api/v1/users | jq -r '.items[] | select(.username=="ci") | .id')
for r in oci-private pypi-local files; do
  RID=$(c $H/api/v1/repositories/$r | jq -r .id)
  c -X POST $H/api/v1/permissions -d "{\"principal_type\":\"user\",\"principal_id\":\"$CI\",\"target_type\":\"repository\",\"target_id\":\"$RID\",\"actions\":[\"read\",\"write\"]}" | jq -r '.target_name // .message'
done
head -c 50000000 /dev/urandom > /tmp/marker.bin; sha256sum /tmp/marker.bin | cut -d' ' -f1 > /tmp/marker.sha
curl -s -o /dev/null -w "marker PUT %{http_code}\n" -T /tmp/marker.bin -H "Authorization: Bearer $T" $H/api/v1/repositories/files/artifacts/seed/marker.bin
skopeo --insecure-policy copy --src-tls-verify=false docker://$H/dockerhub/library/alpine:3.20 dir:/tmp/alp >/dev/null 2>&1 && echo "alpine cached"
echo "seed $(cat /tmp/marker.sha | cut -c1-16)"
