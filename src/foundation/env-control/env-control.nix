# ----------------------------------------
# env-control — an Environment's control plane (ADR-054 D3).
#
# The VM the Environment's Stack managers run on. Each Stack manager is an
# application module installed onto it by module-manager; its executables and
# descriptor go under /var/lib/tappaas/stack/<name>/ (D7), its config and
# desired state under ~tappaas/config/<stack>/ (D12). Nothing here knows a
# Stack: the stackHost service makes a manager's directories when it is
# installed.
# ----------------------------------------

{ config, lib, pkgs, modulesPath, system, ... }:

{
  imports = [
    /etc/nixos/hardware-configuration.nix
    # The TAPPaaS NixOS baseline every VM shares (#324).
    /etc/nixos/tappaas-common.nix
    /etc/nixos/tappaas-backup.nix
  ];

  # The instance's own name (env-control-<env>), so its DNS name follows it.
  networking.hostName = let
    cfg = if builtins.pathExists ./env-control.json
          then builtins.fromJSON (builtins.readFile ./env-control.json)
          else {};
  in lib.mkDefault (cfg.vmname or "env-control");

  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  # SSH, and the Environment Console (D7) for the proxy; who may reach the
  # console is the site's decision, made by network:proxy and network:rules.
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 9097 ];
  };

  # The Environment Console (ADR-054 D7). Its build is the mothership's
  # console, copied here by env-control's update (nix copy) and linked as
  # /var/lib/tappaas/env-console/current; its settings (environment, group,
  # the proxy's address) are in the env file the same update writes. It runs as
  # env-console, never tappaas, and may run only the Stack managers' own
  # binaries, each as its manager's user (sudo, below).
  # stack-managers is made by stackHost when it adds a manager's user, as the
  # stack-<stack> groups are, so a rebuild never resets its members.
  users.groups.env-console = { };
  users.users.env-console = {
    isSystemUser = true;
    group = "env-console";
    home = "/var/lib/tappaas/env-console";
  };
  security.sudo.extraRules = [
    {
      users = [ "env-console" ];
      runAs = "%stack-managers";
      commands = [ { command = "/var/lib/tappaas/stack/*/bin/*"; options = [ "NOPASSWD" ]; } ];
    }
  ];
  systemd.services.tappaas-env-console = {
    description = "TAPPaaS Environment Console";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.ConditionPathExists = [ "/var/lib/tappaas/env-console/current/bin/console" "/var/lib/tappaas/env-console/env" ];
    path = [ "/run/wrappers" ];
    serviceConfig = {
      User = "env-console";
      Group = "env-console";
      EnvironmentFile = "/var/lib/tappaas/env-console/env";
      ExecStart = "/var/lib/tappaas/env-console/current/bin/console environment";
      Restart = "always";
      RestartSec = 5;
    };
  };

  # The Environment CMDB (ADR-054 D13): cmdb-controller in its environment
  # mode, with a store of its own. Its build is the mothership's, copied here by
  # env-control's update and linked as /var/lib/env-cmdb/current. It runs as
  # env-cmdb and reaches its database over PostgreSQL's socket by peer
  # authentication; nothing else may. Its API listens on loopback only:
  #   - each Stack manager reports with a token of its own (tokens/<component>,
  #     made by stackHost, the manager's copy in its credentials/), and may
  #     report only objects of the classes its model declares;
  #   - the Environment Console reads with reader-token.
  # It has no model of its own: it reads each manager's cmdb-model.json from
  # /var/lib/tappaas/stack/ and starts again when a manager comes or goes.
  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_16;
    ensureDatabases = [ "env-cmdb" ];
    ensureUsers = [ { name = "env-cmdb"; ensureDBOwnership = true; } ];
  };
  # btree_gist carries the history's exclusion constraints (cmdb-v1.sql).
  systemd.services.env-cmdb-db = {
    description = "Give the Environment CMDB's database btree_gist";
    wantedBy = [ "multi-user.target" ];
    after = [ "postgresql.service" "postgresql-setup.service" ];
    requires = [ "postgresql.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; User = "postgres"; };
    script = ''
      ${config.services.postgresql.package}/bin/psql -d env-cmdb -v ON_ERROR_STOP=1 \
        -c 'CREATE EXTENSION IF NOT EXISTS btree_gist'
    '';
  };
  users.groups.env-cmdb = { };
  users.users.env-cmdb = {
    isSystemUser = true;
    group = "env-cmdb";
    home = "/var/lib/env-cmdb";
  };
  # The reader token: env-cmdb's, readable by the console's group.
  systemd.services.env-cmdb-token = {
    description = "Generate the token the Environment Console reads the CMDB with";
    wantedBy = [ "multi-user.target" ];
    before = [ "env-cmdb.service" ];
    unitConfig.ConditionPathExists = "!/var/lib/env-cmdb/reader-token";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "env-cmdb-token" ''
        ${pkgs.openssl}/bin/openssl rand -hex 32 \
          | ${pkgs.coreutils}/bin/install -m 0640 -o env-cmdb -g env-console /dev/stdin /var/lib/env-cmdb/reader-token
      '';
    };
  };
  systemd.services.env-cmdb = {
    description = "The Environment CMDB (cmdb-controller, environment mode)";
    wantedBy = [ "multi-user.target" ];
    after = [ "postgresql.service" "env-cmdb-db.service" "env-cmdb-token.service" ];
    requires = [ "postgresql.service" "env-cmdb-db.service" ];
    wants = [ "env-cmdb-token.service" ];
    unitConfig.ConditionPathExists = "/var/lib/env-cmdb/current/bin/cmdb-controller";
    environment = {
      CMDB_MODE = "environment";
      CMDB_PGDATABASE = "env-cmdb";
      CMDB_PGUSER = "env-cmdb";
      CMDB_LISTEN = "127.0.0.1:9098";
      CMDB_TOKEN_FILE = "/var/lib/env-cmdb/reader-token";
      CMDB_TOKENS_DIR = "/var/lib/env-cmdb/tokens";
      CMDB_STACK_DIR = "/var/lib/tappaas/stack";
      CMDB_SHARE = "/var/lib/env-cmdb/current";
    };
    serviceConfig = {
      User = "env-cmdb";
      Group = "env-cmdb";
      ExecStart = "/var/lib/env-cmdb/current/bin/cmdb-controller serve";
      # It exits when the models or tokens change, and is started again.
      Restart = "always";
      RestartSec = 3;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };

  # Where Stack managers live (D7) and keep their state (D12). The tappaas user
  # is the baseline's, and its group is `users`: there is no group tappaas.
  # Each manager runs as a user of its own (stackHost makes it), so ~tappaas
  # and ~tappaas/config can be passed through but not listed;
  # ~tappaas/config/<stack>/ is open to its Stack's group only.
  users.users.tappaas.homeMode = "711";
  systemd.tmpfiles.rules = [
    "d /var/lib/tappaas 0755 root root -"
    "d /var/lib/tappaas/stack 0755 tappaas users -"
    "d /home/tappaas/config 0711 tappaas users -"
    "d /var/lib/tappaas/env-console 0750 env-console env-console -"
    # passed through to reader-token; tokens/ is env-cmdb's alone
    "d /var/lib/env-cmdb 0711 env-cmdb env-cmdb -"
    "d /var/lib/env-cmdb/tokens 0700 env-cmdb env-cmdb -"
  ];

  environment.systemPackages = with pkgs; [ jq curl ];

  system.stateVersion = "25.05";
}
