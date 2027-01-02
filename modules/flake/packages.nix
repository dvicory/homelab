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

  perSystem =
    { pkgs, system, ... }:
    let
      linux = pkgs.stdenv.hostPlatform.isLinux;
      gpu = pkgs.local.gpu-native-context;
    in
    {
      # These outputs and their runtime dependencies may be published to the public cache.
      hostedPublicPackages = {
        inherit (pkgs.local) compute-runtime;
      }
      // lib.optionalAttrs linux {
        inherit (pkgs.local)
          agenix-restart-guard
          jellyfin-ldap-plugin
          prepare-luks-storage
          ;
      };

      packages = {
        inherit (pkgs.local)
          generate-secrets
          helper-release
          install
          preserve
          provision-keys
          rekey
          ;
      }
      // lib.optionalAttrs linux {
        inherit (pkgs.local)
          initrd-show-ip
          initrd-zfs-rollback
          initrd-zfs-setup
          jellarr-image
          jellyfin-provisioner-image
          kanidm-provision-image
          retained-directories-image
          ;
      }
      // lib.optionalAttrs (system == "x86_64-linux") {
        i915-native-qemu = gpu.qemu;
        i915-native-drivers = gpu.driverEnvironment;
        i915-native-test-tools = gpu.testTools;
      };
    };
}
