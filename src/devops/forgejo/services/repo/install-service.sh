#!/usr/bin/env bash
#
# TAPPaaS Forgejo Repo Service — Install
#
# Gives a consuming module a Forgejo repository its content lives in, and lets
# the consumer's VM read it:
#
#   - the repository websites/<consumer vmname>, private, created on the first
#     install with a starter index.md (never overwritten after that);
#   - a read-only deploy key: the key pair is made on the consumer's VM
#     (/etc/secrets/forgejo-repo.key), only its public half leaves it;
#   - /etc/secrets/forgejo-repo.env (REPO_SSH_URL, REPO_WEB_URL, REPO_BRANCH)
#     and /etc/secrets/forgejo-repo.known_hosts (Forgejo's host key) on the
#     consumer's VM;
#   - write access for the people in the consumer's repoEditors field, and write
#     deploy keys for the pipelines in its repoPushKeys field, and a push user with
#     a token for a pipeline that pushes over HTTPS (repoPushUser).
#
# The repository and the organisation belong to the local Forgejo user the
# forgejo services act as (service-lib.sh). The consumer pulls over SSH
# (pinhole.json: TCP 22 from the consumer to Forgejo).
#
# Idempotent. Called by install-module.sh / update-module.sh when a module
# declares dependsOn ["forgejo:repo"].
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
mapfile -t EDITORS < <(jq -r '.config["forgejo:repo"].repoEditors // [] | .[]' "${CONSUMING_JSON}")

ORG="websites"
REPO="${CONSUMING_VMNAME}"
KEY_TITLE="tappaas-${CONSUMING_VMNAME}"

debug "forgejo:repo install-service: wiring ${CONSUMING_MODULE}"
debug "  repository: ${ORG}/${REPO} on ${FORGEJO_HOST}   consumer: ${CONSUMING_HOST}"

if [[ "${DRY_RUN}" -eq 1 ]]; then
    info "  ${YW}[dry-run]${CL} would ensure ${ORG}/${REPO}, a read-only deploy key from ${CONSUMING_HOST}, and /etc/secrets/forgejo-repo.* there"
    exit 0
fi

fsvc_wait
fsvc_token

# ── Organisation and repository ───────────────────────────────────────────────
if ! fsvc_api GET "/orgs/${ORG}" >/dev/null 2>&1; then
    fsvc_api POST /orgs "$(jq -nc --arg o "${ORG}" '{username: $o, full_name: "Websites", visibility: "private",
        description: "Content of the sites TAPPaaS publishes"}')" >/dev/null \
        || die "could not create the organisation ${ORG}"
    info "  ${GN}✓${CL} organisation ${ORG} created"
fi
if REPO_JSON="$(fsvc_api GET "/repos/${ORG}/${REPO}" 2>/dev/null)"; then
    debug "  repository ${ORG}/${REPO} exists"
else
    REPO_JSON="$(fsvc_api POST "/orgs/${ORG}/repos" "$(jq -nc --arg r "${REPO}" '{name: $r, private: true,
        auto_init: false, default_branch: "main", description: "Website content: Markdown pages, served as HTML"}')")" \
        || die "could not create ${ORG}/${REPO}"
    STARTER="$(printf '%s\n' '---' 'title: Welcome' '---' '' '# Welcome' '' \
        'This page is `index.md` in this site'"'"'s Forgejo repository. Edit it, commit, and the site shows the' \
        'new text within a minute. Every `.md` file is a page: `about.md` is `/about`.' | base64 -w0)"
    fsvc_api POST "/repos/${ORG}/${REPO}/contents/index.md" "$(jq -nc --arg c "${STARTER}" \
        '{content: $c, message: "Starter page", branch: "main"}')" >/dev/null \
        || die "could not write the starter page into ${ORG}/${REPO}"
    REPO_JSON="$(fsvc_api GET "/repos/${ORG}/${REPO}")"
    info "  ${GN}✓${CL} repository ${ORG}/${REPO} created with a starter page"
fi
SSH_URL="$(jq -r '.ssh_url' <<<"${REPO_JSON}")"
WEB_URL="$(jq -r '.html_url' <<<"${REPO_JSON}")"
BRANCH="$(jq -r '.default_branch // "main"' <<<"${REPO_JSON}")"

# ── The consumer's deploy key ─────────────────────────────────────────────────
PUBKEY="$(consumer_run <<EOSH
set -euo pipefail
[ -d /etc/secrets ] || sudo install -d -m 700 /etc/secrets
sudo test -s /etc/secrets/forgejo-repo.key || sudo ssh-keygen -q -t ed25519 -N '' -C '${KEY_TITLE}' -f /etc/secrets/forgejo-repo.key
sudo chmod 600 /etc/secrets/forgejo-repo.key
sudo cat /etc/secrets/forgejo-repo.key.pub
EOSH
)" || die "could not read or make the deploy key on ${CONSUMING_HOST}"
PUBKEY_BARE="$(awk '{print $1" "$2}' <<<"${PUBKEY}")"
KEYS="$(fsvc_api GET "/repos/${ORG}/${REPO}/keys")" || die "could not list the deploy keys of ${ORG}/${REPO}"
if [[ "$(jq -r --arg t "${KEY_TITLE}" --arg k "${PUBKEY_BARE}" \
        '[.[] | select(.title == $t and (.key | split(" ") | .[0:2] | join(" ")) == $k and .read_only)] | length' <<<"${KEYS}")" == "0" ]]; then
    for id in $(jq -r --arg t "${KEY_TITLE}" '.[] | select(.title == $t) | .id' <<<"${KEYS}"); do
        fsvc_api DELETE "/repos/${ORG}/${REPO}/keys/${id}" >/dev/null || true
    done
    fsvc_api POST "/repos/${ORG}/${REPO}/keys" "$(jq -nc --arg t "${KEY_TITLE}" --arg k "${PUBKEY_BARE}" \
        '{title: $t, key: $k, read_only: true}')" >/dev/null || die "could not add the deploy key to ${ORG}/${REPO}"
    info "  ${GN}✓${CL} read-only deploy key ${KEY_TITLE} added"
else
    debug "  read-only deploy key ${KEY_TITLE} in place"
fi

# ── Editors ───────────────────────────────────────────────────────────────────
for who in "${EDITORS[@]}"; do
    if ! fsvc_api GET "/users/${who}" >/dev/null 2>&1; then
        warn "  ${who} has no Forgejo account yet (signs in once with Authentik first) — added on a later update"
        continue
    fi
    fsvc_api PUT "/repos/${ORG}/${REPO}/collaborators/${who}" '{"permission":"write"}' >/dev/null \
        && debug "  ${who} may edit ${ORG}/${REPO}" || warn "  could not add ${who} to ${ORG}/${REPO}"
done

# ── Push keys (repoPushKeys): write deploy keys for a pipeline ────────────────
# The public halves of SSH keys a pipeline (a Woodpecker secret, say) pushes the
# content with. Each becomes a write deploy key titled tappaas-push-<hash>; a key
# no longer listed is removed, so taking it out of the field revokes it.
mapfile -t PUSH_KEYS < <(jq -r '.config["forgejo:repo"].repoPushKeys // [] | .[]' "${CONSUMING_JSON}")
declare -a WANT_TITLES=()
KEYS="$(fsvc_api GET "/repos/${ORG}/${REPO}/keys")" || die "could not list the deploy keys of ${ORG}/${REPO}"
for k in "${PUSH_KEYS[@]+"${PUSH_KEYS[@]}"}"; do
    bare="$(awk '{print $1" "$2}' <<<"${k}")"
    [[ "${bare}" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))\ [A-Za-z0-9+/]+=*$ ]] \
        || die "repoPushKeys: '${k:0:40}...' is not an SSH public key"
    title="tappaas-push-$(printf '%s' "${bare}" | sha256sum | cut -c1-12)"
    WANT_TITLES+=("${title}")
    if [[ "$(jq -r --arg t "${title}" '[.[] | select(.title == $t and (.read_only | not))] | length' <<<"${KEYS}")" == "0" ]]; then
        fsvc_api POST "/repos/${ORG}/${REPO}/keys" "$(jq -nc --arg t "${title}" --arg k "${bare}" \
            '{title: $t, key: $k, read_only: false}')" >/dev/null || die "could not add the push key ${title} to ${ORG}/${REPO}"
        info "  ${GN}✓${CL} push key ${title} may write to ${ORG}/${REPO}"
    else
        debug "  push key ${title} in place"
    fi
done
WANT_JSON="$(printf '%s\n' "${WANT_TITLES[@]+"${WANT_TITLES[@]}"}" | jq -R 'select(length > 0)' | jq -sc .)"
for id in $(jq -r --argjson w "${WANT_JSON}" \
        '.[] | select(.title | startswith("tappaas-push-")) | select(.title as $t | $w | index($t) | not) | .id' <<<"${KEYS}"); do
    fsvc_api DELETE "/repos/${ORG}/${REPO}/keys/${id}" >/dev/null || warn "  could not remove push key ${id} from ${ORG}/${REPO}"
    info "  push key ${id} removed from ${ORG}/${REPO} (no longer in repoPushKeys)"
done

# ── Push user (repoPushUser): a bot that pushes over HTTPS ───────────────────
# For a pipeline that reaches Forgejo only through the proxy (Woodpecker's
# pipelines do): a local Forgejo user push-<vmname>, restricted (it sees only what
# it is given), a write collaborator on this one repository, and an access token
# (write:repository) kept on the mothership for the pipeline's secret. Turning the
# field off deletes the user, which revokes the token.
PUSH_USER="push-${CONSUMING_VMNAME}"
PUSH_TOKEN_FILE="/home/tappaas/secrets/forgejo-push.${CONSUMING_MODULE}.token"
PUSH_USER_ON="$(jq -r '.config["forgejo:repo"].repoPushUser // false' "${CONSUMING_JSON}")"
push_user_exists() { fsvc_api GET "/users/${PUSH_USER}" >/dev/null 2>&1; }
if [[ "${PUSH_USER_ON}" == "true" ]]; then
    if ! push_user_exists; then
        forgejo_run <<EOSH >/dev/null || die "could not create the Forgejo user ${PUSH_USER}"
set -euo pipefail
args=(--username '${PUSH_USER}' --email '${PUSH_USER}@tappaas.invalid' --fullname 'Pipeline push for ${ORG}/${REPO}' --random-password --must-change-password=false)
sudo forgejo-admin admin user create "\${args[@]}" --restricted 2>/dev/null || sudo forgejo-admin admin user create "\${args[@]}"
EOSH
        info "  ${GN}✓${CL} Forgejo user ${PUSH_USER} created (restricted)"
    fi
    fsvc_api PUT "/repos/${ORG}/${REPO}/collaborators/${PUSH_USER}" '{"permission":"write"}' >/dev/null \
        || die "could not give ${PUSH_USER} write access to ${ORG}/${REPO}"
    # Kept while it still may push here (a write:repository token cannot read /user).
    _ptok=""; [[ -s "${PUSH_TOKEN_FILE}" ]] && _ptok="$(cat "${PUSH_TOKEN_FILE}")"
    if [[ -z "${_ptok}" ]] || [[ "$(curl -s --max-time 15 -H "Authorization: token ${_ptok}" "${API}/repos/${ORG}/${REPO}" | jq -r '.permissions.push // false' 2>/dev/null)" != "true" ]]; then
        _ptok="$(forgejo_run <<EOSH
sudo forgejo-admin admin user generate-access-token --username '${PUSH_USER}' --token-name "push-\$(date +%s)" --scopes 'write:repository' --raw
EOSH
)" || die "could not make the push token of ${PUSH_USER}"
        [[ -n "${_ptok}" ]] || die "Forgejo returned an empty token for ${PUSH_USER}"
        install -d -m 0700 "$(dirname "${PUSH_TOKEN_FILE}")"
        ( umask 077; printf '%s' "${_ptok}" > "${PUSH_TOKEN_FILE}" )
        info "  ${GN}✓${CL} push token of ${PUSH_USER} written to ${PUSH_TOKEN_FILE} (for the pipeline's secret)"
    else
        debug "  push user ${PUSH_USER} and its token in place"
    fi
    unset _ptok
elif push_user_exists; then
    forgejo_run <<EOSH >/dev/null || warn "  could not delete the Forgejo user ${PUSH_USER}"
sudo forgejo-admin admin user delete --username '${PUSH_USER}'
EOSH
    rm -f "${PUSH_TOKEN_FILE}"
    info "  push user ${PUSH_USER} deleted (repoPushUser is off): its token no longer works"
fi

# ── What the consumer needs to pull ──────────────────────────────────────────
SSH_HOST="$(sed -E 's/^[^@]+@([^:/]+).*/\1/' <<<"${SSH_URL}")"
HOSTKEY="$(forgejo_run <<'EOSH'
cat /etc/ssh/ssh_host_ed25519_key.pub
EOSH
)" || die "could not read Forgejo's host key"
consumer_run <<EOSH || die "could not write /etc/secrets/forgejo-repo.env on ${CONSUMING_HOST}"
set -euo pipefail
write() { local t; t=\$(sudo mktemp /etc/secrets/.forgejo-repo.XXXXXX); printf '%s\n' "\$2" | sudo tee "\$t" >/dev/null; sudo chmod 600 "\$t"
          if sudo cmp -s "\$t" "\$1"; then sudo rm -f "\$t"; else sudo mv -f "\$t" "\$1"; fi; }
write /etc/secrets/forgejo-repo.known_hosts '${SSH_HOST} $(awk '{print $1" "$2}' <<<"${HOSTKEY}")'
write /etc/secrets/forgejo-repo.env 'REPO_SSH_URL=${SSH_URL}
REPO_WEB_URL=${WEB_URL}
REPO_BRANCH=${BRANCH}'
EOSH
debug "  /etc/secrets/forgejo-repo.env on ${CONSUMING_HOST}"

info "  ${GN}✓${CL} forgejo:repo wired for ${CONSUMING_MODULE}: ${ORG}/${REPO}, read-only deploy key${EDITORS[*]:+, editors ${EDITORS[*]}}${PUSH_KEYS[*]:+, ${#PUSH_KEYS[@]} push key(s)}$([[ "${PUSH_USER_ON}" == "true" ]] && echo ", push user ${PUSH_USER}")"
install_note "    Repository : ${WEB_URL}"
install_note "    Clone      : ${SSH_URL} (read-only from ${CONSUMING_HOST})"
