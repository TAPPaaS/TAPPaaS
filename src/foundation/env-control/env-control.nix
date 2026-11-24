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

  # SSH only, for now: the Environment Console (D7) adds its port when it comes.
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 ];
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
  ];

  environment.systemPackages = with pkgs; [ jq ];

  system.stateVersion = "25.05";
}
