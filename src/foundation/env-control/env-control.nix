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
  ];

  environment.systemPackages = with pkgs; [ jq ];

  system.stateVersion = "25.05";
}
