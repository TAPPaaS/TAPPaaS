# Copyright (c) 2026 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ============================================================================
# TAPPaaS - Static deploy target
# ============================================================================
# Self-contained NixOS configuration, applied by update-os.sh on install and
# every update.
#
# A web server that follows one line of a project's builds repository:
#   - nginx serves /var/lib/static-target/current on port 8080;
#   - static-target-follow (a timer every two minutes, and at once when the
#     Stack manager configures it) runs bin/follow: the newest build of the
#     line is installed, its test/staging run against the site as
#     static-target-test (who cannot read the tokens), and the result set as
#     the commit's status "staging" on the forge;
#   - the Stack manager reaches it only as stack-target, whose keys
#     (stack-credential.sh) force one command, bin/configure, through sudo.
# bin/follow and bin/configure are follow.sh and configure.sh of the module,
# put there by update.sh.
# ============================================================================

{ config, lib, pkgs, modulesPath, ... }:

let
  moduleCfg = if builtins.pathExists ./static-target.json
              then builtins.fromJSON (builtins.readFile ./static-target.json)
              else {};
  vmname = moduleCfg.vmname or "static-target";
  state = "/var/lib/static-target";
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix
    # The TAPPaaS NixOS baseline every VM shares.
    /etc/nixos/tappaas-common.nix
  ];

  networking.hostName = lib.mkDefault vmname;
  networking.firewall = { enable = true; allowedTCPPorts = [ 22 8080 ]; };
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  services.nginx = {
    enable = true;
    virtualHosts.static-target = {
      default = true;
      listen = [ { addr = "0.0.0.0"; port = 8080; } { addr = "[::]"; port = 8080; } ];
      root = "${state}/current";
      locations."/".tryFiles = "$uri $uri/ $uri.html =404";
      # A link inside a build is never followed: only the path up to the
      # installed release (the `current` link the follow pass swaps) is.
      extraConfig = "disable_symlinks on from=$document_root;";
    };
  };
  # nginx reads the installed builds; nothing else of the state.
  systemd.services.nginx.serviceConfig.ReadOnlyPaths = [ state ];

  users.groups.static-target-test = { };
  users.users.static-target-test = { isSystemUser = true; group = "static-target-test"; home = "/var/empty"; };
  users.groups.stack-target = { };
  users.users.stack-target = {
    isSystemUser = true;
    group = "stack-target";
    home = "/var/lib/stack-target";
    createHome = true;
    shell = pkgs.bashInteractive;
  };
  security.sudo.extraRules = [{
    users = [ "stack-target" ];
    runAs = "root";
    commands = [{ command = "${state}/bin/configure"; options = [ "NOPASSWD" ]; }];
  }];

  systemd.tmpfiles.rules = [
    "d ${state} 0755 root root - -"
    "d ${state}/bin 0755 root root - -"
    "d ${state}/releases 0755 root root - -"
  ];

  systemd.services.static-target-follow = {
    description = "Static deploy target: install and test the newest build of its line";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = with pkgs; [ bash coreutils curl jq gnutar gzip util-linux findutils gnused ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.bash}/bin/bash ${state}/bin/follow";
      TimeoutStartSec = "20min";
    };
  };
  systemd.timers.static-target-follow = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "2min"; OnUnitInactiveSec = "2min"; };
  };
  environment.systemPackages = with pkgs; [ jq curl ];
}
