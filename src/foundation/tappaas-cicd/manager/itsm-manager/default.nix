# itsm-manager — the site's request queue (config/requests/): what an
# Environment asks the site for, and a site administrator approves or refuses.
# Approving runs module-manager, which is on the mothership's PATH.
#   nix-build -A default default.nix
{
  pkgs ? import <nixpkgs> { },
}:
let
  itsm-manager = import ../../lib/nix/ts-manager.nix {
    inherit pkgs;
    name = "itsm-manager";
    componentRel = "manager/itsm-manager";
    description = "TAPPaaS itsm manager — the site's request queue";
  };
in
{
  inherit itsm-manager;
  default = itsm-manager;
}
