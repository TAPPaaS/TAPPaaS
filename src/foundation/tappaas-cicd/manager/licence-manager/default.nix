# licence-manager — the site's key and its call home: the licence that says
# which paid modules the site may install, and the tokens it reads them with.
# Thin wrapper over the shared TS-manager builder; git and curl on its PATH (the
# per-repository credential helper, the calls home).
#   nix-build -A default default.nix
{
  pkgs ? import <nixpkgs> { },
}:
let
  licence-manager = import ../../lib/nix/ts-manager.nix {
    inherit pkgs;
    name = "licence-manager";
    componentRel = "manager/licence-manager";
    description = "TAPPaaS licence manager — the site key, the licence and the paid modules' tokens";
    runtimeInputs = [ pkgs.git pkgs.curl ];
  };
in
{
  inherit licence-manager;
  default = licence-manager;
}
