let
  nixConfig = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
  };
in
{
  flake-file.nixConfig = nixConfig;
  den.aspects.core.nix.os.nix.settings = nixConfig;
  flake.modules.generic.nix-common.nix.settings = nixConfig;
}
