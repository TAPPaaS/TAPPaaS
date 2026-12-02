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
for t in tsc node openssl curl jq initdb pg_ctl createdb psql; do command -v "$t" >/dev/null || { echo "skip: $t missing"; exit 0; }; done
T="$(mktemp -d)"; trap 'kill "${PEER_PID:-}" "${CMDB_PID:-}" 2>/dev/null; [[ -d "${T}/pg" ]] && pg_ctl -D "${T}/pg" -m immediate stop >/dev/null 2>&1; rm -rf -- "${T}"' EXIT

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
# The site's records of its modules: jellyfin gated on home's users (and a
# site role home does not see), immich open to every user and integrating with
# jellyfin and the site's identity, another Environment's nextcloud.
mod() { printf '%s' "$2" > "${T}/cfg/$1.json"; }
mod jellyfin '{"moduleSource":"/x/src/home/jellyfin","environment":"home","dependsOn":["cluster:vm","identity:accessControl"],"config":{"identity:accessControl":{"gateGroups":["{environment}-users","admin"]}}}'
mod immich '{"moduleSource":"/x/src/home/immich","environment":"home","dependsOn":["identity:identity","identity:accessControl"],"integratesWith":["jellyfin:media"]}'
mod identity '{"moduleSource":"/x/src/foundation/identity","environment":"mgmt"}'
mod nextcloud-lab '{"moduleSource":"/x/src/apps/nextcloud","environment":"lab","dependsOn":["identity:identity","jellyfin:media"]}'

cat > "${T}/rec.json" <<'JSON'
{ "group": [{ "name": "home-admins", "environment": "home", "roles": ["admin"] }, { "name": "home-users", "environment": "home" }, { "name": "installer" }],
  "user": [{ "name": "anna", "displayName": "Anna", "primaryEmail": "anna@x.dk", "state": "active", "memberOf": ["home-users"] },
           { "name": "lars", "displayName": "Lars", "primaryEmail": "l@x.dk", "memberOf": ["home-admins", "installer"] }] }
JSON
PORT=$(( 40000 + RANDOM % 20000 ))
node -e '
  const { FoundationPeer } = require(process.argv[1] + "/ui/src/peer.js");
  const fs = require("fs");
  const d = process.argv[2];
  // The identity records, read at each request: the test changes them between calls.
  const rec = () => JSON.parse(fs.readFileSync(d + "/rec.json", "utf8"));
  const jobs = {
    create: async (me, _s, req) => { fs.appendFileSync(d + "/jobs", JSON.stringify({ who: me.user, argv: req.argv, confirm: req.confirm }) + "\n"); return { status: 201, job: { id: "j1" } }; },
    get: () => ({ state: "done", exit: 0 }), output: () => "pushed to Authentik",
  };
  new FoundationPeer({ configDir: d + "/cfg", key: d + "/server.key", cert: d + "/server.pem", ca: d + "/ca.pem", log: () => {} }, {
    identity: async () => rec(), refreshIdentity: async () => {},
    modules: async () => ({ rows: ["jellyfin:home", "immich:home", "identity:mgmt", "nextcloud-lab:lab"].map((x) => { const [name, environment] = x.split(":"); return { name, kind: "vm", vmname: name, environment, stack: "home", running: "running" }; }), health: null, backup: null,
      // The worst condition per module (health.ts moduleHealth): jellyfin failing, one of its two issues acknowledged; another Environment'"'"'s nextcloud.
      conditions: new Map([
        ["jellyfin", { status: "critical", objects: 2, acknowledged: false, maintenance: false, flapping: false, issues: [
          { object: "ci-1", label: "jellyfin", type: "reachability", status: "critical", reason: "timeout", message: "no answer on 8096", since: "2026-11-28T08:00:00Z", rootCause: ["node-1"], acknowledged: false, maintenance: false, heldBy: "lars" },
          { object: "ci-2", label: "jellyfin data", type: "disk", status: "warning", reason: "82% used", message: null, since: "2026-11-27T10:00:00Z", rootCause: [], acknowledged: true, maintenance: false }] }],
        ["nextcloud-lab", { status: "warning", objects: 1, issues: [{ object: "ci-9", label: "nextcloud-lab", type: "disk", status: "warning", acknowledged: false }] }],
      ]) }),
    // The module reads of the site console, as its routes answer them.
    moduleDetail: async (name) => ({ status: 200, body: { data: { summary: { name, kind: "vm", badges: { run: "running", health: "pass", backup: "covered" } }, findings: [{ gate: "guest-memory", status: "pass", text: name + "  2.0G" }],
      show: { data: { description: "Media for " + name, version: "0.3.0", config: { secret: "s" }, moduleSource: "/home/tappaas/TAPPaaS/src/home/" + name }, at: null, error: null }, resolve: { data: { config: {} } }, backup: null, activity: [], jobs: [{ id: "j" }] }, at: "2026-11-28T00:00:00.000Z", error: null } }),
    moduleSections: async () => ({ status: 200, body: { data: [{ id: "resources", title: "Resources", source: "health-manager guests", blocks: [{ kind: "kv", rows: [{ label: "node", value: "tappaas1", format: "module" }] }], operations: [{ bin: "module-manager", verb: "snapshot-vm", fixed: [] }], operationErrors: [] }, { id: "operate", generic: true, blocks: [] }], at: null, error: null } }),
    perfLevels: async () => ({ value: { rows: [{ scope: "module", name: "jellyfin", environment: "home", ciId: "8efd3a92-3e11-4aa4-a2ff-ba32e72ebf4b", routes: [{ id: "2a32fa87-4fbd-486d-9bee-4d8a681aa1c0", label: "jellyfin.x" }] }, { scope: "module", name: "nextcloud-lab", environment: "lab", ciId: "11111111-2222-4333-8444-555555555555", routes: [] }] }, at: 1, error: null, loading: false }),
    perfCi: async (id, range) => ({ value: { ci: { id, class: "vm", name: "jellyfin", label: "Jellyfin" }, range, store: "on", storeError: null, level: { level: "basic", resolution: "normal", from: "site", until: null, by: null, cascaded: "basic" }, series: [], annotations: [], links: { grafana: "https://logging.x/d", traces: null, rootCause: null }, note: null }, at: 1, error: null, loading: false }),
  }, jobs).listen("127.0.0.1", Number(process.argv[3]));
' "${T}/ui" "${T}" "${PORT}" &
PEER_PID=$!
fm() { FOUNDATION_STACK_DIR="${T}/stack" FOUNDATION_PEER_URL="https://localhost:${PORT}" node "${FM}" "$@"; }
for _ in $(seq 1 50); do fm status >/dev/null 2>&1 && break; sleep 0.1; done

echo "== reads, through the peer =="
s="$(fm status --json 2>&1)"
[[ "$(jq -r '"\(.answers) \(.environment) \(.groups | join(","))"' <<<"${s}")" == "true home home-admins,home-users" ]] && ok "status: the peer answers for home, with its groups" || bad "status: ${s}"
u="$(fm user list --json)"
[[ "$(jq -r '[.[] | "\(.name):\(.shared):\(.email // "-")"] | join(" ")' <<<"${u}")" == "anna:false:anna@x.dk lars:true:l@x.dk" ]] && ok "user list: its users; one also elsewhere marked, with who they are" || bad "user list: ${u}"
fm module list | grep -c '^jellyfin' >/dev/null && ok "module list: its modules" || bad "module list"
ml="$(fm module list --json)"
[[ "$(jq -r '[.[] | "\(.name):\(.health):\(.condition.objects // "-"):\([.condition.issues[]? | "\(.label)/\(.type)/\(.acknowledged)"] | join(";"))"] | join(" ")' <<<"${ml}")" == "immich:unknown:-: jellyfin:fail:2:jellyfin/reachability/false;jellyfin data/disk/true" ]] \
    && ok "module list --json: each module's open conditions, acknowledged ones marked; none of another environment's" || bad "module list conditions: ${ml}"
[[ "$(jq -r '[.[] | select(.name == "jellyfin") | .condition.issues[0] | "\(.message) \(.since) \(.object // "-") \(.rootCause // "-") \(.heldBy // "-")"] | join("")' <<<"${ml}")" == "no answer on 8096 2026-11-28T08:00:00Z - - -" ]] \
    && ok "…what each says and since when, without the site's object ids, root causes or who held it" || bad "module list issue: ${ml}"
fm module list | grep -E '^jellyfin .* 2 \(1 acknowledged\)$' >/dev/null && fm module list | grep -E '^immich .* -$' >/dev/null && ok "module list: how many conditions are open on each" || bad "module list open: $(fm module list)"
# The Environment Console runs a verb with its service's PATH, which has no
# curl: the system's is named outright, PATH is only the fallback.
out="$(node -e 'const m = require(process.argv[1]); console.log([m.curlBin({}, () => true), m.curlBin({}, () => false), m.curlBin({ FOUNDATION_CURL: "/x/curl" }, () => true)].join(" "))' "${FM}")"
[[ "${out}" == "/run/current-system/sw/bin/curl curl /x/curl" ]] && ok "curl: the system's by its path where there is one, else PATH, or the one named" || bad "curl: ${out}"
r="$(fm report --json)"
[[ "$(jq -r '[.objects[] | .class] | unique | join(",")' <<<"${r}")" == "foundation.module,foundation.role,foundation.user" ]] && ok "report: modules, users and roles in its own classes" || bad "report: ${r}"
[[ "$(jq -r '[.relations[] | select(.type == "member-of") | "\(.from.name)>\(.to.name)"] | join(",")' <<<"${r}")" == "anna>home-users,lars>home-admins" ]] && ok "…a user member-of only this Environment's groups" || bad "report relations: ${r}"
[[ "$(jq -r '[.objects[] | select(.class == "foundation.module") | "\(.name):\(.attributes.module):\(.attributes.access)"] | join(" ")' <<<"${r}")" == "immich:immich:everyone jellyfin:jellyfin:groups" ]] \
    && ok "report: its modules only, each with its catalogue name and who may sign in" || bad "report modules: ${r}"
[[ "$(jq -r '[.relations[] | select(.type != "member-of") | "\(.type) \(.from.name)>\(.to.name)"] | join(",")' <<<"${r}")" == "depends-on immich>jellyfin,may-use home-users>jellyfin" ]] \
    && ok "…a group may-use the module its gate admits, a module depends-on one of its own Environment (never the site's identity)" || bad "report may-use/depends-on: ${r}"
[[ "$(jq -r '[.complete[] | .type] | unique | join(",")' <<<"${r}")" == "depends-on,may-use,member-of" ]] && ok "…each relation named in full from its object (complete)" || bad "report complete: ${r}"
fm drift --json | jq -e '.drift == []' >/dev/null && ok "drift: none here" || bad "drift"

echo "== a module's page, through the peer =="
out="$(fm module show immich --json)"
[[ "$(jq -r '"\(.summary.name) \(.show.data.description) \(.show.data.config // "-") \(.show.data.moduleSource // "-") \(.resolve // "-") \(.jobs // "-")"' <<<"${out}")" == "immich Media for immich - - - -" ]] \
    && ok "module show: its page as the site reads it, without its config, source or the site's jobs" || bad "module show: ${out}"
out="$(fm module show immich)"
[[ "${out}" == *"immich: vm, running, health pass, backup covered"* && "${out}" == *"Media for immich"* ]] && ok "module show: in words" || bad "module show words: ${out}"
out="$(fm module show nextcloud-lab --json 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"the site has no module nextcloud-lab in this environment"* ]] && ok "module show: another environment's module is refused, in words" || bad "module show foreign (rc=${rc}): ${out}"
out="$(fm module sections jellyfin --json)"
[[ "$(jq -r '"\([.[].id] | join(",")) \(.[0].operations | length) \(.[0].source) \(.[0].blocks[0].rows[0].format // "-")"' <<<"${out}")" == "resources 0 null -" ]] \
    && ok "module sections: no Operate, no operations, no manager's name, no link to a site's module" || bad "module sections: ${out}"
out="$(fm module performance jellyfin --json)"
[[ "$(jq -r '"\(.ciId) \(.routes | length)"' <<<"${out}")" == "8efd3a92-3e11-4aa4-a2ff-ba32e72ebf4b 1" ]] && ok "module performance: what is measured of it" || bad "module performance: ${out}"
out="$(fm module performance jellyfin --id 2a32fa87-4fbd-486d-9bee-4d8a681aa1c0 --range 7d --json)"
[[ "$(jq -r '"\(.range) \(.links.grafana)"' <<<"${out}")" == "7d null" ]] && ok "module performance --id: one of its web names over the range, no link into the site's views" || bad "module performance --id: ${out}"
out="$(fm module performance jellyfin --id 11111111-2222-4333-8444-555555555555 --json 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"the site refused"* ]] && ok "module performance: another environment's object is refused, in words" || bad "module performance foreign (rc=${rc}): ${out}"
out="$(fm module performance jellyfin --range 1y --json 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"24h, 7d, 30d or 90d"* ]] && ok "module performance: a range it does not know, refused before asking" || bad "range (rc=${rc}): ${out}"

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

echo "== the report ends who has left =="
# A real Environment CMDB holding the foundation-manager's model.
tsc -p "${CICD}/controller/cmdb-controller/tsconfig.json" --outDir "${T}/cmdb" >"${T}/tsc3.log" 2>&1 || bad "cmdb-controller: $(head -3 "${T}/tsc3.log")"
PGP=$(( 20000 + RANDOM % 20000 ))
initdb -D "${T}/pg" -U tappaas --auth=trust -E UTF8 --no-locale >/dev/null 2>&1 \
  && pg_ctl -D "${T}/pg" -o "-k ${T} -c listen_addresses='' -p ${PGP}" -w -l "${T}/pg.log" start >/dev/null 2>&1 \
  && PGHOST="${T}" PGPORT="${PGP}" PGUSER=tappaas createdb envcmdb && PGHOST="${T}" PGPORT="${PGP}" PGUSER=tappaas psql -q -d envcmdb -c 'CREATE EXTENSION IF NOT EXISTS btree_gist'
ES="${T}/estack"; mkdir -p "${ES}/foundation-manager" "${T}/etokens"
# Its rules too (a test rule set), written before the CMDB starts: it starts again on any change here.
printf '{"descriptor":1,"component":"foundation-manager","module":"foundation-manager","stack":"foundation","version":"0.1.0","bin":"bin/foundation-manager","cmdbModel":"cmdb-model.json","rules":"stack-rules.json"}\n' > "${ES}/foundation-manager/descriptor.json"
cat > "${ES}/foundation-manager/stack-rules.json" <<'JSON'
{ "schema": 1, "rules": [
  { "id": "foundation.admins-single-person", "kind": "sanity", "type": "upkeep", "on": "foundation.role", "title": "one administrator",
    "says": "{object.label} has one member, {related.member-of.names}: if they are away, nobody can administer this environment.",
    "severity": "warning", "evaluate": "cmdb", "causes": ["elsewhere", "changed"],
    "match": { "object": { "name": { "glob": "*-admins" } }, "related": [ { "relation": "member-of", "walk": "inbound", "count": { "lte": 1 } } ] },
    "fix": [ { "operation": "user groups", "label": "Add a second administrator" }, { "decision": "One person administers this environment." } ] } ] }
JSON
cp "${HERE}/cmdb-model.json" "${ES}/foundation-manager/"
printf 'fm-token-%s-0123456789abcdef0123456789' "$$" | tee "${T}/etokens/foundation-manager" > "${T}/stack/credentials/cmdb-token"
printf 'health-token-%s-0123456789abcdef0123456789' "$$" | tee "${T}/etokens/env-health" > "${T}/ehealth"
echo "reader-$$-0123456789abcdef0123456789" > "${T}/ereader"
CP=$(( PGP + 1 ))
CMDB_MODE=environment CMDB_SHARE="${CICD}/controller/cmdb-controller" CMDB_STACK_DIR="${ES}" CMDB_TOKENS_DIR="${T}/etokens" CMDB_PGHOST="${T}" CMDB_PGPORT="${PGP}" CMDB_PGDATABASE=envcmdb CMDB_PGUSER=tappaas \
  PGHOST="${T}" PGPORT="${PGP}" CMDB_LISTEN="127.0.0.1:${CP}" CMDB_TOKEN_FILE="${T}/ereader" node "$(find "${T}/cmdb" -path '*cmdb-controller/src/main.js')" serve > "${T}/cmdb.log" 2>&1 &
CMDB_PID=$!
for _ in $(seq 1 100); do curl -sf -o /dev/null -H "Authorization: Bearer $(cat "${T}/ereader")" "http://127.0.0.1:${CP}/v1/health" && break; sleep 0.1; done
users_live() { curl -s -H "Authorization: Bearer $(cat "${T}/ereader")" -H 'Content-Type: application/json' -d '{"class":"foundation.user"}' "http://127.0.0.1:${CP}/v1/query" | jq -r '[.data[].name] | sort | join(",")'; }
CMDB_URL="http://127.0.0.1:${CP}" fm report >/dev/null 2>&1
[[ "$(users_live)" == "anna,lars" ]] && ok "report: the environment's people" || bad "report: $(users_live) $(tail -2 "${T}/cmdb.log")"
# anna leaves home's groups: the peer stops naming her, and the report ends her.
jq '(.user[] | select(.name == "anna") | .memberOf) = []' "${T}/rec.json" > "${T}/rec.new" && mv "${T}/rec.new" "${T}/rec.json"
CMDB_URL="http://127.0.0.1:${CP}" fm report >/dev/null 2>&1
[[ "$(users_live)" == "lars" ]] && ok "…someone who left the environment's groups is ended, not left as one of its people" || bad "after anna left: $(users_live)"
rels_live() { curl -s -H "Authorization: Bearer $(cat "${T}/ereader")" -H 'Content-Type: application/json' -d "{\"type\":\"$1\"}" "http://127.0.0.1:${CP}/v1/relations" | jq -r '[.data[] | "\(.from.name)>\(.to.name)"] | sort | join(",")'; }
[[ "$(rels_live may-use) $(rels_live depends-on)" == "home-users>jellyfin immich>jellyfin" ]] && ok "the CMDB holds who may use a module and what it depends on" || bad "relations: $(rels_live may-use) $(rels_live depends-on) $(tail -2 "${T}/cmdb.log")"
# jellyfin is gated on home's admins now, and immich no longer integrates with it.
mod jellyfin '{"moduleSource":"/x/src/home/jellyfin","environment":"home","dependsOn":["identity:accessControl"],"config":{"identity:accessControl":{"gateGroups":["{environment}-admins"]}}}'
mod immich '{"moduleSource":"/x/src/home/immich","environment":"home","dependsOn":["identity:identity"]}'
CMDB_URL="http://127.0.0.1:${CP}" fm report >/dev/null 2>&1
[[ "$(rels_live may-use)|$(rels_live depends-on)" == "home-admins>jellyfin|" ]] && ok "…a group no longer admitted, a dependency dropped: closed at the next report" || bad "after the change: $(rels_live may-use)|$(rels_live depends-on)"
echo "== its own change is a change, not drift =="
obj_live() { curl -s -H "Authorization: Bearer $(cat "${T}/ereader")" "http://127.0.0.1:${CP}/v1/objects/$1?class=$2" | jq .data; }
hist_live() { curl -s -H "Authorization: Bearer $(cat "${T}/ereader")" "http://127.0.0.1:${CP}/v1/objects/$1/history?class=$2" | jq .data; }
jq '.user += [{ "name": "dag", "displayName": "Dag", "primaryEmail": "d@x.dk", "state": "active", "memberOf": ["home-users"] }]' "${T}/rec.json" > "${T}/rec.new" && mv "${T}/rec.new" "${T}/rec.json"
CMDB_URL="http://127.0.0.1:${CP}" fm report >/dev/null 2>&1
# The job on the mothership renamed dag; the manager's report after it is the change.
jq '(.user[] | select(.name == "dag") | .displayName) = "Dag D"' "${T}/rec.json" > "${T}/rec.new" && mv "${T}/rec.new" "${T}/rec.json"
CMDB_URL="http://127.0.0.1:${CP}" TAPPAAS_JOB_ID=act-7 TAPPAAS_ACTOR=lars fm user modify dag --display-name "Dag D" --apply >/dev/null 2>&1
o="$(obj_live dag foundation.user)"
[[ "$(jq -r '"\(.attributes.displayName.value) \(.drift)"' <<<"${o}")" == "Dag D null" ]] && ok "an applied verb leaves no drift mark" || bad "after user modify: ${o}"
[[ "$(hist_live dag foundation.user | jq -r '[.changes[] | select(.kind == "change") | "\(.verb) \(.job) \(.actor)"] | join(",")')" == "user modify act-7 lars" ]] \
    && ok "…its report is a change with the verb, the console's job and actor" || bad "change row: $(hist_live dag foundation.user | jq -c .changes)"
# Changed outside the manager: the sweep's observation marks it.
jq '(.user[] | select(.name == "dag") | .displayName) = "Dag X"' "${T}/rec.json" > "${T}/rec.new" && mv "${T}/rec.new" "${T}/rec.json"
CMDB_URL="http://127.0.0.1:${CP}" fm report >/dev/null 2>&1
[[ "$(obj_live dag foundation.user | jq -r '"\(.drift.attributes.displayName.was)>\(.drift.attributes.displayName.now)"')" == "Dag D>Dag X" ]] \
    && ok "…while a change made outside it is marked as drift, with what it was" || bad "outside change: $(obj_live dag foundation.user | jq -c .drift)"
d="$(fm drift --json)"
[[ "$(jq -r '"\(.version) \(.findings | length) \(.drift | length) \(.notDecided | length)"' <<<"${d}")" == "2 0 0 0" ]] && ok "drift --json: version 2, no findings here" || bad "drift v2: ${d}"

echo "== env-health: findings, their cause, conditions (ADR-055 P1) =="
# The foundation-manager's rules (a test rule set), and a sweep in which its drift found dag changed.
SWD="${T}/sweep"; mkdir -p "${SWD}"
sweepfile() { jq -n --argjson f "$1" '{component: "foundation-manager", time: "x", report: {rc: 0, output: ""}, drift: {rc: 0, items: [], version: 2, findings: $f, notDecided: [], unreached: []}}' > "${SWD}/foundation-manager.json"; }
sweepfile '[{"rule":"foundation.drift","object":{"class":"foundation.user","name":"dag"},"key":"name","severity":"warning","values":{"change":"Dag X should be Dag D"}}]'
eh() { CMDB_URL="http://127.0.0.1:${CP}" ENV_HEALTH_READER_TOKEN="${T}/ereader" ENV_HEALTH_TOKEN="${T}/ehealth" ENV_HEALTH_STACK_DIR="${ES}" ENV_HEALTH_SWEEP_DIR="${SWD}" node "${T}/ui/ui/src/main.js" env-health "$@"; }
out="$(eh assess --json 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(tail -1 <<<"${out}" | jq -r '.counts["foundation-manager"].warning')" == "2" ]] && ok "env-health assess: the manager's finding and the cmdb rule's, written" || bad "assess (rc=${rc}): ${out} $(tail -3 "${T}/cmdb.log")"
grep -q '"event":"opened","rule":"foundation.drift"' <<<"${out}" && ok "…one event per transition, on stdout" || bad "events: ${out}"
f="$(obj_live dag foundation.user | jq -c '.attributes.findings.value[0]')"
[[ "$(jq -r '"\(.rule) \(.cause.kind) \(.cause.attributes.displayName.was)>\(.cause.attributes.displayName.now)"' <<<"${f}")" == "foundation.drift drift Dag D>Dag X" ]] \
  && ok "a change made outside the manager: its finding's cause is the drift mark, what it was and what it is" || bad "dag finding: ${f}"
c="$(obj_live dag foundation.user | jq -c '.attributes.conditions.value')"
[[ "$(jq -r '.[0] | "\(.type) \(.status) \(.owner) \(.message)"' <<<"${c}")" == "drift warning foundation-manager Dag X should be Dag D" ]] && ok "…its condition: drift, warning, owned by the manager, its sentence rendered" || bad "dag condition: ${c}"
a="$(curl -s -H "Authorization: Bearer $(cat "${T}/ereader")" -H 'Content-Type: application/json' -d '{"class":"foundation.role"}' "http://127.0.0.1:${CP}/v1/query" | jq -r '[.data[] | select(.name == "home-admins") | .attributes.conditions[0].message][0]')"
[[ "${a}" == "home-admins has one member, Lars: if they are away, nobody can administer this environment." ]] && ok "a cmdb rule decided from the CMDB alone: one administrator" || bad "admins: ${a}"
[[ "$(eh list | grep -c 'foundation')" == "2" ]] && ok "env-health list: the findings in words" || bad "list: $(eh list)"
# Put back by the manager: its change report clears the mark; its drift no longer finds it.
jq '(.user[] | select(.name == "dag") | .displayName) = "Dag D"' "${T}/rec.json" > "${T}/rec.new" && mv "${T}/rec.new" "${T}/rec.json"
CMDB_URL="http://127.0.0.1:${CP}" TAPPAAS_JOB_ID=act-8 TAPPAAS_ACTOR=lars fm user modify dag --display-name "Dag D" --apply >/dev/null 2>&1
sweepfile '[]'
out="$(eh assess 2>&1)"
[[ "$(obj_live dag foundation.user | jq -c '[.drift, (.attributes.findings.value | length), (.attributes.conditions.value | length)]')" == "[null,0,0]" ]] && grep -q '"event":"gone","rule":"foundation.drift"' <<<"${out}" \
  && ok "…put back: the drift mark cleared by the change, the finding and its condition gone, and said" || bad "after put back: $(obj_live dag foundation.user | jq -c '[.drift, .attributes.findings, .attributes.conditions]') ${out}"
out="$(curl -s -H "Authorization: Bearer $(cat "${T}/stack/credentials/cmdb-token")" -H 'Content-Type: application/json' -d '{"source":"x","objects":[{"class":"foundation.user","name":"dag","attributes":{"findings":[]}}]}' "http://127.0.0.1:${CP}/v1/report")"
[[ "$(jq -r .ok <<<"${out}")" == "false" ]] && ok "a manager's token may not write findings" || bad "manager wrote findings: ${out}"

echo "== teams and roles (ADR-057) =="
# Two teams, three roles, carla in both with a different role in each; another Environment's team and role.
jq '.group += [{ "name": "home-web", "environment": "home", "type": "team", "displayName": "Web" }, { "name": "home-shop", "environment": "home", "type": "team" }, { "name": "lab-web", "environment": "lab", "type": "team" }]
    | .role = [{ "name": "admin" }, { "name": "home-reviewer", "displayName": "Reviewer", "environment": "home", "description": "Reviews changes." }, { "name": "home-developer", "environment": "home" }, { "name": "home-release-manager", "environment": "home" }, { "name": "lab-reviewer", "environment": "lab" }]
    | .user += [{ "name": "carla", "displayName": "Carla", "memberOf": ["home-web", "home-shop", "lab-web"], "rolesIn": { "home-web": ["home-reviewer"], "home-shop": ["home-developer", { "role": "home-release-manager", "for": "billing" }], "lab-web": ["lab-reviewer"] } }]' \
    "${T}/rec.json" > "${T}/rec.new" && mv "${T}/rec.new" "${T}/rec.json"
# A Stack whose model names the roles it uses.
SR="${T}/stacks"; mkdir -p "${SR}/devops-manager"
printf '{"component":"devops-manager","stack":"devops","cmdbModel":"cmdb-model.json"}' > "${SR}/devops-manager/descriptor.json"
printf '{"classes":{},"roles":[{"name":"reviewer","label":"Reviewer"},{"name":"operator","label":"Operator","about":"Installs."}]}' > "${SR}/devops-manager/cmdb-model.json"
export FOUNDATION_STACKS_ROOT="${SR}"
out="$(fm team list --json)"
[[ "$(jq -r '[.[] | "\(.name):" + ([.members[] | "\(.user)=\([.roles[] | if type == "string" then . else "\(.role)@\(.for)" end] | join("+"))"] | join(";"))] | join(" ")' <<<"${out}")" == "home-shop:carla=developer+release-manager@billing home-web:carla=reviewer" ]] \
  && ok "team list: its teams, a person in both with a different role in each, by this environment's names" || bad "team list: ${out}"
out="$(fm role list --json)"
[[ "$(jq -r '[.[] | "\(.name):\(.made):\(.stacks | join("+")):\(.held | length)"] | join(" ")' <<<"${out}")" == "developer:true::1 operator:false:devops:0 release-manager:true::1 reviewer:true:devops:1" ]] \
  && ok "role list: its roles with who holds them and which Stacks use them; a Stack's role not made yet" || bad "role list: ${out}"
fm role list | grep -q '^operator (Operator): not made yet; used by devops' && ok "…in words" || bad "role list words: $(fm role list)"
[[ "$(fm team list --json; fm role list --json)" != *lab* ]] && ok "…nothing of another environment's team or role" || bad "another environment shows"
out="$(fm team member home-web dag --roles developer 2>&1)"; rc=$?
[[ ${rc} -eq 2 && "${out}" == *"would put dag in home-web as developer"* ]] && ok "team member without --apply: the plan" || bad "team member plan (rc=${rc}): ${out}"
out="$(fm team member home-web dag --roles developer,reviewer --for billing --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '"\(.who) \(.argv | join(" "))"' "${T}/jobs" | tail -1)" == "env:home identity-manager user modify dag --add-memberOf home-web --add-rolesIn home-web=developer@billing,reviewer@billing" ]] \
  && ok "team member --apply: a job on the mothership, the roles for a part" || bad "team member apply (rc=${rc}): ${out} $(tail -1 "${T}/jobs")"
out="$(fm team member home-web dag --roles admin --apply 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"admin: not one of this environment's roles"* ]] && ok "team member: giving admin is refused before anything is sent" || bad "admin (rc=${rc}): ${out}"
out="$(fm team member home-shop carla --remove --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '.argv | join(" ")' "${T}/jobs" | tail -1)" == "identity-manager user modify carla --remove-memberOf home-shop" ]] && ok "team member --remove: out of the team" || bad "remove (rc=${rc}): ${out}"
out="$(fm role add operator --display-name Operator --about "Installs and runs." --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '.argv | join(" ")' "${T}/jobs" | tail -1)" == "identity-manager role add home-operator --displayName Operator --environment home --description Installs and runs." ]] \
  && ok "role add: the site's record of the environment's role" || bad "role add (rc=${rc}): ${out}"
out="$(fm role make --stack devops 2>&1)"; rc=$?
[[ ${rc} -eq 2 && "${out}" == *"would make 1 role(s) devops uses:"* && "${out}" == *"operator (Operator): Installs."* ]] && ok "role make --stack devops: the plan names the role devops uses that is not made" || bad "role make plan (rc=${rc}): ${out}"
out="$(fm role make --stack devops --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '.argv | join(" ")' "${T}/jobs" | tail -1)" == "identity-manager role add home-operator --displayName Operator --environment home --description Installs." ]] \
  && ok "role make --apply: each role made, with the words the Stack's model gives" || bad "role make apply (rc=${rc}): ${out} $(tail -1 "${T}/jobs")"
out="$(fm role remove reviewer --apply 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"held by carla in home-web"* ]] && ok "role remove: refused while held" || bad "role remove (rc=${rc}): ${out}"
out="$(fm team add home-ops --display-name Ops --apply 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(jq -r '.argv | join(" ")' "${T}/jobs" | tail -1)" == "identity-manager group add home-ops --ownerOrg rossen --environment home --displayName Ops --type team" ]] && ok "team add: a group of kind team" || bad "team add (rc=${rc}): ${out}"
CMDB_URL="http://127.0.0.1:${CP}" fm report >/dev/null 2>&1
mr="$(curl -s -H "Authorization: Bearer $(cat "${T}/ereader")" -H 'Content-Type: application/json' -d '{"type":"member-of"}' "http://127.0.0.1:${CP}/v1/relations" | jq -r '[.data[] | select(.from.name == "carla") | "\(.to.name)=\(.attributes.roles | map(if type == "string" then . else "\(.role)@\(.for)" end) | join("+"))"] | sort | join(" ")')"
[[ "${mr}" == "home-shop=developer+release-manager@billing home-web=reviewer" ]] && ok "the CMDB: member-of carries the roles held in that team" || bad "member-of roles: ${mr} $(tail -2 "${T}/cmdb.log")"
du="$(curl -s -H "Authorization: Bearer $(cat "${T}/ereader")" -H 'Content-Type: application/json' -d '{"class":"foundation.duty"}' "http://127.0.0.1:${CP}/v1/query" | jq -r '[.data[] | "\(.name):\(.attributes.stacks | join("+"))"] | sort | join(" ")')"
[[ "${du}" == "developer: release-manager: reviewer:devops" ]] && ok "…and the environment's roles, with the Stacks that use them" || bad "duties: ${du}"
ty="$(curl -s -H "Authorization: Bearer $(cat "${T}/ereader")" -H 'Content-Type: application/json' -d '{"class":"foundation.role"}' "http://127.0.0.1:${CP}/v1/query" | jq -r '[.data[] | "\(.name):\(.attributes.kind)"] | sort | join(" ")')"
[[ "${ty}" == "home-admins:admins home-shop:team home-users:users home-web:team" ]] && ok "…and each group's kind" || bad "kinds: ${ty}"
unset FOUNDATION_STACKS_ROOT

echo "== without its certificate =="
mv "${T}/stack/peer" "${T}/stack/peer.away"
out="$(fm status 2>&1)"; rc=$?
[[ ${rc} -ne 0 && "${out}" == *"no client certificate"* ]] && ok "status without a certificate: says so, exits 1" || bad "no cert (rc=${rc}): ${out}"

echo ""
echo "Results: ${PASSED} passed, ${FAILED} failed"
[[ ${FAILED} -eq 0 ]]
