{
  config,
  den,
  lib,
  withSystem,
  ...
}:
let
  # Runner platforms are independent of the machine hosting the service.
  project =
    scope: name:
    den.lib.policy.instantiate {
      inherit name;
      class = "verification";
      intoAttr = [
        "verification"
        scope
        name
      ];
      instantiate =
        { modules, ... }:
        (lib.evalModules {
          modules = modules ++ [
            {
              options =
                lib.genAttrs
                  (
                    [
                      "all"
                      "linux"
                    ]
                    ++ config.systems
                  )
                  (
                    _:
                    lib.mkOption {
                      type = lib.types.attrsOf lib.types.str;
                      default = { };
                    }
                  );
            }
          ];
        }).config;
    };
in
{
  den.classes.verification.description = "Evidence required by selected host and cluster aspects";
  den.policies.host-verification = { host, ... }: project "hosts" host.name;
  den.policies.cluster-verification = { cluster, ... }: project "clusters" cluster.name;
  den.schema.host.includes = [ den.policies.host-verification ];
  den.schema.cluster.includes = [ den.policies.cluster-verification ];

  # Opt-in experiment. The scheduler must still resolve actual derivations.
  flake.verificationRecipes = lib.genAttrs config.systems (
    system:
    withSystem system (
      { config, ... }:
      import ../../tests/_verification-recipes.nix {
        inherit lib system;
        inherit (config) checks verificationRequirements;
        lock = ../../../flake.lock;
      }
    )
  );

  perSystem =
    { system, ... }:
    let
      scopes = config.flake.verification or { };
      owners = lib.attrValues (scopes.hosts or { }) ++ lib.attrValues (scopes.clusters or { });
    in
    {
      verificationRequirements = lib.mkMerge (
        lib.concatMap (
          owner:
          [
            owner.all
            owner.${system}
          ]
          ++ lib.optional (lib.hasSuffix "-linux" system) owner.linux
        ) owners
      );
    };
}
