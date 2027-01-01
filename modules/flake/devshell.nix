{ inputs, lib, ... }:
{
  flake-file.inputs.devshell = {
    url = "github:numtide/devshell";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  imports = [ inputs.devshell.flakeModule ];

  perSystem =
    { pkgs, ... }:
    let
      isLinux = pkgs.stdenv.hostPlatform.isLinux;
    in
    {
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
              package = pkgs.local.prepare-luks-storage;
              help = "Read-only direct-source preflight, separately approved LUKS2 format, and verified copy";
            }
          ]
          ++ [
            {
              package = pkgs.local.generate-secrets;
              help = "Generate agenix secrets (boot keys) for a host";
            }
            {
              package = pkgs.local.rekey;
              help = "Rekey all agenix secrets for all hosts";
            }
            {
              package = pkgs.local.provision-keys;
              help = "Full new-host secrets provisioning pipeline";
            }
            {
              package = pkgs.local.install;
              help = "nixos-anywhere install helper";
            }
          ];
      };
    };
}
