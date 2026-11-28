# Copyright (c) 2026 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ============================================================================
# TAPPaaS - Woodpecker image builder
# ============================================================================
# Self-contained NixOS configuration, applied by update-os.sh on install and
# every update (built on the mothership against the release's nixpkgs).
#
# A Woodpecker agent for one repository's image pipelines: the NixOS template
# (a nix build that boots a VM, so it wants KVM) and the OPNsense firewall
# image (written inside a FreeBSD VM, since Linux cannot write UFS2).
#
#   - the agent runs steps on this VM itself (the local backend), as the
#     static user woodpecker-builder in the kvm group; nix builds go through the
#     daemon, which offers the kvm system feature;
#   - it takes a workflow only when it is from woodpeckerBuilderRepo AND carries
#     the label image-builder: "true" (a required label); every other workflow
#     stays with the server's own agent;
#   - it connects to its server (woodpeckerBuilderServer) on port 9000, with the
#     server's agent secret; update.sh writes both to agent.env;
#   - what the builder user may reach on the site's networks is fenced
#     (woodpecker-builder-egress): DNS, its server's gRPC port, and the names
#     update.sh lists in egress.env (the forge to clone, the artifact
#     repository to upload). Everything else private is refused; the internet
#     is open (nixpkgs cache, base images, GitHub).
# ============================================================================

{ config, lib, pkgs, modulesPath, ... }:

let
  moduleCfg = if builtins.pathExists ./woodpecker-builder.json
              then builtins.fromJSON (builtins.readFile ./woodpecker-builder.json)
              else {};
  vmname = moduleCfg.vmname or "woodpecker-builder";
  repo = let r = moduleCfg.woodpeckerBuilderRepo or null; in if r == null then "tappaas/TAPPaaS" else r;
  state = "/var/lib/woodpecker-builder";
  user = "woodpecker-builder";

  # What an image pipeline step finds on PATH.
  tools = with pkgs; [
    bash coreutils findutils gnugrep gnused gawk gnutar gzip bzip2 xz zstd util-linux procps
    git git-lfs woodpecker-plugin-git openssh
    nix qemu_kvm cdrkit curl jq openssl iproute2 file
  ];

  egressScript = pkgs.writeShellScript "woodpecker-builder-egress" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.iptables pkgs.gawk pkgs.gnused pkgs.getent pkgs.coreutils ]}
    allow=""
    [ -r ${state}/egress.env ] && allow="$(sed -n 's/^ALLOW=//p' ${state}/egress.env | tail -1)"
    iptables -N TAPPAAS-BUILDER 2>/dev/null || true
    iptables -F TAPPAAS-BUILDER
    iptables -C OUTPUT -m owner --uid-owner ${user} -j TAPPAAS-BUILDER 2>/dev/null \
      || iptables -I OUTPUT 1 -m owner --uid-owner ${user} -j TAPPAAS-BUILDER
    iptables -A TAPPAAS-BUILDER -o lo -j RETURN
    iptables -A TAPPAAS-BUILDER -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
    for ns in $(awk '/^nameserver/ && $2 !~ /:/ {print $2}' /etc/resolv.conf); do
      iptables -A TAPPAAS-BUILDER -d "$ns" -p udp --dport 53 -j RETURN
      iptables -A TAPPAAS-BUILDER -d "$ns" -p tcp --dport 53 -j RETURN
    done
    missing=""
    for hp in $allow; do
      h="''${hp%:*}"; p="''${hp##*:}"
      ips="$(getent ahostsv4 "$h" | awk '{print $1}' | sort -u)" || true
      [ -n "$ips" ] || { missing="$missing $h"; continue; }
      for ip in $ips; do iptables -A TAPPAAS-BUILDER -d "$ip" -p tcp --dport "$p" -j RETURN; done
    done
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16; do
      iptables -A TAPPAAS-BUILDER -d "$net" -j REJECT --reject-with icmp-port-unreachable
    done
    iptables -A TAPPAAS-BUILDER -j RETURN
    # IPv6: the site's own networks are public prefixes, which the VM cannot
    # tell from the internet's, so the builder user gets no IPv6 at all. A
    # refused connection makes clients fall back at once to IPv4, where the
    # fence above applies (the internet stays reachable over IPv4).
    ip6tables -N TAPPAAS-BUILDER 2>/dev/null || true
    ip6tables -F TAPPAAS-BUILDER
    ip6tables -C OUTPUT -m owner --uid-owner ${user} -j TAPPAAS-BUILDER 2>/dev/null \
      || ip6tables -I OUTPUT 1 -m owner --uid-owner ${user} -j TAPPAAS-BUILDER
    ip6tables -A TAPPAAS-BUILDER -o lo -j RETURN
    ip6tables -A TAPPAAS-BUILDER -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
    ip6tables -A TAPPAAS-BUILDER -p tcp -j REJECT --reject-with tcp-reset
    ip6tables -A TAPPAAS-BUILDER -j REJECT --reject-with icmp6-adm-prohibited
    # A name that does not resolve yet: fenced out for now, retried by systemd.
    [ -z "$missing" ] || { echo "woodpecker-builder-egress: not resolvable:$missing — retrying"; exit 1; }
    echo "woodpecker-builder-egress: the builder reaches the internet (IPv4), DNS and ''${allow:-nothing else}; other private addresses and all IPv6 refused"
  '';
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix
    # The TAPPaaS NixOS baseline every VM shares.
    /etc/nixos/tappaas-common.nix
  ];

  networking.hostName = lib.mkDefault vmname;
  # Outbound only: the agent dials its server.
  networking.firewall = { enable = true; allowedTCPPorts = [ 22 ]; };
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  # -- KVM: the guest runs with cputype host; the node offers nested virtualisation.
  boot.kernelModules = [ "kvm-amd" "kvm-intel" ];

  # -- Nix: builds that need KVM (the NixOS image's VM) run here.
  nix.settings = {
    system-features = [ "kvm" "big-parallel" "nixos-test" "benchmark" ];
    experimental-features = [ "nix-command" "flakes" ];
  };
  nix.gc = { automatic = true; dates = "weekly"; options = "--delete-older-than 14d"; };

  users.groups.${user} = { };
  users.users.${user} = {
    isSystemUser = true;
    group = user;
    extraGroups = [ "kvm" ];
    home = state;
  };
  systemd.tmpfiles.rules = [
    "d ${state} 0750 ${user} ${user} - -"
    "d ${state}/work 0750 ${user} ${user} 7d -"
    "d ${state}/tmp 0750 ${user} ${user} 2d -"
  ];

  environment.systemPackages = tools;

  systemd.services.woodpecker-builder-egress = {
    description = "Woodpecker builder: what pipeline steps may reach on the site's networks";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = egressScript; Restart = "on-failure"; RestartSec = 15; };
  };

  # -- The agent ---------------------------------------------------------------
  # Not services.woodpecker-agents: its unit is a DynamicUser with PrivateDevices,
  # which takes away /dev/kvm and the stable user the egress fence matches.
  systemd.services.woodpecker-builder-agent = {
    description = "Woodpecker builder: the agent for ${repo}'s image pipelines";
    after = [ "network-online.target" "woodpecker-builder-egress.service" "nix-daemon.service" ];
    wants = [ "network-online.target" "woodpecker-builder-egress.service" ];
    wantedBy = [ "multi-user.target" ];
    # update.sh writes the server's address and secret; until then, nothing to run.
    unitConfig.ConditionPathExists = "${state}/agent.env";
    path = tools;
    environment = {
      WOODPECKER_BACKEND = "local";
      WOODPECKER_MAX_WORKFLOWS = "1";
      # repo: only this repository; !image-builder: only workflows that ask for it.
      WOODPECKER_AGENT_LABELS = "repo=${repo},!image-builder=true";
      WOODPECKER_HEALTHCHECK_ADDR = "127.0.0.1:3000";
      WOODPECKER_AGENT_CONFIG_FILE = "${state}/agent.conf";
      WOODPECKER_BACKEND_LOCAL_TEMP_DIR = "${state}/work";
      WOODPECKER_GRPC_SECURE = "false";
      HOME = state;
      TMPDIR = "${state}/tmp";
      NIX_REMOTE = "daemon";
    };
    serviceConfig = {
      User = user;
      Group = user;
      EnvironmentFile = "${state}/agent.env";
      ExecStart = lib.getExe pkgs.woodpecker-agent;
      Restart = "always";
      RestartSec = 10;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      # The nix daemon's socket: builds run in the daemon, not under this unit.
      ReadWritePaths = [ state "/nix/var/nix/daemon-socket" ];
      PrivateTmp = true;
    };
  };

  system.stateVersion = "25.05";
}
