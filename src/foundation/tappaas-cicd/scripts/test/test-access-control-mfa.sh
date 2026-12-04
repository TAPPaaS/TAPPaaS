#!/usr/bin/env bash
#
# test-access-control-mfa.sh — identity:accessControl's gateMfa.
#
# A module with gateMfa true gets a gate that asks for a second factor
# (proxy-app-ensure --mfa); a module without it gets the plain gate, so turning
# the field off sets the default flow back. test-service.sh asks
# authentik-controller app-mfa-check for such a module only.
#
# Tabletop: fixture config dir, a stub authentik-controller that records what it
# is asked, no VM, no Authentik. install-service.sh stops at the Caddy step (no
# OPNsense credentials here); the gate's arguments are sent before that.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FOUNDATION="$(cd "${HERE}/../../.." && pwd)"
AC="${FOUNDATION}/identity/services/accessControl"
[[ -f "${AC}/install-service.sh" ]] || { echo "identity:accessControl not found beside this suite — cannot run here."; exit 77; }
[[ -f "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" ]] || {
    echo "common-install-routines.sh is not installed — cannot run here."; exit 77; }
command -v jq >/dev/null 2>&1 || { echo "jq not found — cannot run here."; exit 77; }

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/ac-mfa.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT INT TERM
mkdir -p "${TMP}/environments" "${TMP}/bin" "${TMP}/home"
cat > "${TMP}/environments/pub.json" <<'EOF'
{ "name": "pub", "displayName": "Published", "ownerOrg": "test",
  "domains": { "primary": "example.test", "dnsMode": "wildcard" } }
EOF
: > "${TMP}/home/.authentik-credentials.txt"
# The stub: every call appended to calls.log; app-mfa-check answers as told.
cat > "${TMP}/bin/authentik-controller" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${TMP}/calls.log"
[[ "\$1" == app-mfa-check ]] && { cat "${TMP}/mfa-answer" 2>/dev/null; exit "\$(cat "${TMP}/mfa-rc" 2>/dev/null || echo 0)"; }
[[ "\$1" == app-bind-groups ]] && echo "bound"
exit 0
EOF
chmod +x "${TMP}/bin/authentik-controller"

write_module() {  # $1 = extra JSON for the identity:accessControl block
    jq -n --argjson ac "$1" '
        { vmname: "console", zone0: "srv", environment: "pub", kind: "vm", vmid: 9999,
          dependsOn: ["network:proxy", "identity:accessControl"],
          config: { "network:proxy": { proxyPort: 9097 },
                    "identity:accessControl": ({ gateGroups: ["{environment}-admins"] } + $ac) } }' \
        > "${TMP}/console.json"
}
install_args() {  # the proxy-app-ensure line the install sent
    : > "${TMP}/calls.log"
    CONFIG_DIR="${TMP}" TAPPAAS_CONFIG="${TMP}" HOME="${TMP}/home" PATH="${TMP}/bin:${PATH}" \
        timeout 45 "${AC}/install-service.sh" console > "${TMP}/out.txt" 2>&1
    grep '^proxy-app-ensure ' "${TMP}/calls.log" || true
}

echo "── install: gateMfa true asks for a second factor ──"
write_module '{"gateMfa": true}'
line="$(install_args)"
[[ -n "${line}" ]] || { bad "install-service never called proxy-app-ensure: $(tail -3 "${TMP}/out.txt")"; }
[[ " ${line} " == *" --mfa "* ]] && ok "proxy-app-ensure gets --mfa" || bad "no --mfa in: ${line}"
[[ "${line}" == *"https://console.example.test"* ]] && ok "for the console's own route" || bad "route not in: ${line}"

echo "── install: no gateMfa, or false, is the plain gate ──"
write_module '{}'
line="$(install_args)"
[[ -n "${line}" && " ${line} " != *" --mfa "* ]] && ok "unset: no --mfa" || bad "unset: ${line:-no call}"
write_module '{"gateMfa": false}'
line="$(install_args)"
[[ -n "${line}" && " ${line} " != *" --mfa "* ]] && ok "false: no --mfa (the default flow comes back)" || bad "false: ${line:-no call}"

echo "── the field ──"
jq -e '.fields.gateMfa.default == false' "${AC}/fields.json" >/dev/null \
    && ok "the field is declared, default off" || bad "gateMfa is not declared default off in fields.json"

echo "── test-service: only a gateMfa module is asked about ──"
grep -q 'app-mfa-check "${GATE_SLUG}"' "${AC}/test-service.sh" \
    && ok "test-service.sh asks app-mfa-check for the gate" || bad "test-service.sh does not call app-mfa-check"
grep -B3 'app-mfa-check' "${AC}/test-service.sh" | grep -c 'gateMfa' >/dev/null \
    && ok "and only when gateMfa is on" || bad "app-mfa-check is not guarded by gateMfa"

echo "── summary: ${PASS} pass, ${FAIL} fail ──"
[[ "${FAIL}" -eq 0 ]]
