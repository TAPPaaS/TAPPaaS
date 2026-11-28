# Copyright (c) 2026 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ============================================================================
# TAPPaaS - Artifact Keeper
# ============================================================================
# Self-contained NixOS configuration, applied by update-os.sh on install and
# every update (built on the mothership against the release's nixpkgs).
#
# Artifact Keeper (MIT) is an artifact repository: local repositories for what
# the site builds, remote repositories that cache public registries, and
# virtual ones that group both, for OCI images and some forty package formats.
#
# How it runs here:
#   - the backend (Rust) and the web UI (Next.js) as pinned containers on the
#     host network, the backend on 127.0.0.1:8080, the UI on 127.0.0.1:3000;
#   - PostgreSQL and Caddy from nixpkgs, not as containers: Caddy on :80 sends
#     the API and the package protocols to the backend and the rest to the UI
#     (the route list of upstream's docker/Caddyfile);
#   - no OpenSearch (search falls back to PostgreSQL full text), no Trivy,
#     OpenSCAP or Dependency-Track: the site's CVE work stays authoritative;
#   - sign-in with Authentik (identity:identity writes
#     /etc/secrets/artifact-keeper.env); with it, local passwords are refused
#     except the built-in admin's break-glass login, which the VM's Caddy
#     keeps to the sign-in page (site-only): its password is refused on
#     every other path, from anywhere but the VM itself;
#   - guest access on, so a repository marked public is readable without a
#     credential; each repository's visibility decides;
#   - from outside the site (the caller in X-Forwarded-For, which the site's
#     proxy sets, is not in the networks update.sh writes to caddy.env), only
#     reads of the paths the proxy opens to the internet are served;
#   - secrets made once on the VM (/var/lib/artifact-keeper/secrets).
# ============================================================================

{ config, lib, pkgs, modulesPath, ... }:

let
  # Pinned images (src/image-pins.json tracks them). Immutable tags. The web UI
  # is released on its own cadence (upstream #2708).
  backendImage = "ghcr.io/artifact-keeper/artifact-keeper-backend:1.12.4";
  webImage = "ghcr.io/artifact-keeper/artifact-keeper-web:1.12.1";

  state = "/var/lib/artifact-keeper";

  moduleCfg = if builtins.pathExists ./artifact-keeper.json
              then builtins.fromJSON (builtins.readFile ./artifact-keeper.json)
              else {};
  vmname = moduleCfg.vmname or "artifact-keeper";
  proxyCfg = (moduleCfg.config or {})."network:proxy" or {};
  proxyDomain = proxyCfg.proxyDomain or (moduleCfg.proxyDomain or "");
  published = proxyDomain != "" && (moduleCfg.proxyPublished or true);
  zone0 = let z = moduleCfg.zone0 or null; in if z == null then "" else z;  # `or` misses an explicit null
  publicUrl = if published then "https://${proxyDomain}"
              else "http://${vmname}${lib.optionalString (zone0 != "") ".${zone0}"}.internal";

  # The paths the site's proxy opens to the internet: the proxyAccess rules
  # whose zones include `internet` (network:proxy applies the same rules).
  # From outside the site, the VM's Caddy serves reads of these and nothing else.
  orNull = v: if v == null then [] else v;
  proxyAccess = orNull (proxyCfg.proxyAccess or (moduleCfg.proxyAccess or null));
  internetPaths = lib.unique (lib.concatMap (r: orNull (r.paths or null))
    (builtins.filter (r: builtins.elem "internet" (orNull (r.zones or null))) proxyAccess));

  # The API and every package protocol go to the backend; the rest is the UI.
  backendPaths = [
    "/api/*"
    "/health"
    "/livez"
    "/readyz"
    "/v2"
    "/v2/*"
    "/general/*"
    "/maven/*"
    "/npm/*"
    "/pypi/*"
    "/nuget/*"
    "/cargo/*"
    "/gems/*"
    "/go/*"
    "/helm/*"
    "/debian/*"
    "/rpm/*"
    "/alpine/*"
    "/pacman/*"
    "/composer/*"
    "/conan/*"
    "/conda/*"
    "/t/*"
    "/swift/*"
    "/terraform/*"
    "/cocoapods/*"
    "/hex/*"
    "/pub/*"
    "/lfs/*"
    "/ivy/*"
    "/chef/*"
    "/puppet/*"
    "/ansible/*"
    "/cran/*"
    "/bazel/*"
    "/huggingface/*"
    "/mcp/*"
    "/jetbrains/*"
    "/agentplugins/*"
    "/vscode/*"
    "/proto/*"
    "/incus/*"
    "/lxc/*"
    "/ext/*"
  ];

  # Assembles the backend's environment at every start, so a new sign-in
  # configuration takes effect, then brings the containers to it.
  akUp = pkgs.writeShellScript "artifact-keeper-up" ''
    set -euo pipefail
    install -d -m 0755 ${state}
    install -d -m 0700 ${state}/secrets /run/artifact-keeper
    # The backend runs as uid 1001 inside its container.
    install -d -m 0750 -o 1001 -g 0 ${state}/storage ${state}/backups ${state}/plugins
    s=${state}/secrets
    for k in db jwt admin; do
      [ -s "$s/$k" ] || (umask 077; ${pkgs.openssl}/bin/openssl rand -hex 24 > "$s/$k")
    done
    readvar() { [ -r "$1" ] || return 0; sed -n "s/^$2=//p" "$1" | tail -1; }
    out=/run/artifact-keeper/backend.env.new
    umask 077
    {
      echo "DATABASE_URL=postgresql://artifact_keeper:$(cat $s/db)@127.0.0.1:5432/artifact_keeper"
      echo "JWT_SECRET=$(cat $s/jwt)"
      echo "ADMIN_PASSWORD=$(cat $s/admin)"
      echo "AK_EXTERNAL_URL=${publicUrl}"
      echo "CORS_ORIGINS=${publicUrl}"
      # Anonymous reads of repositories marked public (a repository is
      # private unless it says otherwise). Pinned: the admin setting cannot
      # switch it off under a public repository.
      echo "AK_GUEST_ACCESS_ENABLED=true"

      # Sign in with Authentik (identity:identity). Its groups are reflected as
      # local groups, so a repository can be granted to an Authentik group.
      oidc=/etc/secrets/artifact-keeper.env
      cid="$(readvar "$oidc" OIDC_CLIENT_ID)"; cse="$(readvar "$oidc" OIDC_CLIENT_SECRET)"; dis="$(readvar "$oidc" OIDC_DISCOVERY_URI)"
      if [ -n "$cid" ] && [ -n "$cse" ] && [ -n "$dis" ]; then
        # Authentik's issuer keeps its trailing slash (…/application/o/<slug>/),
        # and the ID token's iss must match it exactly (InvalidIssuer otherwise).
        echo "OIDC_ISSUER=''${dis%.well-known/openid-configuration}"
        echo "OIDC_CLIENT_ID=$cid"
        echo "OIDC_CLIENT_SECRET=$cse"
        echo "OIDC_REDIRECT_URI=${publicUrl}/api/v1/auth/sso/oidc/callback"
        echo "OIDC_SCOPES=openid profile email"
        echo "OIDC_GROUPS_CLAIM=groups"
        echo "OIDC_MAP_GROUPS_TO_GROUPS=true"
        echo "OIDC_AUTO_CREATE_USERS=true"
        # Inside the site the issuer resolves to the DMZ gateway, a private
        # address, which Artifact Keeper's outbound guard refuses by default.
        # This opens the sign-in path only (not remotes, not webhooks).
        echo "SSO_ALLOW_PRIVATE_IPS=true"
      fi

      # The operator's own settings last, so they win. Never written by TAPPaaS.
      if [ -s ${state}/local.env ]; then cat ${state}/local.env; fi
    } > "$out"
    mv "$out" /run/artifact-keeper/backend.env

    # The database role's password follows the secret (made on first start).
    # postgresql-setup creates the role (ensureUsers); wait for it.
    psql() { ${pkgs.util-linux}/bin/runuser -u postgres -- ${config.services.postgresql.package}/bin/psql -qtA "$@"; }
    for i in $(seq 1 30); do
      [ "$(psql -c "SELECT 1 FROM pg_roles WHERE rolname = 'artifact_keeper'")" = 1 ] && break
      sleep 2
    done
    psql -c "ALTER ROLE artifact_keeper WITH LOGIN PASSWORD '$(cat $s/db)'" >/dev/null

    # A first boot can reach this before the VM resolves names: wait for DNS,
    # and retry the pull rather than fail the activation on a transient.
    for i in $(seq 1 30); do ${pkgs.getent}/bin/getent hosts ghcr.io >/dev/null && break; sleep 10; done
    for img in ${backendImage} ${webImage}; do
      for i in 1 2 3 4 5; do docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null && break; sleep 30; done
    done
  '';
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix
    # The TAPPaaS NixOS baseline every VM shares (#324).
    /etc/nixos/tappaas-common.nix
    /etc/nixos/tappaas-backup.nix
  ];

  # The VM's own name (an install into another environment is <module>-<env>).
  networking.hostName = lib.mkDefault vmname;
  networking.firewall = { enable = true; allowedTCPPorts = [ 22 80 ]; };
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  # -- PostgreSQL ------------------------------------------------------------
  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_17;
    enableTCPIP = false;   # 127.0.0.1 only (listen_addresses below)
    settings.listen_addresses = lib.mkForce "127.0.0.1";
    ensureDatabases = [ "artifact_keeper" ];
    ensureUsers = [ { name = "artifact_keeper"; ensureDBOwnership = true; } ];
    authentication = lib.mkOverride 10 ''
      local all postgres peer
      local all all      peer
      host  artifact_keeper artifact_keeper 127.0.0.1/32 scram-sha-256
    '';
  };

  # -- Containers ------------------------------------------------------------
  virtualisation.docker = { enable = true; autoPrune = { enable = true; dates = "weekly"; }; };
  virtualisation.oci-containers.backend = "docker";
  virtualisation.oci-containers.containers = {
    artifact-keeper-backend = {
      image = backendImage;
      extraOptions = [ "--network=host" ];
      environmentFiles = [ "/run/artifact-keeper/backend.env" ];
      environment = {
        # Loopback only: Caddy is the one way in.
        BIND_ADDRESS = "127.0.0.1:8080";
        GRPC_BIND_IP = "127.0.0.1";
        STORAGE_PATH = "/data/storage";
        BACKUP_PATH = "/data/backups";
        PLUGINS_DIR = "/data/plugins";
        ENVIRONMENT = "production";
        RUST_LOG = "info";
        LOG_FORMAT = "text";
        LOG_ANSI = "false";
        MAX_UPLOAD_SIZE = "10737418240";
        # Requests reach the backend from the local Caddy only.
        RATE_LIMIT_TRUSTED_PROXY_CIDRS = "127.0.0.0/8";
      };
      volumes = [
        "${state}/storage:/data/storage"
        "${state}/backups:/data/backups"
        "${state}/plugins:/data/plugins"
      ];
    };
    artifact-keeper-web = {
      image = webImage;
      extraOptions = [ "--network=host" ];
      environment = { BACKEND_URL = "http://127.0.0.1:8080"; HOSTNAME = "127.0.0.1"; PORT = "3000"; };
      dependsOn = [ "artifact-keeper-backend" ];
    };
  };

  # The environment and the pulls before the backend starts; it restarts the
  # backend when the sign-in configuration changes (identity:identity restarts
  # artifact-keeper.service after writing it).
  systemd.services.artifact-keeper = {
    description = "Artifact Keeper: environment, database role and images";
    after = [ "docker.service" "postgresql.service" "postgresql-setup.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    requires = [ "docker.service" "postgresql.service" ];
    before = [ "docker-artifact-keeper-backend.service" ];
    requiredBy = [ "docker-artifact-keeper-backend.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.docker pkgs.coreutils pkgs.gnused ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = akUp; TimeoutStartSec = "15min"; };
    # A restart (new sign-in configuration) restarts the containers too.
    postStart = "systemctl --no-block restart docker-artifact-keeper-backend.service docker-artifact-keeper-web.service || true";
  };

  # -- Caddy: one port for the UI, the API and the package protocols ----------
  # One `route`, so the order below is the order Caddy applies: the refusals
  # first, then the backend, then the UI. (Bare `handle` blocks are re-sorted by
  # Caddy, path matchers first, which would put the backend before a refusal.)
  services.caddy = {
    enable = true;
    # Restart, not reload, on a config change: reload goes through the admin
    # API, which is off below. update.sh restarts it when caddy.env changes.
    enableReload = false;
    # The site's proxy is the trusted hop: the caller's address is the one it
    # puts in X-Forwarded-For (it discards whatever the caller sent; strict
    # takes the rightmost address that is not a trusted hop, so a forged value
    # on the left never counts). update.sh writes caddy.env: the networks of
    # the VM's own zone, where the proxy's interface is (AK_TRUSTED_PROXIES),
    # and the site's networks, read from the route's access list on the proxy
    # (AK_SITE_NETWORKS). Without them only the VM itself is "the site".
    globalConfig = ''
      auto_https off
      admin off
      servers {
        trusted_proxies static 127.0.0.0/8 ::1 {$AK_TRUSTED_PROXIES}
        trusted_proxies_strict
      }
    '';
    virtualHosts.":80".extraConfig = ''
      # The built-in admin's password (HTTP Basic, user "admin"; "YWRtaW46" is
      # "admin:" in base64) from anywhere but the VM itself. Artifact Keeper
      # takes Basic credentials on every package path, and its admin keeps a
      # password as the break-glass; that stays at the sign-in page.
      @adminBasic {
        header_regexp Authorization ^[Bb]asic[[:space:]]+YWRtaW46
        not remote_ip 127.0.0.0/8 ::1
      }
      # From outside the site: everything but a read of an internet path.
      @offsite {
        not client_ip 127.0.0.0/8 ::1 {$AK_SITE_NETWORKS:127.0.0.1/32}
      ${lib.optionalString (internetPaths != []) ''
        not {
          method GET HEAD
          path ${lib.concatStringsSep " " internetPaths}
        }
      ''}
      }
      @backend path ${lib.concatStringsSep " " backendPaths}
      # The web app's own background requests (a browser marks them
      # Sec-Fetch-Dest: empty) get a 401 without the Basic challenge: with it
      # the browser opens its own login dialog over the app before the app
      # can send the user to its sign-in page. Package clients send no
      # Sec-Fetch headers and keep the challenge they need.
      @browserApi {
        path ${lib.concatStringsSep " " backendPaths}
        header Sec-Fetch-Dest empty
      }
      route {
        respond @adminBasic "The built-in admin account signs in at the sign-in page, from inside the site." 403
        respond @offsite "Only the public download paths are reachable from outside the site." 403
        reverse_proxy @browserApi 127.0.0.1:8080 {
          flush_interval -1
          header_down -Www-Authenticate
        }
        reverse_proxy @backend 127.0.0.1:8080 {
          flush_interval -1
        }
        reverse_proxy 127.0.0.1:3000
      }
    '';
  };
  # AK_TRUSTED_PROXIES and AK_SITE_NETWORKS, written by update.sh. Optional: a
  # first boot before the update serves the VM itself only.
  systemd.services.caddy.serviceConfig.EnvironmentFile = "-${state}/caddy.env";

  environment.systemPackages = with pkgs; [ jq curl ];

  system.stateVersion = "25.05";
}
