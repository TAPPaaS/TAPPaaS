#!/usr/bin/env bash
# test-proxy-acl-verdict.sh — network:proxy test-service Check 2c: does the
# route's handler carry the access list update-service attaches, holding what
# the declared zones resolve to? Offline, against a `caddy-manager list`
# fixture in the live format.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACL="${HERE}/../../../network/services/proxy/access-list.sh"
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT

pass=0; fail=0
ck() { if [[ "$2" == "$3" ]]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL: $1 (got '$2', want '$3')"; fi; }

info() { :; }; debug() { :; }; warn() { :; }; error() { echo "ERR: $*" >> "${W}/err"; }
BL=""; CL=""; : "${BL}${CL}"
normalize_module_config() { cat; }
# shellcheck source=../../../network/services/proxy/access-list.sh disable=SC1091
. "${ACL}"

LIST='Domains (3):
  forgejo.example.org                      [enabled]  (TAPPaaS: forgejo)  uuid=1
  nomad.example.org                        [enabled]  (TAPPaaS: nomad)  uuid=2
Handlers (8):
  -> http://forgejo.srv.internal:3000   [enabled]  (TAPPaaS: forgejo)  uuid=d1
  -> http://nomad.dmz.internal:8080   [enabled]  (TAPPaaS: nomad)  [acl:tappaas-nomad]  uuid=d2
  -> http://jelly.srv.internal:8096   [enabled]  (TAPPaaS: jelly /metrics*)  [acl:tappaas-jelly:home]  uuid=d3
  -> http://jelly.srv.internal:8096   [enabled]  (TAPPaaS: jelly)  uuid=d4
  -> http://gone.srv.internal:80   [enabled]  (TAPPaaS: gone)  [acl:tappaas-gone]  uuid=d5
  -> http://shut.srv.internal:80   [enabled]  (TAPPaaS: shut)  [acl:tappaas-none]  uuid=d6
  -> https://web.dmz.internal:443   [enabled]  (TAPPaaS: web)  [http1 acl:tappaas-web]  uuid=d7
  -> https://uos.dmz.internal:443   [enabled]  (TAPPaaS: uos)  [http1]  uuid=d8
Access lists (4):
  tappaas-nomad                  allow only remote_ip 10.3.10.0/24,10.0.0.0/24,10.255.1.0/24,2a13:e747:a210:31::/64  -> 403  uuid=a1
                                 message: Access to this service is limited to approved networks.
  tappaas-jelly:home             allow only remote_ip 10.3.10.0/24  -> 403  uuid=a2
  tappaas-web                    allow only remote_ip 10.3.10.0/24  -> 403  uuid=a4
  tappaas-none                   block remote_ip 0.0.0.0/0,::/0  -> 403  uuid=a3'

v() { proxy_acl_verdict "${LIST}" "TAPPaaS: $1" "tappaas-$1" "$2"; }
ck "internet, nothing attached → ok"                 "$(v forgejo internet)" "ok"
ck "restricted, list matches (v6 added) → ok"       "$(v nomad 10.3.10.0/24,10.0.0.0/24,10.255.1.0/24)" "ok"
ck "order does not matter"                           "$(v nomad 10.0.0.0/24,10.255.1.0/24,10.3.10.0/24)" "ok"
ck "a declared zone missing from the list"           "$(v nomad 10.3.10.0/24,10.0.0.0/24,10.255.1.0/24,10.2.0.0/24)" "differs:10.2.0.0/24|"
ck "the list lets in more than declared"             "$(v nomad 10.0.0.0/24,10.255.1.0/24)" "differs:|10.3.10.0/24"
ck "a named IPv6 network is compared"                "$(v nomad 10.3.10.0/24,10.0.0.0/24,10.255.1.0/24,2001:db8::/32)" "differs:2001:db8::/32|"
ck "restricted but nothing attached → detached"      "$(v forgejo 10.0.0.0/24)" "detached"
ck "open to the internet but a list attached"        "$(v nomad internet)" "attached:tappaas-nomad"
ck "the main handler, not a path handle"             "$(v jelly internet)" "ok"
ck "attached list missing from Caddy"                "$(v gone 10.0.0.0/24)" "missing-list"
ck "none → tappaas-none attached → ok"               "$(v shut none)" "ok"
ck "none but its own list attached → wrong-list"     "$(v nomad none)" "wrong-list:tappaas-nomad"
ck "a list after another flag → ok"                "$(v web 10.3.10.0/24)" "ok"
ck "another flag but no list → detached"            "$(v uos 10.3.10.0/24)" "detached"
ck "another flag, no list, internet → ok"           "$(v uos internet)" "ok"
ck "no handler with that description"                "$(v absent internet)" "no-handler"
pv() { proxy_acl_verdict "${LIST}" "TAPPaaS: jelly $1" "tappaas-jelly:$2" "$3"; }
ck "a path handle with its rule's list → ok"         "$(pv '/metrics*' home 10.3.10.0/24)" "ok"
ck "a path rule's zones changed"                     "$(pv '/metrics*' home+mgmt 10.0.0.0/24,10.3.10.0/24)" "wrong-list:tappaas-jelly:home"
ck "a declared path with no handle"                  "$(pv '/admin*' home 10.3.10.0/24)" "no-handler"

# The expected side comes from the apply's own helpers.
cat > "${W}/zones.json" <<'EOF'
{"mgmt":{"ip":"10.0.0.0/24","state":"Manual","type":"Management"},
 "admin":{"ip":"10.255.1.0/24","state":"Manual","type":"Overlay"},
 "netbird":{"ip":"100.64.0.0/10","state":"Manual","type":"Overlay"},
 "srv":{"ip":"10.2.0.0/24","state":"Active","type":"Service"},
 "home":{"ip":"10.3.10.0/24","state":"Active","type":"Client"},
 "guest":{"ip":"10.5.10.0/24","state":"Active","type":"Guest"}}
EOF
echo '{"proxyAllowedZones":["home","mgmt"]}' > "${W}/m.json"
ck "declared zones are used"            "$(proxy_access_zones "${W}/m.json" "${W}/zones.json" | paste -sd, -)" "home,mgmt"
ck "mgmt brings the admin VPN"          "$(proxy_access_cidrs m "${W}/zones.json" home mgmt)" "10.3.10.0/24,10.0.0.0/24,10.255.1.0/24"
echo '{}' > "${W}/d.json"
ck "default internal zones"             "$(proxy_access_zones "${W}/d.json" "${W}/zones.json" | paste -sd, -)" "mgmt,netbird,srv,home"
ck "internet"                           "$(proxy_access_cidrs m "${W}/zones.json" internet)" "internet"
ck "none"                               "$(proxy_access_cidrs m "${W}/zones.json" none)" "none"
proxy_access_cidrs m "${W}/zones.json" none home >/dev/null 2>&1; ck "none with others refused" "$?" "1"
proxy_access_cidrs m "${W}/zones.json" nosuch >/dev/null 2>&1;   ck "unknown zone refused"     "$?" "1"
proxy_access_cidrs m "${W}/zones.json" 10.0.0.0/33 >/dev/null 2>&1; ck "malformed network refused" "$?" "1"

echo "test-proxy-acl-verdict: ${pass} passed, ${fail} failed"
(( fail == 0 ))
