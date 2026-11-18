#!/usr/bin/env bash
#
# TAPPaaS Forgejo Issues Service — Install
#
# Lets a consuming module follow the issues of named Forgejo organisations
# (Vikunja mirrors them as tasks):
#
#   - each organisation in the consumer's issueOrgs exists; a missing one is
#     made by tappaas-sites, which then owns it. One a person made needs
#     tappaas-sites in its Owners team: the service says so and skips it;
#   - an organisation webhook (issues, labels, milestones, assignees, pushes,
#     pull requests) to the consumer's relay, http://<consumer>:3457/forgejo,
#     signed with a secret made for it;
#   - /etc/secrets/forgejo-issues.env on the consumer's VM: FORGEJO_URL (Forgejo's
#     own address, http://<forgejo>:3000, which the relay reads from),
#     FORGEJO_TOKEN (a token of tappaas-sites that can only read issues,
#     repositories, organisations and itself), FORGEJO_WEBHOOK_SECRET, FORGEJO_ORGS and
#     LINK_TEAM (the consumer's issueTeam).
#
# The secret and the read token are kept on tappaas-cicd
# (/home/tappaas/secrets/forgejo-issues-<vmname>.env), with the organisations
# that have a webhook, so a webhook for an organisation no longer named goes.
# No organisation named: the webhooks go and so does the consumer's file.
#
# Idempotent. Called by install-module.sh / update-module.sh for a module that
# lists forgejo:issues in integratesWith (only when the site has Forgejo).
#
# Usage: install-service.sh <consuming-module-name> [--dry-run]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
# shellcheck source=../../service-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../service-lib.sh"

DRY_RUN=0
CONSUMING_MODULE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --force) shift ;;   # ADR-020 D8: nothing here needs downtime
        -*) die "unknown option: $1" ;;
        *) if [[ -z "${CONSUMING_MODULE}" ]]; then CONSUMING_MODULE="$1"; shift
           else die "unexpected argument: $1"; fi ;;
    esac
done
[[ -n "${CONSUMING_MODULE}" ]] || die "Usage: $0 <consuming-module-name> [--dry-run]"

fsvc_init "${CONSUMING_MODULE}"
STORE="/home/tappaas/secrets/forgejo-issues-${CONSUMING_VMNAME}.env"
TOKEN_NAME="tappaas-issues-${CONSUMING_VMNAME}"
HOOK_URL="http://${CONSUMING_HOST}:3457/forgejo"
# The fields sit at the top or under config["forgejo:issues"] (both layouts).
CFG="$(normalize_module_config < "${CONSUMING_JSON}")"
mapfile -t ORGS < <(jq -r '.issueOrgs // [] | .[]' <<<"${CFG}")
TEAM="$(jq -r '.issueTeam // ""' <<<"${CFG}")"
for o in "${ORGS[@]}"; do
    [[ "${o}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "issueOrgs: '${o}' is not an organisation name"
done
[[ -z "${TEAM}" || "${TEAM}" =~ ^[A-Za-z0-9_-]+$ ]] || die "issueTeam: '${TEAM}' is not a group name"

debug "forgejo:issues install-service: wiring ${CONSUMING_MODULE}"
debug "  organisations: ${ORGS[*]:-none}   relay: ${HOOK_URL}   team: ${TEAM:-none}"

if [[ "${DRY_RUN}" -eq 1 ]]; then
    info "  ${YW}[dry-run]${CL} would ensure webhooks on ${ORGS[*]:-no organisation} to ${HOOK_URL} and /etc/secrets/forgejo-issues.env on ${CONSUMING_HOST}"
    exit 0
fi

fsvc_wait
fsvc_token
storevar() { [[ -r "${STORE}" ]] || return 0; sed -n "s/^$1=//p" "${STORE}" | tail -1; }

# The webhook of one organisation pointing at this relay, if any: its id.
hook_id() {
    fsvc_api GET "/orgs/$1/hooks?limit=50" 2>/dev/null \
        | jq -r --arg u "${HOOK_URL}" '[.[] | select(.config.url == $u)] | first | .id // empty' 2>/dev/null
}
remove_hooks() {
    local org id
    for org in "$@"; do
        id="$(hook_id "${org}")"
        [[ -n "${id}" ]] || continue
        fsvc_api DELETE "/orgs/${org}/hooks/${id}" >/dev/null \
            && info "  ${GN}✓${CL} webhook on ${org} to ${CONSUMING_VMNAME} removed" \
            || warn "  could not remove the webhook ${id} on ${org}"
    done
}

# ── Organisations no longer named lose their webhook ─────────────────────────
read -ra HAD <<<"$(storevar HOOK_ORGS)"
GONE=()
for o in "${HAD[@]}"; do
    [[ " ${ORGS[*]} " == *" ${o} "* ]] || GONE+=("${o}")
done
[[ ${#GONE[@]} -gt 0 ]] && remove_hooks "${GONE[@]}"

if [[ ${#ORGS[@]} -eq 0 ]]; then
    consumer_run <<<'sudo rm -f /etc/secrets/forgejo-issues.env' >/dev/null 2>&1 || true
    [[ -s "${STORE}" ]] && sed -i 's/^HOOK_ORGS=.*/HOOK_ORGS=/' "${STORE}"
    info "  forgejo:issues: ${CONSUMING_MODULE} names no organisation (issueOrgs) — nothing linked"
    exit 0
fi

# ── The webhook secret and the read token ────────────────────────────────────
SECRET="$(storevar FORGEJO_WEBHOOK_SECRET)"
[[ -n "${SECRET}" ]] || SECRET="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
READ_TOKEN="$(storevar FORGEJO_TOKEN)"
if [[ -z "${READ_TOKEN}" ]] || ! curl -sf --max-time 10 -H "Authorization: token ${READ_TOKEN}" "${API}/user" >/dev/null; then
    # Earlier read tokens of this consumer go first (Forgejo's API deletes a
    # token only with a password, so from its database).
    READ_TOKEN="$(forgejo_run <<EOSH
set -euo pipefail
[ -f /var/lib/forgejo/data/forgejo.db ] && sudo sqlite3 /var/lib/forgejo/data/forgejo.db \
    "delete from access_token where name like '${TOKEN_NAME}-%'" >/dev/null
sudo forgejo-admin admin user generate-access-token --username '${FSVC_USER}' --token-name "${TOKEN_NAME}-\$(date +%s)" \
    --scopes 'read:issue,read:repository,read:organization,read:user' --raw
EOSH
)" || die "could not make the read token ${TOKEN_NAME} on ${FORGEJO_HOST}"
    [[ -n "${READ_TOKEN}" ]] || die "Forgejo returned an empty read token"
    info "  ${GN}✓${CL} read token ${TOKEN_NAME} made"
fi

# ── Each organisation: it exists, and has the webhook ────────────────────────
HOOKED=()
for org in "${ORGS[@]}"; do
    if ! fsvc_api GET "/orgs/${org}" >/dev/null 2>&1; then
        fsvc_api POST /orgs "$(jq -nc --arg o "${org}" '{username: $o, visibility: "private", repo_admin_change_team_access: false}')" >/dev/null \
            || die "could not create the organisation ${org}"
        info "  ${GN}✓${CL} organisation ${org} created (owned by ${FSVC_USER})"
    fi
    if ! fsvc_api GET "/orgs/${org}/hooks?limit=1" >/dev/null 2>&1; then
        warn "  ${org}: ${FSVC_USER} is not an owner — add it to ${org}'s Owners team in Forgejo, then update ${CONSUMING_MODULE}"
        continue
    fi
    BODY="$(jq -nc --arg u "${HOOK_URL}" --arg s "${SECRET}" '{type: "forgejo", active: true, branch_filter: "*",
        config: {url: $u, content_type: "json", secret: $s},
        events: ["issues", "issue_assign", "issue_label", "issue_milestone", "push", "pull_request"]}')"
    ID="$(hook_id "${org}")"
    if [[ -z "${ID}" ]]; then
        fsvc_api POST "/orgs/${org}/hooks" "${BODY}" >/dev/null || die "could not add the webhook on ${org}"
        info "  ${GN}✓${CL} webhook on ${org} to ${CONSUMING_VMNAME}'s relay added"
    else
        # Re-applied every time: the secret cannot be read back to compare.
        fsvc_api PATCH "/orgs/${org}/hooks/${ID}" "$(jq -c 'del(.type)' <<<"${BODY}")" >/dev/null \
            || die "could not update the webhook ${ID} on ${org}"
        debug "  webhook on ${org} in place"
    fi
    HOOKED+=("${org}")
done

install -d -m 0700 "$(dirname "${STORE}")"
( umask 077; printf 'FORGEJO_WEBHOOK_SECRET=%s\nFORGEJO_TOKEN=%s\nHOOK_ORGS=%s\n' \
    "${SECRET}" "${READ_TOKEN}" "${HOOKED[*]}" > "${STORE}" )

# ── What the consumer needs ──────────────────────────────────────────────────
consumer_run <<EOSH || die "could not write /etc/secrets/forgejo-issues.env on ${CONSUMING_HOST}"
set -euo pipefail
[ -d /etc/secrets ] || sudo install -d -m 700 /etc/secrets
t=\$(sudo mktemp /etc/secrets/.forgejo-issues.XXXXXX)
printf 'FORGEJO_URL=%s\nFORGEJO_TOKEN=%s\nFORGEJO_WEBHOOK_SECRET=%s\nFORGEJO_ORGS=%s\nLINK_TEAM=%s\n' \
    'http://${FORGEJO_HOST}:3000' '${READ_TOKEN}' '${SECRET}' '${HOOKED[*]}' '${TEAM}' | sudo tee "\$t" >/dev/null
sudo chmod 600 "\$t"
if sudo cmp -s "\$t" /etc/secrets/forgejo-issues.env; then sudo rm -f "\$t"; else sudo mv -f "\$t" /etc/secrets/forgejo-issues.env; fi
EOSH
debug "  /etc/secrets/forgejo-issues.env on ${CONSUMING_HOST}"

if [[ ${#HOOKED[@]} -gt 0 ]]; then
    info "  ${GN}✓${CL} forgejo:issues wired for ${CONSUMING_MODULE}: issues of ${HOOKED[*]}"
else
    warn "  forgejo:issues: no organisation could be linked for ${CONSUMING_MODULE} (see above)"
fi
