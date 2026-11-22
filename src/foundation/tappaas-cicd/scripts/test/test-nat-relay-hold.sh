#!/usr/bin/env bash
#
# test-nat-relay-hold.sh — a module a satellite relays (mail-relay) never gets
# its port forwards on the WAN. network:nat's install and update run against a
# recording nat-manager: a relayed module with its satellite's tunnel wired gets
# its forwards on the tunnel; with no tunnel ready — not wired yet, the
# satellite being taken down, natVia "satellite" and no satellite naming it — it
# gets none at all (update sweeps any it had), and the service still succeeds.
# A module that is not relayed keeps its forwards on the WAN.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAT="$(readlink -f "${HERE}/../../../network/services/nat")"

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (expected '$2', got '$3')"; FAIL=$((FAIL+1)); fi; }

[[ -f "${NAT}/nat-common.sh" ]] || { echo "nat-common.sh not found — cannot run here."; exit 77; }
command -v jq >/dev/null || { echo "jq not found — cannot run here."; exit 77; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/natrelay.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT INT TERM
CFG="${TMP}/config"; BIN="${TMP}/bin"; LOG="${TMP}/nat.log"
mkdir -p "${CFG}" "${BIN}"

# The routines the service scripts use, and nothing else.
cat > "${BIN}/common-install-routines.sh" <<'R'
CONFIG_DIR="${CONFIG_DIR:-/home/tappaas/config}"
BL=""; CL=""; GN=""; BOLD=""; YW=""; RD=""
info() { echo "[Info] $*"; }; warn() { echo "[Warning] $*"; }; debug() { :; }
error() { echo "[Error] $*" >&2; }; die() { echo "[Error] $*" >&2; exit 1; }
get_config_value() { local v; v="$(echo "${JSON}" | jq -r --arg k "$1" '.[$k] // empty')"; echo "${v:-$2}"; }
if [[ -n "${1:-}" && -f "${CONFIG_DIR}/${1}.json" ]]; then
    JSON="$(jq 'if (.config | type) == "object" then reduce (.config | to_entries[]) as $s (.; . * $s.value) | del(.config) else . end' "${CONFIG_DIR}/${1}.json")"
fi
R

# A nat-manager that records what it is asked: one existing forward of the
# module (so a sweep is visible), the tunnel interface present unless NO_IFACE.
cat > "${BIN}/nat-manager" <<'N'
#!/usr/bin/env bash
case "$1" in
    list-rules) echo '[{"uuid":"U1","description":"TAPPaaS: mailserver - SMTP","interface":"wan"}]' ;;
    resolve-interface) [[ "${NO_IFACE:-}" == 1 ]] && exit 1; echo opt7 ;;
    *) echo "$*" >> "${NAT_LOG}" ;;
esac
N
chmod +x "${BIN}/nat-manager"

echo '{"firewallType":"opnsense"}' > "${CFG}/network.json"
echo '{"dmz":{"pinhole-allowed-from":["internet"]}}' > "${CFG}/zones.json"
mail() {  # [natVia] — the relayed module's config
    jq -n --arg v "${1:-}" '{vmname:"mailserver", zone0:"dmz", ip:"10.6.0.10", dependsOn:["network:nat"],
        config:{"network:nat":({natRules:[{externalPort:25,description:"SMTP"},{externalPort:993}]}
                               + (if $v == "" then {} else {natVia:$v} end))}}' > "${CFG}/mailserver.json"
}
sat() { echo '{"moduleSource":"/r/satellite","name":"hel1","roles":["mail-relay"],"mailRelay":{"modules":["mailserver"]}}' > "${CFG}/hel1.json"; }

# run <install|update> → "rc=<n> <the nat-manager writes, '|'-joined>"; the
# output in ${TMP}/out
run() {
    : > "${LOG}"
    CONFIG_DIR="${CFG}" TAPPAAS_BIN="${BIN}" PATH="${BIN}:${PATH}" NAT_LOG="${LOG}" \
        bash "${NAT}/$1-service.sh" mailserver > "${TMP}/out" 2>&1
    local rc=$?
    echo "rc=${rc} $(sed -E 's/ --no-ssl-verify//; s/--description [^-]*//' "${LOG}" | awk '{print $1, ($0 ~ /--interface wan/ ? "WAN" : ($0 ~ /--interface SAT_HEL1 / ? "TUNNEL" : ""))}' | tr '\n' '|')"
}
onwan() { grep -c -- '--interface wan' "${LOG}"; }

echo "── a relayed module, its satellite's tunnel wired: the tunnel"
mail; sat
r="$(run install)"
ck "install: both forwards on the tunnel, applied"   "rc=0 add-rule TUNNEL|add-rule TUNNEL|apply |" "${r}"
ck "…with reply-to the tunnel's gateway"             "2" "$(grep -c -- '--reply-to SAT_HEL1_GW' "${LOG}")"
r="$(run update)"
ck "update: the old forward swept, both on the tunnel" "rc=0 delete-rule |apply |add-rule TUNNEL|add-rule TUNNEL|apply |" "${r}"

echo "── the satellite named but its tunnel not wired yet: held"
r="$(NO_IFACE=1 run install)"
ck "install: no forward, and it succeeds"             "rc=0 " "${r}"
ck "…saying they are held"                            "1" "$(grep -c 'held, not put on the WAN' "${TMP}/out")"
r="$(NO_IFACE=1 run update)"
ck "update: the old forward swept, none created"      "rc=0 delete-rule |apply |" "${r}"

echo "── the satellite being taken down: held"
r="$(TAPPAAS_RELAY_EXCLUDE=hel1 run update)"
ck "update: swept, none created"                      "rc=0 delete-rule |apply |" "${r}"
ck "…naming the satellite"                            "1" "$(grep -c 'satellite hel1 is being taken down' "${TMP}/out")"

echo "── natVia satellite, no satellite names it: held"
rm -f "${CFG}/hel1.json"; mail satellite
r="$(run install)";  ck "install: no forward"           "rc=0 " "${r}"
r="$(run update)";   ck "update: swept, none created"   "rc=0 delete-rule |apply |" "${r}"
ck "…and how to forward it on the WAN instead"          "1" "$(grep -c 'natVia=wan' "${TMP}/out")"

echo "── not relayed: the WAN, as before"
mail; r="$(run install)"
ck "install: both on the WAN"                          "rc=0 add-rule WAN|add-rule WAN|apply |" "${r}"
mail wan; r="$(run update)"
ck "natVia wan: the WAN"                               "rc=0 delete-rule |apply |add-rule WAN|add-rule WAN|apply |" "${r}"

echo "── never the WAN for a relayed module, in any of the above"
total=0
for setup in "mail; sat" "mail; sat; export NO_IFACE=1" "mail; sat; export TAPPAAS_RELAY_EXCLUDE=hel1" "rm -f ${CFG}/hel1.json; mail satellite"; do
    for verb in install update; do
        ( eval "${setup}"; run "${verb}" >/dev/null; onwan ) > "${TMP}/n"; total=$((total + $(cat "${TMP}/n")))
    done
done
ck "no add-rule on the WAN"                            "0" "${total}"

echo "── nat relay hold: ${PASS} passed, ${FAIL} failed ──"
[[ "${FAIL}" -eq 0 ]]
