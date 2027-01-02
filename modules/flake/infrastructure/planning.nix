{ den, ... }:
let
  example = import ../../../examples/infrastructure/remote-sites.nix;
  plan = den.lib.infrastructure.extendSites example;
in
{
  flake.infrastructurePlans.remote-sites = plan;
  perSystem = { pkgs, ... }: {
    packages.infrastructure-explorer-remote-sites = pkgs.writeTextDir "index.html" (
      builtins.replaceStrings
        [ "@PLAN@" ]
        [
          (builtins.replaceStrings [ "<" ] [ "\\u003c" ] (builtins.toJSON plan))
        ]
        (builtins.readFile ../../../pkgs/infrastructure-explorer/plan.html)
    );
  };
}
