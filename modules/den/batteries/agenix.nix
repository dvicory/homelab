# Agenix battery — flake-level plumbing for agenix/agenix-rekey.
#
# This battery provides:
# - flake-file.inputs (agenix, agenix-rekey)
# - agenix-rekey.flakeModule (wires the `agenix` CLI in the devshell)
# - perSystem config (devshell command, rekey targets)
# - per-user Home Manager configuration and host-owned identity delivery
#
# Sini puts ALL agenix config (module imports, secretRequests, age.rekey,
# age.identityPaths) in an agenixHostAspect via den.schema.host.includes.
# We deviate: that config lives in aspects/secrets/agenix.nix instead,
# keeping it as an explicit aspect include.
{
  den,
  inputs,
  lib,
  self,
  ...
}:
let
  agenixUserAspect =
    {
      user,
      host,
      secretsConfig,
      ...
    }:
    let
      materializeSecrets = host.settings.core.users.secrets.enable or true;
      identityPub = self + "/.secrets/users/${user.name}/user-identity-${user.name}.pub";

      homeCfg =
        { osConfig, ... }:
        lib.optionalAttrs materializeSecrets {
          age = {
            identityPaths = lib.optionals (osConfig.age.secrets ? "user-identity-${user.name}") [
              osConfig.age.secrets."user-identity-${user.name}".path
            ];
            rekey = {
              inherit (secretsConfig) masterIdentities;
              storageMode = "local";
              hostPubkey =
                if (osConfig.age.secrets ? "user-identity-${user.name}") then
                  identityPub
                else
                  osConfig.age.rekey.hostPubkey;
              generatedSecretsDir = self + "/.secrets/generated/${user.name}/${host.name}";
              localStorageDir = self + "/.secrets/rekeyed/${user.name}/${host.name}";
            };
          };
        };
    in
    {
      name = "agenix-identity/${user.name}@${host.name}";
      homeManager = homeCfg;
    };
in
{
  flake-file.inputs = {
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    agenix-rekey = {
      url = "github:sini/agenix-rekey/feat/settings";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  imports = [
    inputs.agenix-rekey.flakeModule
  ];

  den.policies.agenix-user-identity =
    { host, user, home ? null, ... }:
    lib.optional (home == null && host ? class && builtins.elem host.class [ "nixos" "darwin" ]) (
      den.lib.policy.provide {
        inherit (host) class;
        receiver = host;
        module = lib.optionalAttrs (
          (host.settings.core.users.secrets.enable or true) && (user.identity.sshKeys or [ ]) != [ ]
        ) {
          age.secrets."user-identity-${user.name}" = {
            rekeyFile = self + "/.secrets/users/${user.name}/user-identity-${user.name}.age";
            owner = user.userName;
            group = if host.class == "darwin" then "staff" else user.userName;
            mode = "600";
            generator.script = "age-identity";
          };
        };
      }
    );

  den.schema.user.includes = [
    agenixUserAspect
    den.policies.agenix-user-identity
  ];

  perSystem =
    {
      config,
      pkgs,
      system,
      ...
    }:
    {
      agenix-rekey = {
        nixosConfigurations = lib.filterAttrs (_: node: node.config ? age.rekey) self.nixosConfigurations;
        agePackage = pkgs.age;
      };

      devshells.default = {
        packages = [
          pkgs.age
        ];
        commands = [
          {
            inherit (config.agenix-rekey) package;
            help = "Manage agenix secrets (edit, view, generate, rekey)";
          }
        ];
      };
    };
}
