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
      k3sPackage = self.nixosConfigurations.compute-1.config.services.k3s.package;
      k3sVersion = k3sPackage.version;
      syncPackage = pkgs.callPackage ../../pkgs/by-name/dependency-track-sync/package.nix { };
      # Select the actual Den variant only inside this qualification evaluation.
      # Its NixOS leaf supplies the exact production credential preparation code.
      base =
        inputs.flake-parts.lib.mkFlake
          {
            inputs = inputs // {
              inherit self;
            };
          }
          {
            imports = [ (inputs.import-tree [ (self.outPath + "/modules") ]) ];
            debug = true;
          };
      selected = base.debug.extendModules {
        modules = [
          ({ den, ... }: {
            den.aspects.prod-home.includes = [ den.aspects.kubernetes.services.dependency-track ];
            den.clusters.prod-home.settings.kubernetes.services.dependency-track = {
              databasePhase = "bootstrap";
              automaticInventory = true;
              privateAccess = true;
            };
            den.aspects.compute-1.includes = [
              den.aspects.workloads.dependency-track-sync.compute-guest
            ];
            den.hosts.x86_64-linux.compute-1.settings.workloads.dependency-track-sync.apiUrl =
              "http://127.0.0.1:1022";
          })
        ];
      };
      credentialStage =
        selected.config.flake.nixosConfigurations.compute-1.config.systemd.services.dependency-track-sync-credentials.serviceConfig.ExecStart;
      brokerPortGuard =
        selected.config.flake.nixosConfigurations.compute-1.config.systemd.services.dependency-track-sync-api-tunnel.serviceConfig.ExecStartPre;
      failureNotifier =
        selected.config.flake.nixosConfigurations.compute-1.config.systemd.services.dependency-track-sync-failure.serviceConfig.ExecStart;
      accessPolicy =
        selected.config.flake.nixosConfigurations.compute-1.config.systemd.services.dependency-track-access-policy.serviceConfig.ExecStart;
      accessBroker =
        selected.config.flake.nixosConfigurations.compute-1.config.systemd.services.dependency-track-sync-api-tunnel.serviceConfig.ExecStart;
      monitoring =
        (import ../den/aspects/kubernetes/services/monitoring/alerting.nix {
          inherit config inputs lib;
        }).den.aspects.kubernetes.services.monitoring.alerting.k8s-manifests
          {
            cluster = config.den.clusters.prod-home;
            routes = config.flake.clusterRoutes.prod-home.routes;
            computeResources = config.flake.clusterResources.prod-home;
            charts = { };
          };
      alertmanagerValues = monitoring.applications.monitoring.helm.releases.alertmanager.values;
      alertmanagerContainer = alertmanagerValues.controllers.main.containers.alertmanager;
      alertmanagerConfig = builtins.fromJSON (
        (lib.findSingle
          (object: object.kind == "ConfigMap" && object.metadata.name == "alertmanager-config")
          (throw "Missing source Alertmanager configuration")
          (throw "Ambiguous source Alertmanager configuration")
          monitoring.applications.monitoring.objects
        ).data."alertmanager.yaml"
      );
      failureEventRoute =
        lib.findSingle
          (route: builtins.elem "alertname=\"DependencyTrackInventoryRefreshFailed\"" (route.matchers or [ ]))
          (throw "Missing source inventory failure event route")
          (throw "Ambiguous source inventory failure event route")
          alertmanagerConfig.route.routes;
      alertmanager = {
        image = "${alertmanagerContainer.image.repository}:${alertmanagerContainer.image.tag}";
        resources = alertmanagerContainer.resources;
        eventRoute = failureEventRoute;
        # Keep the source event route, but no provider configuration or credentials.
        config = {
          route = alertmanagerConfig.route // {
            routes = [ failureEventRoute ];
          };
          receivers = map (receiver: { inherit (receiver) name; }) alertmanagerConfig.receivers;
        };
      };
      service =
        (import ../den/aspects/kubernetes/services/dependency-track.nix {
          inherit config inputs lib;
        }).den.aspects.kubernetes.services.dependency-track;
      retainedPaths =
        lib.mapAttrs
          (
            name: value:
            value
            // {
              guestPath = "/srv/dependency-track/${lib.removePrefix "dependency-track-" name}";
              readOnly = false;
            }
          )
          (service.compute-resources {
            cluster.settings.kubernetes.services.dependency-track.databasePhase = "bootstrap";
            cluster.settings.kubernetes.services.dependency-track.automaticInventory = false;
          }).retainedPaths;
      routeStage = lib.recursiveUpdate selected.config.den.clusters.prod-home {
        settings.kubernetes.services = {
          dependency-track.databasePhase = "restore";
          identity.phase = "normal";
        };
      };
      sourceRoutes =
        (import ../den/clusters/home.nix {
          inherit inputs lib;
          den = selected.config.den;
          config = selected.config // {
            den = selected.config.den // {
              clusters = selected.config.den.clusters // {
                prod-home = routeStage;
              };
            };
          };
        }).den.clusters.prod-home.routes;
      # Apply the real route schema without pretending recovered credentials exist.
      routeSelected = selected.extendModules {
        modules = [ { den.clusters.prod-home.routes = lib.mkForce sourceRoutes; } ];
      };
      fixtureCluster =
        lib.recursiveUpdate
          (
            routeSelected.config.den.clusters.prod-home
            // {
              routes = routeSelected.config.flake.clusterRoutes.prod-home.routes;
            }
          )
          {
            routes = {
              idm.hostnames = [ "idm.dt-fixture.invalid" ];
              idm.backendHostname = "idm.dt-fixture.invalid";
              dependency-track.hostnames = [ "dt.dt-fixture.invalid" ];
              dependency-track-api.hostnames = [ "api.dt-fixture.invalid" ];
            };
            settings.kubernetes.services.identity.phase = "normal";
          };
      inherit (routeSelected.config.flake.nixidyEnvs.${system}.prod-home.config) oidcClients;
      render =
        databasePhase:
        service.k8s-manifests {
          config = { inherit oidcClients; };
          cluster = lib.recursiveUpdate fixtureCluster {
            settings.kubernetes.services.dependency-track = {
              inherit databasePhase;
              privateAccess = true;
              apiBaseUrl = "http://127.0.0.1:18080";
              advisoryRefresh = false;
              initialMirror = false;
              automaticInventory = false;
            };
          };
          computeResources = {
            inherit retainedPaths;
            instance = "compute-1";
          };
        };
      bootstrap = render "bootstrap";
      identityService =
        (import ../den/aspects/kubernetes/services/identity.nix { inherit config inputs lib; })
        .den.aspects.kubernetes.services.identity;
      identityArgs = phase: {
        cluster = lib.recursiveUpdate fixtureCluster {
          settings.kubernetes.services.identity.phase = phase;
          settings.kubernetes.services.dependency-track = {
            privateAccess = true;
            databasePhase = "restore";
          };
        };
        computeResources = config.flake.clusterResources.prod-home // {
          instance = "compute-1";
        };
        inherit lib;
        inherit (fixtureCluster) routes;
        config.oidcClients =
          if phase == "normal" then oidcClients else removeAttrs oidcClients [ "dependency-track" ];
        config.applications = (render "restore").applications;
      };
      identityRender = phase: identityService.k8s-manifests (identityArgs phase);
      identityInitial =
        lib.filter (
          object:
          builtins.elem object.kind [
            "Deployment"
            "Service"
            "ConfigMap"
          ]
        ) (identityRender "initial").applications.identity.objects
        ++
          lib.filter (object: object.kind == "NetworkPolicy")
            (identityRender "normal").applications.identity.objects;
      # Read only desired data. Do not force the protected production Job image:
      # this isolated fixture runs the genuine source-built public wrapper below.
      desired =
        args:
        (lib.findSingle (object: object.kind == "ConfigMap" && object.metadata.name == "kanidm-provision")
          (throw "Missing identity desired state")
          (throw "Ambiguous identity desired state")
          (identityService.k8s-manifests args).applications.identity.objects
        ).data;
      normal = identityArgs "normal";
      identityDesired = desired normal;
      client = (builtins.fromJSON identityDesired."state.json").systems.oauth2.dependency-track;
      provisioned = args: builtins.fromJSON (desired args)."clients.json";
      rejected = args: !(builtins.tryEval (provisioned args)).success;
      apiLabels = labels: {
        config.applications.dependency-track.objects = map (
          object:
          if object.kind == "Deployment" && object.metadata.name == "dependency-track-api" then
            lib.recursiveUpdate object { spec.template.metadata.labels = labels; }
          else
            object
        ) normal.config.applications.dependency-track.objects;
      };
      peers =
        lib.concatMap (rule: rule.from)
          (lib.findSingle (
            object: object.kind == "NetworkPolicy" && object.metadata.name == "kanidm-private"
          ) (throw "Missing Kanidm policy") (throw "Ambiguous Kanidm policy") identityInitial).spec.ingress;
      provisionImage = self.packages.${system}.kanidm-provision-image;
      retained = bootstrap.applications.dependency-track-retained.resources;
      objects = [
        {
          apiVersion = "v1";
          kind = "Namespace";
          metadata.name = "dependency-track";
        }
      ]
      ++ lib.mapAttrsToList (
        name: value:
        value
        // {
          apiVersion = "v1";
          kind = "PersistentVolume";
          metadata = value.metadata // {
            inherit name;
          };
        }
      ) retained.persistentVolumes
      ++ lib.mapAttrsToList (
        name: value:
        value
        // {
          apiVersion = "v1";
          kind = "PersistentVolumeClaim";
          metadata = value.metadata // {
            inherit name;
            namespace = "dependency-track";
          };
        }
      ) retained.persistentVolumeClaims;
      manifest =
        name: items:
        pkgs.writeText name (
          builtins.toJSON {
            apiVersion = "v1";
            kind = "List";
            inherit items;
          }
        );
      settings = pkgs.writeText "dependency-track-qualification.json" (
        builtins.toJSON {
          docker = lib.getExe' pkgs.docker-client "docker";
          kubectl = lib.getExe' k3sPackage.k3sBundle "kubectl";
          system = k3sPackage.system;
          sync = lib.getExe syncPackage;
          credentialStage = toString credentialStage;
          brokerPortGuard = toString brokerPortGuard;
          failureNotifier = toString failureNotifier;
          accessPolicy = toString accessPolicy;
          accessBroker = toString accessBroker;
          oidcGroup = fixtureCluster.settings.kubernetes.services.identity.adminGroup;
          identityInitial = manifest "dependency-track-fixture-identity.json" identityInitial;
          inherit identityDesired;
          provisionImage = toString provisionImage;
          provisionImageDrv = builtins.unsafeDiscardStringContext provisionImage.drvPath;
          provisionImageRef = provisionImage.imageReference;
          # The browser is test equipment. Fleet Go overrides force a Chromium source build.
          chromium = lib.getExe inputs.nixpkgs.legacyPackages.${system}.chromium;
          certutil = lib.getExe' pkgs.nssTools "certutil";
          openssl = lib.getExe pkgs.openssl;
          keytool = lib.getExe' pkgs.jdk_headless "keytool";
          failureHost = "compute-1";
          inherit alertmanager;
          cat = lib.getExe' pkgs.coreutils "cat";
          id = lib.getExe' pkgs.coreutils "id";
          nonLoginShell = lib.getExe' pkgs.coreutils "false";
          bash = lib.getExe' pkgs.bash "bash";
          unshare = lib.getExe' pkgs.util-linux "unshare";
          nsenter = lib.getExe' pkgs.util-linux "nsenter";
          useradd = lib.getExe' pkgs.shadow "useradd";
          groupadd = lib.getExe' pkgs.shadow "groupadd";
          userdel = lib.getExe' pkgs.shadow "userdel";
          groupdel = lib.getExe' pkgs.shadow "groupdel";
          repository = "dvicory/homelab";
          qualificationTargets = {
            host = {
              id = "3ca171bb4d06a0d2584c981f";
              kind = "nix";
              state = "desired";
              system = "x86_64-linux";
              target = "nixosConfigurations.compute-1.config.system.build.toplevel";
            };
            oci = {
              id = "cc64e08c1afb4776b4d587d4";
              kind = "oci";
              state = "referenced";
              system = "x86_64-linux";
              source = "generated/manifests/prod-home/argocd/Deployment-argocd-redis.yaml";
              pointer = "/spec/template/spec/containers/redis/image";
              ociPlatform = "linux/amd64";
            };
          };
          inherit k3sVersion;
          # Resolve the source-selected upstream release to an immutable digest.
          image = "rancher/k3s:v${lib.replaceStrings [ "+" ] [ "-" ] k3sVersion}";
          networkPolicy = ../../generated/manifests/prod-home/network-policy;
          retained = manifest "dependency-track-qualification-retained.json" objects;
          bootstrap = manifest "dependency-track-qualification-bootstrap.json" bootstrap.applications.dependency-track.objects;
          restore = manifest "dependency-track-qualification-restore.json" (render "restore")
          .applications.dependency-track.objects;
        }
      );
      python = pkgs.python3.withPackages (p: [
        p.pyyaml
        p.playwright
      ]);
      runner = pkgs.writeShellScriptBin "qualify-dependency-track" ''
        export PYTHONPATH=${syncPackage}/lib/dependency-track-sync
        exec ${python}/bin/python3 -B ${./_dependency-track/run.py} --settings ${settings} "$@"
      '';
    in
    lib.optionalAttrs (system == "x86_64-linux") {
      checks.dependency-track-registration =
        assert client.public && !client.allowInsecureClientDisablePkce;
        assert client.originUrl == [ "https://dt.dt-fixture.invalid/static/oidc-callback.html" ];
        assert
          lib.filter (
            peer: (peer.namespaceSelector.matchLabels."kubernetes.io/metadata.name" or "") == "dependency-track"
          ) peers == [
            {
              namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "dependency-track";
              podSelector.matchLabels."app.kubernetes.io/name" = "dependency-track-api";
            }
          ];
        assert
          provisioned (
            lib.recursiveUpdate normal (apiLabels {
              revision = "2";
            })
          ) == provisioned normal;
        assert rejected (
          normal
          // {
            config = {
              inherit oidcClients;
              applications = { };
            };
          }
        );
        assert rejected (
          normal
          // {
            config = normal.config // {
              oidcClients = removeAttrs oidcClients [ "dependency-track" ];
            };
          }
        );
        assert lib.all (changes: rejected (lib.recursiveUpdate normal changes)) [
          (apiLabels { "app.kubernetes.io/name" = "dependency-track-frontend"; })
          { config.oidcClients.dependency-track.callbackPath = "/other"; }
          { config.oidcClients.dependency-track.eligibleGroup = "other"; }
          { config.oidcClients.dependency-track.secret = oidcClients.argocd.secret; }
          {
            routes.dependency-track-api.backendPodSelector =
              fixtureCluster.routes.dependency-track.backendPodSelector;
          }
          { config.applications.dependency-track.objects = bootstrap.applications.dependency-track.objects; }
          { cluster.settings.kubernetes.services.dependency-track.databasePhase = "bootstrap"; }
        ];
        pkgs.writeText "dependency-track-registration" "ok\n";
      apps.qualify-dependency-track = {
        type = "app";
        program = lib.getExe runner;
      };
      packages.qualify-dependency-track = runner;
      hostedNativeApplications = lib.mkAfter [
        {
          name = "qualify-dependency-track";
          arguments = [
            "--docker-context"
            "default"
            "--admit-disposable-github-runner"
            "--report"
            "dependency-track-result.json"
            "--producer-branch"
            "main"
            "--github-token-file"
            "../dependency-track-github-token"
          ];
          reportFile = "dependency-track-result.json";
          reportCheckArguments = [
            "--check-report"
            "dependency-track-result.json"
            "--producer-branch"
            "main"
          ];
          timeoutSeconds = 3600;
          requirements = {
            docker = true;
            root = true;
            ownedStorage = true;
          };
          cleanupPrefix = "homelab-dt-";
        }
      ];
    };
}
