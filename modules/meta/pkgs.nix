{
  config,
  inputs,
  lib,
  ...
}:
{
  options.pkgs-overlays = lib.mkOption {
    type = with lib.types; listOf raw;
    default = [ ];
    description = "Nixpkgs overlays shared by flake outputs and Den hosts.";
  };

  config = {
    perSystem =
      { system, ... }:
      {
        _module.args.pkgs = inputs.nixpkgs.legacyPackages.${system}.appendOverlays config.pkgs-overlays;
      };

    den.schema.host.includes = [
      {
        name = "core/package-overlays";
        os.nixpkgs.overlays = config.pkgs-overlays;
      }
    ];
  };
}
