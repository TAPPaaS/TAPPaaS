# Copyright (c) 2026 TAPPaaS org
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# ============================================================================
# TAPPaaS - Nix cache
# ============================================================================
# Self-contained NixOS configuration, applied by update-os.sh on install and
# every update (built on the mothership against the release's nixpkgs).
#
# Two Nix binary caches on one VM, both from nixpkgs:
#   - Attic (Apache-2.0) on :8080, published by the site's proxy: caches the
#     site's own builds. A cache is public (anyone may pull) or private (a
#     pull token); pushing always needs a token. Attic signs each cache with
#     its own key and skips what cache.nixos.org already has.
#   - ncps (MIT) on :8501, inside the site: a cache of cache.nixos.org. It
#     keeps cache.nixos.org's signatures, so a client that trusts only
#     cache.nixos.org's key can use it, and it answers what it has when the
#     internet is gone. Anonymous usage reporting is off.
# Tokens are made on the VM: `sudo atticd-atticadm make-token …` (INSTALL.md).
# ============================================================================

{ config, lib, pkgs, modulesPath, ... }:

let
  moduleCfg = if builtins.pathExists ./nix-cache.json
              then builtins.fromJSON (builtins.readFile ./nix-cache.json)
              else {};
  vmname = moduleCfg.vmname or "nix-cache";
  proxyCfg = (moduleCfg.config or {})."network:proxy" or {};
  proxyDomain = proxyCfg.proxyDomain or (moduleCfg.proxyDomain or "");
  published = proxyDomain != "" && (moduleCfg.proxyPublished or true);
  zone0 = let z = moduleCfg.zone0 or null; in if z == null then "" else z;
  internalHost = "${vmname}${lib.optionalString (zone0 != "") ".${zone0}"}.internal";
  atticUrl = if published then "https://${proxyDomain}/" else "http://${internalHost}:8080/";
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix
    /etc/nixos/tappaas-common.nix
    /etc/nixos/tappaas-backup.nix
  ];

  networking.hostName = lib.mkDefault vmname;
  networking.firewall = { enable = true; allowedTCPPorts = [ 22 8080 8501 ]; };
  services.openssh.settings = { PasswordAuthentication = false; PermitRootLogin = "no"; };

  # -- Attic -----------------------------------------------------------------
  # Its token-signing key, made once on the VM.
  systemd.services.atticd-secret = {
    description = "Attic: create the token-signing key";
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
        printf 'ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64="%s"\n' "$k" > "$f"
      fi
    '';
  };

  services.atticd = {
    enable = true;
    environmentFile = "/var/lib/atticd-secrets/env";
    settings = {
      listen = "[::]:8080";
      api-endpoint = atticUrl;
      # A path not pulled for this long goes at the next collection; a cache
      # may set its own (attic cache configure --retention-period).
      garbage-collection = { interval = "12 hours"; default-retention-period = "90 days"; };
    };
  };

  # -- ncps ------------------------------------------------------------------
  services.ncps = {
    enable = true;
    analytics.reporting.enable = false;
    cache = {
      hostName = internalHost;
      maxSize = "100G";
      lru.schedule = "0 3 * * *";
      upstream = {
        urls = [ "https://cache.nixos.org" ];
        publicKeys = [ "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=" ];
      };
    };
  };

  environment.systemPackages = with pkgs; [ jq curl attic-client ];

  system.stateVersion = "25.05";
}
