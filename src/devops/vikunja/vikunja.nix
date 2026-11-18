# Copyright (c) 2026 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ============================================================================
# TAPPaaS - Vikunja
# ============================================================================
# Self-contained NixOS configuration, applied by update-os.sh on install and
# every update (built on the mothership against the release's nixpkgs).
#
# Vikunja (AGPL-3.0+) is one Go binary with its web app built in, on port 3456.
# The service module is the pinned release's `services.vikunja`.
#
# What TAPPaaS adds:
#   - the package from a pinned nixos-unstable revision while the release
#     carries an older Vikunja (below);
#   - Postgres on the VM over its Unix socket, peer authentication, no password;
#     a daily pg_dump to /var/backup/vikunja, kept 14 days;
#   - the signing secret made once and kept (/var/lib/vikunja-secrets), so a
#     restart does not sign everyone out;
#   - sign-in with Authentik: identity:identity writes /etc/secrets/vikunja.env
#     and restarts vikunja-env.service, which rebuilds Vikunja's environment and
#     restarts Vikunja. With a client, local login is off; without one,
#     registration is closed and nobody can sign in. Registration through
#     Vikunja's own form is always off;
#   - Caddy (on the firewall) as the only trusted proxy for X-Forwarded-For.
# ============================================================================

{ config, lib, pkgs, ... }:

let
  # Vikunja 2.8.0 comes from nixos-unstable: the pinned release (26.05) has
  # 2.7.1, which misses 2.8.0's nineteen security fixes. Only the package is
  # taken from it; the service module stays the pinned release's. Drop this
  # when the pinned release carries 2.8.0 or later.
  # Bump: new rev + `nix-prefetch-url --unpack <url>` (on the mothership).
  unstableSrc = builtins.fetchTarball {
    url    = "https://github.com/NixOS/nixpkgs/archive/04906337b6d53e8bb0eaf0470ae9f070a4d4eb55.tar.gz";
    sha256 = "1ixmpdkxv55py03w9gj4qn4p90jn494a5zzx3j90c703gaa3dhcl";
  };
  unstable = import unstableSrc { inherit (pkgs.stdenv.hostPlatform) system; };
  vikunjaPkg = unstable.vikunja;

  port = 3456;
  secretsDir = "/var/lib/vikunja-secrets";
  envDir = "/run/vikunja-env";

  # The address people reach Vikunja at -- its OIDC callback, its CalDAV URLs
  # and its links are built from it. update-os.sh ships the module's config
  # beside this file as /etc/nixos/vikunja.json, with the name the proxy
  # publishes it under and whether that name has a public record (the immich
  # idiom). Unpublished, it is the VM's own name.
  moduleCfg = if builtins.pathExists ./vikunja.json
              then builtins.fromJSON (builtins.readFile ./vikunja.json)
              else {};
  proxyCfg = (moduleCfg.config or {})."network:proxy" or {};
  proxyDomain = proxyCfg.proxyDomain or (moduleCfg.proxyDomain or "");
  published = proxyDomain != "" && (moduleCfg.proxyPublished or true);
  zone0 = let z = moduleCfg.zone0 or null; in if z == null then "srvWork" else z;  # `or` misses an explicit null
  internalHost = "${moduleCfg.vmname or "vikunja"}.${zone0}.internal";
  scheme = if published then "https" else "http";
  # The module builds service.publicurl from these two: ${scheme}://${hostname}/
  hostname = if published then proxyDomain else "${internalHost}:${toString port}";

  # Caddy runs on the OPNsense firewall, which holds the gateway address of
  # every zone (10.x.y.1); over IPv6 it comes from the firewall's address in
  # this zone (the immich idiom).
  proxySourceV6 = moduleCfg.proxySourceV6 or "";
  trustedProxies = lib.concatStringsSep ","
    ([ "10.0.0.0/8" ] ++ lib.optional (proxySourceV6 != "") proxySourceV6);

  # Builds Vikunja's environment from the kept secret, the Authentik client
  # (when there is one) and the operator's own settings. Run before every start
  # of Vikunja (vikunja-env.service).
  vikunjaEnv = pkgs.writeShellScript "vikunja-env" ''
    set -euo pipefail
    umask 077
    install -d -m 0700 ${secretsDir} ${envDir}
    secrets=${secretsDir}/secret.env
    if [ ! -s "$secrets" ]; then
      echo "VIKUNJA_SERVICE_SECRET=$(${pkgs.openssl}/bin/openssl rand -hex 32)" > "$secrets"
    fi
    # A file not written yet (no sign-in) is empty, not an error.
    readvar() { [ -r "$1" ] || return 0; sed -n "s/^$2=//p" "$1" | tail -1; }

    out=${envDir}/env.new
    {
      cat "$secrets"
      oidc=/etc/secrets/vikunja.env
      cid="$(readvar "$oidc" OIDC_CLIENT_ID)"; cse="$(readvar "$oidc" OIDC_CLIENT_SECRET)"; dis="$(readvar "$oidc" OIDC_DISCOVERY_URI)"
      if [ -n "$cid" ] && [ -n "$cse" ] && [ -n "$dis" ]; then
        # Vikunja wants the issuer and finds the discovery document itself.
        echo "VIKUNJA_AUTH_OPENID_ENABLED=true"
        echo "VIKUNJA_AUTH_OPENID_PROVIDERS_AUTHENTIK_NAME=Authentik"
        echo "VIKUNJA_AUTH_OPENID_PROVIDERS_AUTHENTIK_AUTHURL=''${dis%.well-known/openid-configuration}"
        echo "VIKUNJA_AUTH_OPENID_PROVIDERS_AUTHENTIK_CLIENTID=$cid"
        echo "VIKUNJA_AUTH_OPENID_PROVIDERS_AUTHENTIK_CLIENTSECRET=$cse"
        echo "VIKUNJA_AUTH_OPENID_PROVIDERS_AUTHENTIK_SCOPE=openid email profile"
        echo "VIKUNJA_AUTH_LOCAL_ENABLED=false"
      else
        echo "VIKUNJA_AUTH_OPENID_ENABLED=false"
      fi
      # The operator's own settings last, so they win (a VIKUNJA_LICENSE_KEY
      # for Pro, a mailer, ...). Never written by TAPPaaS.
      if [ -s ${secretsDir}/local.env ]; then cat ${secretsDir}/local.env; fi
    } > "$out"
    mv "$out" ${envDir}/env
  '';
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix
    # The TAPPaaS NixOS baseline every VM shares (#324).
    /etc/nixos/tappaas-common.nix
    /etc/nixos/tappaas-backup.nix
  ];

  system.stateVersion = "26.05";

  # -- Networking ------------------------------------------------------------
  networking.hostName = lib.mkDefault "vikunja";

  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 port ];
  };

  # -- SSH: keys only ----------------------------------------------------------
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  # -- Postgres ----------------------------------------------------------------
  # Vikunja runs as the dynamic user `vikunja`; peer authentication over the
  # socket maps it to the database role of the same name.
  services.postgresql = {
    enable = true;
    ensureDatabases = [ "vikunja" ];
    ensureUsers = [ { name = "vikunja"; ensureDBOwnership = true; } ];
  };

  # -- Vikunja -----------------------------------------------------------------
  services.vikunja = {
    enable = true;
    package = vikunjaPkg;
    inherit port;
    frontendScheme = scheme;
    frontendHostname = hostname;
    environmentFiles = [ "${envDir}/env" ];
    database = {
      type = "postgres";
      host = "/run/postgresql";
      user = "vikunja";
      database = "vikunja";
    };
    settings = {
      service = {
        timezone = config.time.timeZone;
        enableregistration = false;
        # Users find each other by exact e-mail or within a shared team, not
        # by searching every account on the site.
        enableopenidteamusersearch = true;
        ipextractionmethod = "xff";
        trustedproxies = trustedProxies;
      };
      cors.enable = false;
      mailer.enabled = false;
      metrics.enabled = false;
      log = {
        standard = "stdout";
        http = "off";
      };
    };
  };

  systemd.services.vikunja = {
    # postgresql.target: the server is up and ensureUsers has run.
    after = [ "postgresql.target" "vikunja-env.service" ];
    requires = [ "postgresql.target" "vikunja-env.service" ];
    # Restarting vikunja-env (identity:identity does, on a new client)
    # restarts Vikunja with the new environment.
    partOf = [ "vikunja-env.service" ];
  };

  systemd.services.vikunja-env = {
    description = "Build Vikunja's environment (secret, Authentik sign-in, local settings)";
    wantedBy = [ "multi-user.target" ];
    before = [ "vikunja.service" ];
    path = [ pkgs.coreutils pkgs.gnused ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = vikunjaEnv;
    };
  };

  # A client written or removed without a restart (identity removed, a manual
  # edit): rebuild the environment too.
  systemd.paths.vikunja-secrets = {
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = [ "/etc/secrets/vikunja.env" "${secretsDir}/local.env" ];
      Unit = "vikunja-reconfigure.service";
    };
  };
  systemd.services.vikunja-reconfigure = {
    description = "Restart Vikunja for a new sign-in or local configuration";
    serviceConfig = { Type = "oneshot"; ExecStart = "${pkgs.systemd}/bin/systemctl restart vikunja-env.service"; };
  };

  # -- Backup: daily database dump, kept 14 days --------------------------------
  # The attachments (/var/lib/private/vikunja/files) and the dumps are on the
  # VM's disk, which backup:vm takes whole.
  systemd.tmpfiles.rules = [ "d /var/backup/vikunja 0700 postgres postgres -" ];

  systemd.services.vikunja-backup = {
    description = "Vikunja daily database dump";
    after = [ "postgresql.service" ];
    requires = [ "postgresql.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "postgres";
      ExecStart = pkgs.writeShellScript "vikunja-backup" ''
        set -euo pipefail
        dest=/var/backup/vikunja/vikunja-$(date +%F).sql.gz
        ${config.services.postgresql.package}/bin/pg_dump --no-owner vikunja | ${pkgs.gzip}/bin/gzip > "$dest.tmp"
        mv "$dest.tmp" "$dest"
        ${pkgs.findutils}/bin/find /var/backup/vikunja -name 'vikunja-*.sql.gz' -mtime +14 -delete
        echo "vikunja-backup: $dest"
      '';
    };
  };
  systemd.timers.vikunja-backup = {
    description = "Daily Vikunja database dump at 02:30";
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 02:30:00"; Persistent = true; };
  };

  # The CLI as the service runs it, for `vikunja user ...` (INSTALL.md).
  environment.systemPackages = [
    pkgs.jq
    (pkgs.writeShellScriptBin "vikunja-admin" ''
      exec ${pkgs.systemd}/bin/systemd-run --quiet --pty --wait --collect \
        --property=DynamicUser=yes --property=User=vikunja \
        --property=StateDirectory=vikunja \
        --property=EnvironmentFile=${envDir}/env \
        --working-directory=/var/lib/vikunja \
        ${vikunjaPkg}/bin/vikunja "$@"
    '')
  ];
}
