# ----------------------------------------
# TAPPaaS Community Module
# Name:    Forgejo — self-hosted Git service (Gitea fork)
# Type:    NixOS VM
# Zone:    srvWork
# Version: 17.0.1
# Date:    2026-06-01
# Author:  @ErikDaniel007
# License: MIT (Forgejo upstream)
# ----------------------------------------

{ config, pkgs, lib, ... }:

let
  versions = {
    forgejo    = "17.0.1";
    forgejoApp = pkgs.forgejo;  # resolved from nixpkgs — pin overrideAttrs if needed
  };

  # The site's own values (#282), not ours to guess: update-os.sh deploys the
  # module's config beside this file as /etc/nixos/forgejo.json, with the name
  # the proxy publishes it under and whether that name has a public record
  # (#715) — the immich/vaultwarden idiom. ROOT_URL is what Forgejo builds every
  # link and its OAuth callback from, so it must be the public https URL.
  moduleCfg   = if builtins.pathExists ./forgejo.json
                then builtins.fromJSON (builtins.readFile ./forgejo.json)
                else {};
  proxyCfg    = (moduleCfg.config or {})."network:proxy" or {};
  proxyDomain = proxyCfg.proxyDomain or (moduleCfg.proxyDomain or "");
  published   = proxyDomain != "" && (moduleCfg.proxyPublished or true);
  internalHost = "${moduleCfg.vmname or "forgejo"}.${let z = moduleCfg.zone0 or null; in if z == null then "srvWork" else z}.internal";
  rootUrl     = if published then "https://${proxyDomain}/" else "http://${internalHost}:3000/";

  # Forge-wide settings, from the module's fields (fields.json). At its default
  # a field writes nothing, so app.ini keeps Forgejo's own defaults.
  boolField = name: default:
    let v = moduleCfg.${name} or default; in
    assert lib.assertMsg (builtins.isBool v)
      "forgejo.json: ${name} must be true or false, not ${builtins.toJSON v}";
    v;
  exploreSignin  = boolField "forgejoExploreRequireSignin" false;
  passwordSignin = boolField "forgejoPasswordSignin" true;
  userVisibility = let v = moduleCfg.forgejoDefaultUserVisibility or "public"; in
    assert lib.assertOneOf "forgejoDefaultUserVisibility" v [ "public" "limited" "private" ];
    v;
  # The outsiders' group (identity's publicSignin): its members sign in
  # restricted (public repositories only) and may not create repositories.
  publicGroup = let v = moduleCfg.forgejoPublicGroup or ""; in
    assert lib.assertMsg (builtins.isString v && builtins.match "[A-Za-z0-9_-]*" v != null)
      "forgejo.json: forgejoPublicGroup must be a plain group name, not ${builtins.toJSON v}";
    v;
  # The team outsiders join at each sign-in, "org/team". Forgejo shows a
  # restricted account only what it is given, public repositories included,
  # so the team's repositories are what outsiders see. The team itself (its
  # repositories, read access) is made in the forge, not here.
  publicTeam = let v = moduleCfg.forgejoPublicTeam or ""; in
    assert lib.assertMsg (builtins.isString v && builtins.match "([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?" v != null)
      "forgejo.json: forgejoPublicTeam must be org/team, not ${builtins.toJSON v}";
    v;
  publicTeamMap =
    if publicGroup == "" || publicTeam == "" then ""
    else let p = lib.splitString "/" publicTeam; in
      builtins.toJSON { ${publicGroup} = { ${builtins.elemAt p 0} = [ (builtins.elemAt p 1) ]; }; };

  fcfg = config.services.forgejo;
  # The forgejo CLI as the service runs it: its user, work path and app.ini.
  forgejoCli = pkgs.writeShellScriptBin "forgejo-admin" ''
    exec ${pkgs.util-linux}/bin/runuser -u ${fcfg.user} -- \
      ${fcfg.package}/bin/forgejo --work-path ${fcfg.stateDir} \
        --custom-path ${fcfg.customDir} --config ${fcfg.customDir}/conf/app.ini "$@"
  '';

  # Every token of the forge, for a Stack manager's inventory (stack-credential.sh's
  # inventory part): per token its account, name, scopes, when it was made and
  # last used (Forgejo moves updated_unix on use). Never token_hash, token_salt or
  # token_last_eight: the columns are named one by one, read-only.
  tokenInventory = pkgs.writeShellScriptBin "forgejo-token-inventory" ''
    exec ${pkgs.util-linux}/bin/runuser -u ${fcfg.user} -- ${pkgs.sqlite}/bin/sqlite3 -readonly -json ${fcfg.database.path} \
      'SELECT u.lower_name AS account, t.name AS name, t.scope AS scope, t.created_unix AS created, t.updated_unix AS used, t.resource_all_repos AS allRepositories FROM access_token t JOIN "user" u ON u.id = t.uid ORDER BY u.lower_name, t.name;'
  '';
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix
    # The TAPPaaS NixOS baseline every VM shares (#324), shipped by update-os.sh
    # before every rebuild; it imports the site's time and locale.
    /etc/nixos/tappaas-common.nix
    # When this guest captures its declared paths, if it captures at all (#691).
    # Always present: update-os.sh ships an empty one, and backup:filesystem
    # overwrites it with the real trigger.
    /etc/nixos/tappaas-backup.nix
  ];

  # Everything a TAPPaaS VM has in common -- boot, cloud-init, NetworkManager,
  # the tappaas user and sudo, ssh, qemu-guest, serial console, zram/oomd, nix
  # settings and gc, the site's time zone -- comes from the baseline (#324).
  # This file states only what forgejo adds or changes.

  system.stateVersion = "25.05";

  # === Networking ===
  # The instance's own name (forgejo-<environment> in an environment): the VM
  # registers it with DHCP, which is how <vmname>.<zone>.internal resolves.
  networking.hostName = lib.mkDefault (moduleCfg.vmname or "forgejo");

  networking.firewall = {
    enable          = true;
    allowedTCPPorts = [ 22 3000 ];
  };

  # === SSH: keys only (the baseline's defaults allow passwords) ===
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  # === Forgejo service ===
  services.forgejo = {
    enable   = true;
    package  = versions.forgejoApp;

    settings = {
      DEFAULT = {
        APP_NAME = lib.mkDefault "Forgejo";
      };

      server = {
        HTTP_PORT        = lib.mkDefault 3000;
        SSH_PORT         = lib.mkDefault 22;
        START_SSH_SERVER = lib.mkDefault false;  # Use system OpenSSH
        # From the site (#282): the public https URL when published, else the
        # internal address. SSH clones use the internal name (port 22 is not
        # proxied).
        ROOT_URL         = rootUrl;
        DOMAIN           = if published then proxyDomain else internalHost;
        SSH_DOMAIN       = internalHost;
      };

      database = {
        # SQLite is the default backend — sufficient for single-team use.
        # Switch to postgres if concurrent load exceeds 50 users:
        #   DB_TYPE  = "postgres";
        #   HOST     = "127.0.0.1:5432";
        #   NAME     = "forgejo";
        #   USER     = "forgejo";
        DB_TYPE = lib.mkDefault "sqlite3";
        PATH    = lib.mkDefault "/var/lib/forgejo/data/forgejo.db";
      };

      repository = {
        ROOT = lib.mkDefault "/var/lib/forgejo/repositories";
      };

      # Accounts come from the site's Authentik (#282): no local sign-up page;
      # a first SSO login creates the account. While the name is unpublished
      # there is no SSO, and registration is closed altogether. The NixOS module
      # sets INSTALL_LOCK and generates SECRET_KEY / INTERNAL_TOKEN itself (no
      # web installer). No local admin is created: INSTALL.md §Local admin.
      service = {
        DEFAULT_ORG_VISIBILITY           = lib.mkDefault "private";
        DISABLE_REGISTRATION             = !published;
        ALLOW_ONLY_EXTERNAL_REGISTRATION = true;
        SHOW_REGISTRATION_BUTTON         = false;
      } // lib.optionalAttrs (userVisibility != "public") {
        DEFAULT_USER_VISIBILITY = userVisibility;
      } // lib.optionalAttrs (!passwordSignin) {
        # People sign in with Authentik only: no password form, and basic auth
        # takes tokens only (Forgejo tries access and OAuth tokens before it).
        ENABLE_INTERNAL_SIGNIN      = false;
        ENABLE_BASIC_AUTHENTICATION = false;
      };

      oauth2_client = {
        ENABLE_AUTO_REGISTRATION = true;
        # Authentik's preferred_username arrives as the OIDC nickname.
        USERNAME                 = "nickname";
        # The IdP is the site's own Authentik with verified e-mail: an SSO login
        # attaches to the local account with the same e-mail without a prompt.
        ACCOUNT_LINKING          = "auto";
        UPDATE_AVATAR            = false;
      };

      # OpenID 2.0 (the pre-OIDC protocol) sign-in: off, Authentik is the IdP.
      openid = {
        ENABLE_OPENID_SIGNIN = false;
        ENABLE_OPENID_SIGNUP = false;
      };

      mailer = {
        ENABLED = lib.mkDefault false;  # Configure in INSTALL.md §Post-install
      };

      log = {
        MODE  = lib.mkDefault "file";
        LEVEL = lib.mkDefault "Info";
      };

      webhook = {
        ALLOWED_HOST_LIST = lib.mkDefault "loopback,private";
      };
    } // lib.optionalAttrs exploreSignin {
      # Listing accounts, organisations and repositories needs a sign-in (the
      # explore pages and GET /api/v1/users/search). Not [service]
      # REQUIRE_SIGNIN_VIEW: that also refuses anonymous clones of public repos.
      "service.explore" = { REQUIRE_SIGNIN_VIEW = true; };
    };
  };

  # === SSO: the Authentik login source (#282) ===
  #
  # identity:identity registers an OIDC application for this module and writes
  # its client to /etc/secrets/forgejo.env (OIDC_CLIENT_ID / _SECRET /
  # _DISCOVERY_URI), then restarts this unit — the module's
  # identity.configureService. It keeps ONE Forgejo login source named
  # "authentik" in step with that client (add-oauth, else update-oauth). The
  # groups claim carries "admin" for members of Authentik's forgejo-admins
  # (identity.adminGroupClaim), and Forgejo makes those users site admins.
  # Members of forgejoPublicGroup (outsiders, identity's publicSignin) get that
  # group in the claim too (identity.publicGroupField), and Forgejo marks them
  # restricted at every sign-in; everyone else is unrestricted. Unset: the
  # source's restricted group is cleared.
  # forgejoPublicTeam: they join that team at every sign-in (and leave it when
  # they leave the group); a restricted account sees nothing else.
  # No client (unpublished, or identity removed): the source is deleted, so the
  # login page offers no button that cannot work.
  systemd.services.forgejo-configure-oidc = {
    description = "Configure the Authentik login source in Forgejo";
    wantedBy    = [ "multi-user.target" ];
    after       = [ "forgejo.service" ];
    requires    = [ "forgejo.service" ];
    serviceConfig = {
      Type            = "oneshot";
      RemainAfterExit = true;
      EnvironmentFile = "-/etc/secrets/forgejo.env";
    };
    path = [ forgejoCli pkgs.curl pkgs.gawk pkgs.coreutils ];
    script = ''
      set -euo pipefail
      ready=0
      for _ in $(seq 1 60); do
        if curl -sf --max-time 5 http://127.0.0.1:3000/api/healthz >/dev/null; then ready=1; break; fi
        sleep 2
      done
      [ "$ready" -eq 1 ] || { echo "forgejo-configure-oidc: forgejo never became healthy" >&2; exit 1; }

      ID="$(forgejo-admin admin auth list 2>/dev/null | awk 'NR>1 && $2=="authentik" {print $1; exit}')"
      if [ -z "''${OIDC_CLIENT_ID:-}" ] || [ -z "''${OIDC_CLIENT_SECRET:-}" ] || [ -z "''${OIDC_DISCOVERY_URI:-}" ]; then
        if [ -n "$ID" ]; then
          forgejo-admin admin auth delete --id "$ID"
          echo "forgejo-configure-oidc: no OIDC client — removed the authentik login source"
        else
          echo "forgejo-configure-oidc: no OIDC client — SSO off"
        fi
        exit 0
      fi

      ARGS=(--name authentik --provider openidConnect
            --key "$OIDC_CLIENT_ID" --secret "$OIDC_CLIENT_SECRET"
            --auto-discover-url "$OIDC_DISCOVERY_URI"
            --scopes openid --scopes email --scopes profile --scopes groups
            --group-claim-name groups --admin-group admin
            --restricted-group ${lib.escapeShellArg publicGroup}
            --group-team-map ${lib.escapeShellArg publicTeamMap}
            --group-team-map-removal
            --skip-local-2fa)
      # Forgejo resolves and fetches the discovery URL itself when the source is
      # added or updated — with Go's own resolver, reading /etc/resolv.conf. A
      # NixOS switch restarts this unit while the network units restart too, and
      # in that window the lookup fails ("lookup identity.hrossen.dk: no such
      # host"; curl, through the system resolver, still answered). Twice that
      # failed forgejo's OS update and stopped the 2026-10-10 boundary: retry.
      for attempt in $(seq 1 12); do
        if [ -z "$ID" ]; then
          if forgejo-admin admin auth add-oauth "''${ARGS[@]}"; then
            echo "forgejo-configure-oidc: authentik login source added"; exit 0
          fi
        elif forgejo-admin admin auth update-oauth --id "$ID" "''${ARGS[@]}"; then
          echo "forgejo-configure-oidc: authentik login source $ID updated"; exit 0
        fi
        echo "forgejo-configure-oidc: attempt $attempt failed — retrying in 10 s" >&2
        sleep 10
      done
      echo "forgejo-configure-oidc: Forgejo could not reach $OIDC_DISCOVERY_URI in 2 minutes" >&2
      exit 1
    '';
  };

  # === Data directories ===
  # Owned by the user Forgejo runs as. These said git:git, a user this VM never
  # had: tmpfiles skipped both lines and every nightly backup failed with
  # 217/USER (found on hrossen 2026-10-06, #282's live test).
  systemd.tmpfiles.rules = [
    # A Stack manager's token inventory (below): its keys, one line per manager.
    "d /var/lib/stack-inventory/.ssh 0700 stack-inventory stack-inventory -"
    "f /var/lib/stack-inventory/.ssh/authorized_keys 0600 stack-inventory stack-inventory -"
    "d /var/lib/forgejo/repositories 0750 ${fcfg.user} ${fcfg.group} -"
    "d /var/backup/forgejo            0700 ${fcfg.user} ${fcfg.group} -"
  ];

  # === Backup: daily dump of repositories + SQLite ===
  systemd.services.forgejo-backup = {
    description = "Forgejo daily backup";
    after       = [ "forgejo.service" ];
    serviceConfig = {
      Type    = "oneshot";
      User    = fcfg.user;
      ExecStart = pkgs.writeShellScript "forgejo-backup" ''
        set -euo pipefail
        DEST=/var/backup/forgejo/forgejo-$(date +%F)
        mkdir -p "$DEST"
        # Repositories (bare git)
        ${pkgs.rsync}/bin/rsync -a /var/lib/forgejo/repositories/ "$DEST/repositories/"
        # SQLite DB — pause Forgejo write-ahead log with PRAGMA
        ${pkgs.sqlite}/bin/sqlite3 /var/lib/forgejo/data/forgejo.db \
          "VACUUM INTO '$DEST/forgejo.db.bak';"
        echo "Backup complete: $DEST"
      '';
    };
  };
  systemd.timers.forgejo-backup = {
    description         = "Daily Forgejo backup at 03:00";
    wantedBy            = [ "timers.target" ];
    timerConfig.OnCalendar = "*-*-* 03:00:00";
    timerConfig.Persistent = true;
  };

  # === Backup rotation (30 days) ===
  systemd.services.forgejo-cleanup = {
    description = "Remove Forgejo backups older than 30 days";
    serviceConfig = {
      Type    = "oneshot";
      User    = "root";
      ExecStart = pkgs.writeShellScript "forgejo-cleanup" ''
        ${pkgs.findutils}/bin/find /var/backup/forgejo -maxdepth 1 -type d -mtime +30 -exec rm -rf {} +
      '';
    };
  };
  systemd.timers.forgejo-cleanup = {
    description         = "Monthly Forgejo backup cleanup";
    wantedBy            = [ "timers.target" ];
    timerConfig.OnCalendar = "monthly";
    timerConfig.Persistent = true;
  };

  # === Outsiders create no repositories ===
  # Forgejo has no per-group repository limit, only a site-wide one that would
  # stop organisations too. So every few minutes each restricted account made
  # by an Authentik sign-in and still at the default limit (-1) gets 0. A limit
  # an admin set by hand is kept, and so is every local account's: TAPPaaS's
  # own restricted service accounts (push-*, site-*) are never touched.
  systemd.services.forgejo-public-repo-limit = lib.mkIf (publicGroup != "") {
    description = "Restricted Forgejo accounts may not create repositories";
    after       = [ "forgejo.service" ];
    serviceConfig = {
      Type      = "oneshot";
      User      = fcfg.user;
      ExecStart = pkgs.writeShellScript "forgejo-public-repo-limit" ''
        ${pkgs.sqlite}/bin/sqlite3 ${fcfg.database.path} < ${pkgs.writeText "forgejo-public-repo-limit.sql" ''
          .timeout 10000
          UPDATE "user" SET max_repo_creation = 0
           WHERE type = 0 AND is_restricted = 1 AND max_repo_creation = -1
             AND login_type = 6
             AND login_source = (SELECT id FROM login_source WHERE name = 'authentik');
          SELECT changes();
        ''}
      '';
    };
  };
  systemd.timers.forgejo-public-repo-limit = lib.mkIf (publicGroup != "") {
    description           = "Restricted Forgejo accounts may not create repositories";
    wantedBy              = [ "timers.target" ];
    timerConfig.OnBootSec = "5min";
    timerConfig.OnUnitActiveSec = "5min";
  };

  # === System packages ===
  # vim, wget, curl, htop and git come from the baseline.
  environment.systemPackages = with pkgs; [ rsync sqlite forgejoCli tokenInventory ];

  # === A Stack manager's token inventory ===
  # stack-inventory has no rights of its own: its keys (one line per manager,
  # written by stack-credential.sh) each force the one command below, which it
  # may run through sudo and nothing else.
  users.groups.stack-inventory = { };
  users.users.stack-inventory = {
    isSystemUser = true;
    group = "stack-inventory";
    home = "/var/lib/stack-inventory";
    createHome = true;
    shell = pkgs.bashInteractive;
  };
  security.sudo.extraRules = [{
    users = [ "stack-inventory" ];
    runAs = "root";
    commands = [{ command = "/run/current-system/sw/bin/forgejo-token-inventory"; options = [ "NOPASSWD" ]; }];
  }];
}
