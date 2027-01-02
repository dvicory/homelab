{
  config,
  extendModules,
  lib,
  ...
}:
{
  perSystem =
    { pkgs, system, ... }:
    let
      oidcClients = config.flake.nixidyEnvs.${system}.prod-home.config.oidcClients;
      cluster = config.den.clusters.prod-home // {
        routes = config.flake.clusterRoutes.prod-home.routes;
      };
      compute =
        config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute;
      inherit (config.den.aspects.kubernetes.services) homarr gateway;
      render =
        inventory:
        homarr.k8s-manifests {
          cluster = inventory;
          routes = inventory.routes;
          config = { inherit oidcClients; };
          computeResources = compute;
          charts.bjw-s-labs.app-template = { };
        };
      phases = [
        "initial"
        "ready"
      ];
      phaseBoundary = lib.all (
        phase:
        let
          inventory = lib.recursiveUpdate cluster {
            settings.kubernetes.services.homarr.phase = phase;
          };
          ingress =
            (render inventory).applications.homarr.resources.networkPolicies.homarr-ingress.spec.ingress;
        in
        if phase == "initial" then
          ingress == [ ]
        else
          ingress == [
            {
              from = [
                {
                  namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "gateway";
                  podSelector.matchLabels = {
                    "gateway.envoyproxy.io/owning-gateway-namespace" = "gateway";
                    "gateway.envoyproxy.io/owning-gateway-name" = "household";
                  };
                }
              ];
              ports = [
                {
                  protocol = "TCP";
                  port = 7575;
                }
              ];
            }
          ]
      ) phases;
      publicationBoundary =
        lib.all
          (
            phase:
            let
              fixture = extendModules {
                modules = [
                  {
                    den.clusters.prod-home.settings.kubernetes.services = {
                      identity.phase = lib.mkForce phase.identity;
                      homarr.phase = lib.mkForce phase.homarr;
                      # The policy matrix pairs these phases; test the opposite state here.
                      seerr.phase = lib.mkForce (if phase.homarr == "ready" then "initial" else "ready");
                    };
                  }
                ];
              };
              objects =
                (gateway.k8s-manifests {
                  cluster = fixture.config.den.clusters.prod-home;
                  routes = fixture.config.flake.clusterRoutes.prod-home.routes;
                  computeResources = compute;
                  charts = { };
                  inherit lib;
                }).applications.gateway.objects;
            in
            builtins.length (lib.filter (o: o.kind == "HTTPRoute" && o.metadata.name == "home") objects)
            == (if phase.identity == "normal" && phase.homarr == "ready" then 1 else 0)
          )
          (
            lib.cartesianProduct {
              identity = [
                "initial"
                "provisioning"
                "normal"
              ];
              homarr = phases;
            }
          );
      failures = lib.filterAttrs (_: value: !value) {
        private-onboarding-and-gateway-only-ingress = phaseBoundary;
        publication-independent-of-seerr = publicationBoundary;
      };
    in
    {
      checks.homarr-contracts =
        assert lib.assertMsg (
          failures == { }
        ) "Homarr checks failed: ${lib.concatStringsSep ", " (builtins.attrNames failures)}";
        pkgs.writeText "homarr-contracts" "ok\n";
      checks.homarr-encryption-key = pkgs.runCommand "homarr-encryption-key" { } ''
        {
          ${(homarr.compute-resources { }).runtimeSecrets.portal--homarr--SECRET_ENCRYPTION_KEY.generator {
            inherit pkgs;
          }}
        } > key
        test "$(wc -c < key)" -eq 64
        LC_ALL=C grep -Eq '^[0-9a-fA-F]{64}$' key
        touch "$out"
      '';
    };
}
