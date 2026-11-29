# Copyright (c) 2026 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ============================================================================
# TAPPaaS - Woodpecker test runner
# ============================================================================
# Self-contained NixOS configuration, applied by update-os.sh on install and
# every update (built on the mothership against the release's nixpkgs).
#
# A Woodpecker agent for one repository's test pipelines: the code of any
# writer's branch, so it trusts nothing it runs and holds nothing worth taking.
#
#   - steps run in fresh, unprivileged Docker containers (the server allows no
#     privileged plugin, the repository is untrusted: no volumes, no host
#     network); each container is capped (memory, CPU), two workflows at most;
#   - it takes a workflow only when it is from woodpeckerTesterRepo AND carries
#     the label ci-test: "true" (a required label); every other workflow stays
#     with the server's own agent or the image builder;
#   - it connects to its server (woodpeckerTesterServer) on port 9000 with the
#     server's agent secret; update.sh writes both to agent.env;
#   - containers reach the internet (images are pulled by the host, but a suite
#     may fetch a package), the site's DNS and the forge (to clone) — never
#     another address on the site's networks, never the VM itself, no IPv6;
#   - no secret is ever put here: the test pipelines declare none.
# ============================================================================

{ config, lib, pkgs, modulesPath, ... }:

let
  moduleCfg = if builtins.pathExists ./woodpecker-tester.json
              then builtins.fromJSON (builtins.readFile ./woodpecker-tester.json)
              else {};
  vmname = moduleCfg.vmname or "woodpecker-tester";
  repo = let r = moduleCfg.woodpeckerTesterRepo or null; in if r == null then "tappaas/TAPPaaS" else r;
  state = "/var/lib/woodpecker-tester";

  # What a container may reach beyond the internet: the site's resolvers and the
  # names update.sh lists in egress.env (the forge, for the clone). Docker keeps
  # the DOCKER-USER chain for rules of the host's own.
  egressScript = pkgs.writeShellScript "woodpecker-tester-egress" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.iptables pkgs.iproute2 pkgs.gawk pkgs.gnused pkgs.getent pkgs.coreutils ]}
    for _ in $(seq 60); do
      up="$(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')"
      [ -z "$up" ] || break
      sleep 1
    done
    [ -n "$up" ] || { echo "woodpecker-tester-egress: no default route after 60s"; exit 1; }
    allow=""
    [ -r ${state}/egress.env ] && allow="$(sed -n 's/^ALLOW=//p' ${state}/egress.env | tail -1)"
    iptables -N DOCKER-USER 2>/dev/null || true
    iptables -F DOCKER-USER
    iptables -A DOCKER-USER -o "$up" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
    for ns in $(awk '/^nameserver/ && $2 !~ /:/ {print $2}' /etc/resolv.conf); do
      iptables -A DOCKER-USER -o "$up" -d "$ns" -p udp --dport 53 -j RETURN
      iptables -A DOCKER-USER -o "$up" -d "$ns" -p tcp --dport 53 -j RETURN
    done
    missing=""
    for hp in $allow; do
      h="''${hp%:*}"; p="''${hp##*:}"
      ips="$(getent ahostsv4 "$h" | awk '{print $1}' | sort -u)" || true
      [ -n "$ips" ] || { missing="$missing $h"; continue; }
      for ip in $ips; do iptables -A DOCKER-USER -o "$up" -d "$ip" -p tcp --dport "$p" -j RETURN; done
    done
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16; do
      iptables -A DOCKER-USER -o "$up" -d "$net" -j REJECT --reject-with icmp-port-unreachable
    done
    iptables -A DOCKER-USER -j RETURN
    [ -z "$missing" ] || { echo "woodpecker-tester-egress: not resolvable:$missing — retrying"; exit 1; }
    echo "woodpecker-tester-egress: containers reach the internet, DNS and ''${allow:-nothing else}; other private addresses refused"
  '';
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix
    # The TAPPaaS NixOS baseline every VM shares.
    /etc/nixos/tappaas-common.nix
  ];

  networking.hostName = lib.mkDefault vmname;
  networking.firewall = {
    enable = true;
    allowedTCPPorts = [ 22 ];
    # Containers never reach the VM itself (its sshd included): anything that
    # arrives from a Docker bridge is refused before the allowed ports apply.
    extraCommands = ''
      iptables -I nixos-fw 1 -i docker0 -j nixos-fw-refuse
      iptables -I nixos-fw 1 -i br-+ -j nixos-fw-refuse
    '';
    extraStopCommands = ''
      iptables -D nixos-fw -i docker0 -j nixos-fw-refuse 2>/dev/null || true
      iptables -D nixos-fw -i br-+ -j nixos-fw-refuse 2>/dev/null || true
    '';
  };
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  # -- Docker: the steps' runtime. No IPv6 for containers: the site's IPv6
  # networks are public prefixes the fence could not tell from the internet.
  virtualisation.docker = {
    enable = true;
    daemon.settings = { ipv6 = false; ip6tables = false; };
    autoPrune = { enable = true; dates = "weekly"; flags = [ "--all" "--volumes" "--filter" "until=168h" ]; };
  };
  systemd.tmpfiles.rules = [ "d ${state} 0750 root root - -" ];
  environment.systemPackages = with pkgs; [ jq curl ];

  systemd.services.woodpecker-tester-egress = {
    description = "Woodpecker test runner: what containers may reach";
    after = [ "docker.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    partOf = [ "docker.service" ];
    wantedBy = [ "docker.service" "multi-user.target" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = egressScript; Restart = "on-failure"; RestartSec = 15; };
  };

  # -- The agent ---------------------------------------------------------------
  services.woodpecker-agents.agents.tester = {
    enable = true;
    extraGroups = [ "docker" ];
    environment = {
      WOODPECKER_BACKEND = "docker";
      DOCKER_HOST = "unix:///run/docker.sock";
      WOODPECKER_MAX_WORKFLOWS = "2";
      # repo: only this repository; !ci-test: only workflows that ask for it.
      WOODPECKER_AGENT_LABELS = "repo=${repo},!ci-test=true";
      WOODPECKER_HEALTHCHECK_ADDR = "127.0.0.1:3000";
      WOODPECKER_GRPC_SECURE = "false";
      # Each step's container: 5 GiB of memory (no extra swap), 3 CPUs' worth.
      WOODPECKER_BACKEND_DOCKER_LIMIT_MEM = "5368709120";
      WOODPECKER_BACKEND_DOCKER_LIMIT_MEM_SWAP = "5368709120";
      WOODPECKER_BACKEND_DOCKER_LIMIT_CPU_QUOTA = "300000";
      WOODPECKER_BACKEND_DOCKER_LIMIT_SHM_SIZE = "268435456";
      WOODPECKER_BACKEND_DOCKER_ENABLE_IPV6 = "false";
      # The agent keeps its id here; without it every restart registers a new agent.
      WOODPECKER_AGENT_CONFIG_FILE = "/var/lib/woodpecker-agent-tester/agent.conf";
    };
    environmentFile = [ "${state}/agent.env" ];
  };
  systemd.services.woodpecker-agent-tester = {
    serviceConfig.StateDirectory = "woodpecker-agent-tester";
    requires = [ "docker.service" ];
    after = [ "docker.service" "woodpecker-tester-egress.service" "network-online.target" ];
    wants = [ "woodpecker-tester-egress.service" "network-online.target" ];
    # update.sh writes the server's address and secret; until then, nothing to run.
    unitConfig.ConditionPathExists = "${state}/agent.env";
  };

  system.stateVersion = "25.05";
}
