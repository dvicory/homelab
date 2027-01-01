{ inputs, lib, ... }:
{
  flake-file.inputs.nixpkgs-multiverse.url = "github:fzakaria/nixpkgs-multiverse/9e89229225547747c0150f396ffa413d80bc1427";

  pkgs-overlays = [
    (final: _: {
      local = lib.filesystem.packagesFromDirectoryRecursive {
        directory = ../../pkgs/by-name;
        inherit (final) callPackage;
        newScope = scope: final.newScope (scope // { inherit inputs; });
      };
    })
  ];

  # Every local recipe is available to aspects. Only public outputs belong in CI.
  perSystem =
    { pkgs, ... }:
    {
      packages = {
        inherit (pkgs.local)
          compute-runtime
          generate-secrets
          helper-release
          install
          preserve
          provision-keys
          rekey
          ;
      }
      // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        inherit (pkgs.local)
          agenix-restart-guard
          initrd-show-ip
          initrd-zfs-rollback
          initrd-zfs-setup
          jellarr-image
          jellyfin-ldap-plugin
          jellyfin-provisioner-image
          kanidm-provision-image
          prepare-luks-storage
          retained-directories-image
          ;
      };
    };
}
