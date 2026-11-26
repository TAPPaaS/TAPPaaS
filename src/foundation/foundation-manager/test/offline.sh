#!/usr/bin/env bash
# offline.sh — the foundation-manager against the real foundation peer, on this
# machine: the console's peer (ui/src/peer.ts) on loopback with real mutual TLS
# and a job runner that records instead of running, and this manager built as
# the TypeScript builder stages it. No env-control, no mothership.
#   bash test/offline.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CICD="$(cd "${HERE}/../tappaas-cicd" && pwd)"
PASSED=0; FAILED=0
ok() { echo "  ok: $1"; PASSED=$((PASSED + 1)); }
bad() { echo "  FAIL: $1"; FAILED=$((FAILED + 1)); }
for t in tsc node openssl curl jq; do command -v "$t" >/dev/null || { echo "skip: $t missing"; exit 0; }; done
T="$(mktemp -d)"; trap 'kill "${PEER_PID:-}" 2>/dev/null; rm -rf -- "${T}"' EXIT

echo "== build: the manager as the builder stages it, and the console's peer =="
mkdir -p "${T}/stage/lib" "${T}/stage/manager"
cp -R "${CICD}/lib/ts" "${T}/stage/lib/ts"; cp -R "${HERE}" "${T}/stage/manager/foundation-manager"
tsc -p "${T}/stage/manager/foundation-manager/tsconfig.json" --outDir "${T}/fm" >"${T}/tsc1.log" 2>&1 && ok "foundation-manager builds" || { bad "foundation-manager: $(head -3 "${T}/tsc1.log")"; exit 1; }
tsc -p "${CICD}/ui/test/unit/tsconfig.json" --outDir "${T}/ui" >"${T}/tsc2.log" 2>&1 && ok "the console builds" || { bad "console: $(head -3 "${T}/tsc2.log")"; exit 1; }
FM="$(find "${T}/fm" -path '*foundation-manager/src/main.js')"

echo "== certificates: a CA, the peer's, env-control-home's =="
openssl req -x509 -newkey rsa:2048 -nodes -keyout "${T}/ca.key" -out "${T}/ca.pem" -days 2 -subj /CN=test-internal \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" >/dev/null 2>&1
sign() {
    openssl req -newkey rsa:2048 -nodes -keyout "${T}/$1.key" -out "${T}/$1.csr" -subj "/CN=$2" >/dev/null 2>&1
    printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth,clientAuth\n' "$2" > "${T}/$1.ext"
    openssl x509 -req -in "${T}/$1.csr" -CA "${T}/ca.pem" -CAkey "${T}/ca.key" -CAcreateserial -days 1 -extfile "${T}/$1.ext" -out "${T}/$1.pem" >/dev/null 2>&1
}
sign server localhost; sign client env-control-home.home.internal
mkdir -p "${T}/cfg" "${T}/stack/peer" "${T}/stack/credentials"
printf '{"moduleSource":"/x/src/foundation/env-control","environment":"home","zone0":"home"}' > "${T}/cfg/env-control-home.json"
cp "${T}/client.pem" "${T}/stack/peer/peer.pem"; cp "${T}/client.key" "${T}/stack/peer/peer.key"; cp "${T}/ca.pem" "${T}/stack/peer/ca.pem"

PORT=$(( 40000 + RANDOM % 20000 ))
node -e '
  const { FoundationPeer } = require(process.argv[1] + "/ui/src/peer.js");
  const fs = require("fs");
  const d = process.argv[2];
  const rec = {
    group: [{ name: "home-admins", environment: "home", roles: ["admin"] }, { name: "home-users", environment: "home" }, { name: "installer" }],
    user: [{ name: "anna", displayName: "Anna", primaryEmail: "anna@x.dk", state: "active", memberOf: ["home-users"] },
           { name: "lars", displayName: "Lars", primaryEmail: "l@x.dk", memberOf: ["home-admins", "installer"] }],
  };
  const jobs = {
    create: async (me, _s, req) => { fs.appendFileSync(d + "/jobs", JSON.stringify({ who: me.user, argv: req.argv, confirm: req.confirm }) + "\n"); return { status: 201, job: { id: "j1" } }; },
    get: () => ({ state: "done", exit: 0 }), output: () => "pushed to Authentik",
  };
  new FoundationPeer({ configDir: d + "/cfg", key: d + "/server.key", cert: d + "/server.pem", ca: d + "/ca.pem", log: () => {} }, {
    identity: async () => rec, refreshIdentity: async () => {},
    modules: async () => ({ rows: [{ name: "jellyfin", kind: "vm", vmname: "jellyfin", environment: "home", stack: "home", running: "running" }], health: null, backup: null }),
  }, jobs).listen("127.0.0.1", Number(process.argv[3]));
' "${T}/ui" "${T}" "${PORT}" &
PEER_PID=$!
fm() { FOUNDATION_STACK_DIR="${T}/stack" FOUNDATION_PEER_URL="https://localhost:${PORT}" node "${FM}" "$@"; }
for _ in $(seq 1 50); do fm status >/dev/null 2>&1 && break; sleep 0.1; done

echo "== reads, through the peer =="
s="$(fm status --json 2>&1)"
[[ "$(jq -r '"\(.answers) \(.environment) \(.groups | join(","))"' <<<"${s}")" == "true home home-admins,home-users" ]] && ok "status: the peer answers for home, with its groups" || bad "status: ${s}"
u="$(fm user list --json)"
[[ "$(jq -r '[.[] | "\(.name):\(.shared):\(.email // "-")"] | join(" ")' <<<"${u}")" == "anna:false:anna@x.dk lars:true:-" ]] && ok "user list: its users; one also elsewhere by name only" || bad "user list: ${u}"
fm module list | grep -c '^jellyfin' >/dev/null && ok "module list: its modules" || bad "module list"
r="$(fm report --json)"
[[ "$(jq -r '[.objects[] | .class] | unique | join(",")' <<<"${r}")" == "foundation.module,foundation.role,foundation.user" ]] && ok "report: modules, users and roles in its own classes" || bad "report: ${r}"
[[ "$(jq -r '[.relations[] | "\(.from.name)>\(.to.name)"] | join(",")' <<<"${r}")" == "anna>home-users,lars>home-admins" ]] && ok "…a user member-of only this Environment's groups" || bad "report relations: ${r}"
fm drift --json | jq -e '.drift == []' >/dev/null && ok "drift: none here" || bad "drift"

echo "== changes: a plan, then the peer =="
out="$(fm user add bo --display-name Bo --email bo@x.dk --groups home-users 2>&1)"; rc=$?
[[ ${rc} -eq 2 && "${out}" == *"would add bo"* && ! -s "${T}/jobs" ]] && ok "user add without --apply: the plan, exit 2, nothing sent" || bad "user add plan (rc=${rc}): ${out}"
out="$(fm user add bo --display-name Bo --email bo@x.dk --groups home-users --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '"\(.who) \(.argv | join(" "))"' "${T}/jobs" | tail -1)" == "env:home identity-manager user add bo --displayName Bo --email bo@x.dk --memberOf home-users --state active" ]] \
    && ok "user add --apply: a job on the mothership, as env:home" || bad "user add apply (rc=${rc}): ${out}"
out="$(fm user add bo --display-name Bo --email bo@x.dk --groups installer 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"not this environment's groups"* ]] && ok "user add: a group not its own is refused before anything is sent" || bad "user add foreign group (rc=${rc}): ${out}"
out="$(fm user remove lars --apply 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"--leave home-admins"* ]] && ok "user remove: someone also elsewhere is taken out instead, and how" || bad "user remove shared (rc=${rc}): ${out}"
out="$(fm user groups lars --leave home-admins --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '.argv | join(" ")' "${T}/jobs" | tail -1)" == "identity-manager user modify lars --remove-memberOf home-admins" ]] && ok "user groups --leave: out of this Environment's group only" || bad "user groups (rc=${rc}): ${out}"
out="$(fm user remove anna --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '"\(.argv | join(" ")) \(.confirm)"' "${T}/jobs" | tail -1)" == "identity-manager user delete anna anna" ]] && ok "user remove: one who is only its own, the name typed for the job" || bad "user remove (rc=${rc}): ${out}"

echo "== its own groups =="
mkdir -p "${T}/cfg/environments"; printf '{"name":"home","ownerOrg":"rossen"}' > "${T}/cfg/environments/home.json"
out="$(fm group add home-kids --display-name Kids 2>&1)"; rc=$?
[[ ${rc} -eq 2 && "${out}" == *"would make the group home-kids"* ]] && ok "group add without --apply: the plan, exit 2" || bad "group add plan (rc=${rc}): ${out}"
out="$(fm group add home-kids --display-name Kids --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '"\(.who) \(.argv | join(" "))"' "${T}/jobs" | tail -1)" == "env:home identity-manager group add home-kids --ownerOrg rossen --environment home --displayName Kids" ]] \
    && ok "group add --apply: a job on the mothership, owned by home's organization" || bad "group add apply (rc=${rc}): ${out}"
out="$(fm group add kids --display-name Kids 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"named home-<name>"* ]] && ok "group add: without the prefix refused" || bad "group add prefix (rc=${rc}): ${out}"
out="$(fm group remove home-users --apply 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"goes with the environment"* ]] && ok "group remove: the environment's own refused" || bad "group remove own (rc=${rc}): ${out}"

echo "== without its certificate =="
mv "${T}/stack/peer" "${T}/stack/peer.away"
out="$(fm status 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"no client certificate"* ]] && ok "status without a certificate: says so, exits 1" || bad "no cert (rc=${rc}): ${out}"

echo ""
echo "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
