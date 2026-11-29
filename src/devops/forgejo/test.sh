#!/usr/bin/env bash
#
# forgejo — test
#
# Verifies that the Forgejo VM is running and all key services are reachable.
# Supports TAPPAAS_VMID_OVERRIDE and TAPPAAS_ZONE0_OVERRIDE for multi-instance testing.
#
# Usage: test.sh [vmname]
#
# Exit codes:
#   0  all tests passed
#   1  one or more tests failed
#
set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh" "${1:-forgejo}" 2>/dev/null || true

VMNAME="$(get_config_value 'vmname' "${1:-forgejo}")"
VMID="${TAPPAAS_VMID_OVERRIDE:-$(get_config_value 'vmid')}"
ZONE0NAME="${TAPPAAS_ZONE0_OVERRIDE:-$(get_config_value 'zone0' 'srvWork')}"
VM_HOST="${VMNAME}.${ZONE0NAME}.internal"
SSH_OPTS="-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o BatchMode=yes"

PASS=0; FAIL=0; SKIP=0

pass() { echo "  PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
skip() { echo "  SKIP: $1"; SKIP=$((SKIP+1)); }

echo ""
echo "Forgejo test — ${VMNAME} (VMID: ${VMID}, zone: ${ZONE0NAME})"
echo "─────────────────────────────────────────────────────────────"

# ── Test 1: VM is running ─────────────────────────────────────────────────────
echo ""
echo "[ Infrastructure ]"

if ssh ${SSH_OPTS} "tappaas@${VM_HOST}" true 2>/dev/null; then
    pass "VM is running and SSH is reachable"
else
    fail "VM not reachable via SSH at ${VM_HOST}"
    echo ""
    echo "Results: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
    exit 1
fi

# ── Test 2: Disk usage ────────────────────────────────────────────────────────
DISK_USAGE=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
    "df / --output=pcent | tail -1 | tr -d ' %'" 2>/dev/null || echo "UNKNOWN")
if [[ "${DISK_USAGE}" != "UNKNOWN" && "${DISK_USAGE}" -lt 85 ]]; then
    pass "Disk usage ${DISK_USAGE}% (< 85%)"
else
    fail "Disk usage ${DISK_USAGE}% — check available space"
fi

# ── Test 3: Memory ────────────────────────────────────────────────────────────
MEM_FREE=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
    "awk '/MemAvailable/ {print int(\$2/1024)}' /proc/meminfo" 2>/dev/null || echo "0")
if [[ "${MEM_FREE}" -gt 256 ]]; then
    pass "Memory available: ${MEM_FREE} MB"
else
    fail "Low memory: only ${MEM_FREE} MB available"
fi

# ── Test 4: Forgejo service active ────────────────────────────────────────────
echo ""
echo "[ Forgejo service ]"

SVC_STATUS=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
    "systemctl is-active forgejo 2>/dev/null || echo inactive")
if [[ "${SVC_STATUS}" == "active" ]]; then
    pass "Forgejo systemd service is active"
else
    fail "Forgejo service state: ${SVC_STATUS}"
fi

# ── Test 5: Web UI port 3000 ──────────────────────────────────────────────────
if nc -zv -w 5 "${VM_HOST}" 3000 2>&1 | grep -c "succeeded" >/dev/null; then
    pass "Web UI reachable on TCP 3000"
else
    fail "Web UI NOT reachable on TCP 3000 — check forgejo service and firewall"
fi

# ── Test 6: HTTP response ─────────────────────────────────────────────────────
HTTP_CODE=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
    "curl -s -o /dev/null -w '%{http_code}' http://localhost:3000" 2>/dev/null || echo "000")
if [[ "${HTTP_CODE}" == "200" || "${HTTP_CODE}" == "302" ]]; then
    pass "Forgejo HTTP response: ${HTTP_CODE}"
else
    fail "Forgejo HTTP response: ${HTTP_CODE} (expected 200 or 302)"
fi

# ── Test 7: API health endpoint ───────────────────────────────────────────────
API_RESP=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
    "curl -sf http://localhost:3000/api/healthz 2>/dev/null | grep -o '\"status\"[[:space:]]*:[[:space:]]*\"pass\"' || echo FAIL")
if [[ "${API_RESP}" == *"pass"* ]]; then
    pass "Forgejo API /healthz: pass"
else
    fail "Forgejo API /healthz did not return status:pass (got: ${API_RESP})"
fi

# ── Test 8: SSH port 22 ───────────────────────────────────────────────────────
if nc -zv -w 5 "${VM_HOST}" 22 2>&1 | grep -c "succeeded" >/dev/null; then
    pass "SSH git port 22 reachable"
else
    fail "SSH git port 22 NOT reachable"
fi

# ── Test 9: Repository data directory ────────────────────────────────────────
REPO_DIR=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
    "sudo test -d /var/lib/forgejo/repositories && echo OK || echo MISSING" 2>/dev/null)
if [[ "${REPO_DIR}" == "OK" ]]; then
    pass "Repository data directory exists: /var/lib/forgejo/repositories"
else
    fail "Repository data directory missing: /var/lib/forgejo/repositories"
fi

# ── Test 10: Backup timer scheduled ───────────────────────────────────────────
TIMER_STATE=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
    "systemctl is-active forgejo-backup.timer 2>/dev/null || echo inactive")
if [[ "${TIMER_STATE}" == "active" ]]; then
    pass "Backup timer (forgejo-backup.timer) is active"
else
    fail "Backup timer NOT active: ${TIMER_STATE}"
fi

# ── Test 10b: the last backup run did not fail ───────────────────────────────
# The timer being active says nothing about the job: it ran as a user the VM
# did not have and failed every night (217/USER) while Test 10 passed.
BACKUP_RESULT=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
    "systemctl show forgejo-backup.service -p Result --value 2>/dev/null" 2>/dev/null)
if [[ "${BACKUP_RESULT}" == "success" ]]; then
    pass "Last backup run: success (or none yet)"
else
    fail "Last backup run failed (${BACKUP_RESULT:-unknown}) — journalctl -u forgejo-backup"
fi

# ── Test 11: SSO — the Authentik login source (#282) ──────────────────────────
# With an OIDC client on the VM, Forgejo must hold the "authentik" source and the
# login page must offer it; without one (unpublished), there must be no source.
echo ""
echo "[ SSO ]"
HAS_CLIENT=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
    "sudo grep -q '^OIDC_CLIENT_ID=.' /etc/secrets/forgejo.env 2>/dev/null && echo yes || echo no")
SOURCE=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
    "sudo forgejo-admin admin auth list 2>/dev/null | awk 'NR>1 && \$2==\"authentik\" {print \$4; exit}'" 2>/dev/null)
if [[ "${HAS_CLIENT}" == "yes" ]]; then
    if [[ "${SOURCE}" == "true" ]]; then
        pass "Authentik login source configured and enabled"
    else
        fail "OIDC client present but no enabled 'authentik' source — journalctl -u forgejo-configure-oidc"
    fi
    LOGIN=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "curl -s http://localhost:3000/user/login | grep -c '/user/oauth2/authentik'" 2>/dev/null || echo 0)
    if [[ "${LOGIN}" =~ ^[0-9]+$ && "${LOGIN}" -gt 0 ]]; then
        pass "Login page offers sign-in with Authentik"
    else
        fail "Login page has no Authentik button"
    fi
    ROOT=$(ssh ${SSH_OPTS} "tappaas@${VM_HOST}" \
        "sudo grep -m1 '^ROOT_URL' /var/lib/forgejo/custom/conf/app.ini | sed 's/.*= *//'" 2>/dev/null)
    if [[ "${ROOT}" == https://* ]]; then
        pass "ROOT_URL is the public URL (${ROOT})"
    else
        fail "ROOT_URL is '${ROOT}' — the OAuth callback needs the public https URL"
    fi
else
    if [[ -z "${SOURCE}" ]]; then
        pass "No OIDC client (not published) and no login source — SSO off"
    else
        fail "No OIDC client, but an 'authentik' login source remains"
    fi
fi

# ── Test 12: forge-wide settings (fields.json) ───────────────────────────────
# What the module's fields ask for is what Forgejo does: read the deployed
# values, then ask Forgejo as a visitor who is not signed in, and with the
# tappaas-sites token (kept on the mothership) as a signed-in client would.
echo ""
echo "[ Forge-wide settings ]"
on_vm() { ssh ${SSH_OPTS} "tappaas@${VM_HOST}" "$@"; }
field() { on_vm "jq -r '.$1 | if . == null then \"$2\" else tostring end' /etc/nixos/forgejo.json" 2>/dev/null || echo "$2"; }
EXPLORE="$(field forgejoExploreRequireSignin false)"
VISIBILITY="$(field forgejoDefaultUserVisibility public)"
PASSWORD="$(field forgejoPasswordSignin true)"
TOKEN_FILE="${FSVC_SECRETS_DIR:-${HOME}/secrets}/forgejo-sites.${1:-forgejo}.token"
SITES_TOKEN="$(cat "${TOKEN_FILE}" 2>/dev/null || true)"
# curl on the VM, the credential on stdin (a curl config), never in argv.
anon_code() { on_vm "curl -s -o /dev/null -w '%{http_code}' 'http://localhost:3000$1'" 2>/dev/null || echo 000; }
tok_code() { printf '%s\n' "$1" | on_vm "curl -s -K - -o /dev/null -w '%{http_code}' 'http://localhost:3000$2'" 2>/dev/null || echo 000; }

CODE="$(anon_code /api/v1/users/search)"
if [[ "${EXPLORE}" == true ]]; then
    [[ "${CODE}" == 401 ]] && pass "Account search refused to a visitor (forgejoExploreRequireSignin)" \
        || fail "forgejoExploreRequireSignin is set, but GET /api/v1/users/search answered a visitor ${CODE}"
    CODE="$(anon_code /explore/users)"
    [[ "${CODE}" == 30* ]] && pass "Explore pages send a visitor to sign in (${CODE})" \
        || fail "forgejoExploreRequireSignin is set, but /explore/users answered a visitor ${CODE}"
else
    [[ "${CODE}" == 200 ]] && pass "Account search open to visitors (forgejoExploreRequireSignin off)" \
        || fail "GET /api/v1/users/search answered a visitor ${CODE} (expected 200 with the field off)"
fi

INI_VIS="$(on_vm "sudo sed -n 's/^DEFAULT_USER_VISIBILITY *= *//p' /var/lib/forgejo/custom/conf/app.ini" 2>/dev/null || true)"
[[ "${INI_VIS:-public}" == "${VISIBILITY}" ]] && pass "New accounts are ${VISIBILITY} (forgejoDefaultUserVisibility)" \
    || fail "forgejoDefaultUserVisibility is ${VISIBILITY}, but app.ini says '${INI_VIS:-public}'"

FORM="$(on_vm "curl -s http://localhost:3000/user/login | grep -c 'name=\"password\"' || true" 2>/dev/null || echo 0)"
if [[ "${PASSWORD}" == false ]]; then
    [[ "${FORM}" == 0 ]] && pass "Login page has no password form (forgejoPasswordSignin off)" \
        || fail "forgejoPasswordSignin is off, but the login page still has a password field"
else
    [[ "${FORM}" =~ ^[1-9] ]] && pass "Login page has the password form (forgejoPasswordSignin on)" \
        || fail "forgejoPasswordSignin is on, but the login page has no password field"
fi

# Tokens work whatever the fields say: as a token header, and as the password
# of HTTP basic auth (how git over HTTPS sends one).
if [[ -n "${SITES_TOKEN}" ]]; then
    CODE="$(tok_code "header = \"Authorization: token ${SITES_TOKEN}\"" /api/v1/users/search)"
    [[ "${CODE}" == 200 ]] && pass "A token may search accounts" || fail "GET /api/v1/users/search with the tappaas-sites token: ${CODE}"
    CODE="$(tok_code "user = \"tappaas-sites:${SITES_TOKEN}\"" /api/v1/user)"
    [[ "${CODE}" == 200 ]] && pass "A token works as a basic-auth password" || fail "The tappaas-sites token over basic auth: ${CODE}"
    # A visitor may still clone a public repository (the explore setting must
    # not reach git): the first public repository the token can see.
    PUBLIC_REPO="$(printf '%s\n' "header = \"Authorization: token ${SITES_TOKEN}\"" \
        | on_vm "curl -s -K - 'http://localhost:3000/api/v1/repos/search?limit=50'" 2>/dev/null \
        | jq -r '[.data[]? | select(.private == false and .internal != true and .owner.visibility == "public")][0].full_name // empty' 2>/dev/null || true)"
    if [[ -n "${PUBLIC_REPO}" ]]; then
        on_vm "GIT_TERMINAL_PROMPT=0 git ls-remote 'http://localhost:3000/${PUBLIC_REPO}.git' >/dev/null 2>&1" \
            && pass "A visitor may clone the public repository ${PUBLIC_REPO}" \
            || fail "A visitor cannot clone the public repository ${PUBLIC_REPO}"
    else
        skip "No public repository to try an anonymous clone on"
    fi
else
    skip "No tappaas-sites token (${TOKEN_FILE}) — token and anonymous-clone checks"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo "─────────────────────────────────────────────────────────────"
echo "Results: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
[[ "${FAIL}" -eq 0 ]] || exit 1
