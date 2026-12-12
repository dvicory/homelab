{
  self,
  inputs,
  ...
}:
{
  flake-file.inputs.devshell = {
    url = "github:numtide/devshell";
    inputs.nixpkgs.follows = "nixpkgs";
  };
  flake-file.inputs.nixpkgs-multiverse.url = "github:fzakaria/nixpkgs-multiverse/9e89229225547747c0150f396ffa413d80bc1427";

  imports = [
    inputs.devshell.flakeModule
  ];

  perSystem =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    let
      callPackage = pkgs.callPackage;
      isLinux = pkgs.stdenv.hostPlatform.isLinux;

      generate-secrets = callPackage (self + "/pkgs/by-name/generate-secrets/package.nix") { };
      rekey = callPackage (self + "/pkgs/by-name/rekey/package.nix") { };
      install = callPackage (self + "/pkgs/by-name/install/package.nix") { };

      agenix-restart-guard = lib.optionalAttrs isLinux {
        agenix-restart-guard = callPackage (self + "/pkgs/by-name/agenix-restart-guard/package.nix") { };
      };
      compute-runtime = callPackage (self + "/pkgs/by-name/compute-runtime/package.nix") { };
      helper-release = callPackage (self + "/pkgs/by-name/helper-release/package.nix") { };
      dependency-track-sync = callPackage (self + "/pkgs/by-name/dependency-track-sync/package.nix") { };
      prepare-luks-storage = lib.optionalAttrs isLinux {
        prepare-luks-storage = callPackage (self + "/pkgs/by-name/prepare-luks-storage/package.nix") { };
      };
      retained-directories-image = lib.optionalAttrs isLinux {
        retained-directories-image = callPackage (
          self + "/pkgs/by-name/retained-directories-image/package.nix"
        ) { inherit compute-runtime; };
      };
      kanidm-provision-image = lib.optionalAttrs isLinux {
        kanidm-provision-image = callPackage (
          self + "/pkgs/by-name/kanidm-provision-image/package.nix"
        ) { };
      };
      jellyfin-ldap-plugin = lib.optionalAttrs isLinux {
        jellyfin-ldap-plugin = callPackage (self + "/pkgs/by-name/jellyfin-ldap-plugin/package.nix") { };
      };
      jellyfin-provisioner-image = lib.optionalAttrs isLinux {
        jellyfin-provisioner-image =
          callPackage (self + "/pkgs/by-name/jellyfin-provisioner-image/package.nix")
            {
              jellyfinMultiverse = inputs.nixpkgs-multiverse.multiverse.${pkgs.stdenv.hostPlatform.system};
              jellyfinLdapPlugin = jellyfin-ldap-plugin.jellyfin-ldap-plugin;
            };
      };
      jellarr-image = lib.optionalAttrs isLinux {
        jellarr-image = callPackage (self + "/pkgs/by-name/jellarr-image/package.nix") { };
      };

      provision-keys = callPackage (self + "/pkgs/by-name/provision-keys/package.nix") {
        inherit generate-secrets rekey;
      };
    in
    {
      packages = {
        preserve = callPackage (self + "/pkgs/by-name/preserve/package.nix") { };
        inherit
          generate-secrets
          rekey
          provision-keys
          install
          compute-runtime
          ;
        inherit helper-release;
        inherit dependency-track-sync;
      }
      // agenix-restart-guard
      // prepare-luks-storage
      // kanidm-provision-image
      // retained-directories-image
      // jellyfin-provisioner-image
      // jellarr-image
      // jellyfin-ldap-plugin;

      checks = {
        compute-runtime = config.packages.compute-runtime;
        dependency-track-sync = config.packages.dependency-track-sync.tests;
        helper-source =
          pkgs.runCommand "helper-source-authorization" { nativeBuildInputs = [ pkgs.python3 ]; }
            ''
              python ${../../.github/release/test_verify_source.py} ${../../.github/release/verify_source.py}
              touch "$out"
            '';
        helper-release =
          pkgs.runCommand "helper-release-audit"
            {
              nativeBuildInputs = [
                pkgs.python3
                pkgs.openssl
              ];
            }
            ''
              python ${../../pkgs/by-name/helper-release/test.py} ${../../pkgs/by-name/helper-release/helper-release.py}
              touch "$out"
            '';
      }
      // lib.optionalAttrs isLinux {
        prepare-luks-storage =
          pkgs.runCommand "prepare-luks-storage-check"
            {
              # Real filesystem transfer/verification; block probes and format
              # mutators remain isolated fakes in the refusal scenarios. The
              # prepare-luks-storage-runtime VM check runs every production
              # call of those tools against the real binaries.
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.findutils
                pkgs.gnugrep
                pkgs.gnused
                pkgs.python3
                pkgs.rsync
              ];
            }
            ''
              ${pkgs.bash}/bin/bash ${../../pkgs/by-name/prepare-luks-storage}/test.sh
              touch "$out"
            '';
      };

      devshells.default = {
        packages = [
          pkgs.age
          pkgs.openssh
          pkgs.coreutils
          pkgs.git
        ]
        ++ lib.optionals isLinux [
          pkgs.python3
          pkgs.rsync
          pkgs.xfsprogs
        ];

        commands =
          lib.optionals isLinux [
            {
              package = prepare-luks-storage.prepare-luks-storage;
              help = "Read-only direct-source preflight, separately approved LUKS2 format, and verified copy";
            }
          ]
          ++ [
            {
              package = generate-secrets;
              help = "Generate agenix secrets (boot keys) for a host";
            }
            {
              package = rekey;
              help = "Rekey all agenix secrets for all hosts";
            }
            {
              package = provision-keys;
              help = "Full new-host secrets provisioning pipeline";
            }
            {
              package = install;
              help = "nixos-anywhere install helper";
            }
          ];
      };
    };
}
