{ lib, ... }:
let
  # Container IDs coincide with host service-account numbers by convention only.
  identity = {
    uid = 755;
    gid = 755;
  };
  app = {
    namespace = "media";
    service = "prowlarr";
    port = 9696;
    memory = "1Gi";
    apiSecretKey = "PROWLARR_API_KEY";
  };
  image = {
    repository = "ghcr.io/linuxserver/prowlarr";
    tag = "2.7.0.5723-ls167";
    digest = "sha256:431d7efebcef466e56adaa40a7a2fa2b0e85159a037b8bf465eaadbf0cf5bedf";
  };
  retainedEntry =
    computeResources: key:
    assert lib.assertMsg (builtins.hasAttr key computeResources.retainedPaths)
      "Media state ${key} is not declared in computeResources.retainedPaths.";
    builtins.getAttr key computeResources.retainedPaths;
  routePrefix = route: if route.pathPrefix == "/" then "" else lib.removeSuffix "/" route.pathPrefix;
  secretRef = secretName: key: {
    valueFrom.secretKeyRef = {
      name = secretName;
      inherit key;
    };
  };
in
{
  den.aspects.kubernetes.services.prowlarr.settings.integration = lib.mkOption {
    type = lib.types.attrs;
    readOnly = true;
    default = {
      inherit (app)
        namespace
        service
        port
        apiSecretKey
        ;
    };
    description = "Read-only Prowlarr Service endpoint and API Secret key for consumers.";
  };
  den.aspects.kubernetes.services.prowlarr.route-metadata =
    { cluster, ... }:
    let
      endpoint = cluster.settings.kubernetes.services.prowlarr.integration;
    in
    {
      routes.prowlarr = lib.mapAttrs (_: lib.mkDefault) {
        inherit (endpoint) namespace service port;
        displayName = "Prowlarr";
        backendPodSelector = {
          "app.kubernetes.io/controller" = "main";
          "app.kubernetes.io/instance" = endpoint.service;
          "app.kubernetes.io/name" = endpoint.service;
        };
      };
    };
  den.aspects.kubernetes.services.prowlarr.compute-resources = { cluster, ... }: {
    retainedPaths.prowlarr = {
      inherit (identity) uid gid;
      mode = "0700";
    };
    runtimeSecrets."${app.namespace}--${cluster.settings.kubernetes.services.media.configurationSecret}--${app.apiSecretKey}" =
      {
        namespace = app.namespace;
        name = cluster.settings.kubernetes.services.media.configurationSecret;
        key = app.apiSecretKey;
        format = "single-line";
        generator = "api-key";
      };
  };
  den.aspects.kubernetes.services.prowlarr.k8s-manifests =
    {
      cluster,
      routes,
      computeResources,
      charts,
      config,
      ...
    }:
    let
      state = retainedEntry computeResources "prowlarr";
      route =
        assert lib.assertMsg (builtins.hasAttr "prowlarr" routes) "Media route prowlarr is not declared.";
        let
          value = routes.prowlarr;
        in
        assert lib.assertMsg (
          value.namespace == app.namespace && value.service == app.service && value.port == app.port
        ) "Media route prowlarr must target ${app.namespace}/${app.service}:${toString app.port}.";
        value;
      prefix = routePrefix route;
      secretName = cluster.settings.kubernetes.services.media.configurationSecret;
    in
    assert lib.assertMsg (!state.readOnly) "Media state prowlarr must be writable.";
    {
      config.applications.prowlarr = {
        namespace = app.namespace;
        annotations."argocd.argoproj.io/sync-wave" = "1";
        helm.releases.prowlarr = {
          chart = charts.bjw-s-labs.app-template;
          values = {
            fullnameOverride = app.service;
            defaultPodOptions = {
              nodeSelector."kubernetes.io/hostname" = computeResources.instance;
              automountServiceAccountToken = false;
            };
            controllers.main = {
              type = "deployment";
              strategy = "Recreate";
              replicas = 1;
              containers.main = {
                image = image;
                env = {
                  TZ = "UTC";
                  PUID = toString identity.uid;
                  PGID = toString identity.gid;
                  UMASK = "007";
                  PROWLARR__AUTH__APIKEY = secretRef secretName app.apiSecretKey;
                  PROWLARR__SERVER__URLBASE = prefix;
                  # Gateway-only browser sign-in, as for Radarr and Sonarr
                  # (see arr.nix).
                  PROWLARR__AUTH__METHOD = "External";
                  PROWLARR__AUTH__REQUIRED = "Enabled";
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
            persistence.config = {
              type = "persistentVolumeClaim";
              existingClaim = "media-prowlarr";
              globalMounts = [ { path = "/config"; } ];
            };
          };
        };
      };
    };
}
