{
  config,
  den,
  lib,
  ...
}:
let
  scopes = config.flake.verification or { };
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
                  )
                // lib.optionalAttrs (scope == "clusters") {
                  artifacts = lib.mkOption {
                    type = lib.types.attrsOf (
                      lib.types.uniq (lib.types.nonEmptyListOf (lib.types.strMatching "[a-z0-9][a-z0-9-]*"))
                    );
                    default = { };
                    description = "Named sets of committed Nixidy applications supplied by this cluster's services.";
                  };
                  clusterSuites = lib.mkOption {
                    type = lib.types.listOf lib.types.str;
                    default = [ ];
                  };
                };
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

  perSystem =
    { system, config, ... }:
    let
      owners =
        lib.concatMap
          (
            scope:
            lib.mapAttrsToList (name: owner: {
              label = "${scope}.${name}";
              requirements = [
                owner.all
                owner.${system}
              ]
              ++ lib.optional (lib.hasSuffix "-linux" system) owner.linux;
            }) (scopes.${scope} or { })
          )
          [
            "hosts"
            "clusters"
          ];
      selections = lib.flatten (
        lib.mapAttrsToList (
          cluster: owner:
          map (
            suite:
            lib.mapAttrsToList (name: check: {
              inherit cluster name check;
              label = "clusters.${cluster} / ${suite}";
            }) config.verificationSuites.${suite}.${cluster}
          ) (lib.unique owner.clusterSuites)
        ) (scopes.clusters or { })
      );
      # Only compare derivations when more than one cluster selects the same test.
      # Distinct fixtures must never be hidden by a shared suite name.
      selected = lib.concatMap (
        entries:
        let
          groups =
            if builtins.length entries == 1 then
              [ entries ]
            else
              builtins.attrValues (
                builtins.groupBy (
                  e:
                  builtins.unsafeDiscardStringContext (
                    builtins.toJSON [
                      e.check.drvPath
                      e.check.verificationKind
                      (e.check.executions or null)
                    ]
                  )
                ) entries
              );
        in
        map (
          group:
          let
            first = builtins.head group;
          in
          {
            name =
              if first.check.verificationKind == "native" then
                first.name + lib.optionalString (builtins.length groups > 1) "-${first.cluster}"
              else
                lib.escapeURL first.name
                + lib.optionalString (builtins.length groups > 1) "@${lib.escapeURL first.cluster}";
            inherit (first) check;
            labels = map (e: e.label) group;
          }
        ) groups
      ) (builtins.attrValues (builtins.groupBy (e: e.name) selections));
      suites = lib.partition (entry: entry.check.verificationKind == "native") selected;
      # Multiple scenarios can share a local command without sharing a result.
      runs = lib.concatMap (
        entry:
        map (execution: {
          inherit (entry) check labels;
          name = entry.name + lib.optionalString (execution ? scenario) "-${execution.scenario}";
          registration =
            removeAttrs execution [ "scenario" ]
            // lib.optionalAttrs (execution ? scenario) {
              app = entry.name;
            };
        }) entry.check.executions
      ) suites.right;
      requirements = suites.wrong ++ runs;
    in
    {
      # legacyPackages has one definition per key. Merge the independently
      # owned suites here and expose the registry once for local use.
      options.verificationSuites = lib.mkOption {
        type = lib.types.lazyAttrsOf (
          lib.types.uniq (lib.types.lazyAttrsOf (lib.types.lazyAttrsOf lib.types.package))
        );
        default = { };
      };
      config.legacyPackages.verificationSuites = config.verificationSuites;
      options.verificationOwners = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = { };
      };
      config.checks = lib.mkMerge (map (e: { ${e.name} = e.check; }) suites.wrong);
      config.packages = lib.mkMerge (map (e: { ${e.name} = e.check; }) suites.right);
      config.apps = lib.mkMerge (
        map (e: {
          ${e.name} = {
            type = "app";
            program = lib.getExe e.check;
          };
        }) suites.right
      );
      config.hostedNativeApplications = lib.mkBefore (
        map (run: run.registration // { inherit (run) name; }) runs
      );
      config.verificationRequirements = lib.mkMerge (
        lib.concatMap (owner: owner.requirements) owners
        ++ map (e: { ${e.name} = e.check.verificationKind; }) requirements
      );
      config.verificationOwners = lib.mkMerge (
        map (
          owner: lib.genAttrs (lib.concatMap builtins.attrNames owner.requirements) (_: [ owner.label ])
        ) owners
        ++ map (e: { ${e.name} = e.labels; }) requirements
      );
    };
}
