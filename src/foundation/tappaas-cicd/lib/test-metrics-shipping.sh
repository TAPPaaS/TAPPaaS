#!/usr/bin/env bash
#
# test-metrics-shipping.sh — unit tests for lib/metrics-shipping.sh (ADR-046
# P1). Offline: no node, no CMDB, no logging VM.
#
#   - the level and retention follow site.json, else the site's size;
#   - the identity module stamps hosts and guests, drops what a sender says,
#     lets only the cluster's credential speak for nodes and only nodes for
#     guests, and leaves out anything that is not a plain name, id or vmid;
#   - the CMDB map is built from nodes and the PBS app, and cached;
#   - the PVE target's state follows the level and the credential.
#
# Usage: test-metrics-shipping.sh   (prints "Results: N passed, M failed"; exit 1 on fail)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
info(){ :; }; warn(){ :; }; error(){ :; }; debug(){ :; }
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export CONFIG_DIR="${T}/config" LOG_SHIPPING_CRED_DIR="${T}/cred" LOG_SHIPPING_ADMIN_FILE="${T}/admin" \
       METRICS_IDENTITY_CACHE="${T}/identity-cache.json"
mkdir -p "${CONFIG_DIR}"
# shellcheck source=metrics-shipping.sh
. "${HERE}/metrics-shipping.sh"

pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }
eq(){ [[ "$1" == "$2" ]] && ok || no "$3 (got '$1', want '$2')"; }

# ── level and retention ──────────────────────────────────────────────
echo '{}' > "${CONFIG_DIR}/site.json"
eq "$(metrics_level)" service "no size, no level → service"
eq "$(metrics_retention_days)" 15 "medium → 15 days"
echo '{"size":"small"}' > "${CONFIG_DIR}/site.json"
eq "$(metrics_level)" off "small → off"
eq "$(metrics_retention_days)" 7 "small → 7 days"
echo '{"size":"large","performance":{"retentionDays":45}}' > "${CONFIG_DIR}/site.json"
eq "$(metrics_level)" service "large → service"
eq "$(metrics_retention_days)" 45 "retentionDays wins"
echo '{"size":"small","performance":{"level":"basic","retentionDays":0}}' > "${CONFIG_DIR}/site.json"
eq "$(metrics_level)" basic "a set level wins over the size"
eq "$(metrics_retention_days)" 7 "an out-of-range retention falls back to the size"
echo '{"performance":{"level":"trace"}}' > "${CONFIG_DIR}/site.json"
eq "$(metrics_level)" service "trace is never standing: read as service"
echo '{"performance":{"level":"loud"}}' > "${CONFIG_DIR}/site.json"
eq "$(metrics_level 2>/dev/null)" service "an unknown level falls back to the default"
echo '{}' > "${CONFIG_DIR}/site.json"
metrics_wanted && no "wanted without logging" || ok
echo '{}' > "${CONFIG_DIR}/logging.json"
metrics_wanted && ok || no "not wanted with logging at basic"

# ── the identity module ──────────────────────────────────────────────
N1=c11c3e17-fe34-4bd7-bed6-6f8b259469c8
G1=ebf1c948-fb06-4806-b502-234fdf036669
P1=1d05f892-79d6-4dd8-8b5a-a360256112f5
map="$(jq -nc --arg n1 "${N1}" --arg g1 "${G1}" --arg p1 "${P1}" '{
  cluster: "pvecluster", nodes: ["tappaas1", "tappaas2", "bad node"],
  hosts: {tappaas1: $n1, logging: $g1, backup: $p1, "evil\"x": $g1, nocid: "not-a-uuid"},
  guests: {"150": $g1, "15x": $g1},
  ids: {($n1): {name: "tappaas1", ns: "mgmt"}, ($g1): {name: "logging", ns: "mgmt"}, ($p1): {name: "backup", ns: "mgmt"}}}')"
render_metrics_identity "${map}" > "${T}/identity.alloy" || no "render failed"
A="${T}/identity.alloy"
grep -q '^declare "stamp" {' "${A}" && grep -q 'export "receiver"' "${A}" && ok || no "no declare/export"
# Braces balance (a cheap syntax check: no alloy here).
[[ "$(tr -cd '{' < "${A}" | wc -c)" -eq "$(tr -cd '}' < "${A}" | wc -c)" ]] && ok || no "braces do not balance"
grep -q 'regex  = "tappaas_ci_id|service_instance_id|service_name|service_namespace|deployment_environment_name|instance|tappaas_node|tappaas_module"' "${A}" \
    && ok || no "sender identity labels are not dropped first"
[[ "$(grep -n 'labeldrop' "${A}" | head -1 | cut -d: -f1)" -lt "$(grep -n 'target_label  = "tappaas_ci_id"' "${A}" | head -1 | cut -d: -f1)" ]] \
    && ok || no "the drop does not come before the stamps"
grep -q 'regex         = "pvecluster;(tappaas1|tappaas2)"' "${A}" && ok || no "the cluster credential does not map to its nodes"
grep -q 'bad node' "${A}" && no "a node name with a space got in" || ok
grep -q 'evil' "${A}" && no "a host name with a quote got in" || ok
grep -q 'nocid' "${A}" && no "a host without a CI id got in" || ok
grep -q '15x' "${A}" && no "a non-numeric vmid got in" || ok
grep -A2 'source_labels = \["host"\]' "${A}" | grep -c 'regex         = "pvecluster"' >/dev/null && ok || no "leftover cluster pushes are not dropped"
grep -B3 'action        = "drop"' "${A}" | grep -c 'regex         = ";.+"' >/dev/null && ok || no "a non-node's vmid series are not dropped"
# tappaas1 as itself: five labels; logging (vmid 150) as the guest, keyed on the node flag.
[[ "$(sed '/^declare "stamp_traces"/,$d' "${A}" | grep -c 'replacement   = "'"${N1}"'"')" -eq 2 ]] && ok || no "tappaas1's id is not on tappaas_ci_id and service_instance_id"
grep -B3 'target_label  = "service_name"' "${A}" | grep -c 'regex         = "1;150"' >/dev/null && ok || no "guest 150 is not stamped from the node's series"
grep -A3 'regex         = "1;150"' "${A}" | grep -c 'replacement   = "logging"' >/dev/null && ok || no "guest 150 is not named logging"
grep -q 'replacement   = "mgmt"' "${A}" && ok || no "the namespace is missing"
[[ "$(sed '/^declare "stamp_traces"/,$d' "${A}" | grep -c 'regex         = "backup"')" -eq 5 ]] && ok || no "the PBS instance does not get its five labels"
sed '/^declare "stamp_traces"/,$d' "${A}" | tail -12 | grep -c 'regex  = "tappaas_node"' >/dev/null && ok || no "the node flag is not dropped at the end"
# Log lines (ADR-040 step 5): the sender's CI id goes first, then each host's.
LG="$(sed -n '/^declare "stamp_logs"/,$p' "${A}")"
grep -q 'loki.relabel "stamp"' <<<"${LG}" && grep -q 'value = loki.relabel.stamp.receiver' <<<"${LG}" && ok || no "no stamp_logs declare"
[[ "$(grep -n 'labeldrop' <<<"${LG}" | head -1 | cut -d: -f1)" -lt "$(grep -n 'target_label  = "tappaas_ci_id"' <<<"${LG}" | head -1 | cut -d: -f1)" ]] \
    && ok || no "a line's own tappaas_ci_id is not dropped before the stamp"
grep -A3 'regex         = "tappaas1"' <<<"${LG}" | grep -c "replacement   = \"${N1}\"" >/dev/null && ok || no "tappaas1's lines are not stamped"
grep -A3 'regex         = "logging"' <<<"${LG}" | grep -c "replacement   = \"${G1}\"" >/dev/null && ok || no "logging's lines are not stamped"
grep -q 'evil\|nocid' <<<"${LG}" && no "an unsafe host reached the log stamp" || ok
[[ "$(tr -cd '{' <<<"${LG}" | wc -c)" -eq "$(tr -cd '}' <<<"${LG}" | wc -c)" ]] && ok || no "stamp_logs braces do not balance"
# No nodes known: no cluster mapping, the cluster's pushes dropped all the same.
render_metrics_identity '{"cluster":"pvecluster","nodes":[],"hosts":{},"guests":{},"ids":{}}' > "${T}/empty.alloy"
grep -q 'pvecluster;' "${T}/empty.alloy" && no "an empty map maps the cluster" || ok
grep -q 'regex         = "pvecluster"' "${T}/empty.alloy" && ok || no "an empty map lets the cluster's pushes through"

# ── the map from the CMDB, cached ────────────────────────────────────
echo '{"defaultEnvironment":"home"}' > "${CONFIG_DIR}/site.json"
echo '{"environment":"mgmt"}' > "${CONFIG_DIR}/tappaas1.json"
echo '{"environment":"rossen","vmid":340}' > "${CONFIG_DIR}/nextcloud.json"
echo '{"kind":"application","moduleSource":"/x/src/foundation/backup","node":"tappaas3","environment":"mgmt"}' > "${CONFIG_DIR}/backup.json"
cmdb() {
    case "$1 $2" in
        "query node") jq -nc --arg n1 "${N1}" --arg g1 "${G1}" '[
            {id: $n1, class: "machine", name: "tappaas1", attributes: {}},
            {id: $g1, class: "vm", name: "nextcloud", attributes: {vmid: 340}},
            {id: "ab1ce443-0026-4d0c-9579-2cf6c2904a9b", class: "device", name: "crs-a", attributes: {}}]' ;;
        "show backup") jq -nc --arg p1 "${P1}" '{id: $p1, class: "app", name: "backup"}' ;;
        *) return 1 ;;
    esac
}
m="$(metrics_identity_json 2>/dev/null)"
eq "$(jq -r '.nodes | join(",")' <<<"${m}")" tappaas1 "nodes are the machines"
eq "$(jq -r '.guests["340"]' <<<"${m}")" "${G1}" "a guest by its vmid"
eq "$(jq -r '.hosts.backup' <<<"${m}")" "${P1}" "the PBS app is a host"
eq "$(jq -r '.hosts["crs-a"] // "none"' <<<"${m}")" none "a device is not a host"
eq "$(jq -r --arg g "${G1}" '.ids[$g].ns' <<<"${m}")" rossen "the namespace is the instance's environment"
[[ -s "${METRICS_IDENTITY_CACHE}" ]] && ok || no "the map was not cached"
cmdb() { return 1; }
eq "$(metrics_identity_json 2>/dev/null | jq -r '.hosts.tappaas1')" "${N1}" "the CMDB down: the cached map stands"
rm -f "${METRICS_IDENTITY_CACHE}"
eq "$(metrics_identity_json 2>/dev/null | jq -c '.hosts')" '{}' "the CMDB down and nothing cached: no identities"
unset -f cmdb

# ── the PVE target's state ───────────────────────────────────────────
get_all_node_hostnames() { echo tappaas1; }
PVE_JSON="" SAMPLER_SUM=""
fake_node() { # what a node answers to metrics_pve_state's probe
    local cmd="${*: -1}"
    [[ "${cmd}" == true ]] && return 0
    printf '%s\n%s\n' "${PVE_JSON}" "${SAMPLER_SUM}"
}
METRICS_NODE_SSH=fake_node
echo '{}' > "${CONFIG_DIR}/site.json"
eq "$(metrics_pve_state)" missing "level basic, nothing set → missing"
PVE_JSON="$(jq -nc --arg h "$(_ms_pve_headers)" '{type:"opentelemetry", server:"logging.mgmt.internal", port:3120, "otel-headers":$h}')"
SAMPLER_SUM="$(_ms_sampler_conf | sha256sum | cut -d' ' -f1)"
eq "$(metrics_pve_state)" in-sync "set as wanted → in-sync"
PVE_JSON="$(jq -c '.port = 3101' <<<"${PVE_JSON}")"
eq "$(metrics_pve_state)" stale "another port → stale"
PVE_JSON="$(jq -c '.port = 3120' <<<"${PVE_JSON}")"; SAMPLER_SUM="x"
eq "$(metrics_pve_state)" stale "the sampler's file differs → stale"
echo '{"performance":{"level":"off"}}' > "${CONFIG_DIR}/site.json"
eq "$(metrics_pve_state)" unwanted "level off, still set → unwanted"
PVE_JSON="" SAMPLER_SUM=""
eq "$(metrics_pve_state)" absent "level off, nothing set → absent"
# shellcheck disable=SC2034  # read by metrics_pve_state
METRICS_NODE_SSH=false
eq "$(metrics_pve_state)" unknown "no node answers → unknown"
# The header the cluster sends is basic auth of the cluster's own credential.
echo '{}' > "${CONFIG_DIR}/site.json"
h="$(_ms_pve_headers | base64 -d | jq -r '.Authorization' | sed 's/^Basic //' | base64 -d)"
eq "${h}" "pvecluster:$(cat "${LOG_SHIPPING_CRED_DIR}/pvecluster")" "the cluster pushes with its credential from the store"
# PBS's InfluxDB token line, for nginx's map.
eq "$(_ms_influx_map)" "\"Token backup:$(cat "${LOG_SHIPPING_CRED_DIR}/backup")\" \"backup\";" "the PBS token maps to its instance"


# ── the PBS target: where it runs, its trust, an untrusted CA named ──
echo '{}' > "${CONFIG_DIR}/site.json"
echo '{"moduleSource":"foundation/backup","kind":"application","placementState":"node","node":"tappaas2"}' > "${CONFIG_DIR}/backup.json"
eq "$(_ms_pbs_host)" tappaas2.mgmt.internal "a PBS on a node: by its mgmt name"
echo '{"moduleSource":"foundation/backup","kind":"application","placementState":"node","node":"pbsbox"}' > "${CONFIG_DIR}/backup.json"
echo '{"kind":"machine","address":"10.0.0.40"}' > "${CONFIG_DIR}/pbsbox.json"
eq "$(_ms_pbs_host)" 10.0.0.40 "a PBS on a machine: by its recorded address"
echo '{"kind":"machine","address":"10.0.0.40; rm -rf /"}' > "${CONFIG_DIR}/pbsbox.json"
eq "$(_ms_pbs_host)" pbsbox.mgmt.internal "an address that is not one is not used"
echo '{"kind":"machine","address":"10.0.0.40"}' > "${CONFIG_DIR}/pbsbox.json"
PBS_SET_RC=0 VERIFY=19
apply_site_ca_debian() { echo "$1 $2" > "${T}/trusted"; return 1; }
fake_pbs() { # the PBS host: the api set/create, or the TLS probe
    local cmd="${*: -1}"
    [[ "${cmd}" == *ssl_verify_result* ]] && { printf '%s' "${VERIFY}"; return 0; }
    cat >/dev/null; return "${PBS_SET_RC}"
}
METRICS_NODE_SSH=fake_pbs
out="$(apply_metrics_pbs 2>&1)"; rc=$?
eq "${rc}" 0 "PBS set: rc 0"
eq "$(cat "${T}/trusted")" "10.0.0.40 root" "the site's CAs go on the PBS host first, as root"
PBS_SET_RC=1
out="$(apply_metrics_pbs 2>&1)"; rc=$?
eq "${rc}" 1 "PBS refuses the server: rc 1"
if [[ "${out}" == *"does not trust the metrics store's certificate (TLS verify result 19)"* ]]; then ok; else no "an untrusted CA is named (got '${out}')"; fi
VERIFY=0
out="$(apply_metrics_pbs 2>&1)"
if [[ "${out}" != *"does not trust"* ]]; then ok; else no "a trusted CA is not blamed for another failure"; fi
eq "$(metrics_tls_verify 10.0.0.40)" 0 "the probe passes curl's verify result on"
PBS_SET_RC=0; rm -f "${T}/trusted"
echo '{"moduleSource":"foundation/backup","kind":"application","placementState":"external","node":"pbsbox"}' > "${CONFIG_DIR}/backup.json"
out="$(apply_metrics_pbs 2>&1)"; rc=$?
eq "${rc}:$(cat "${T}/trusted" 2>/dev/null)" "0:" "an external PBS: nothing is touched on it"
if [[ "${out}" == *"managed outside TAPPaaS"* ]]; then ok; else no "an external PBS is said to be its owner's (got '${out}')"; fi
eq "$(metrics_pbs_state)" absent "an external PBS: its target reads absent"
rm -f "${CONFIG_DIR}/backup.json" "${CONFIG_DIR}/pbsbox.json"
unset -f apply_site_ca_debian
METRICS_NODE_SSH=false

# ── the cascade (P2) ─────────────────────────────────────────────────
mkdir -p "${CONFIG_DIR}/environments"
echo '{"size":"medium"}' > "${CONFIG_DIR}/site.json"
echo '{"name":"rossen"}' > "${CONFIG_DIR}/environments/rossen.json"
echo '{"kind":"vm","vmname":"web","environment":"rossen","zone0":"srv"}' > "${CONFIG_DIR}/web.json"
eff(){ metrics_effective web | jq -r "$1"; }
eq "$(eff '.level + " " + .source')" "service site (by size)" "nothing set: the site's default by size"
echo '{"size":"medium","performance":{"level":"off"}}' > "${CONFIG_DIR}/site.json"
eq "$(eff '.level + " " + .source')" "off site" "the site's level"
echo '{"name":"rossen","performance":{"level":"service","resolution":"fine"}}' > "${CONFIG_DIR}/environments/rossen.json"
eq "$(eff '.level + " " + .source + " " + .resolution')" "service environment rossen fine" "an environment overrides the site"
echo '{"kind":"vm","vmname":"web","environment":"rossen","performance":{"level":"basic"}}' > "${CONFIG_DIR}/web.json"
eq "$(eff '.level + " " + .source + " " + .resolution')" "basic module fine" "a module overrides its environment; its resolution inherits"
echo '{"kind":"vm","vmname":"web","environment":"rossen","performance":{"level":"trace"}}' > "${CONFIG_DIR}/web.json"
eq "$(eff .level)" service "a module record saying trace reads as service"
now_plus(){ date -u -d "@$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
jq -n --arg u "$(now_plus 3600)" '{investigations: [{module: "web", level: "trace", resolution: "fine", ended: null, until: $u}], history: []}' > "${CONFIG_DIR}/performance-raises.json"
eq "$(eff '.level + " " + .from + " " + (.raise.until != null | tostring)')" "trace service true" "an active raise wins and keeps where it came from"
jq -n --arg u "$(now_plus -60)" '{investigations: [{module: "web", level: "trace", ended: null, until: $u}], history: []}' > "${CONFIG_DIR}/performance-raises.json"
eq "$(eff '.level + " " + (.raise == null | tostring)')" "service true" "a raise past its time counts for nothing"
rm -f "${CONFIG_DIR}/performance-raises.json"
echo '{"kind":"lxc","vmname":"ct1","environment":"rossen"}' > "${CONFIG_DIR}/ct1.json"
eq "$(metrics_class_of ct1)/$(metrics_class_of web)" "lxc/guest" "a container's class"

# ── the guest pipeline ───────────────────────────────────────────────
R="${T}/perf.alloy"
render_metrics_alloy web off normal guest > "${R}"
grep -q '^declare "pipeline" { argument "off" { optional = true } }$' "${R}" && ! grep -q exporter "${R}" && ok || no "level off is not an empty pipeline"
render_metrics_alloy web basic normal guest > "${R}"
grep -q 'scrape_interval = "60s"' "${R}" && grep -q 'username = "web"' "${R}" && grep -q 'endpoint = "https://logging.mgmt.internal:3120"' "${R}" && ok || no "basic: interval, username or endpoint wrong"
grep -q 'node_netstat' "${R}" && no "basic carries the service keep-list" || ok
grep -q 'CREDENTIALS_DIRECTORY' "${R}" && ! grep -qiE 'password *= *"' "${R}" && ok || no "the push secret is not read from the credential"
[[ "$(tr -cd '{' < "${R}" | wc -c)" -eq "$(tr -cd '}' < "${R}" | wc -c)" ]] && ok || no "basic pipeline braces do not balance"
render_metrics_alloy web service fine lxc > "${R}"
grep -q 'scrape_interval = "15s"' "${R}" && grep -q 'node_netstat' "${R}" && grep -q '"netstat"' "${R}" && ok || no "service/fine: interval or keep-list wrong"
grep -q 'regex         = "node_pressure_.\*|node_boot_time_seconds"' "${R}" && ok || no "a container keeps its node's pressure"
grep -q 'level service' <<<"$(render_metrics_alloy web trace normal guest)" && ok || no "trace does not render as service"
render_metrics_alloy 'bad host' basic normal guest >/dev/null 2>&1 && no "a bad host was rendered" || ok
render_metrics_alloy web loud normal guest >/dev/null 2>&1 && no "a bad level was rendered" || ok
# The rendered file follows the cascade and switches off with the store.
echo '{"size":"medium"}' > "${CONFIG_DIR}/site.json"
echo '{"kind":"vm","vmname":"web","environment":"rossen","performance":{"level":"service"}}' > "${CONFIG_DIR}/web.json"
grep -q 'level service, resolution fine' <<<"$(metrics_guest_render web)" && ok || no "the render does not follow the cascade"
mv "${CONFIG_DIR}/logging.json" "${CONFIG_DIR}/logging.json.x"
grep -q 'level off' <<<"$(metrics_guest_render web)" && ok || no "without logging the guest renders a pipeline"
mv "${CONFIG_DIR}/logging.json.x" "${CONFIG_DIR}/logging.json"
metrics_purge not-an-id 2>/dev/null && no "purge took something that is not a CI id" || ok


# ── traces (P6) ──────────────────────────────────────────────────────
# The spans' identity: the sender's identity attributes go first, then each
# host's CI from tappaas.host; nothing that is not a plain name or id.
render_metrics_identity "${map}" > "${T}/idt.alloy"
TR="$(sed -n '/^declare "stamp_traces"/,$p' "${T}/idt.alloy")"
grep -q 'otelcol.processor.transform "stamp"' <<<"${TR}" && grep -q 'export "input"' <<<"${TR}" && ok || no "no stamp_traces declare"
[[ "$(grep -n 'delete_key(attributes, "tappaas.ci.id")' <<<"${TR}" | cut -d: -f1)" -lt "$(grep -n "set(attributes\[\"tappaas.ci.id\"\]" <<<"${TR}" | head -1 | cut -d: -f1)" ]] \
    && ok || no "the sender's tappaas.ci.id is not deleted before the stamp"
grep -qF "set(attributes[\"tappaas.ci.id\"], \"${N1}\") where attributes[\"tappaas.host\"] == \"tappaas1\"" <<<"${TR}" && ok || no "tappaas1's spans are not stamped"
grep -qF "set(attributes[\"service.namespace\"], \"mgmt\") where attributes[\"tappaas.host\"] == \"backup\"" <<<"${TR}" && ok || no "the namespace is not set on spans"
grep -q 'evil\|nocid' <<<"${TR}" && no "an unsafe host reached the span statements" || ok
grep -q 'set(attributes\["service.name"\]' <<<"${TR}" && no "service.name is overwritten (it is the sender's software)" || ok
[[ "$(tr -cd '{' <<<"${TR}" | wc -c)" -eq "$(tr -cd '}' <<<"${TR}" | wc -c)" ]] && ok || no "stamp_traces braces do not balance"
# Which CIs are traced, and what the logging VM should run.
now_plus2(){ date -u -d "@$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
echo '{"vmname":"logging"}' > "${CONFIG_DIR}/logging.json"
rm -f "${CONFIG_DIR}/performance-raises.json"
eq "$(_ms_traces_wanted)" "tempo=off grafana=off" "no raise: Tempo and the senders off"
jq -n --arg u "$(now_plus2 900)" --arg p "$(now_plus2 -60)" '{investigations: [
    {module: "identity", ci: {name: "identity"}, level: "trace", ended: null, until: $u},
    {module: "web", ci: {name: "web"}, level: "service", ended: null, until: $u},
    {module: "old", ci: {name: "old"}, level: "trace", ended: null, until: $p}], history: []}' > "${CONFIG_DIR}/performance-raises.json"
eq "$(metrics_traced_modules | tr '\n' ' ')" "identity " "only an active raise to trace counts"
eq "$(_ms_traces_wanted)" "tempo=on grafana=off" "a trace raise starts Tempo; Grafana only for the logging CI"
jq --arg u "$(now_plus2 900)" '.investigations += [{module: "logging", ci: {name: "logging"}, level: "trace", ended: null, until: $u}]' \
    "${CONFIG_DIR}/performance-raises.json" > "${T}/r.json" && mv "${T}/r.json" "${CONFIG_DIR}/performance-raises.json"
eq "$(_ms_traces_wanted)" "tempo=on grafana=on" "a trace raise on the logging CI switches Grafana's spans on"
mv "${CONFIG_DIR}/logging.json" "${CONFIG_DIR}/logging.json.x"
eq "$(_ms_traces_wanted)" "tempo=off grafana=off" "without logging nothing runs"
mv "${CONFIG_DIR}/logging.json.x" "${CONFIG_DIR}/logging.json"
rm -f "${CONFIG_DIR}/performance-raises.json"

# ── the annotation credential (ADR-046 D4.2) ─────────────────────────
# Grafana faked: what it answers the kept token, its service accounts and
# tokens as files, every admin call logged.
METRICS_ANNOTATIONS_TOKEN_FILE="${T}/grafana-annotations-token"
G="${T}/grafana"; mkdir -p "${G}"
_ms_annotations_token_code() { cat "${G}/code"; }
_ms_grafana_admin() {
    local body; body="$(cat)"; echo "$2 $3 ${body}" >> "${G}/calls"
    case "$2 $3" in
        "GET /api/serviceaccounts/search"*) [[ -f "${G}/sa" ]] && echo '{"serviceAccounts":[{"id":7,"name":"tappaas-annotations"}]}' || echo '{"serviceAccounts":[]}' ;;
        "POST /api/serviceaccounts") touch "${G}/sa"; echo '{"id":7}' ;;
        "GET /api/serviceaccounts/7/tokens") echo '[{"id":1},{"id":2}]' ;;
        "DELETE /api/serviceaccounts/7/tokens/"*) echo '{}' ;;
        "POST /api/serviceaccounts/7/tokens") echo '{"key":"glsa_new"}' ;;
    esac
}
echo 200 > "${G}/code"; echo glsa_old > "${METRICS_ANNOTATIONS_TOKEN_FILE}"
eq "$(metrics_annotations_credential)" kept "a token Grafana takes is kept"
[[ ! -f "${G}/calls" ]] && ok || no "a kept token asks nothing of Grafana's admin"
echo 401 > "${G}/code"
eq "$(metrics_annotations_credential)" made "a refused token is replaced"
eq "$(cat "${METRICS_ANNOTATIONS_TOKEN_FILE}")" glsa_new "the new token is kept"
eq "$(stat -c %a "${METRICS_ANNOTATIONS_TOKEN_FILE}" 2>/dev/null || stat -f %Lp "${METRICS_ANNOTATIONS_TOKEN_FILE}")" 600 "only tappaas reads it"
grep -q '^POST /api/serviceaccounts {"name":"tappaas-annotations","role":"Editor","isDisabled":false}$' "${G}/calls" && ok \
    || no "the account is made with role Editor, no more"
eq "$(grep -c '^DELETE /api/serviceaccounts/7/tokens/' "${G}/calls")" 2 "the account's old tokens are deleted"
: > "${G}/calls"
eq "$(metrics_annotations_credential)" made "a second refusal makes a token again"
grep -q '^POST /api/serviceaccounts ' "${G}/calls" && no "an existing account is made again" || ok
echo "" > "${G}/code"
metrics_annotations_credential >/dev/null 2>&1 && no "a Grafana that does not answer is a failure" || ok
eq "$(cat "${METRICS_ANNOTATIONS_TOKEN_FILE}")" glsa_new "and the kept token stays"
mv "${CONFIG_DIR}/logging.json" "${CONFIG_DIR}/logging.json.x"
eq "$(metrics_annotations_credential)" "" "without logging nothing is made"
mv "${CONFIG_DIR}/logging.json.x" "${CONFIG_DIR}/logging.json"

echo "Results: ${pass} passed, ${fail} failed"
[[ ${fail} -eq 0 ]]
