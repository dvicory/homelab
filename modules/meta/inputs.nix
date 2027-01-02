{ inputs, ... }:
{
  imports = [
    inputs.flake-root.flakeModule
  ];

  # Define all flake inputs
  flake-file.inputs = {
    nixpkgs.url = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.xz";

    # Secure Boot
    lanzaboote.url = "github:nix-community/lanzaboote/v1.1.0";
    lanzaboote.inputs.nixpkgs.follows = "nixpkgs";

    # Darwin
    nix-darwin.url = "github:LnL7/nix-darwin";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs";

    # Home Manager
    home-manager.url = "github:nix-community/home-manager";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";

    # Remote installation
    nixos-anywhere.url = "github:nix-community/nixos-anywhere";
    nixos-anywhere.inputs.nixpkgs.follows = "nixpkgs";

    # Den and our registries must resolve the same schema library.
    den.url = "github:denful/den/dd1467c9218e0b8aaf78de2c67180431e881e30c";
    gen.url = "github:sini/gen/354aa0e51e19c4a686e88bf402a9540ed50c8447";

    gen-lsp = {
      url = "github:sini/gen-lsp/2169e28635d40df79d1f0fd780a95458bed36d21";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixidy = {
      url = "github:sini/nixidy/e8f90b04d508541120341238aded759150d3d63c";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixhelm = {
      url = "github:nix-community/nixhelm/068e160b626290509ffa4841f03b0cd9e3ebe4b3";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # agenix + agenix-rekey declared by batteries/agenix.nix (self-contained)

    # Impermanence
    impermanence.url = "github:nix-community/impermanence/fa627f4c8b8e92f58f58a73d99ee4e1304e64eb2";

    # Hardware detection
    nixos-facter-modules.url = "github:nix-community/nixos-facter-modules";

    # Remote ZFS unlock
    hoopsnake = {
      url = "github:boinkor-net/hoopsnake/58bcf4fd1c8b1893912324eb6afa0d947b438fa3";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        flake-parts.follows = "flake-parts";
      };
    };

    # ZFS disk layout via disko
    disko-zfs = {
      url = "github:numtide/disko-zfs";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
    };

    # Flake root detection
    flake-root.url = "github:srid/flake-root";

  };
}
