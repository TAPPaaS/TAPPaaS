# Spike #930 (throwaway): the two Nix caches side by side.
#   atticd on :8080 — hosted caches (push with tokens, public or private);
#   ncps on :8501 — pull-through proxy of cache.nixos.org, PUT allowed.
{ config, lib, pkgs, modulesPath, ... }:

{
  imports = [
    /etc/nixos/hardware-configuration.nix
    /etc/nixos/tappaas-common.nix
  ];

  networking.hostName = lib.mkDefault "spike-nix";
  networking.firewall = { enable = true; allowedTCPPorts = [ 22 8080 8501 ]; };
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  environment.systemPackages = with pkgs; [ jq curl attic-client ];

  # atticd needs its token-signing secret in an environment file, made once.
  systemd.services.atticd-secret = {
    description = "Create atticd's token secret (spike #930)";
    wantedBy = [ "multi-user.target" ];
    before = [ "atticd.service" ];
    requiredBy = [ "atticd.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      f=/var/lib/atticd-secrets/env
      install -d -m 0700 /var/lib/atticd-secrets
      if [ ! -s "$f" ]; then
        umask 077
        k="$(${pkgs.openssl}/bin/openssl genrsa -traditional 4096 | base64 -w0)"
        printf 'ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64="%s"\nATTIC_SERVER_TOKEN_RS256_SECRET="%s"\n' "$k" "$k" > "$f"
      fi
    '';
  };

  services.atticd = {
    enable = true;
    environmentFile = "/var/lib/atticd-secrets/env";
    settings = {
      listen = "[::]:8080";
      api-endpoint = "http://spike-nix-test.test.internal:8080/";
      garbage-collection.default-retention-period = "30 days";
    };
  };

  services.ncps = {
    enable = true;
    analytics.reporting.enable = false;  # on by default: reports to otlp.ncps.dev
    cache = {
      hostName = "spike-nix-test.test.internal";
      allowPutVerb = true;
      maxSize = "40G";
      upstream = {
        urls = [ "https://cache.nixos.org" ];
        publicKeys = [ "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=" ];
      };
    };
  };

  system.stateVersion = "25.05";
}
