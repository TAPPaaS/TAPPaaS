# Spike #930 (throwaway): Zot 2.1.23 (the release's static binary), on-demand
# sync of docker.io, ghcr.io and quay.io, anonymous read except private/**,
# htpasswd users "pusher" (writes everything) and "subscriber" (reads private/**).
{ config, lib, pkgs, modulesPath, ... }:

let
  zotSrc = pkgs.fetchurl {
    url = "https://github.com/project-zot/zot/releases/download/v2.1.23/zot-linux-amd64";
    sha256 = "1f6bab0b9eee426d0785de701ff510df5c02bdb8d7287494a582634abfc5d638";
  };
  # The full release binary is dynamically linked (glibc): patch its interpreter.
  zotPkg = pkgs.stdenv.mkDerivation {
    pname = "zot"; version = "2.1.23";
    src = zotSrc;
    dontUnpack = true;
    nativeBuildInputs = [ pkgs.autoPatchelfHook ];
    buildInputs = [ pkgs.stdenv.cc.cc.lib ];
    installPhase = "install -D -m 0755 $src $out/bin/zot";
  };
  zot = "${zotPkg}/bin/zot";
  state = "/var/lib/zot";
  upstream = url: dest: {
    urls = [ url ];
    onDemand = true;
    tlsVerify = true;
    content = [ { prefix = "**"; destination = dest; stripPrefix = true; } ];
  };
  zotConfig = pkgs.writeText "zot.json" (builtins.toJSON {
    distSpecVersion = "1.1.1";
    storage = {
      rootDirectory = "${state}/data";
      dedupe = true;
      gc = true;
      gcDelay = "1h";
      gcInterval = "24h";
    };
    http = {
      address = "0.0.0.0";
      port = "5000";
      compat = [ "docker2s2" ];
      auth.htpasswd.path = "/run/zot/htpasswd";
      accessControl = {
        repositories = {
          "**" = {
            anonymousPolicy = [ "read" ];
            policies = [ { users = [ "pusher" ]; actions = [ "read" "create" "update" "delete" ]; } ];
          };
          "private/**" = {
            anonymousPolicy = [ ];
            policies = [
              { users = [ "pusher" ]; actions = [ "read" "create" "update" "delete" ]; }
              { users = [ "subscriber" ]; actions = [ "read" ]; }
            ];
          };
        };
      };
    };
    log.level = "info";
    extensions = {
      sync = {
        enable = true;
        registries = [
          (upstream "https://registry-1.docker.io" "/docker")
          (upstream "https://ghcr.io" "/ghcr")
          (upstream "https://quay.io" "/quay")
        ];
      };
      search = { enable = true; };
      ui = { enable = true; };
    };
  });

  zotPre = pkgs.writeShellScript "zot-pre" ''
    set -euo pipefail
    install -d -m 0700 ${state}/secrets /run/zot
    install -d -m 0755 ${state}/data
    for u in pusher subscriber; do
      [ -s ${state}/secrets/$u ] || (umask 077; ${pkgs.openssl}/bin/openssl rand -hex 16 > ${state}/secrets/$u)
    done
    umask 077
    : > /run/zot/htpasswd.new
    for u in pusher subscriber; do
      ${pkgs.apacheHttpd}/bin/htpasswd -bBn "$u" "$(cat ${state}/secrets/$u)" | head -1 >> /run/zot/htpasswd.new
    done
    mv /run/zot/htpasswd.new /run/zot/htpasswd
  '';
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix
    /etc/nixos/tappaas-common.nix
  ];

  networking.hostName = lib.mkDefault "spike-zot";
  networking.firewall = { enable = true; allowedTCPPorts = [ 22 5000 ]; };
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  virtualisation.docker = { enable = true; daemon.settings.insecure-registries = [ "spike-zot-test.test.internal:5000" "localhost:5000" "spike-ak-test.test.internal" ]; };
  environment.systemPackages = with pkgs; [ jq curl oras skopeo ];
  environment.etc."zot/config.json".source = zotConfig;

  systemd.services.zot = {
    description = "Zot registry (spike #930)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStartPre = zotPre;
      ExecStart = "${zot} serve ${zotConfig}";
      Restart = "on-failure";
      LimitNOFILE = 500000;
    };
    restartTriggers = [ zotConfig ];
  };

  system.stateVersion = "25.05";
}
