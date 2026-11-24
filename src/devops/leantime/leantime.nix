# Copyright (c) 2026 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ============================================================================
# TAPPaaS - Leantime (Development: the ADR-053 D12 trial)
# ============================================================================
# Self-contained NixOS configuration, applied by update-os.sh on install and
# every update (built on the mothership against the release's nixpkgs).
#
# Leantime (AGPL-3.0) has no nixpkgs package; it runs as the official image,
# pinned by digest, under Podman on the host network (its nginx on :8080).
#
# What TAPPaaS adds:
#   - MariaDB from nixpkgs on the VM, on 127.0.0.1 only; a daily mysqldump to
#     /var/backup/leantime, kept 14 days;
#   - secrets made once and kept in /var/lib/leantime-secrets (database and
#     session passwords, the break-glass admin's password, the sync's API key);
#   - nginx on :80, the only way in from the proxy. It refuses the JSON-RPC API
#     (/api/jsonrpc) and /mcp: the API's authorization record (CVEs fixed in
#     3.10.0) keeps it off the network, and the sync reaches it on 127.0.0.1;
#   - sign-in with Authentik: identity:identity writes /etc/secrets/leantime.env
#     and restarts leantime-env.service, which rebuilds Leantime's environment
#     and restarts the container. With a client the login form is off and new
#     users are made at their first sign-in (role editor); the Authentik
#     usernames in leantimeAdmins are raised to owner;
#   - the sync vikunja-to-leantime (vikunja-to-leantime.nix), every ten minutes
#     and on request, once vikunja:tasks has written /etc/secrets/vikunja-tasks.env.
#     It writes Leantime as an API user made here (leantime-setup).
# ============================================================================

{ config, lib, pkgs, ... }:

let
  # The pinned image (src/image-pins.json tracks the version). The digest is
  # the multi-arch index of docker.io/leantime/leantime:3.17.0 as Docker Hub
  # served it on 2026-11-23 (registry-1.docker.io, manifests/3.17.0,
  # Docker-Content-Digest), the same as :latest that day. Built by
  # github.com/Leantime/docker-leantime from the v3.17.0 release tarball.
  leantimeVersion = "3.17.0";
  leantimeDigest = "sha256:4b5c35703d78864f9f08984a37f464ee05d59dab38c5628c3e47025df5495584";
  leantimeImage = "docker.io/leantime/leantime@${leantimeDigest}";

  appPort = 8080;    # the container's nginx, host network, not opened in the firewall
  state = "/var/lib/leantime";
  secrets = "/var/lib/leantime-secrets";
  run = "/run/leantime";

  moduleCfg = if builtins.pathExists ./leantime.json
              then builtins.fromJSON (builtins.readFile ./leantime.json)
              else {};
  vmname = moduleCfg.vmname or "leantime";
  proxyCfg = (moduleCfg.config or {})."network:proxy" or {};
  proxyDomain = proxyCfg.proxyDomain or (moduleCfg.proxyDomain or "");
  published = proxyDomain != "" && (moduleCfg.proxyPublished or true);
  zone0 = let z = moduleCfg.zone0 or null; in if z == null then "srvWork" else z;  # `or` misses an explicit null
  publicUrl = if published then "https://${proxyDomain}" else "http://${vmname}.${zone0}.internal";
  # Authentik usernames raised to owner once they have signed in (an OIDC
  # account's Leantime username is its e-mail; matched on its local part too).
  admins = lib.filter (u: builtins.match "[A-Za-z0-9._@+-]+" u != null) (moduleCfg.leantimeAdmins or []);

  mysql = "${config.services.mysql.package}/bin/mysql";
  podman = "${config.virtualisation.podman.package}/bin/podman";

  sync = import ./vikunja-to-leantime.nix { inherit pkgs; };
  syncEnv = "/etc/secrets/vikunja-tasks.env";

  # Leantime's environment, built before every start of the container from
  # the kept secrets, the Authentik client (when there is one) and the
  # operator's own settings.
  leantimeEnv = pkgs.writeShellScript "leantime-env" ''
    set -euo pipefail
    umask 077
    install -d -m 0700 ${secrets} ${run}
    for k in db session admin; do
      [ -s ${secrets}/$k ] || openssl rand -hex 24 > ${secrets}/$k
    done
    readvar() { [ -r "$1" ] || return 0; sed -n "s/^$2=//p" "$1" | tail -1; }

    out=${run}/env.new
    {
      echo "LEAN_APP_URL=${publicUrl}"
      echo "LEAN_DB_HOST=127.0.0.1"
      echo "LEAN_DB_PORT=3306"
      echo "LEAN_DB_DATABASE=leantime"
      echo "LEAN_DB_USER=leantime"
      echo "LEAN_DB_PASSWORD=$(cat ${secrets}/db)"
      echo "LEAN_SESSION_PASSWORD=$(cat ${secrets}/session)"
      ${lib.optionalString published ''echo "LEAN_SESSION_SECURE=true"''}
      # UTC in the database and as the default for users; each user picks
      # their own zone in their profile. The sync writes dates in UTC too.
      echo "LEAN_DEFAULT_TIMEZONE=UTC"
      echo "LEAN_LANGUAGE=en-US"
      echo "LEAN_LOG_CHANNELS=stderr"
      echo "LEAN_ALLOW_TELEMETRY=false"
      # The sync is the API's only caller, on 127.0.0.1 (nginx does not pass
      # /api/jsonrpc); its first copy needs thousands of calls.
      echo "LEAN_RATELIMIT_API=6000"
      oidc=/etc/secrets/leantime.env
      cid="$(readvar "$oidc" OIDC_CLIENT_ID)"; cse="$(readvar "$oidc" OIDC_CLIENT_SECRET)"; dis="$(readvar "$oidc" OIDC_DISCOVERY_URI)"
      if [ -n "$cid" ] && [ -n "$cse" ] && [ -n "$dis" ]; then
        # Leantime appends /.well-known/openid-configuration itself and
        # compares the ID token's issuer without its trailing slash.
        echo "LEAN_OIDC_ENABLE=true"
        echo "LEAN_OIDC_CLIENT_ID=$cid"
        echo "LEAN_OIDC_CLIENT_SECRET=$cse"
        echo "LEAN_OIDC_PROVIDER_URL=''${dis%/.well-known/openid-configuration}"
        echo "LEAN_OIDC_SCOPES=openid profile email"
        echo "LEAN_OIDC_CREATE_USER=true"
        echo "LEAN_OIDC_DEFAULT_ROLE=20"
        echo "LEAN_OIDC_FIELD_EMAIL=email"
        echo "LEAN_DISABLE_LOGIN_FORM=true"
      else
        echo "LEAN_OIDC_ENABLE=false"
      fi
      # The operator's own settings last, so they win. Never written by TAPPaaS.
      if [ -s ${secrets}/local.env ]; then cat ${secrets}/local.env; fi
    } > "$out"
    mv "$out" ${run}/env

    # The database and its user (password over TCP: the container reaches
    # MariaDB on 127.0.0.1, not through the socket). Root uses the socket.
    for _ in $(seq 1 30); do ${mysql} -e 'select 1' >/dev/null 2>&1 && break; sleep 2; done
    ${mysql} <<SQL
    CREATE DATABASE IF NOT EXISTS leantime CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
    CREATE USER IF NOT EXISTS 'leantime'@'127.0.0.1' IDENTIFIED BY '$(cat ${secrets}/db)';
    ALTER USER 'leantime'@'127.0.0.1' IDENTIFIED BY '$(cat ${secrets}/db)';
    GRANT ALL PRIVILEGES ON leantime.* TO 'leantime'@'127.0.0.1';
    FLUSH PRIVILEGES;
    SQL

    # The container's user (uid 1000) writes these.
    install -d -m 0755 ${state}
    for d in userfiles public-userfiles plugins logs; do install -d -m 0770 -o 1000 -g 0 ${state}/$d; done

    # A first boot can get here before the VM resolves names: wait for DNS,
    # and retry the pull rather than fail on a transient.
    for _ in $(seq 1 30); do getent hosts registry-1.docker.io >/dev/null && break; sleep 10; done
    for _ in 1 2 3 4 5; do
      ${podman} image exists ${leantimeImage} && break
      ${podman} pull -q ${leantimeImage} >/dev/null && break
      sleep 30
    done
  '';

  # After the container answers: the schema (installed on the first start,
  # migrated on every later one), the break-glass admin, the sync's API user
  # and the owners named in leantimeAdmins. Idempotent.
  leantimeSetup = pkgs.writeShellScript "leantime-setup" ''
    set -euo pipefail
    umask 077
    q() { ${mysql} -N -B leantime -e "$1"; }
    for _ in $(seq 1 90); do
      curl -s -o /dev/null --max-time 5 http://127.0.0.1:${toString appPort}/ && break
      sleep 2
    done
    # On a new database this installs the schema and the local owner
    # leantime-admin@tappaas.invalid (the break-glass account, INSTALL.md);
    # on an installed one it runs the pending migrations.
    # Leantime 3.17.0's first install exits 1 after it has made the schema,
    # the owner and a default project (an authorization check that has no
    # user in the CLI); a second run finishes the migrations.
    migrate() {
      ${podman} exec leantime php bin/leantime db:migrate --no-interaction \
        --email=leantime-admin@tappaas.invalid --password="$(cat ${secrets}/admin)" \
        --company-name=TAPPaaS --first-name=TAPPaaS --last-name=Admin
    }
    migrate || { echo "leantime-setup: the first migration run failed, running it again"; migrate; }

    # The sync's account: an API key is a zp_user row with source 'api', the
    # key lt_<username>_<secret>, the secret checked with password_verify().
    # Role 40 (admin): it makes clients and projects. It is used on
    # 127.0.0.1 only; nginx does not pass /api/jsonrpc.
    keyf=${secrets}/sync-api-key
    key=""; [ -s "$keyf" ] && key="$(cat "$keyf")"
    user="$(printf '%s' "$key" | cut -d_ -f2)"
    if [ -z "$key" ] || [ -z "$(q "select id from zp_user where username = '$user' and source = 'api'")" ]; then
      user="$(openssl rand -hex 16)"
      secret="$(openssl rand -hex 16)"
      hash="$(printf '%s\n' "$secret" | ${podman} exec -i leantime php -r 'echo password_hash(trim(fgets(STDIN)), PASSWORD_DEFAULT);')"
      # shellcheck disable=SC2016 # a bcrypt or argon2 hash, literally
      case "$hash" in '$2y$'*|'$argon'*) ;; *) echo "leantime-setup: could not hash the API secret" >&2; exit 1 ;; esac
      q "delete from zp_user where source = 'api' and firstname = 'vikunja-to-leantime'"
      q "insert into zp_user (username, password, firstname, lastname, phone, role, status, source, notifications, createdOn, modified)
         values ('$user', '$hash', 'vikunja-to-leantime', ''', ''', '40', 'a', 'api', 0, utc_timestamp(), utc_timestamp())"
      printf 'lt_%s_%s' "$user" "$secret" > "$keyf"
      echo "leantime-setup: API user of vikunja-to-leantime made"
    fi
    uid="$(q "select id from zp_user where username = '$user' and source = 'api'")"
    install -d -m 0700 ${run}
    printf 'LEANTIME_API_KEY=%s\nLEANTIME_API_USER_ID=%s\n' "$(cat "$keyf")" "$uid" > ${run}/sync.env

    ${lib.concatMapStrings (u: ''
      q "update zp_user set role = '50' where source = 'oidc' and role <> '50'
         and (username = '${u}' or substring_index(username, '@', 1) = '${u}')"
    '') admins}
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
  # The instance's own name (leantime-<environment> in an environment): the VM
  # registers it with DHCP, which is how <vmname>.<zone>.internal resolves.
  networking.hostName = lib.mkDefault vmname;
  networking.firewall = { enable = true; allowedTCPPorts = [ 22 80 ]; };
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  # -- MariaDB -----------------------------------------------------------------
  services.mysql = {
    enable = true;
    package = pkgs.mariadb;
    settings.mysqld = {
      bind-address = "127.0.0.1";
      character-set-server = "utf8mb4";
      collation-server = "utf8mb4_unicode_ci";
    };
  };

  # -- Leantime ----------------------------------------------------------------
  virtualisation.podman = { enable = true; autoPrune = { enable = true; dates = "weekly"; }; };
  virtualisation.oci-containers.backend = "podman";
  virtualisation.oci-containers.containers.leantime = {
    image = leantimeImage;
    extraOptions = [ "--network=host" ];
    environmentFiles = [ "${run}/env" ];
    volumes = [
      "${state}/userfiles:/var/www/html/userfiles"
      "${state}/public-userfiles:/var/www/html/public/userfiles"
      "${state}/plugins:/var/www/html/app/Plugins"
      "${state}/logs:/var/www/html/storage/logs"
    ];
  };

  systemd.services.leantime-env = {
    description = "Build Leantime's environment (secrets, database, Authentik sign-in, image)";
    wantedBy = [ "multi-user.target" ];
    after = [ "mysql.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    requires = [ "mysql.service" ];
    before = [ "podman-leantime.service" ];
    path = [ pkgs.coreutils pkgs.gnused pkgs.openssl pkgs.getent ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = leantimeEnv; TimeoutStartSec = "15min"; };
  };

  systemd.services.podman-leantime = {
    after = [ "leantime-env.service" "mysql.service" ];
    requires = [ "leantime-env.service" "mysql.service" ];
    # identity:identity restarts leantime-env on a new client: the container
    # restarts with the new environment.
    partOf = [ "leantime-env.service" ];
  };

  systemd.services.leantime-setup = {
    description = "Leantime schema, break-glass admin, the sync's API user and owners";
    wantedBy = [ "multi-user.target" ];
    after = [ "podman-leantime.service" ];
    requires = [ "podman-leantime.service" ];
    partOf = [ "podman-leantime.service" ];
    path = [ pkgs.coreutils pkgs.curl pkgs.openssl ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = leantimeSetup; TimeoutStartSec = "10min"; };
  };
  # Owners in leantimeAdmins exist only after their first sign-in: look again.
  systemd.timers.leantime-setup = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "10min"; OnUnitActiveSec = "10min"; Unit = "leantime-setup-again.service"; };
  };
  systemd.services.leantime-setup-again = {
    description = "Run leantime-setup again (owners after their first sign-in)";
    serviceConfig = { Type = "oneshot"; ExecStart = "${pkgs.systemd}/bin/systemctl restart leantime-setup.service"; };
  };

  # A client written or removed without a restart: rebuild the environment.
  systemd.paths.leantime-secrets = {
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = [ "/etc/secrets/leantime.env" "${secrets}/local.env" ];
      Unit = "leantime-reconfigure.service";
    };
  };
  systemd.services.leantime-reconfigure = {
    description = "Restart Leantime for a new sign-in or local configuration";
    serviceConfig = { Type = "oneshot"; ExecStart = "${pkgs.systemd}/bin/systemctl restart leantime-env.service"; };
  };

  # -- nginx: the way in, without the JSON-RPC API ------------------------------
  # nginx matches locations on the decoded, slash-merged path, so /%61pi/jsonrpc
  # and //api//jsonrpc are refused too; Leantime itself routes on the same
  # normalized, case-insensitive segments. Anything naming jsonrpc is refused.
  services.nginx = {
    enable = true;
    recommendedProxySettings = false;
    virtualHosts.leantime = {
      default = true;
      listen = [ { addr = "0.0.0.0"; port = 80; } { addr = "[::]"; port = 80; } ];
      extraConfig = ''
        client_max_body_size 100M;
      '';
      locations."~* jsonrpc".return = "404";
      locations."~* ^/mcp(/|$)".return = "404";
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString appPort}";
        extraConfig = ''
          proxy_set_header Host $host;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_set_header X-Forwarded-Proto ${if published then "https" else "$scheme"};
          proxy_set_header X-Forwarded-Host $host;
          proxy_read_timeout 300s;
        '';
      };
    };
  };

  # -- The sync from Vikunja (vikunja:tasks) -----------------------------------
  systemd.services.vikunja-to-leantime = {
    description = "Copy Vikunja's projects, tasks and labels into Leantime (one way)";
    after = [ "leantime-setup.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.ConditionPathExists = [ syncEnv "${run}/sync.env" ];
    environment = {
      LEANTIME_URL = "http://127.0.0.1:${toString appPort}";
      STATE_DIR = "/var/lib/vikunja-to-leantime";
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${sync}/bin/vikunja-to-leantime";
      EnvironmentFile = [ syncEnv "${run}/sync.env" ];
      DynamicUser = true;
      StateDirectory = "vikunja-to-leantime";
      TimeoutStartSec = "30min";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
    };
  };
  systemd.timers.vikunja-to-leantime = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "5min"; OnUnitActiveSec = "10min"; };
  };
  # A new or changed token (vikunja:tasks rewrites its file): sync at once.
  systemd.paths.vikunja-to-leantime = {
    wantedBy = [ "multi-user.target" ];
    pathConfig = { PathChanged = [ syncEnv ]; Unit = "vikunja-to-leantime.service"; };
  };

  # -- Backup: daily database dump, kept 14 days --------------------------------
  # Uploaded files (/var/lib/leantime) and the dumps are on the VM's disk,
  # which backup:vm takes whole.
  systemd.tmpfiles.rules = [ "d /var/backup/leantime 0700 root root -" ];
  systemd.services.leantime-backup = {
    description = "Leantime daily database dump";
    after = [ "mysql.service" ];
    requires = [ "mysql.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "leantime-backup" ''
        set -euo pipefail
        dest=/var/backup/leantime/leantime-$(date +%F).sql.gz
        ${config.services.mysql.package}/bin/mysqldump --single-transaction --routines leantime | ${pkgs.gzip}/bin/gzip > "$dest.tmp"
        mv "$dest.tmp" "$dest"
        ${pkgs.findutils}/bin/find /var/backup/leantime -name 'leantime-*.sql.gz' -mtime +14 -delete
        echo "leantime-backup: $dest"
      '';
    };
  };
  systemd.timers.leantime-backup = {
    description = "Daily Leantime database dump at 02:40";
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*-*-* 02:40:00"; Persistent = true; };
  };

  # Leantime's CLI as the container runs it (INSTALL.md).
  environment.systemPackages = [
    pkgs.jq
    pkgs.curl
    (pkgs.writeShellScriptBin "leantime-cli" ''
      exec ${podman} exec -it leantime php bin/leantime "$@"
    '')
  ];
}
