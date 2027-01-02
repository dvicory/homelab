{
  lib,
  den,
  config,
  inputs,
  withSystem,
  ...
}:
let
  inherit (den.lib.policy) resolve;
  clusters = config.den.clusters;
  clusterAspect =
    { cluster, ... }:
    let
      aspect = den.aspects.${cluster.name} or null;
    in
    assert lib.assertMsg (aspect != null) "Cluster ${cluster.name} has no application aspect";
    [ (den.lib.policy.include aspect) ];
in
{
  config = {
    den.policies.environment-to-clusters =
      { environment, ... }:
      lib.concatMap (
        name:
        let
          cluster = clusters.${name};
        in
        assert lib.assertMsg (builtins.hasAttr cluster.environment config.den.environments)
          "Cluster ${name} references unknown environment ${cluster.environment}";
        assert lib.assertMsg (builtins.hasAttr cluster.hostName (
          config.den.hosts.${cluster.hostSystem} or { }
        )) "Cluster ${name} is placed on unknown host ${cluster.hostSystem}.${cluster.hostName}";
        lib.optionals (cluster.environment == environment.name) [
          (resolve.to "cluster" {
            cluster = cluster // {
              inherit name;
            };
          })
        ]
      ) (builtins.attrNames clusters);

    den.policies.cluster-to-resources =
      { cluster, ... }:
      den.lib.policy.instantiate {
        inherit (cluster) name;
        class = "compute-resources";
        intoAttr = [
          "clusterResources"
          cluster.name
        ];
        instantiate =
          { modules, ... }:
          let
            evaluated = lib.evalModules {
              specialArgs = { inherit cluster; };
              modules = modules ++ [
                (inputs.nixpkgs + "/nixos/modules/misc/assertions.nix")
                {
                  options.retainedPaths = lib.mkOption {
                    default = { };
                    type = lib.types.attrsOf (
                      lib.types.submodule {
                        options = {
                          uid = lib.mkOption { type = lib.types.ints.unsigned; };
                          gid = lib.mkOption { type = lib.types.ints.unsigned; };
                          mode = lib.mkOption { type = lib.types.str; };
                          readOnly = lib.mkOption {
                            type = lib.types.bool;
                            default = false;
                          };
                        };
                      }
                    );
                  };
                  # Recovery requirements stay with the application, not the guest's storage descriptor.
                  options.preserve = lib.mkOption {
                    default = { };
                    type = lib.types.attrsOf (
                      lib.types.submodule {
                        options = {
                          state = lib.mkOption { type = lib.types.nonEmptyStr; };
                          consistency = lib.mkOption { type = lib.types.str; };
                          version = lib.mkOption { type = lib.types.str; };
                        };
                      }
                    );
                  };
                  options.mediaPaths = lib.mkOption {
                    type = lib.types.submodule {
                      options = {
                        data = lib.mkOption { type = lib.types.str; };
                        library = lib.mkOption { type = lib.types.str; };
                      };
                    };
                  };
                  options.networkPolicyEnforcer = lib.mkOption {
                    readOnly = true;
                    type = lib.types.submodule {
                      options = {
                        name = lib.mkOption { type = lib.types.nonEmptyStr; };
                        namespace = lib.mkOption { type = lib.types.nonEmptyStr; };
                        k3sManaged = lib.mkOption { type = lib.types.bool; };
                      };
                    };
                  };
                  options.runtimeSecrets = den.aspects.virtualization.compute.settings.runtimeSecrets;
                }
              ];
            };
          in
          lib.asserts.checkAssertWarn evaluated.config.assertions evaluated.config.warnings evaluated.config;
      };

    den.policies.cluster-to-routes =
      { cluster, ... }:
      den.lib.policy.instantiate {
        inherit (cluster) name;
        class = "route-metadata";
        intoAttr = [
          "clusterRoutes"
          cluster.name
        ];
        instantiate =
          { modules, ... }:
          let
            evaluated = lib.evalModules {
              specialArgs = { inherit cluster; };
              modules = modules ++ [ (inputs.nixpkgs + "/nixos/modules/misc/assertions.nix") ];
            };
            checked =
              lib.asserts.checkAssertWarn evaluated.config.assertions evaluated.config.warnings
                evaluated.config;
          in
          {
            # Selecting a service supplies defaults, not permission to publish it.
            routes = lib.getAttrs (builtins.attrNames cluster.routes) checked.routes;
          };
      };

    den.policies.cluster-to-nixidy =
      { cluster, environment, ... }:
      let
        hostCompute =
          config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute;
        resources = config.flake.clusterResources.${cluster.name};
        computeResources = {
          inherit (hostCompute) accelerator;
          instance = hostCompute.instance;
          retainedPaths = hostCompute.retainedPaths;
          stateRoot = {
            guestPath = hostCompute.stateGuestPath;
            marker = hostCompute.stateMarker;
          }
          // lib.optionalAttrs (hostCompute.vmState != null) {
            inherit (hostCompute.vmState) filesystemUUID;
          };
          storageCapabilities = hostCompute.storageCapabilities;
          inherit (resources) mediaPaths networkPolicyEnforcer runtimeSecrets;
        };
      in
      assert lib.assertMsg (
        lib.sort builtins.lessThan (builtins.attrNames computeResources) == [
          "accelerator"
          "instance"
          "mediaPaths"
          "networkPolicyEnforcer"
          "retainedPaths"
          "runtimeSecrets"
          "stateRoot"
          "storageCapabilities"
        ]
      ) "Cluster projection must expose only selected compute resource facts";
      # Every entry is a renderer/build-platform snapshot of the same deployment
      # cluster. `system` names the Nix toolchain used to realize this output; it
      # is not the target workload architecture or a separate cluster identity.
      map (
        system:
        den.lib.policy.instantiate {
          inherit (cluster) name;
          class = "k8s-manifests";
          intoAttr = [
            "nixidyEnvs"
            system
            cluster.name
          ];
          instantiate =
            { modules, ... }:
            withSystem system (
              { pkgs, ... }:
              (lib.makeOverridable inputs.nixidy.lib.mkEnv) {
                inherit pkgs;
                # Den emits module diagnostics at the standard root paths.
                modules = modules ++ [
                  (lib.mkAliasOptionModule [ "warnings" ] [ "nixidy" "warnings" ])
                  (lib.mkAliasOptionModule [ "assertions" ] [ "nixidy" "assertions" ])
                ];
                charts = lib.recursiveUpdate (inputs.nixhelm.chartsDerivations.${system} or { }) {
                  bjw-s-labs.app-template =
                    (inputs.nixhelm.inputs.nix-kube-generators.lib { inherit pkgs; }).downloadHelmChart
                      (
                        inputs.nixhelm.chartsMetadata.bjw-s-labs.app-template
                        // {
                          repo = "oci://ghcr.io/bjw-s-labs/helm";
                        }
                      );
                };
                extraSpecialArgs = {
                  inherit
                    inputs
                    system
                    cluster
                    environment
                    ;
                  inherit computeResources;
                  routes = config.flake.clusterRoutes.${cluster.name}.routes;
                };
              }
            );
        }
      ) (lib.unique config.systems);

    den.policies.cluster-aspect = clusterAspect;
    den.schema.environment.includes = [ den.policies.environment-to-clusters ];
    den.schema.cluster.includes = [
      den.policies.cluster-to-routes
      den.policies.cluster-to-resources
      den.policies.cluster-to-nixidy
      den.policies.cluster-aspect
    ];
  };
}
