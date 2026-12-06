#!/usr/bin/env bash
#
# Install and configure Caddy reverse proxy on OPNsense firewall
#
# This script:
# 1. Installs the os-caddy package on OPNsense
# 2. Installs os-acme-client + os-ddclient (issue #254 — needed for DNS-01
#    wildcard certificates and DynDNS; both additive, non-disruptive)
# 3. Reconfigures OPNsense web GUI to port 8443 (frees 443 for Caddy)
# 4. Creates firewall rules to allow HTTP/HTTPS traffic to Caddy
# 5. Enables Caddy, sets ACME email — DOES NOT configure Caddy's built-in
#    DNS provider (os-caddy >= 2.0.0 stripped all providers except Cloudflare;
#    operators get their wildcard via `acme-setup.sh` instead, see #254)

set -e

# shellcheck source=/home/tappaas/bin/common-install-routines.sh
. "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"

FIREWALL_FQDN="firewall.mgmt.internal"

info "Setting up Caddy reverse proxy on OPNsense firewall..."

# Domain comes from the default environment (config/environments/<env>.json via
# get_variant_config); email from site.json .email (installer_email). Both fall
# back to configuration.json during the phased migration.
DOMAIN="$(jq -r '.domain // empty' <<<"$(get_variant_config "" 2>/dev/null || echo '{}')")"
EMAIL="$(installer_email)"

if [[ -z "$DOMAIN" || "$DOMAIN" == "null" || "$DOMAIN" == CHANGE* ]]; then
    die "Domain not configured. Set domains.primary in config/environments/<env>.json (or tappaas.domain in configuration.json)."
fi

if [[ -z "$EMAIL" || "$EMAIL" == "null" || "$EMAIL" == CHANGE* ]]; then
    die "Email not configured. Set .email in site.json (or tappaas.email in configuration.json) for Let's Encrypt."
fi

debug "Domain: $DOMAIN"
debug "Email: $EMAIL"

# Check SSH access to firewall
debug "Checking SSH access to firewall..."
if ! ssh -o ConnectTimeout=5 -o BatchMode=yes root@"$FIREWALL_FQDN" echo "ok" >/dev/null 2>&1; then
    die "Cannot connect to firewall via SSH. Please ensure SSH is enabled and keys are configured."
fi
debug "SSH access confirmed"

# Load OPNsense API credentials up front. Used by Step 1c (enable os-acme-client)
# and Step 4 (enable Caddy). Raw config.xml writes don't update the MVC model, so
# every plugin toggle must go through the API with these credentials.
CRED_FILE="/home/tappaas/.opnsense-credentials.txt"
if [[ ! -f "$CRED_FILE" ]]; then
    die "OPNsense credentials not found: $CRED_FILE"
fi
API_KEY=$(grep '^key=' "$CRED_FILE" | cut -d= -f2-)
API_SECRET=$(grep '^secret=' "$CRED_FILE" | cut -d= -f2-)

# Step 0: bring the firewall's packages current before installing any plugin.
# A plugin install on an older image upgrades only what the plugin needs: the
# core package can move to a newer Python while Unbound stays linked to the old
# one, and Unbound's blocklist module then fails to load (DNS down). Upgrading
# everything first keeps them in step; Unbound is restarted and must answer.
fw_packages_current() {
    local missing=0 p ok=0 i
    for p in os-caddy os-acme-client os-ddclient; do
        ssh root@"$FIREWALL_FQDN" "/bin/sh -c 'pkg info $p'" &>/dev/null || missing=1
    done
    [[ "$missing" -eq 1 ]] || return 0
    info "Step 0: Bringing the firewall's packages up to date..."
    ssh root@"$FIREWALL_FQDN" "/bin/sh -c 'opnsense-update -p'" 2>&1 \
        | while IFS= read -r _; do printf "."; done || true
    echo ""
    ssh root@"$FIREWALL_FQDN" "/bin/sh -c 'configctl unbound restart'" >/dev/null 2>&1 || true
    for i in 1 2 3 4 5 6; do
        if ssh root@"$FIREWALL_FQDN" "/bin/sh -c 'drill @127.0.0.1 firewall.mgmt.internal A'" 2>/dev/null | grep -q 'ANSWER SECTION'; then
            ok=1; break
        fi
        sleep 5
    done
    [[ "$ok" -eq 1 ]] || die "the firewall's DNS does not answer after its package update: check Unbound on 10.0.0.1 (ssh root@10.0.0.1 configctl unbound restart)"
    info "  ${GN}✓${CL} firewall packages current, DNS answering"
}
fw_packages_current

# Step 1: Install os-caddy package
info "Step 1: Installing os-caddy package..."
if ssh root@"$FIREWALL_FQDN" "/bin/sh -c 'pkg info os-caddy'" &>/dev/null; then
    debug "  os-caddy already installed"
else
    if [[ "${OPT_DEBUG:-0}" -eq 1 ]]; then
        ssh root@"$FIREWALL_FQDN" "/bin/sh -c 'pkg install -y os-caddy'" || {
            warn "os-caddy installation failed or returned non-zero"
        }
    else
        ssh root@"$FIREWALL_FQDN" "/bin/sh -c 'pkg install -y os-caddy'" 2>&1 | while IFS= read -r _; do printf "."; done || {
            echo ""
            warn "os-caddy installation failed or returned non-zero"
        }
        echo ""
    fi

    # Verify the package actually got installed
    if ! ssh root@"$FIREWALL_FQDN" "/bin/sh -c 'pkg info os-caddy'" &>/dev/null; then
        die "os-caddy package installation failed — package is not present on the firewall."
    fi
fi

# Step 1b: Install os-acme-client + os-ddclient (issue #254).
# These give us wildcard DNS-01 certs via any acme.sh-supported DNS provider
# (os-caddy >= 2.0.0 ships only the Cloudflare provider, so this is how a
# TAPPaaS operator with another DNS provider — or anyone who wants a single
# wildcard for internal services — actually gets a public cert). Both are
# additive: no impact on the running Caddy or webgui.
for pkg in os-acme-client os-ddclient; do
    if ssh root@"$FIREWALL_FQDN" "/bin/sh -c 'pkg info $pkg'" &>/dev/null; then
        debug "  $pkg already installed"
    else
        info "Step 1b: Installing $pkg..."
        ssh root@"$FIREWALL_FQDN" "/bin/sh -c 'pkg install -y $pkg'" 2>&1 \
            | while IFS= read -r _; do printf "."; done || \
            warn "$pkg installation returned non-zero"
        echo ""
        if ! ssh root@"$FIREWALL_FQDN" "/bin/sh -c 'pkg info $pkg'" &>/dev/null; then
            die "$pkg installation failed"
        fi
    fi
done

# Step 1c: Enable os-acme-client plugin (issue #267, #379).
# The plugin ships disabled by default (<enabled>0</enabled> in model.xml); cert
# signing fails with status=400 if the plugin isn't enabled before issuance.
# Use the standard API credentials — the old `/var/db/api_token` path does not
# exist on a fresh OPNsense, so the enable step silently failed and left the
# plugin disabled (#379). The web GUI is still on :443 here (Step 2 moves it to
# :8443), so the API base is the default HTTPS port.
info "Step 1c: Enabling os-acme-client plugin..."
ACME_API_BASE="https://${FIREWALL_FQDN}/api"
# Payload MUST be nested under the model root ("acmeclient"): the flat
# {"settings":{"enabled":"1"}} still returns {"result":"saved"} but leaves
# enabled=0, so the plugin silently stayed disabled and issuance failed 400.
ACME_ENABLE_RESP=$(curl -sk -u "${API_KEY}:${API_SECRET}" \
    -X POST -H 'Content-Type: application/json' \
    -d '{"acmeclient":{"settings":{"enabled":"1"}}}' \
    "${ACME_API_BASE}/acmeclient/settings/set" 2>/dev/null) || true
if echo "$ACME_ENABLE_RESP" | grep -q '"result":"saved"'; then
    debug "  os-acme-client plugin enabled"
    # Reconfigure to apply the change
    curl -sk -u "${API_KEY}:${API_SECRET}" \
        -X POST -H 'Content-Type: application/json' \
        "${ACME_API_BASE}/acmeclient/service/reconfigure" >/dev/null 2>&1 || true
else
    warn "  Could not enable os-acme-client via API (response: ${ACME_ENABLE_RESP:-empty})"
    warn "  The plugin may already be enabled or manual intervention may be required"
fi

# Step 2: Reconfigure OPNsense web GUI to port 8443 and disable HTTP redirect
info "Step 2: Reconfiguring OPNsense web GUI to port 8443..."
# Pipe PHP script via stdin to avoid csh heredoc issues on OPNsense (csh).
# Capture the output and route it to [Debug] (the "OK" marker is noise).
_s2out="$(ssh root@"$FIREWALL_FQDN" /bin/sh -c 'php /dev/stdin' 2>&1 << 'EOFPHP'
<?php
require_once("config.inc");
require_once("util.inc");

global $config;

if (!isset($config["system"]["webgui"])) {
    $config["system"]["webgui"] = array();
}
$config["system"]["webgui"]["port"] = "8443";
$config["system"]["webgui"]["disablehttpredirect"] = "1";

write_config("Changed web GUI port to 8443 and disabled HTTP redirect for Caddy reverse proxy");
echo "OK\n";
EOFPHP
)" || true
if [ -n "$_s2out" ]; then while IFS= read -r _l; do debug "  $_l"; done <<<"$_s2out"; fi

# Restart web GUI to pick up the new port from config.xml
# (the connection may drop as lighttpd restarts on a different port)
debug "Restarting web GUI on port 8443..."
# Suppress BOTH streams: configctl prints "OK" to stdout, and the GUI restart
# drops the SSH session (trailing blank lines) — all console noise.
ssh root@"$FIREWALL_FQDN" 'configctl webgui restart' >/dev/null 2>&1 || true
# Wait for the web GUI to come back up on the new port
sleep 3

# Step 3: Create firewall rules for HTTP/HTTPS using opnsense-firewall CLI
info "Step 3: Creating firewall rules for HTTP and HTTPS..."

# Check if opnsense-firewall CLI is available
OPNSENSE_FIREWALL="/home/tappaas/bin/opnsense-firewall"
if [[ ! -x "$OPNSENSE_FIREWALL" ]]; then
    # Try to find it in the nix profile
    OPNSENSE_FIREWALL=$(command -v opnsense-firewall 2>/dev/null || true)
fi

if [[ -x "$OPNSENSE_FIREWALL" ]]; then
    # Create HTTP rule (port 80) on WAN interface
    debug "Creating HTTP (port 80) rule on WAN..."
    "$OPNSENSE_FIREWALL" create-rule \
        --firewall "$FIREWALL_FQDN" \
        --no-ssl-verify \
        --description "TAPPaaS: Allow HTTP to Caddy" \
        --interface wan \
        --action pass \
        --protocol tcp \
        --destination wanip \
        --destination-port 80 \
        --log \
        --no-apply 2>&1 | while IFS= read -r _l; do debug "  $_l"; done \
        || warn "HTTP rule creation failed or already exists"

    # Create HTTPS rule (port 443) on WAN interface
    debug "Creating HTTPS (port 443) rule on WAN..."
    "$OPNSENSE_FIREWALL" create-rule \
        --firewall "$FIREWALL_FQDN" \
        --no-ssl-verify \
        --description "TAPPaaS: Allow HTTPS to Caddy" \
        --interface wan \
        --action pass \
        --protocol tcp \
        --destination wanip \
        --destination-port 443 \
        --log \
        --no-apply 2>&1 | while IFS= read -r _l; do debug "  $_l"; done \
        || warn "HTTPS rule creation failed or already exists"

    # Apply firewall changes
    debug "Applying firewall changes..."
    "$OPNSENSE_FIREWALL" apply \
        --firewall "$FIREWALL_FQDN" \
        --no-ssl-verify 2>&1 | while IFS= read -r _l; do debug "  $_l"; done \
        || warn "Could not apply firewall changes"
else
    warn "opnsense-firewall CLI not found, falling back to SSH/PHP method..."

    # Fallback: Create firewall rules using PHP on OPNsense
    ssh root@"$FIREWALL_FQDN" /bin/sh -c 'php /dev/stdin' << 'EOFPHP' || {
<?php
require_once("config.inc");
require_once("filter.inc");
require_once("util.inc");

global $config;

if (!isset($config["filter"]["rule"])) {
    $config["filter"]["rule"] = array();
}

$http_exists = false;
$https_exists = false;
foreach ($config["filter"]["rule"] as $rule) {
    if (isset($rule["descr"]) && strpos($rule["descr"], "TAPPaaS: Allow HTTP to Caddy") !== false) {
        $http_exists = true;
    }
    if (isset($rule["descr"]) && strpos($rule["descr"], "TAPPaaS: Allow HTTPS to Caddy") !== false) {
        $https_exists = true;
    }
}

$changed = false;

if (!$http_exists) {
    $config["filter"]["rule"][] = array(
        "type" => "pass",
        "interface" => "wan",
        "ipprotocol" => "inet",
        "protocol" => "tcp",
        "source" => array("any" => true),
        "destination" => array("network" => "wanip", "port" => "80"),
        "descr" => "TAPPaaS: Allow HTTP to Caddy",
        "log" => true,
    );
    echo "Created HTTP (port 80) rule on WAN\n";
    $changed = true;
} else {
    echo "HTTP rule already exists, skipping\n";
}

if (!$https_exists) {
    $config["filter"]["rule"][] = array(
        "type" => "pass",
        "interface" => "wan",
        "ipprotocol" => "inet",
        "protocol" => "tcp",
        "source" => array("any" => true),
        "destination" => array("network" => "wanip", "port" => "443"),
        "descr" => "TAPPaaS: Allow HTTPS to Caddy",
        "log" => true,
    );
    echo "Created HTTPS (port 443) rule on WAN\n";
    $changed = true;
} else {
    echo "HTTPS rule already exists, skipping\n";
}

if ($changed) {
    write_config("Added TAPPaaS Caddy HTTP/HTTPS firewall rules");
    echo "Configuration saved.\n";
}
EOFPHP
        warn "Could not create firewall rules automatically"
        warn "Please create HTTP (80) and HTTPS (443) rules manually in OPNsense"
    }

    # Apply firewall filter rules
    debug "Applying firewall filter rules..."
    ssh root@"$FIREWALL_FQDN" 'configctl filter reload' || {
        warn "Could not reload filter rules"
    }
fi

# Step 4: Enable Caddy, set ACME email, and configure Auto HTTPS
info "Step 4: Enabling Caddy and configuring ACME settings..."

# Use OPNsense API to enable Caddy and set ACME email.
# The MVC model (OPNsense.Caddy) requires API calls — raw config.xml writes
# don't update the model, so rc.conf.d/caddy won't be regenerated.
# Credentials were loaded up front. The web GUI now lives on :8443 (moved in
# Step 2) and Caddy owns :443, so the API must ALWAYS target :8443 — a :443
# fallback would silently hit Caddy instead of OPNsense (#379).
API_BASE="https://${FIREWALL_FQDN}:8443/api"

# Set Caddy general settings via API
debug "Enabling Caddy via API..."
api_result=$(curl -sk -u "${API_KEY}:${API_SECRET}" \
    -X POST "${API_BASE}/caddy/general/set" \
    -H "Content-Type: application/json" \
    -d "{\"caddy\":{\"general\":{\"enabled\":\"1\",\"TlsEmail\":\"${EMAIL}\"}}}" 2>&1) || \
    die "Failed to enable Caddy via API: ${api_result}"
debug "API response: ${api_result}"

# Apply Caddy settings — reconfigures rc.conf.d, generates Caddyfile, starts service
debug "Applying Caddy configuration via API..."
curl -sk -u "${API_KEY}:${API_SECRET}" \
    -X POST "${API_BASE}/caddy/service/reconfigure" 2>&1 \
    | while IFS= read -r _l; do debug "  $_l"; done \
    || warn "Could not apply Caddy configuration via API"

# Give Caddy a moment to start
sleep 3

# Step 5: Verify Caddy is running
info "Step 5: Verifying Caddy service..."
sleep 2
if ssh root@"$FIREWALL_FQDN" 'configctl caddy status' 2>/dev/null | grep -qi "running"; then
    info "  ${GN}✓${CL} Caddy service is running"
else
    warn "Caddy service does not appear to be running."
    warn "Please check Caddy status in the OPNsense GUI (Services > Caddy)."
fi

# Apply the os-caddy ToDomain underscore patch (#237). os-caddy's HostnameField
# default rejects underscored hostnames; the patch adds <IsDNSName>Y</IsDNSName>
# so internal DNS labels like litellm.srvHome.internal work as reverse-proxy
# upstreams. Idempotent; safe to re-run. Must happen NOW (after os-caddy is
# installed) — pre-update.sh also tries to apply it on every update-tappaas,
# but on a FRESH install pre-update.sh runs BEFORE os-caddy exists (Caddy.xml
# doesn't yet) and silently skips. Without this call here, the very first
# network:proxy install of an underscored-zone module (which install.sh runs
# right after this script) would hit the OPNsense ToDomain validator.
PATCH_SCRIPT="/home/tappaas/TAPPaaS/src/foundation/tappaas-cicd/controller/opnsense-controller/patches/apply-caddy-isdnsname.sh"
if [[ -f "${PATCH_SCRIPT}" ]]; then
    debug "Applying os-caddy ToDomain underscore patch..."
    scp -q "${PATCH_SCRIPT}" root@"$FIREWALL_FQDN":/tmp/apply-caddy-isdnsname.sh
    ssh root@"$FIREWALL_FQDN" 'sh /tmp/apply-caddy-isdnsname.sh' \
        | while IFS= read -r line; do debug "  $line"; done \
        || warn "  os-caddy patch reported an error"
else
    warn "os-caddy patch script not found at ${PATCH_SCRIPT} — underscored upstreams will be rejected by OPNsense"
fi

info "${GN}✓${CL} Caddy setup completed"
info "  OPNsense web UI: https://$FIREWALL_FQDN:8443"
