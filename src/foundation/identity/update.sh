#!/usr/bin/env bash
#
# TAPPaaS Identity VM update / install (idempotent).
#
# Beyond reading config, this script does Phase B of issue #45 — the one-time
# Authentik+Caddy "global" wiring needed before any module's identity:
# accessControl can attach a forward-auth app to the embedded outpost:
#
#   1. Wait for Authentik's API to come up on the identity VM
#   2. Read AUTHENTIK_BOOTSTRAP_TOKEN from /etc/secrets/authentik.env (created
#      on first boot by identity.nix's generate-authentik-secrets service)
#   3. Persist it to ~/.authentik-credentials.txt on the cicd (mode 600) so
#      authentik-controller can talk to Authentik
#   4. Configure Caddy's global AuthProvider = Authentik, point it at the
#      identity outpost, and register the 12 X-Authentik-* copy-headers
#      operators previously added by hand in the GUI
#   5. Set the embedded outpost's authentik_host to the public identity URL
#   6. Create/update the identity self-application + Proxy Provider and attach
#      it to the embedded outpost (so https://identity.<domain>/outpost.* works)
#   7. Create/update the password-recovery flow and point the default brand's
#      flow_recovery at it, so `authentik-controller user-recovery-link <user>`
#      returns a one-time reset link (no SMTP involved)
#
# Re-running is safe: every step is reconcile-in-place.
#
# Usage: ./update.sh <vmname>
#

set -euo pipefail

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

# Shared Authentik credential bootstrap helper (issue #312) — single source of
# truth for materialising ~/.authentik-credentials.txt from the identity VM.
IDENTITY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/ensure-authentik-creds.sh disable=SC1091
. "${IDENTITY_DIR}/lib/ensure-authentik-creds.sh"
# shellcheck source=lib/app-tile.sh disable=SC1091
. "${IDENTITY_DIR}/lib/app-tile.sh"

# authentik-controller and identity-manager are operator CLIs too: their `==>` /
# `[ok]` progress is right when a human runs them by hand, and noise when this
# converge drives them. So the CALLER decides — pipe a call through this to give
# every line a level. A [DRIFT]/WARNING:/ERROR: line is promoted to warn whatever
# level was asked for: the detail may be demoted, but the finding inside it must
# not be demoted with it.
_tag() {
    local _lvl="$1" _l
    while IFS= read -r _l; do
        [[ -n "${_l//[[:space:]]/}" ]] || continue
        case "${_l}" in
            *'[DRIFT]'*|WARNING:*|ERROR:*) warn "${_l}" ;;
            *)                             "${_lvl}" "  ${_l}" ;;
        esac
    done
    return 0
}

VMNAME="$(get_config_value 'vmname' "$1")"
# F5 (defensive): vmid is display-only here; on a first install it may not be
# written back to the module config yet, so default it rather than abort under
# set -e (mirrors logging/update.sh).
VMID="$(get_config_value 'vmid' 'unknown')"
NODE="$(get_config_value 'node' "$(get_node_hostname 0)")"
ZONE0NAME="$(get_config_value 'zone0' 'mgmt')"
HANODE="$(get_config_value 'HANode' "$(get_default_ha_node "$NODE")")"

CONFIG_FILE="${CONFIG_DIR}/configuration.json"
# Domain from the default environment (config/environments/<env>.json via
# get_variant_config), falling back to legacy configuration.json .tappaas.domain.
DOMAIN="$(jq -r '.domain // empty' <<<"$(get_variant_config "" 2>/dev/null || echo '{}')")"
[[ -z "$DOMAIN" ]] && DOMAIN="$(jq -r '.tappaas.domain // empty' "$CONFIG_FILE" 2>/dev/null)"
[[ -n "$DOMAIN" && "$DOMAIN" != CHANGE* ]] || die "No domain resolved (config/environments/ or configuration.json .tappaas.domain)"

IDENTITY_FQDN="${VMNAME}.${ZONE0NAME}.internal"
IDENTITY_PUBLIC="https://identity.${DOMAIN}"
# ~/.authentik-credentials.txt (url=http://${IDENTITY_FQDN}:9000 + token=) is
# materialised by ensure_authentik_credentials below (shared helper, #312).
FIREWALL_FQDN="firewall.mgmt.internal"
OPNSENSE_CREDS="${HOME}/.opnsense-credentials.txt"

# The summary below is for the first install (install_note); an update keeps it
# as detail (DEVELOP.md, "Output").
debug "*** Starting identity update"
install_note "${BOLD}Post-Install / Update Configuration${CL}"
install_note "  VM: ${VMNAME} (VMID: ${VMID})  Node: ${NODE}  Zone: ${ZONE0NAME}"
[[ -n "${HANODE}" ]] && install_note "  HA Node: ${HANODE}"

# ── Phase B step 1-4: bootstrap + verify the cicd-side Authentik credentials ─
# Waits for the Authentik API, fetches AUTHENTIK_BOOTSTRAP_TOKEN from the
# identity VM, writes ~/.authentik-credentials.txt (mode 600), and polls until
# the token is accepted. Shared with accessControl/install-service.sh so a
# consumer install self-heals when the credential is missing/stale (#312).
ensure_authentik_credentials

# ── Phase B step 5-6: Caddy global AuthProvider + 12 X-Authentik-* headers ──

[[ -f "$OPNSENSE_CREDS" ]] || die "OPNsense credentials file missing: $OPNSENSE_CREDS"
OPNSENSE_KEY="$(grep '^key=' "$OPNSENSE_CREDS" | cut -d= -f2-)"
OPNSENSE_SECRET="$(grep '^secret=' "$OPNSENSE_CREDS" | cut -d= -f2-)"
OPNSENSE_AUTH="${OPNSENSE_KEY}:${OPNSENSE_SECRET}"
OPNSENSE_API="https://${FIREWALL_FQDN}:8443/api/caddy"

debug "Configuring Caddy global AuthProvider = Authentik"
# NB: AuthToTls (OptionField) rejects every value form I tried — "http://",
# "http", "1" all → "Option [] not in list" (caddy/general/set bug?). The
# default is "http://" which is what we want for the Authentik outpost on the
# internal mgmt network anyway. Skip it; leave the default.
# `general/set` is partial-replace (doesn't wipe missing fields), so a second
# call below for CopyHeaders won't clobber what we set here.
curl -ksS -u "$OPNSENSE_AUTH" -X POST "${OPNSENSE_API}/general/set" \
    -H 'Content-Type: application/json' \
    -d "{\"caddy\":{\"general\":{\
\"AuthProvider\":\"authentik\",\
\"AuthToDomain\":\"${IDENTITY_FQDN}\",\
\"AuthToPort\":\"9000\",\
\"AuthToUri\":\"/outpost.goauthentik.io/auth/caddy\"\
}}}" | jq -r .result >/dev/null || die "Failed to set Caddy AuthProvider"
debug "  ${GN}✓${CL} AuthProvider set → ${IDENTITY_FQDN}:9000 /outpost.goauthentik.io/auth/caddy"

# The 12 X-Authentik-* headers per the issue. We add each only if absent
# (HeaderType is the natural key — case-sensitive, must match Authentik's).
AUTHENTIK_HEADERS=(
    X-Authentik-Username X-Authentik-Groups X-Authentik-Entitlements
    X-Authentik-Email X-Authentik-Name X-Authentik-Uid X-Authentik-Jwt
    X-Authentik-Meta-Jwks X-Authentik-Meta-Outpost X-Authentik-Meta-Provider
    X-Authentik-Meta-App X-Authentik-Meta-Version
)
debug "Ensuring 12 X-Authentik-* copy-headers (Caddy header model)"
# Snapshot existing rows once
EXISTING_HEADERS="$(curl -ksS -u "$OPNSENSE_AUTH" "${OPNSENSE_API}/ReverseProxy/searchHeader")"
declare -a HEADER_UUIDS=()
for h in "${AUTHENTIK_HEADERS[@]}"; do
    uuid="$(echo "$EXISTING_HEADERS" | jq -r --arg h "$h" '.rows[] | select(.HeaderType==$h) | .uuid' | head -1)"
    if [[ -z "$uuid" || "$uuid" == "null" ]]; then
        body="$(printf '{"header":{"enabled":"1","HeaderUpDown":"header_up","HeaderType":"%s","HeaderValue":"","HeaderReplace":"","description":"TAPPaaS forward-auth header (#45)"}}' "$h")"
        uuid="$(curl -ksS -u "$OPNSENSE_AUTH" -X POST "${OPNSENSE_API}/ReverseProxy/addHeader" \
            -H 'Content-Type: application/json' -d "$body" | jq -r '.uuid // empty')"
        [[ -n "$uuid" ]] || die "Failed to create Caddy header ${h}"
        info "    + ${h} (new uuid=${uuid:0:8})"
    fi
    HEADER_UUIDS+=("$uuid")
done

# Attach all 12 UUIDs to general.CopyHeaders (comma-separated; idempotent set).
COPY_HEADERS_CSV="$(IFS=,; echo "${HEADER_UUIDS[*]}")"
curl -ksS -u "$OPNSENSE_AUTH" -X POST "${OPNSENSE_API}/general/set" \
    -H 'Content-Type: application/json' \
    -d "{\"caddy\":{\"general\":{\"CopyHeaders\":\"${COPY_HEADERS_CSV}\"}}}" | jq -r .result >/dev/null \
    || die "Failed to attach CopyHeaders"
debug "  ${GN}✓${CL} CopyHeaders attached (${#HEADER_UUIDS[@]} headers)"

debug "Applying Caddy config"
curl -ksS -u "$OPNSENSE_AUTH" -X POST "${OPNSENSE_API}/service/reconfigure" | jq -r .status >/dev/null
ssh -o StrictHostKeyChecking=accept-new "root@${FIREWALL_FQDN}" "/bin/sh -c 'configctl caddy reload'" >/dev/null 2>&1 || true

# ── Phase B step 7-8: outpost + identity self-app ───────────────────────────

# Report any drift of the identity self-config (app launch URL, proxy
# external_host, oauth2 redirect_uris, outpost authentik_host) against the
# expected public host BEFORE converging it, so a reconcile surfaces what a
# domain change left stale (#474). Non-fatal: the ensures below fix it.
debug "Checking identity self-config for drift (expected ${IDENTITY_PUBLIC})"
# Per-field findings go to stdout ([ok] when in sync, [DRIFT] when not) and the
# drift summary to stderr. Only stdout is tagged: that keeps the in-sync case
# quiet while _tag still promotes a [DRIFT] line to a warning, so the field that
# actually moved is never hidden. stderr is deliberately left alone — it carries
# the drift summary and any hard API failure, which must stay visible even
# though this call is otherwise demoted to debug.
authentik-controller check-self-config --external-host "${IDENTITY_PUBLIC}" \
    | _tag debug \
    || info "  drift detected — the steps below converge it to ${IDENTITY_PUBLIC}"

debug "  configuring the Authentik embedded outpost (authentik_host=${IDENTITY_PUBLIC})..."
authentik-controller outpost-set-authentik-host "${IDENTITY_PUBLIC}" | _tag debug

debug "  registering the identity self-app..."
authentik-controller proxy-app-ensure identity \
    --name "$(jq -r '.displayName // "identity"' "${IDENTITY_DIR}/identity.json")" \
    --icon "${IDENTITY_DIR}/icon.svg" \
    --group "$(app_tile_group "$(get_config_value 'environment' 'mgmt')")" \
    --external-host "${IDENTITY_PUBLIC}" \
    --description "TAPPaaS identity self-app (#45)" \
    --attach-outpost | _tag debug

# ── Password recovery: flow + brand wiring ──────────────────────────────────
# Authentik ships NO recovery flow, and `/core/users/<pk>/recovery/` returns a
# link only when the default brand has flow_recovery set — so without this step
# `authentik-controller user-recovery-link <user>` exits 2 and the only reset path
# is handing out a password. The flow we install is deliberately minimal (prompt
# for a new password → write it): the flow_token in the link carries the pending
# user, so there is no e-mail stage and nothing here waits on SMTP.
# Non-fatal: a failure costs the link, not the install — user-set-password still
# works.
debug "  ensuring the password-recovery flow (brand.flow_recovery)..."
if authentik-controller recovery-flow-ensure | _tag debug; then
    debug "  ${GN}✓${CL} 'authentik-controller user-recovery-link <user>' returns a reset link"
else
    warn "  recovery-flow-ensure failed — password resets fall back to 'authentik-controller user-set-password <user>'"
fi

# ── The login page shows the site (#479) ─────────────────────────────────────
# Its name with "powered by TAPPaaS" in place of Authentik's logo, the name as the
# page title, "Sign in" over the form. Non-fatal: a failure leaves the stock
# branding, and login works the same.
# site.json `branding.logo` (and `branding.logoDark`) replace the generated logo;
# paths are relative to the config directory.
_site_name="$(jq -r '.displayName // .name // empty' /home/tappaas/config/site.json 2>/dev/null)"
_brand_args=()
for _k in logo logoDark; do
    _f="$(jq -r --arg k "${_k}" '.branding[$k] // empty' /home/tappaas/config/site.json 2>/dev/null)"
    [[ -n "${_f}" ]] || continue
    [[ "${_f}" == /* ]] || _f="/home/tappaas/config/${_f}"
    if [[ -f "${_f}" ]]; then
        [[ "${_k}" == logo ]] && _brand_args+=(--logo "${_f}") || _brand_args+=(--logo-dark "${_f}")
    else
        warn "  site.json branding.${_k}: ${_f} not found — the login page keeps its current logo"
        _brand_args=(); _site_name=""
        break
    fi
done
if [[ -n "${_site_name}" ]]; then
    if authentik-controller brand-ensure --site-name "${_site_name}" "${_brand_args[@]}" | _tag debug; then
        debug "  ${GN}✓${CL} login page branded for '${_site_name}'"
    else
        warn "  brand-ensure failed — the login page keeps Authentik's branding"
    fi
fi

# ── OIDC: email_verified stays true (#748) ─────────────────────────────────────
# Authentik 2025.10 made the stock email scope say email_verified=false. TAPPaaS
# addresses are set by the operator, so they are verified; a client that matches
# accounts by email (openwebui) depends on it. Every OIDC provider gets the
# TAPPaaS mapping in place of the stock one — on every update, so a site that
# walks past 2025.10 is covered from the step it lands on.
if authentik-controller oidc-email-verified-ensure | _tag debug; then
    debug "  ${GN}✓${CL} OIDC providers send email_verified=true"
else
    warn "  oidc-email-verified-ensure failed — from Authentik 2025.10 OIDC clients see email_verified=false"
fi

# ── Public sign-up: outsiders through Codeberg or GitHub (publicSignin) ────────
# Set on a site that lets people outside the organisation in (hrossen, for the
# public tappaas/issues). Outsiders get an account in publicSignin.group ONLY,
# never in `users`, so they reach only an application that binds that group
# (the forge, restricted there: forgejoPublicGroup). Each source reads its
# OAuth client from ~/secrets/authentik-source-<source>.env (CLIENT_ID=,
# CLIENT_SECRET=); a source whose file is missing is skipped, so one can go live
# before the other. Unset: nothing is made, and nothing is removed.
_public="$(jq -c '.publicSignin // empty' <<<"${JSON}")"
if [[ -n "${_public}" ]]; then
    _pgroup="$(jq -r '.group // empty' <<<"${_public}")"
    mapfile -t _psources < <(jq -r '(.sources // [])[]' <<<"${_public}")
    _pargs=()
    for _s in "${_psources[@]}"; do
        _pargs+=(--source "${_s}=${HOME}/secrets/authentik-source-${_s}.env")
    done
    if [[ -z "${_pgroup}" || ${#_pargs[@]} -eq 0 ]]; then
        warn "  publicSignin needs a group and at least one source — public sign-up not set up"
    elif authentik-controller public-signin-ensure --group "${_pgroup}" "${_pargs[@]}" | _tag debug; then
        debug "  ${GN}✓${CL} public sign-up into '${_pgroup}' (${_psources[*]})"
    else
        warn "  public-signin-ensure failed — outsiders cannot sign up"
    fi
fi

# ── ADR-007: role groups are owned by identity-manager ────────────────────────
# The role groups (user/admin/root) and the team group `users` are reconciled
# into Authentik by `identity-manager sync` (run at foundation install and on
# update from config/identities/). This script no longer ensures them here.

# ── Authentik admin rights for the site owner (issue #476) ──────────────────
# The ONLY thing that grants the Authentik admin UI is membership in a group
# with is_superuser — TAPPaaS's own `admin`/`root` ROLES are labels passed to
# apps and confer nothing here. So adopt Authentik's built-in "authentik Admins"
# group and put the site owner in it, and day-2 user administration stops
# needing the akadmin break-glass login.
#
# Two halves, both idempotent and both safe to re-run:
#   Authentik side  — group-ensure --superuser ADOPTS the built-in group, and
#                     re-creates it WITH is_superuser if it was deleted. Without
#                     this, identity-manager's ensure-group would recreate a plain
#                     group of the same name and the grant would silently become
#                     a no-op.
#   config/identities   — a FRESH install inherits the group + membership from
#                     identity-manager's minimal-org bootstrap (which runs later,
#                     in rest-of-foundation.sh). An EXISTING install has neither,
#                     so add them here through the manager verbs and converge the
#                     membership now.
AK_ADMIN_GROUP="authentik Admins"

debug "Ensuring the Authentik admin group '${AK_ADMIN_GROUP}' (is_superuser)"
authentik-controller group-ensure "${AK_ADMIN_GROUP}" --superuser >/dev/null \
    || warn "  group-ensure '${AK_ADMIN_GROUP}' failed — the site owner will not get Authentik admin rights"

# Site owner = the owner USER of the organization that owns the default
# environment (site.json .owner is that same organization). People files are the
# source of truth; an empty/absent people tree means a fresh install, where the
# bootstrap does this instead — so skip quietly rather than guess.
PEOPLE_DIR="${TAPPAAS_CONFIG:-${CONFIG_DIR}}/people"
if [[ -d "${PEOPLE_DIR}/organizations" ]]; then
    # NB: every read is `|| true`-guarded — under `set -e` a jq that finds no
    # file, or a `[[ ]] && assign` whose test is false, would abort the install.
    OWNER_ORG="$(get_site_value '.owner' || true)"
    if [[ -z "${OWNER_ORG}" ]]; then
        DEFAULT_ENV="$(get_site_value '.defaultEnvironment' || true)"
        OWNER_ORG="$(jq -r '.ownerOrg // empty' \
            "${CONFIG_DIR}/environments/${DEFAULT_ENV}.json" 2>/dev/null || true)"
    fi
    OWNER_USER=""
    if [[ -n "${OWNER_ORG}" ]]; then
        OWNER_USER="$(jq -r '.owner // empty' \
            "${PEOPLE_DIR}/organizations/${OWNER_ORG}.json" 2>/dev/null || true)"
    fi

    if [[ -z "${OWNER_USER}" ]]; then
        warn "  no site-owner user resolved (site.json .owner → organizations/<org>.json .owner) — skipping the ${AK_ADMIN_GROUP} grant"
    else
        # Two groups the site owner belongs to: Authentik's admin group (#476) and
        # `installer`, the console's Installer group (ADR-034 D3). Each: config
        # first, so the membership survives every later reconcile. --no-reconcile
        # (issue #482): a people write normally pushes itself, but these are
        # incidental to a MODULE update, not an operator's people edit — a module
        # update must not push whatever else an operator has staged in
        # config/identities, nor reconcile while identity is mid-setup.
        for _grp in "${AK_ADMIN_GROUP}|Authentik Admins" "installer|Installer"; do
            _gname="${_grp%%|*}"; _gdisplay="${_grp#*|}"
            debug "Putting the site owner '${OWNER_USER}' in '${_gname}'"
            if [[ "${_gname}" != "${AK_ADMIN_GROUP}" ]]; then
                authentik-controller group-ensure "${_gname}" >/dev/null \
                    || warn "  group-ensure '${_gname}' failed"
            fi
            if [[ ! -f "${PEOPLE_DIR}/groups/${_gname}.json" ]]; then
                identity-manager group add "${_gname}" --no-reconcile \
                    --displayName "${_gdisplay}" --type access-set --ownerOrg "${OWNER_ORG}" \
                    | _tag debug \
                    || warn "  identity-manager group add '${_gname}' failed"
            fi
            # identity-manager reports the config write and advises running its own
            # reconcile; both are incidental here (--no-reconcile is deliberate,
            # #482) and the ✓ below is the line that matters.
            identity-manager user modify "${OWNER_USER}" --add-groups "${_gname}" --no-reconcile \
                | _tag debug \
                || warn "  identity-manager user modify ${OWNER_USER} --add-groups ${_gname} failed"
            # Then converge just this membership in Authentik — the targeted call the
            # skipped reconcile would otherwise have made.
            if authentik-controller get-user --name "${OWNER_USER}" | jq -e '. != null' >/dev/null 2>&1; then
                authentik-controller add-member --user "${OWNER_USER}" --group "${_gname}" >/dev/null \
                    && debug "  ${GN}✓${CL} ${OWNER_USER} ∈ ${_gname}" \
                    || warn "  add-member ${OWNER_USER} → ${_gname} failed"
            else
                info "  ${OWNER_USER} not in Authentik yet — 'identity-manager reconcile --apply' will create it and apply the membership"
            fi
        done
    fi
fi

install_note "${BOLD}Installation Complete${CL}"
install_note "  VM: ${VMNAME} (VMID: ${VMID})  Node: ${NODE}  Zone: ${ZONE0NAME}"
[[ -n "${HANODE}" ]] && install_note "  HA Node: ${HANODE}"
install_note "  Authentik UI : ${IDENTITY_PUBLIC}"
install_note "  Admin login  : the site owner (member of '${AK_ADMIN_GROUP}') — break-glass: akadmin / (see /etc/secrets/authentik.env on ${IDENTITY_FQDN}: AUTHENTIK_BOOTSTRAP_PASSWORD)"
install_note "  Per-app SSO  : every consumer with dependsOn: identity:accessControl gets forward-auth wired automatically"
install_note "  Password reset: identity-manager user reset-password <user> [--valid-for 3d]  (one-time link on the public sign-in address, 3 days by default)"
