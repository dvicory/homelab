{
  config,
  inputs,
  lib,
  self,
  ...
}:
{
  perSystem =
    { pkgs, system, ... }:
    let
      # Container contents execute as x86_64-linux, never from host/store binds.
      # Non-target frontends explicitly materialize them with a Linux builder;
      # amd64 emulation is reported and is not native ARM evidence.
      linuxPkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
      fixtureArgs = {
        inherit
          pkgs
          linuxPkgs
          lib
          config
          inputs
          self
          ;
      };
      fixtures = {
        argo = import ./_kubernetes-api/argo/fixtures.nix fixtureArgs;
        secret = import ./_kubernetes-api/secret/fixtures.nix fixtureArgs;
        gateway = import ./_kubernetes-api/gateway/fixtures.nix fixtureArgs;
      };
      # Explicit opt-in settings use this system's host helpers while their
      # container contents retain the declared Linux execution architecture.
      fixtureList = builtins.attrValues fixtures;
      python = pkgs.python3.withPackages (p: [ p.pyyaml ]);
      nativePkgs = inputs.nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system};
      nativeKubectl =
        if pkgs.stdenv.hostPlatform.isLinux then
          nativePkgs.k3s_1_35.k3sBundle
        else
          nativePkgs.kubectl.override {
            # K3s' multicall bundle is Linux-only. Reuse the native Unix kubectl
            # recipe with a verified source pin from the supported server minor.
            kubernetes = nativePkgs.kubernetes.overrideAttrs (_: {
              version = "1.35.0";
              src = nativePkgs.fetchFromGitHub {
                owner = "kubernetes";
                repo = "kubernetes";
                tag = "v1.35.0";
                hash = "sha256-AT1/4RhnVK/mAoNVqPIfSwbzD8VNRqKumOpE0fidJ74=";
              };
            });
          };
      imageReference = image: image.imageReference or "${image.imageName}:${image.imageTag}";
      helperPaths = lib.concatMap (fixture: fixture.settings.paths or [ ]) fixtureList;
      # Keep the complete package, but load only the selected family's images
      # and clients. CEL admission precedes the ordered controller suites.
      plan =
        selected:
        let
          families = lib.filter (name: builtins.hasAttr name selected) [
            "argo"
            "secret"
            "gateway"
          ];
          members = builtins.attrValues selected;
        in
        {
          testDirectories =
            lib.optional (selected ? gateway) ./_kubernetes-api/gateway-cel-admission
            ++ lib.concatMap (
              family: selected.${family}.testDirectories or [ (./_kubernetes-api + "/${family}") ]
            ) families;
          images = map (image: {
            archive = image;
            reference = imageReference image;
          }) (lib.concatMap (fixture: fixture.images) members);
          kubernetesImages = lib.unique (lib.concatMap (fixture: fixture.kubernetesImages or [ ]) members);
          containers = lib.concatMap (fixture: fixture.containers or [ ]) members;
          registryImages = lib.unique (
            lib.concatMap (fixture: fixture.settings.registryImages or [ ]) members
          );
          registryManifestDirectories = [
            ../../generated/manifests/prod-home/network-policy
          ]
          ++ lib.concatMap (fixture: fixture.settings.registryManifestDirectories or [ ]) members;
          setup = lib.mapAttrs (_: fixture: fixture.setup) selected;
        };
      settings =
        assert lib.assertMsg (
          lib.versions.majorMinor nativeKubectl.version == "1.35"
        ) "The native Kubernetes fixture requires a host kubectl from the pinned K3s 1.35 minor.";
        pkgs.writeText "kubernetes-api-fixture.json" (
          builtins.toJSON (
            {
              docker = lib.getExe' pkgs.docker-client "docker";
              chainsaw = lib.getExe' pkgs.kyverno-chainsaw "chainsaw";
              kubectl = lib.getExe' nativeKubectl "kubectl";
              kubectlVersion = nativeKubectl.version;
              path = lib.makeBinPath (
                [
                  nativeKubectl
                  pkgs.git
                  pkgs.curl
                  pkgs.jq
                  pkgs.openssl
                  pkgs.coreutils
                  pkgs.docker-client
                  pkgs.kyverno-chainsaw
                ]
                ++ helperPaths
              );
              image = "rancher/k3s:v1.35.8-k3s1@sha256:59fe491fd3b73204e499e40b325240d85c42c7189c3ae50150d37b78243f3b32";
              crd = ../../generated/manifests/prod-home/gateway-crds/CustomResourceDefinition-gateways-gateway-networking-k8s-io.yaml;
              networkPolicy = ../../generated/manifests/prod-home/network-policy;
              scenarios = ./_kubernetes-api;
              requiredScenarios = [
                "gateway-cel-admission"
              ]
              ++ lib.concatMap (fixture: fixture.scenarios) fixtureList;
              familyPlans = lib.mapAttrs (name: fixture: plan { ${name} = fixture; }) fixtures;
            }
            // plan fixtures
            // lib.mapAttrs (_: fixture: fixture.settings) fixtures
          )
        );
      # Only the required Linux wrapper carries the complete fixture closure.
      # Other package jobs build a portable CLI with an explicit input boundary.
      defaultFixture = lib.optionalString (
        pkgs.stdenv.hostPlatform.system == "x86_64-linux"
      ) "--fixture-settings ${settings}";
      runner = pkgs.writeShellScriptBin "verify-kubernetes-api" ''
        if [ "''${1-}" = "--check-report" ]; then
          exec ${python}/bin/python3 ${./_kubernetes-api}/report.py "$@"
        fi
        exec ${python}/bin/python3 ${./_kubernetes-api}/run.py ${defaultFixture} "$@"
      '';
    in
    {
      checks.verification-reports = pkgs.runCommand "verification-reports" { } ''
        export PYTHONDONTWRITEBYTECODE=1
        export PYTHONPATH=${./_kubernetes-api}
        ${python}/bin/python3 ${./_kubernetes-api}/report.py
        ${python}/bin/python3 -c 'import run; run.self_check()'
        ${python}/bin/python3 ${../../.github/ci}/evidence.py --self-test
        ${python}/bin/python3 ${../../.github/ci}/verify.py --self-test
        touch "$out"
      '';
      hostedNativeApplications = lib.mkAfter (
        lib.optionals (system == "x86_64-linux") (
          map (family: {
            inherit family;
            name = "verify-kubernetes-api-${family}";
            app = "verify-kubernetes-api";
            arguments = [
              "--docker-context"
              "default"
              "--family"
              family
              "--report"
              "kubernetes-api-result.json"
            ];
            reportFile = "kubernetes-api-result.json";
            reportCheckArguments = [
              "--check-report"
              "kubernetes-api-result.json"
              "--family"
              family
            ];
            timeoutSeconds = 7200;
            requirements.docker = true;
            cleanupPrefix = "homelab-api-";
          }) (builtins.attrNames fixtures)
        )
      );
      apps.verify-kubernetes-api = {
        type = "app";
        program = lib.getExe runner;
      };
      packages =
        lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
          verify-kubernetes-api-fixture = settings;
        }
        // {
          verify-kubernetes-api = runner;
        };
      legacyPackages.verify-kubernetes-api-fixture = settings;
    };
}
