{
  config,
  lib,
  den,
  ...
}:
let
  retained = {
    "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
  };
in
{
  den.aspects.kubernetes.services.media.verification = {
    all.media-contracts = "fast";
    all.media-storage-contracts = "fast";
    all.media-producer-exit = "fast";
    all.seerr-credential-boundary = "fast";
  };

  den.aspects.kubernetes.services.media = {
    includes = [
      den.aspects.tests.media-ingress
      den.aspects.tests.media-live
      den.aspects.kubernetes.services.radarr
      den.aspects.kubernetes.services.sonarr
      den.aspects.kubernetes.services.prowlarr
      den.aspects.kubernetes.services.sabnzbd
      den.aspects.kubernetes.services.seerr
    ];
    k8s-manifests =
      {
        cluster,
        routes,
        computeResources,
        ...
      }:
      let
        inherit (cluster.settings.kubernetes) services;
        settings = services.media;
        seerr = services.seerr.integration;
        prowlarr = services.prowlarr.integration;
        appPods = service: {
          "app.kubernetes.io/controller" = "main";
          "app.kubernetes.io/instance" = service;
          "app.kubernetes.io/name" = service;
        };
        # Select by instance, not by published route or Seerr role. A private
        # instance needs its own scrape and the same single-backend policy.
        exporter = app: target: rec {
          inherit app target;
          inherit (target) namespace;
          service = "exportarr-${target.service}";
          port = 9707;
          address = "${service}.${namespace}.svc:${toString port}";
          labels = appPods service;
          backend = appPods target.service;
        };
        arrExporters = kind: map (
          cfg: exporter kind (cfg.integration // { inherit (cfg) role; })
        ) (builtins.attrValues settings.${kind});
        exporters = arrExporters "radarr" ++ arrExporters "sonarr" ++ [
          (exporter "prowlarr" prowlarr)
          (exporter "sabnzbd" services.sabnzbd.integration)
        ];
        instances = lib.concatLists [
          (builtins.attrValues settings.radarr)
          (builtins.attrValues settings.sonarr)
        ];
        stateKeys = map (cfg: cfg.state) instances;
        # Only the standard and 4K Sonarr servers in Requests may share a key.
        sonarr = lib.partition (cfg: cfg.role != null) (builtins.attrValues settings.sonarr);
        apiKeys = map (cfg: cfg.apiSecretKey);
        secretKeys =
          apiKeys (builtins.attrValues settings.radarr ++ sonarr.wrong) ++ lib.unique (apiKeys sonarr.right);
        categories = map (cfg: cfg.category) instances;
        unapprovedRootOverlap =
          owners:
          if owners == [ ] then
            false
          else
            let
              owner = builtins.head owners;
              rest = builtins.tail owners;
            in
            lib.any (
              other:
              (
                owner.root == other.root
                || lib.hasPrefix "${owner.root}/" other.root
                || lib.hasPrefix "${other.root}/" owner.root
              )
              && !(lib.any (
                shared:
                shared != "/data"
                && lib.elem shared other.sharedWritablePaths
                && lib.all (root: root == shared || lib.hasPrefix "${shared}/" root) [
                  owner.root
                  other.root
                ]
              ) owner.sharedWritablePaths)
            ) rest
            || unapprovedRootOverlap rest;
        sharedDataDeclared = lib.all (cfg: lib.elem "/data" cfg.sharedWritablePaths) instances;
        # Arr, Prowlarr and SABnzbd have no browser login of their own: the
        # Gateway's Kanidm sign-in is the only one. Anyone who reaches their
        # port can open the UI, and the Servarr UI hands out the API key. So
        # a route to one of them must be an administrator route whose Gateway
        # policy admits only the proxy, and media-ingress below admits only
        # the in-cluster clients each app is configured to serve.
        # Pod labels of the in-cluster clients; the Job labels come from
        # media-configuration.nix.
        clients = {
          configarr."app.kubernetes.io/name" = "media-configarr";
          seerrHelper."app.kubernetes.io/name" = "media-config-seerr";
          seerr = appPods seerr.service;
          prowlarr = appPods prowlarr.service;
        };
        arrClients = map (cfg: appPods cfg.integration.service) instances;
        # Who calls whom, from the media configuration:
        # - Configarr writes every Arr instance and Prowlarr.
        # - Prowlarr pushes indexers to every Arr instance (fullSync).
        # - Seerr and its helper use the Arr instances that have a Seerr role.
        # - Every Arr instance searches through Prowlarr and sends downloads
        #   to SABnzbd.
        # - Each Exportarr reads only its own instance's native API.
        consumers =
          exporter:
          if exporter.app == "sabnzbd" then
            arrClients
          else if exporter.app == "prowlarr" then
            [ clients.configarr ] ++ arrClients
          else
            [
              clients.configarr
              clients.prowlarr
            ]
            ++ lib.optionals (exporter.target.role != null) [
              clients.seerr
              clients.seerrHelper
            ];
        loginlessServices = map (source: source.target.service) exporters;
        exporterServices = map (source: source.service) exporters;
        openLoginlessRoutes = builtins.attrNames (
          lib.filterAttrs (
            _: route:
            route.namespace == "media"
            && lib.elem route.service loginlessServices
            && (route.auth != "admin-gateway" || route.sameNamespaceIngress)
          ) routes
        );
        ingressPolicy = source: from: {
          apiVersion = "networking.k8s.io/v1";
          kind = "NetworkPolicy";
          metadata = {
            name = "media-${source.target.service}-ingress";
            namespace = "media";
          };
          spec = {
            podSelector.matchLabels = source.backend;
            policyTypes = [ "Ingress" ];
            ingress = [
              {
                inherit from;
                ports = [
                  {
                    protocol = "TCP";
                    inherit (source.target) port;
                  }
                ];
              }
            ];
          };
        };
        reserved = [
          "prowlarr"
          "sabnzbd"
          "seerr"
        ];
        reservedSecretKeys = lib.concatMap (
          name:
          map (secret: secret.key) (
            builtins.attrValues (
              (config.den.aspects.kubernetes.services.${name}.compute-resources { inherit cluster; })
              .runtimeSecrets
            )
          )
        ) reserved;
        demandGroups = [
          {
            application = "prowlarr-storage";
            values = [
              {
                claim = "prowlarr";
                size = "5Gi";
              }
            ];
          }
          {
            application = "sabnzbd-storage";
            values = [
              {
                claim = "sabnzbd";
                size = "5Gi";
              }
            ];
          }
          {
            application = "seerr-storage";
            values = [
              {
                claim = "seerr";
                size = "5Gi";
              }
            ];
          }
          {
            application = "radarr-storage";
            values = map (cfg: {
              claim = cfg.state;
              size = "5Gi";
            }) (builtins.attrValues settings.radarr);
          }
          {
            application = "sonarr-storage";
            values = map (cfg: {
              claim = cfg.state;
              size = "5Gi";
            }) (builtins.attrValues settings.sonarr);
          }
        ];
        allClaims = lib.concatMap (group: map (demand: demand.claim) group.values) demandGroups;
        mkStorage =
          demand:
          let
            entry =
              assert lib.assertMsg (builtins.hasAttr demand.claim computeResources.retainedPaths)
                "Media state ${demand.claim} is not declared in computeResources.retainedPaths.";
              builtins.getAttr demand.claim computeResources.retainedPaths;
            claim = "media-${demand.claim}";
          in
          assert lib.assertMsg (!entry.readOnly) "Media claim ${claim} must be writable.";
          [
            {
              apiVersion = "v1";
              kind = "PersistentVolume";
              metadata = {
                name = claim;
                annotations = retained;
              };
              spec = {
                capacity.storage = demand.size;
                volumeMode = "Filesystem";
                accessModes = [ "ReadWriteOnce" ];
                persistentVolumeReclaimPolicy = "Retain";
                storageClassName = "";
                local.path = entry.guestPath;
                claimRef = {
                  namespace = "media";
                  name = claim;
                };
                nodeAffinity.required.nodeSelectorTerms = [
                  {
                    matchExpressions = [
                      {
                        key = "kubernetes.io/hostname";
                        operator = "In";
                        values = [ computeResources.instance ];
                      }
                    ];
                  }
                ];
              };
            }
            {
              apiVersion = "v1";
              kind = "PersistentVolumeClaim";
              metadata = {
                name = claim;
                namespace = "media";
                annotations = retained;
              };
              spec = {
                accessModes = [ "ReadWriteOnce" ];
                storageClassName = "";
                volumeName = claim;
                resources.requests.storage = demand.size;
              };
            }
          ];
        storageApplication = group: {
          namespace = "media";
          annotations."argocd.argoproj.io/sync-wave" = "0";
          retained = true;
          objects = lib.concatMap mkStorage group.values;
        };
      in
      assert lib.assertMsg (
        lib.unique stateKeys == stateKeys
      ) "Media instances must not share private retained state mappings.";
      assert lib.assertMsg (
        lib.unique secretKeys == secretKeys
      ) "Only Sonarr's standard and 4K request servers may share an API credential.";
      assert lib.assertMsg (lib.all (key: !(lib.elem key reservedSecretKeys))
        secretKeys
      ) "Media instance API credentials may not reuse credentials owned by another media service.";
      assert lib.assertMsg (
        !unapprovedRootOverlap instances
      ) "Overlapping library roots require both instances to grant a common library path below /data.";
      assert lib.assertMsg (
        lib.unique categories == categories
      ) "Media instances must not share writable download categories.";
      assert lib.assertMsg (lib.all (
        key: !(builtins.elem key reserved)
      ) stateKeys) "Media instance state mappings may not reuse shared or fixed media claims.";
      assert lib.assertMsg sharedDataDeclared
        "Every media instance must declare its shared writable /data path.";
      assert lib.assertMsg (lib.all (
        route: route.namespace != "media" || !(lib.elem route.service exporterServices)
      ) (builtins.attrValues routes)) "Media acquisition metrics must not be routed through the Gateway.";
      assert lib.assertMsg (openLoginlessRoutes == [ ])
        "Routes to media apps without their own login must use auth = \"admin-gateway\" and sameNamespaceIngress = false: ${lib.concatStringsSep ", " openLoginlessRoutes}";
      assert lib.assertMsg (
        lib.unique allClaims == allClaims
      ) "Media retained storage claims must be unique.";
      {
        _module.args.mediaExporters = exporters;
        applications = {
          media-access = {
            namespace = routes.jellyfin.namespace;
            objects = [
              {
                apiVersion = "networking.k8s.io/v1";
                kind = "NetworkPolicy";
                metadata = {
                  name = "media-jellyfin-ingress";
                  namespace = routes.jellyfin.namespace;
                };
                spec = {
                  podSelector.matchLabels = {
                    "app.kubernetes.io/controller" = "main";
                    "app.kubernetes.io/instance" = "jellyfin";
                    "app.kubernetes.io/name" = "jellyfin";
                  };
                  policyTypes = [ "Ingress" ];
                  ingress = [
                    {
                      from = [
                        {
                          namespaceSelector.matchLabels."kubernetes.io/metadata.name" = seerr.namespace;
                          podSelector.matchLabels = clients.seerr;
                        }
                      ];
                      ports = [
                        {
                          protocol = "TCP";
                          port = routes.jellyfin.port;
                        }
                      ];
                    }
                  ];
                };
              }
            ];
          };
          # Wave 0 isolates the wave-1 workloads before they start. Loginless
          # apps admit only their configured clients; Seerr keeps local peers
          # even while the Gateway route is unpublished.
          media-ingress = {
            namespace = "media";
            annotations."argocd.argoproj.io/sync-wave" = "0";
            resources.networkPolicies.seerr-local-ingress.spec = {
              podSelector.matchLabels = routes.requests.backendPodSelector;
              policyTypes = [ "Ingress" ];
              ingress = [
                {
                  from = [
                    { namespaceSelector.matchLabels."kubernetes.io/metadata.name" = routes.requests.namespace; }
                  ];
                }
              ];
            };
            objects = map (
              source:
              ingressPolicy source (
                map (labels: { podSelector.matchLabels = labels; }) (
                  consumers source ++ [ source.labels ]
                )
              )
            ) exporters;
          };
          media-storage = {
            namespace = "media";
            annotations."argocd.argoproj.io/sync-wave" = "0";
            retained = true;
            objects = [
              {
                apiVersion = "v1";
                kind = "Namespace";
                metadata = {
                  name = "media";
                  annotations = retained;
                };
              }
            ];
          };
        }
        // lib.listToAttrs (
          map (group: {
            name = group.application;
            value = storageApplication group;
          }) demandGroups
        );
      };
  };
}
