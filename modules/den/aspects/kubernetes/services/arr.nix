{ config, lib, ... }:
let
  routePrefix =
    route:
    if route == null || route.pathPrefix == "/" then "" else lib.removeSuffix "/" route.pathPrefix;
  secretRef = secretName: key: {
    valueFrom.secretKeyRef = {
      name = secretName;
      inherit key;
    };
  };
  retainedEntry =
    computeResources: key:
    assert lib.assertMsg (builtins.hasAttr key computeResources.retainedPaths)
      "Media state ${key} is not declared in computeResources.retainedPaths.";
    builtins.getAttr key computeResources.retainedPaths;

  mkArr =
    {
      kind,
      port,
      image,
      identity,
    }:
    let
      fleetGroups = config.den.groups or { };
      app = {
        namespace = "media";
        inherit port;
        memory = "1Gi";
      };
      mediaGid = fleetGroups.media.gid;
      hdProfiles = [
        "hd-preferred"
        "web-1080p"
        "remux-web-1080p"
      ];
      uhdProfiles = lib.optionals (kind == "sonarr") [
        "uhd-preferred"
        "web-2160p"
        "remux-web-2160p"
      ];
      dataPathType = lib.types.addCheck lib.types.str (
        path:
        (path == "/data" || lib.hasPrefix "/data/" path)
        && lib.all (part: part != "" && part != ".." && part != ".") (
          builtins.tail (lib.splitString "/" path)
        )
      );
      instanceType = lib.types.submodule (
        { name, config, ... }:
        let
          service = if name == kind then kind else "${kind}-${name}";
          # Storage follows the instance, not a later change to its Seerr role.
          isUhd = kind == "sonarr" && name == "4k";
          library =
            if kind == "radarr" then
              "movies"
            else if isUhd then
              "tv-4k"
            else
              "tv";
        in
        {
          options = {
            integration = lib.mkOption {
              type = lib.types.attrs;
              readOnly = true;
              default = {
                inherit (app) namespace port;
                inherit service;
                inherit (config) routeKey apiSecretKey;
              };
              description = "Read-only instance endpoint, route and API-key reference for consumers.";
            };
            state = lib.mkOption {
              type = lib.types.strMatching "[a-z0-9]([-a-z0-9]*[a-z0-9])?";
              default = if isUhd then service else name;
              description = "computeResources.retainedPaths key for this instance's private configuration.";
            };
            routeKey = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = if name == kind || isUhd then service else null;
              description = "Cluster route key for this instance; null keeps it private.";
            };
            apiSecretKey = lib.mkOption {
              type = lib.types.strMatching "[A-Z][A-Z0-9_]*";
              default = "${lib.toUpper kind}_API_KEY";
              description = "Runtime Secret key containing this instance's native API key.";
            };
            role = lib.mkOption {
              type = lib.types.nullOr (
                lib.types.enum [
                  "standard"
                  "4k"
                ]
              );
              default =
                if name == kind then
                  "standard"
                else if isUhd then
                  "4k"
                else
                  null;
              description = "Optional Seerr role. Exactly one standard instance per kind; Sonarr may also have one 4k instance.";
            };
            root = lib.mkOption {
              type = lib.types.addCheck dataPathType (path: path != "/data");
              default = "/data/library/${library}";
              description = "Fresh writable library root managed by the native root-folder reconciler.";
            };
            category = lib.mkOption {
              type = lib.types.strMatching "[A-Za-z0-9][A-Za-z0-9._-]*";
              default = library;
              description = "Distinct managed download category: an alphanumeric name with dots, underscores or hyphens, never SABnzbd's reserved wildcard.";
            };
            qualityProfiles = lib.mkOption {
              type = lib.types.addCheck (lib.types.listOf (lib.types.enum (hdProfiles ++ uhdProfiles))) (
                profiles:
                profiles != [ ]
                && lib.unique profiles == profiles
                && lib.all (key: (lib.elem key uhdProfiles) == (config.role == "4k")) profiles
              );
              default = if config.role == "4k" then uhdProfiles else hdProfiles;
              description = "Distinct managed profiles. The 4k role requires 2160p profiles; all other instances use HD profiles.";
            };
            defaultQualityProfile = lib.mkOption {
              type = lib.types.addCheck lib.types.str (profile: lib.elem profile config.qualityProfiles);
              default = if config.role == "4k" then "uhd-preferred" else "hd-preferred";
              description = "Selected managed quality profile used by Seerr for new requests.";
            };
            sharedWritablePaths = lib.mkOption {
              type = lib.types.listOf dataPathType;
              default = [ ];
              description = "Grant /data for the shared mount. Overlapping library roots additionally require both instances to grant a common containing path below /data.";
            };
          };
        }
      );
      routeFor =
        {
          routes,
          instanceName,
          cfg,
        }:
        let
          routeKey = cfg.routeKey;
          expected = cfg.integration;
        in
        if routeKey == null then
          null
        else
          assert lib.assertMsg (builtins.hasAttr routeKey routes)
            "Media instance ${kind}/${instanceName} references missing route ${routeKey}.";
          let
            route = builtins.getAttr routeKey routes;
          in
          assert lib.assertMsg
            (
              route.namespace == expected.namespace
              && route.service == expected.service
              && route.port == expected.port
            )
            "Media route ${routeKey} must target ${expected.namespace}/${expected.service}:${toString expected.port}.";
          route;
      mkArrValues =
        {
          cluster,
          routes,
          computeResources,
          kind,
          instanceName,
          cfg,
        }:
        let
          state = retainedEntry computeResources cfg.state;
          route = routeFor { inherit routes instanceName cfg; };
          prefix = routePrefix route;
          service = cfg.integration.service;
          secretName = cluster.settings.kubernetes.services.media.configurationSecret;
          envPrefix = lib.toUpper kind;
          apiKeyEnv = "${envPrefix}__AUTH__APIKEY";
        in
        assert lib.assertMsg (!state.readOnly) "Media state ${cfg.state} must be writable.";
        assert lib.assertMsg (lib.elem "/data" cfg.sharedWritablePaths)
          "Media instance ${kind}/${instanceName} must explicitly declare shared writable path /data.";
        lib.recursiveUpdate (import ./_linuxserver-media.nix mediaGid) {
          fullnameOverride = service;
          defaultPodOptions = {
            nodeSelector."kubernetes.io/hostname" = computeResources.instance;
            automountServiceAccountToken = false;
            securityContext.supplementalGroups = [ mediaGid ];
          };
          controllers.main = {
            type = "deployment";
            strategy = "Recreate";
            replicas = 1;
            containers.main = {
              inherit image;
              env = {
                TZ = "UTC";
                PUID = toString identity.uid;
                PGID = toString identity.gid;
                UMASK = "007";
                "${apiKeyEnv}" = secretRef secretName cfg.apiSecretKey;
                "${envPrefix}__SERVER__URLBASE" = prefix;
                # Browser sign-in is the Gateway's Kanidm sign-in: the admin
                # route's SecurityPolicy requires homelab-admin. NetworkPolicy
                # admits only the Gateway proxy and the declared in-cluster
                # clients to this port (media.nix). External makes the UI
                # trust that and skips Servarr's first-visit local account;
                # /api still needs the key. Environment wins over config.xml,
                # so the UI cannot switch it back. REQUIRED pins intent if
                # METHOD ever changes.
                "${envPrefix}__AUTH__METHOD" = "External";
                "${envPrefix}__AUTH__REQUIRED" = "Enabled";
              };
              securityContext = {
                allowPrivilegeEscalation = false;
                seccompProfile.type = "RuntimeDefault";
              };
              resources = {
                requests = {
                  cpu = "100m";
                  memory = "256Mi";
                };
                limits = {
                  cpu = "2";
                  memory = app.memory;
                };
              };
              probes = lib.genAttrs [ "startup" "readiness" "liveness" ] (probe: {
                enabled = true;
                custom = true;
                spec = {
                  httpGet = {
                    path = "${prefix}/ping";
                    port = app.port;
                  };
                  periodSeconds = 10;
                  timeoutSeconds = 5;
                  failureThreshold = if probe == "startup" then 60 else 6;
                };
              });
            };
          };
          service.main = {
            controller = "main";
            ports.http.port = app.port;
          };
          persistence = {
            config = {
              type = "persistentVolumeClaim";
              existingClaim = "media-${cfg.state}";
              globalMounts = [ { path = "/config"; } ];
            };
            data = {
              type = "hostPath";
              hostPath = computeResources.mediaPaths.data;
              hostPathType = "Directory";
              globalMounts = [ { path = "/data"; } ];
            };
          };
        };
      mkArrApplications =
        {
          cluster,
          routes,
          computeResources,
          charts,
        }:
        let
          instances = cluster.settings.kubernetes.services.media.${kind};
        in
        lib.mapAttrs' (
          instanceName: cfg:
          lib.nameValuePair cfg.integration.service {
            namespace = app.namespace;
            annotations."argocd.argoproj.io/sync-wave" = "1";
            helm.releases.${cfg.integration.service} = {
              chart = charts.bjw-s-labs.app-template;
              values = mkArrValues {
                inherit
                  cluster
                  routes
                  computeResources
                  kind
                  instanceName
                  cfg
                  ;
              };
            };
          }
        ) instances;
    in
    {
      option = lib.mkOption {
        type = lib.types.attrsOf instanceType;
        default = {
          ${kind} = { };
        };
        description = "Independent ${kind} instances and their state, routes and policy.";
      };
      aspect = {
        route-metadata =
          { cluster, ... }:
          {
            config = lib.mkMerge (
              lib.mapAttrsToList (
                _: cfg:
                lib.optionalAttrs (cfg.integration.routeKey != null) {
                  routes.${cfg.integration.routeKey} = lib.mapAttrs (_: lib.mkDefault) {
                    inherit (cfg.integration) namespace service port;
                    displayName =
                      (if kind == "radarr" then "Radarr" else "Sonarr") + lib.optionalString (cfg.role == "4k") " 4K";
                    backendPodSelector = {
                      "app.kubernetes.io/controller" = "main";
                      "app.kubernetes.io/instance" = cfg.integration.service;
                      "app.kubernetes.io/name" = cfg.integration.service;
                    };
                  };
                }
              ) cluster.settings.kubernetes.services.media.${kind}
            );
          };
        compute-resources =
          { cluster, ... }:
          let
            settings = cluster.settings.kubernetes.services.media;
          in
          {
            retainedPaths = lib.mapAttrs' (
              _: cfg:
              lib.nameValuePair cfg.state {
                inherit (identity) uid gid;
                mode = "0700";
              }
            ) settings.${kind};
            runtimeSecrets = lib.listToAttrs (
              map (cfg: {
                name = "media--${settings.configurationSecret}--${cfg.apiSecretKey}";
                value = {
                  namespace = "media";
                  name = settings.configurationSecret;
                  key = cfg.apiSecretKey;
                  format = "single-line";
                  generator = "api-key";
                };
              }) (builtins.attrValues settings.${kind})
            );
          };
        k8s-manifests =
          {
            cluster,
            routes,
            computeResources,
            charts,
            ...
          }:
          let
            settings = cluster.settings.kubernetes.services.media;
          in
          {
            config.applications = mkArrApplications {
              inherit
                cluster
                routes
                computeResources
                charts
                ;
            };
          };
      };
    };
  radarr = mkArr {
    kind = "radarr";
    port = 7878;
    # Container IDs coincide with host service-account numbers by convention only.
    identity = {
      uid = 752;
      gid = 752;
    };
    image = {
      repository = "ghcr.io/linuxserver/radarr";
      tag = "6.4.4.10685-ls325";
      digest = "sha256:ade5937813c6ae415b29db729386e53fea3ecf067a019849bafbe2d2a6ec02ba";
    };
  };
  sonarr = mkArr {
    kind = "sonarr";
    port = 8989;
    # Container IDs coincide with host service-account numbers by convention only.
    identity = {
      uid = 753;
      gid = 753;
    };
    image = {
      repository = "ghcr.io/linuxserver/sonarr";
      tag = "4.0.20.3014-ls2";
      digest = "sha256:386c962ee6e260e3a5656b25df2ed056bcc9b6410e197d075f9547fd14c23bca";
    };
  };
in
{
  den.aspects.kubernetes.services.media = {
    settings = {
      radarr = radarr.option;
      sonarr = sonarr.option;
    };
    arr.provides = {
      radarr = radarr.aspect;
      sonarr = sonarr.aspect;
    };
  };
}
