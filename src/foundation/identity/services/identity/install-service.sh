#!/usr/bin/env bash
#
# TAPPaaS Identity Service — Install (ADR-006 Phase 4, issue #56).
#
# Runs when a module declares identity:identity in `dependsOn` (SSO is its login)
# or `integratesWith` (SSO when identity is installed, a local login otherwise,
# #701) — i.e. an app
# with NATIVE OIDC (e.g. Nextcloud user_oidc), as opposed to the header/forward-
# auth path (identity:accessControl). It is the OIDC counterpart of
# accessControl/install-service.sh and does NOT layer forward-auth (never stack
# the two — ADR-006 §4).
#
# Steps (all idempotent):
#   1. If the module opts in (identity.providesAdminRole), ensure the opt-in
#      <module>-admins group exists (group-ensure). The baseline role groups
#      (user/admin/root) are owned + reconciled by identity-manager (run at
#      foundation install and on update); this script no longer ensures them.
#   2. Authentik: oidc-app-ensure — create/update an OAuth2/OpenID Provider +
#      Application for the module; read back client_id/client_secret.
#   3. Access gate: bind the allowed groups to the Application (app-bind-groups)
#      — MANDATORY (Authentik is allow-all without a binding; ADR-006 §5).
#   4. Write OIDC_CLIENT_ID / OIDC_CLIENT_SECRET / OIDC_DISCOVERY_URI into the
#      module VM's secrets env file, and (if declared) restart its configure
#      service so the app registers the provider.
#
# Access gate (ALLOW_GROUPS): the team group `users`, or exactly the module's
# gateGroups when it sets them (bound with --exact). A module that opts into its
# own admin role adds <module>-admins on top.
#
# Module JSON contract (object `identity`, all optional — defaults suit Nextcloud):
#   identity.providesAdminRole   bool   create <module>-admins (default false)
#   identity.oidcRedirectPaths   [str]  callback paths (default ["/apps/user_oidc/code"])
#   identity.scopes              [str]  OIDC scope-mapping names (default openid/email/profile)
#   identity.secretsEnv          str    path on the VM (default /etc/secrets/<base>.env)
#   identity.configureService    str    systemd unit to restart after writing env (default "")
#
# Usage: install-service.sh <effective-module-name> [--dry-run]

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

# Shared Authentik credential bootstrap helper (issue #312).
_IDENTITY_SVC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/ensure-authentik-creds.sh disable=SC1091
. "${_IDENTITY_SVC_DIR}/../../lib/ensure-authentik-creds.sh"
# shellcheck source=../../lib/oidc-consumer.sh disable=SC1091
. "${_IDENTITY_SVC_DIR}/../../lib/oidc-consumer.sh"
# shellcheck source=../../lib/app-tile.sh
. "${_IDENTITY_SVC_DIR}/../../lib/app-tile.sh"

AUTHENTIK_MANAGER="${AUTHENTIK_MANAGER:-authentik-controller}"
DRY_RUN=0

MODULE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        # ADR-020 D8: accepted and ignored. Authentik configuration needs no
        # downtime, so there is nothing to authorize — but update-service.sh
        # execs this script with "$@", so a rejected --force failed every module
        # that dependsOn identity:identity whenever the operator ran
        # `site-manager update --force`.
        --force) shift ;;
        -*) die "unknown option: $1" ;;
        *) if [[ -z "${MODULE}" ]]; then MODULE="$1"; shift; else die "unexpected arg: $1"; fi ;;
    esac
done
[[ -n "${MODULE}" ]] || die "Usage: $0 <effective-module-name> [--dry-run]"

MODULE_JSON="${CONFIG_DIR}/${MODULE}.json"
[[ -f "${MODULE_JSON}" ]] || die "module config not found: ${MODULE_JSON}"
# Load this module's config explicitly (normalized flat) — robust to arg order,
# since common-install-routines only auto-loads $1 which may be a flag.
JSON="$(normalize_module_config < "${MODULE_JSON}")"

VMNAME="$(get_config_value 'vmname' '')"
ZONE0="$(get_config_value 'zone0' '')"
ENVIRONMENT="$(get_config_value 'environment' '')"
# Explicit proxyDomain, else <vmname>.<environment domain> — the Nextcloud
# pattern ("no proxyDomain is hardcoded") and the name network:proxy publishes
# at, so the OIDC redirect URIs match the reverse proxy character for character.
# Taken from the module's own environment, not the default one (#438). The
# predicate lives in the shared lib because test-service.sh must reach the same
# verdict: when they disagreed, a module was registered and then reported as
# drifted (#698).
PROXY_DOMAIN="$(oidc_public_domain "${VMNAME}" "${ENVIRONMENT}" "${JSON}")"
[[ -n "${VMNAME}" && -n "${ZONE0}" ]] \
    || die "module ${MODULE} must set vmname and zone0"

# An environment with no domains.primary is internal-only and legitimate — the
# schema does not require `domains` at all, and `mgmt` is the standard case:
# its modules are reached at <vmname>.<zone>.internal and published nowhere. A
# browser therefore has no URL to be redirected back to, so there is no OIDC
# application to register. network:proxy already skips on exactly this fact
# (#438); identity died on it instead, which failed the whole module update and
# rolled it back — #698, found when `logging` gained identity:identity and the
# scheduled sweep ran it against a site whose mgmt environment has no domain.
# The module's own nix agrees: logging.nix sets `published = proxyDomain != ""`
# and configures no OIDC when it is false.
if [[ -z "${PROXY_DOMAIN}" ]]; then
    warn "Environment '${ENVIRONMENT:-default}' publishes no domain, so '${MODULE}' is reachable only at ${VMNAME}.${ZONE0}.internal"
    warn "  No OIDC redirect URI can exist for it — skipping identity registration (the module keeps its own login)."
    warn "  To give it SSO, publish it: set proxyDomain on the module, or give the environment a domains.primary."
    exit 0
fi

# A public NAME is not a published one (#778): on a per-service site a name with
# no public A record has no route through the proxy and no certificate, so no
# OIDC redirect to it can ever complete. Registering it anyway put a dead tile in
# Authentik's application list (logging on hrossen, 2026-10-06). Same verdict as
# with_public_domain and network:proxy — the ONE resolver (ADR-021): exit 3 is
# "not published". The module keeps its own login; a registration left from
# before is removed. Creating the public record and re-running update gives it SSO.
if oidc_domain_unpublished "${PROXY_DOMAIN}"; then
    warn "${PROXY_DOMAIN} is not published (no public DNS record) — no SSO for '${MODULE}'; it keeps its own login"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        debug "  ${YW}[dry-run]${CL} ${AUTHENTIK_MANAGER} app-delete ${MODULE}"
    else
        ${AUTHENTIK_MANAGER} app-delete "${MODULE}" >/dev/null \
            || warn "  could not remove a previous Authentik registration for '${MODULE}'"
    fi
    exit 0
fi

# identity.* contract (with Nextcloud-friendly defaults).
PROVIDES_ADMIN="$(echo "${JSON}" | jq -r '.identity.providesAdminRole // false')"
ADMIN_CLAIM="$(echo "${JSON}" | jq -r '.identity.adminGroupClaim // empty')"
mapfile -t REDIRECT_PATHS < <(echo "${JSON}" | jq -r '(.identity.oidcRedirectPaths // ["/apps/user_oidc/code"])[]')
mapfile -t OIDC_SCOPES   < <(echo "${JSON}" | jq -r '(.identity.scopes // [])[]')
# identity.launchPath: where Authentik's application list opens the app -- its
# SSO entry point, so a user signed in to Authentik goes straight in instead of
# landing on the app's own login screen. Unset: Authentik's default (front page).
LAUNCH_PATH="$(echo "${JSON}" | jq -r '.identity.launchPath // empty')"
[[ -z "${LAUNCH_PATH}" || "${LAUNCH_PATH}" == /* ]] \
    || die "identity.launchPath must be an absolute path on the module's domain (got '${LAUNCH_PATH}')"

# The base module name (strip the -<environment> suffix) — used for the VM
# secrets path and the module-admin group, so an environment install shares the
# base name. The configure unit defaults to <base>-configure-oidc.service so a
# module needn't declare it (Nextcloud ships nextcloud-configure-oidc.service).
# Restart is best-effort (warns if absent → applies on next rebuild/boot).
# A module that registers the provider itself (e.g. via the app's API, like
# Portainer on a Debian VM) sets configureService to "none" to opt out — there is
# no systemd unit to restart, so the default convention would only warn.
oidc_consumer_paths "${MODULE}" "${ENVIRONMENT}" "${JSON}" \
    || die "identity.secretsEnv / identity.configureService must be a plain absolute path / <name>.service"
MODULE_BASE="${OIDC_MODULE_BASE}"
SECRETS_ENV="${OIDC_SECRETS_ENV}"
CONFIGURE_SERVICE="${OIDC_CONFIGURE_SERVICE}"

SLUG="${MODULE}"                                  # unique per variant
UPSTREAM="${VMNAME}.${ZONE0}.internal"

# The OIDC issuer/discovery lives on the single identity instance, at the
# DEFAULT variant's domain (one Authentik for the whole cluster).
DEFAULT_DOMAIN="$(get_variant_config '' | jq -r '.domain')"
[[ -n "${DEFAULT_DOMAIN}" && "${DEFAULT_DOMAIN}" != "null" ]] || die "default environment domain not set (config/environments/<env>.json)"
DISCOVERY_URI="https://identity.${DEFAULT_DOMAIN}/application/o/${SLUG}/.well-known/openid-configuration"

debug "${BOLD}identity:identity (OIDC): wiring ${BL}${MODULE}${CL}"
debug "  scope '${ENVIRONMENT:-<default>}'  app/slug '${SLUG}'  upstream ${UPSTREAM}"

command -v "${AUTHENTIK_MANAGER%% *}" >/dev/null 2>&1 || [[ -x "${AUTHENTIK_MANAGER}" ]] \
    || die "authentik-controller not available (rebuild opnsense-controller)"
ensure_authentik_credentials

# ── Step 1: access groups (+ opt-in module-admin) ───────────────────────────
# Access is gated by GROUP MEMBERSHIP — Authentik's OIDC groups claim carries the
# user's group memberships, NOT the RBAC roles (admin/user/root are roles, not
# groups; binding them does not gate access). The org membership group is `users`
# (identity-manager creates it; every org member — including the `root` superuser via
# its membership — is in it). So general apps allow `users`. A module that declares
# an admin role ALSO binds its `<module>-admins` membership group (for the app's own
# admin recognition); admins are added to that group by identity-manager. group-ensure
# is an idempotent safety net (no dependency on configuration.json).
# A module that sets gateGroups (the field identity:accessControl declares: who
# may sign in) binds exactly those groups instead of `users` — other group
# bindings on the application go; a user binding (a service account) stays.
mapfile -t GATE_GROUPS < <(echo "${JSON}" | jq -r '(.gateGroups // [])[]')
declare -a ALLOW_GROUPS=("users")
declare -a BIND_EXACT=()
declare -a CLAIM_PAIRS=()
if [[ ${#GATE_GROUPS[@]} -gt 0 ]]; then
    ALLOW_GROUPS=("${GATE_GROUPS[@]}")
    BIND_EXACT=(--exact)
fi
if [[ "${PROVIDES_ADMIN}" == "true" ]]; then
    ADMIN_GROUP="${MODULE_BASE}-admins"
    debug "  module declares an admin role → ensuring group ${ADMIN_GROUP}"
    [[ "${DRY_RUN}" -eq 0 ]] && ${AUTHENTIK_MANAGER} group-ensure "${ADMIN_GROUP}" \
        --attr "tappaas.role=module-admin" --attr "tappaas.module=${MODULE_BASE}" >/dev/null
    ALLOW_GROUPS+=("${ADMIN_GROUP}")
    # adminGroupClaim: members of <module>-admins get this group in the OIDC
    # "groups" claim, and nobody else gets any. For apps that only honour one
    # literal group (Nextcloud: admin), passing every Authentik group through
    # would promote whoever sits in Authentik's own group of that name.
    if [[ -n "${ADMIN_CLAIM}" ]]; then
        [[ "${ADMIN_CLAIM}" =~ ^[A-Za-z0-9_-]+$ && "${ADMIN_GROUP}" =~ ^[A-Za-z0-9_-]+$ ]] \
            || die "identity.adminGroupClaim and the admin group must be plain names (got '${ADMIN_CLAIM}', '${ADMIN_GROUP}')"
        CLAIM_PAIRS+=("${ADMIN_GROUP}=${ADMIN_CLAIM}")
    fi
fi
# publicGroupField: names one of the module's own fields (forgejo:
# forgejoPublicGroup) holding the group of outsiders (identity's publicSignin).
# Set, that group may sign in too, and its members get the group's own name in
# the groups claim, so the app can treat them apart (the forge: restricted).
# The field unset or empty: nothing changes.
PUBLIC_FIELD="$(echo "${JSON}" | jq -r '.identity.publicGroupField // empty')"
PUBLIC_GROUP=""
[[ -n "${PUBLIC_FIELD}" ]] && PUBLIC_GROUP="$(echo "${JSON}" | jq -r --arg f "${PUBLIC_FIELD}" '.[$f] // empty')"
if [[ -n "${PUBLIC_GROUP}" ]]; then
    [[ "${PUBLIC_GROUP}" =~ ^[A-Za-z0-9_-]+$ ]] \
        || die "${PUBLIC_FIELD} must be a plain group name (got '${PUBLIC_GROUP}')"
    case "${PUBLIC_GROUP,,}" in
        users|admin|"${ADMIN_CLAIM,,}"|"${MODULE_BASE}-admins")
            die "${PUBLIC_FIELD} '${PUBLIC_GROUP}' is a members' group; outsiders need a group of their own" ;;
    esac
    ALLOW_GROUPS+=("${PUBLIC_GROUP}")
    CLAIM_PAIRS+=("${PUBLIC_GROUP}=${PUBLIC_GROUP}")
fi
# One groups mapping per instance: for each pair group=claim, members of group get
# claim in the groups claim; nobody gets any other group. Named after the
# instance, not the module: two forges share a module but not their outsiders.
if [[ ${#CLAIM_PAIRS[@]} -gt 0 ]]; then
    CLAIM_MAPPING="TAPPaaS OAuth Mapping: ${MODULE} groups"
    _pairs=""
    for _p in "${CLAIM_PAIRS[@]}"; do
        _pairs+="${_pairs:+, }(\"${_p%%=*}\", \"${_p#*=}\")"
    done
    CLAIM_EXPR="groups = [g.name for g in request.user.groups.all()]
pairs = [${_pairs}]
return {\"groups\": [c for g, c in pairs if g in groups]}"
    debug "  groups claim for ${MODULE_BASE}: ${CLAIM_PAIRS[*]} (${CLAIM_MAPPING})"
    [[ "${DRY_RUN}" -eq 0 ]] && ${AUTHENTIK_MANAGER} scope-mapping-ensure "${CLAIM_MAPPING}" \
        --scope-name groups --expression "${CLAIM_EXPR}" \
        --description "TAPPaaS: ${CLAIM_PAIRS[*]} for ${MODULE_BASE}" >/dev/null
    [[ ${#OIDC_SCOPES[@]} -gt 0 ]] || OIDC_SCOPES=(openid email profile)
    OIDC_SCOPES+=("${CLAIM_MAPPING}")
fi
# teamClaim: the named Authentik groups become teams in the app. Each is ensured,
# and a scope mapping under teamClaim.scope puts {"name","oidcID"} for each of
# them the user is in into teamClaim.claim -- the named groups only, never the
# user's other groups (Vikunja would make every one a team). Named per instance:
# each environment's install may name other groups.
TEAM_SCOPE="$(echo "${JSON}" | jq -r '.identity.teamClaim.scope // empty')"
TEAM_CLAIM="$(echo "${JSON}" | jq -r '.identity.teamClaim.claim // empty')"
mapfile -t TEAM_GROUPS < <(echo "${JSON}" | jq -r '(.identity.teamClaim.groups // [])[]')
if [[ -n "${TEAM_SCOPE}${TEAM_CLAIM}" || ${#TEAM_GROUPS[@]} -gt 0 ]]; then
    [[ "${TEAM_SCOPE}" =~ ^[A-Za-z0-9_-]+$ && "${TEAM_CLAIM}" =~ ^[A-Za-z0-9_-]+$ && ${#TEAM_GROUPS[@]} -gt 0 ]] \
        || die "identity.teamClaim needs a plain scope, a plain claim and at least one group (got '${TEAM_SCOPE}', '${TEAM_CLAIM}', ${#TEAM_GROUPS[@]} group(s))"
    _team_list=""
    for g in "${TEAM_GROUPS[@]}"; do
        [[ "${g}" =~ ^[A-Za-z0-9_-]+$ ]] || die "identity.teamClaim.groups must be plain names (got '${g}')"
        _team_list+="${_team_list:+, }\"${g}\""
        [[ "${DRY_RUN}" -eq 0 ]] && ${AUTHENTIK_MANAGER} group-ensure "${g}" \
            --attr "tappaas.role=team" --attr "tappaas.module=${MODULE_BASE}" >/dev/null
    done
    TEAM_MAPPING="TAPPaaS OAuth Mapping: ${MODULE} teams"
    TEAM_EXPR="teams = [${_team_list}]
groups = [g.name for g in request.user.groups.all()]
return {\"${TEAM_CLAIM}\": [{\"name\": t, \"oidcID\": t} for t in teams if t in groups]}"
    debug "  members of ${TEAM_GROUPS[*]} get their team in '${TEAM_CLAIM}' (scope ${TEAM_SCOPE}, ${TEAM_MAPPING})"
    [[ "${DRY_RUN}" -eq 0 ]] && ${AUTHENTIK_MANAGER} scope-mapping-ensure "${TEAM_MAPPING}" \
        --scope-name "${TEAM_SCOPE}" --expression "${TEAM_EXPR}" \
        --description "TAPPaaS: ${TEAM_GROUPS[*]} -> ${TEAM_CLAIM} for ${MODULE}" >/dev/null
    [[ ${#OIDC_SCOPES[@]} -gt 0 ]] || OIDC_SCOPES=(openid email profile)
    OIDC_SCOPES+=("${TEAM_MAPPING}")
fi
if [[ "${DRY_RUN}" -eq 0 ]]; then
    for g in "${ALLOW_GROUPS[@]}"; do
        ${AUTHENTIK_MANAGER} group-ensure "${g}" >/dev/null 2>&1 \
            || warn "group-ensure ${g} failed; assuming identity-manager already created it"
    done
fi

# ── Step 3: OIDC provider + application ──────────────────────────────────────
declare -a oidc_args=("oidc-app-ensure" "${SLUG}" "--name" "$(app_tile_name "${MODULE}" "${JSON}")" \
    "--icon" "$(app_tile_icon "${MODULE}" "${JSON}")" \
    "--group" "$(app_tile_group "${ENVIRONMENT}")" \
    "--description" "TAPPaaS OIDC for ${MODULE} (ADR-006)" "--show-secret")
for p in "${REDIRECT_PATHS[@]}"; do oidc_args+=("--redirect-uri" "https://${PROXY_DOMAIN}${p}"); done
for s in "${OIDC_SCOPES[@]}"; do oidc_args+=("--scope" "${s}"); done
[[ -n "${LAUNCH_PATH}" ]] && oidc_args+=("--launch-url" "https://${PROXY_DOMAIN}${LAUNCH_PATH}")

if [[ "${DRY_RUN}" -eq 1 ]]; then
    debug "  ${YW}[dry-run]${CL} oidc: ${AUTHENTIK_MANAGER} ${oidc_args[*]}"
    debug "  ${YW}[dry-run]${CL} bind groups: ${ALLOW_GROUPS[*]}"
    debug "  ${YW}[dry-run]${CL} write ${SECRETS_ENV} on ${UPSTREAM} (OIDC_CLIENT_ID/SECRET/DISCOVERY_URI)"
    debug "  ${YW}[dry-run]${CL} discovery: ${DISCOVERY_URI}"
    [[ -n "${CONFIGURE_SERVICE}" ]] && debug "  ${YW}[dry-run]${CL} restart ${CONFIGURE_SERVICE} on ${UPSTREAM}"
    exit 0
fi

debug "  Authentik: ensuring OIDC app/provider '${SLUG}'"
OIDC_OUT="$(${AUTHENTIK_MANAGER} "${oidc_args[@]}")" || die "oidc-app-ensure failed for ${SLUG}"
CLIENT_ID="$(echo "${OIDC_OUT}" | awk -F'client_id=' '/client_id=/{print $2; exit}' | tr -d '[:space:]')"
CLIENT_SECRET="$(echo "${OIDC_OUT}" | awk -F'client_secret=' '/client_secret=/{print $2; exit}' | tr -d '[:space:]')"
[[ -n "${CLIENT_ID}" && -n "${CLIENT_SECRET}" ]] || die "could not read client_id/secret from oidc-app-ensure output"

# ── Step 4: access gate (MANDATORY — allow-all without it) ────────────────────
debug "  Authentik: binding access groups (${ALLOW_GROUPS[*]})"
declare -a bind_args=("app-bind-groups" "${SLUG}" ${BIND_EXACT[@]+"${BIND_EXACT[@]}"})
for g in "${ALLOW_GROUPS[@]}"; do bind_args+=("--group" "${g}"); done
_bind_out="$(${AUTHENTIK_MANAGER} "${bind_args[@]}")" || die "app-bind-groups failed for ${SLUG}"
# "==> app '<slug>': N new group binding(s); M requested" — news only when N > 0.
case "${_bind_out}" in
    *": 0 new group binding"*) debug "  ${_bind_out}" ;;
    *)                         info "  ${_bind_out}" ;;
esac

# ── Step 5: write the OIDC client config onto the module VM ──────────────────
# 5a — verify the discovery URI is reachable from the module VM before writing.
# Writing unreachable OIDC vars causes silent worker crash loops in apps that
# eagerly initialise SSO on startup. Fail here rather than produce a broken
# deployment (issue #369).
# A freshly (re)created or rebuilt VM can come back with a NEW host key under the
# same name; a changed key's stale entry is dropped first so StrictHostKeyChecking=
# accept-new doesn't refuse it. Only a changed one: a valid pin stays, or a check
# running beside this one loses it. Done before the check, not only before the
# write: a refused key made the check fail and blame the firewall (#738).
tappaas_forget_changed_host_key "${UPSTREAM}"
debug "  VM: verifying OIDC discovery URI reachable from ${UPSTREAM}"
_oidc_ok=0 _oidc_rc=0
for _attempt in 1 2 3; do
    _oidc_rc=0
    ssh -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR -o ConnectTimeout=10 "tappaas@${UPSTREAM}" \
        "curl --silent --max-time 10 --output /dev/null --fail '${DISCOVERY_URI}' 2>/dev/null" || _oidc_rc=$?
    if [[ "${_oidc_rc}" -eq 0 ]]; then
        _oidc_ok=1; break
    fi
    [[ "${_attempt}" -lt 3 ]] && { warn "  OIDC check attempt ${_attempt}/3 failed (exit ${_oidc_rc}) — waiting 15 s (network may still be settling after nixos activation)"; sleep 15; }
done
if [[ "${_oidc_ok}" -eq 0 ]]; then
    # ssh's own failure is exit 255; anything else is curl's verdict from the VM.
    if [[ "${_oidc_rc}" -eq 255 ]]; then
        die "cannot ssh to ${UPSTREAM} to check the OIDC discovery URI (ssh exit 255: host down, or its host key changed) — the firewall was not tested"
    fi
    die "OIDC discovery URI unreachable from ${UPSTREAM}: ${DISCOVERY_URI} (curl exit ${_oidc_rc}) — add a firewall rule allowing ${VMNAME} to reach Authentik, then re-run"
fi

# 5b — merge-write: strip any prior OIDC_ lines, append new values. Preserves
# co-managed keys (e.g. LITELLM_MASTER_KEY) that other services write to the
# same secrets file (issue #369).
# Stage through a temp file in the same dir and atomically mv into place: never
# read and truncate the secrets file in one pipeline (a `grep file | tee file`
# race could let tee truncate before grep reads, silently dropping the very
# co-managed keys we mean to preserve). The merge runs in a single `sudo sh -c`.
debug "  VM: merging OIDC vars into ${SECRETS_ENV} on ${UPSTREAM} (mode 600)"
# Two rules for the remote side (#715):
#   - the credentials travel on STDIN. Interpolated into the command they were
#     part of `sudo sh -c '…'`, and sudo logs every command line: the guest's
#     journal held the client secret in clear.
#   - the directory is created only when missing, never re-moded. It is shared,
#     and its mode belongs to the module's own tmpfiles rule (logging.nix makes
#     it 0750 root:grafana); `install -d -m 700` on an existing directory
#     CHANGES it, and Grafana then crash-looped on its admin-password file.
ENV_CONTENT="$(printf 'OIDC_CLIENT_ID=%s\nOIDC_CLIENT_SECRET=%s\nOIDC_DISCOVERY_URI=%s\n' \
    "${CLIENT_ID}" "${CLIENT_SECRET}" "${DISCOVERY_URI}")"
if printf '%s\n' "${ENV_CONTENT}" | \
   ssh -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR -o ConnectTimeout=10 "tappaas@${UPSTREAM}" \
    "d=\"\$(dirname '${SECRETS_ENV}')\"; { [ -d \"\$d\" ] || sudo install -d -m 700 \"\$d\"; } && \
     sudo sh -c 'umask 077; t=\$(mktemp \"\$(dirname \"${SECRETS_ENV}\")/.oidc.XXXXXX\") || exit 1; \
       { [ -f \"${SECRETS_ENV}\" ] && grep -v \"^OIDC_\" \"${SECRETS_ENV}\"; cat; } > \"\$t\" && \
       chmod 600 \"\$t\" && mv -f \"\$t\" \"${SECRETS_ENV}\"'"; then
    debug "  ${GN}✓${CL} merged OIDC vars into ${SECRETS_ENV}"
else
    die "failed to write ${SECRETS_ENV} on ${UPSTREAM} (is the VM up and SSH reachable?)"
fi

if [[ -n "${CONFIGURE_SERVICE}" ]]; then
    debug "  VM: restarting ${CONFIGURE_SERVICE}"
    ssh -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR -o ConnectTimeout=10 "tappaas@${UPSTREAM}" \
        "sudo systemctl restart '${CONFIGURE_SERVICE}'" \
        || warn "could not restart ${CONFIGURE_SERVICE} — it applies on next nixos-rebuild/boot"
fi

debug "  ${GN}✓${CL} identity:identity (OIDC) wired for ${MODULE}"
debug "      users in ${ALLOW_GROUPS[*]} can log in at https://${PROXY_DOMAIN}/ via Authentik;"
debug "      accounts are provisioned in ${MODULE} on first login (JIT)"
