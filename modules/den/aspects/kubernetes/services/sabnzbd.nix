{ config, lib, ... }:
let
  fleetGroups = config.den.groups or { };
  # Container IDs coincide with host service-account numbers by convention only.
  identity = {
    uid = 757;
    gid = 757;
  };
  app = {
    namespace = "media";
    service = "sabnzbd";
    port = 8080;
    memory = "2Gi";
    apiSecretKey = "SABNZBD_API_KEY";
  };
  images.sabnzbd = {
    repository = "ghcr.io/linuxserver/sabnzbd";
    tag = "5.1.3-ls280";
    digest = "sha256:693c208f697d0b411410edd92a98b52c8c754c01f5c078a975cbc892044260f5";
  };
  retainedEntry =
    computeResources: key:
    assert lib.assertMsg (builtins.hasAttr key computeResources.retainedPaths)
      "Media state ${key} is not declared in computeResources.retainedPaths.";
    builtins.getAttr key computeResources.retainedPaths;
  fixedRoute =
    {
      routes,
      name,
      app,
    }:
    assert lib.assertMsg (builtins.hasAttr name routes) "Media route ${name} is not declared.";
    let
      route = builtins.getAttr name routes;
    in
    assert lib.assertMsg (
      route.namespace == app.namespace
      && route.service == app.service
      && route.port == app.port
      && route.pathPrefix == "/"
    ) "Media route ${name} must target ${app.namespace}/${app.service}:${toString app.port} at /.";
    route;
  secretRef = secretName: key: {
    valueFrom.secretKeyRef = {
      name = secretName;
      inherit key;
    };
  };
  mediaGid = fleetGroups.media.gid;
  inherit (lib) mkOption types;
  # SABnzbd has no web login: the Gateway's Kanidm sign-in is the only one.
  # The API key stays for Radarr, Sonarr and Configarr.
  ownSecretKeys = [ app.apiSecretKey ];
  providerEnvName = name: lib.toUpper (builtins.replaceStrings [ "-" "." ] [ "_" "_" ] name);
  providerSecretKeys =
    providers:
    lib.concatMap (
      name:
      let
        envName = providerEnvName name;
      in
      [
        "USENET_${envName}_USERNAME"
        "USENET_${envName}_PASSWORD"
      ]
    ) (builtins.attrNames providers);
  providerType = types.submodule {
    options = {
      host = mkOption {
        type = types.strMatching "[a-zA-Z0-9]([-a-zA-Z0-9.]*[a-zA-Z0-9])?";
        description = "Usenet server hostname.";
      };
      port = mkOption {
        type = types.port;
        default = 563;
        description = "Usenet server port.";
      };
      ssl = mkOption {
        type = types.bool;
        default = true;
        description = "Whether SABnzbd connects with TLS.";
      };
      connections = mkOption {
        type = types.ints.between 1 100;
        description = "Maximum concurrent connections SABnzbd opens to this server.";
      };
      priority = mkOption {
        type = types.ints.between 0 99;
        default = 0;
        description = "SABnzbd server priority; 0 is the primary tier.";
      };
    };
  };
  checkedProviders =
    providers:
    let
      names = builtins.attrNames providers;
      keys = providerSecretKeys providers;
    in
    assert lib.assertMsg (lib.all (
      name: builtins.match "[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?" name != null
    ) names) "SABnzbd provider names must contain only letters, numbers, '.', '-' or '_'.";
    assert lib.assertMsg (
      lib.unique keys == keys
    ) "SABnzbd provider names must not collide after runtime Secret key normalization.";
    providers;
in
{
  den.aspects.kubernetes.services.sabnzbd.settings.integration = mkOption {
    type = types.attrs;
    readOnly = true;
    default = {
      inherit (app)
        namespace
        service
        port
        apiSecretKey
        ;
    };
    description = "Read-only SABnzbd Service endpoint and API Secret key for consumers.";
  };
  den.aspects.kubernetes.services.sabnzbd.route-metadata =
    { cluster, ... }:
    let
      endpoint = cluster.settings.kubernetes.services.sabnzbd.integration;
    in
    {
      routes.sabnzbd = lib.mapAttrs (_: lib.mkDefault) {
        inherit (endpoint) namespace service port;
        displayName = "SABnzbd";
        backendPodSelector = {
          "app.kubernetes.io/controller" = "main";
          "app.kubernetes.io/instance" = endpoint.service;
          "app.kubernetes.io/name" = endpoint.service;
        };
      };
    };
  den.aspects.kubernetes.services.media.settings.sabnzbd = mkOption {
    type = types.submodule {
      options.providers = mkOption {
        type = types.attrsOf providerType;
        default = { };
        description = ''
          Usenet servers written to SABnzbd's [servers] section by the config
          init container. Provider credentials are separate runtime Secret keys
          derived from provider names; the operator supplies their values with
          agenix.
        '';
      };
    };
    default = { };
    description = "SABnzbd-specific declarative configuration.";
  };
  den.aspects.kubernetes.services.sabnzbd.compute-resources =
    { cluster, ... }:
    let
      settings = cluster.settings.kubernetes.services.media;
      providers = checkedProviders settings.sabnzbd.providers;
      generators.${app.apiSecretKey} = "api-key";
    in
    {
      # LinuxServer PUID/PGID are guest-local; media is a supplemental capability.
      retainedPaths.sabnzbd = {
        inherit (identity) uid gid;
        mode = "0700";
      };
      runtimeSecrets = lib.listToAttrs (
        map (key: {
          name = "${app.namespace}--${settings.configurationSecret}--${key}";
          value = {
            namespace = app.namespace;
            name = settings.configurationSecret;
            inherit key;
            format = if key == app.apiSecretKey then "single-line" else "verbatim";
            generator = generators.${key} or null;
          };
        }) (ownSecretKeys ++ providerSecretKeys providers)
      );
    };
  den.aspects.kubernetes.services.sabnzbd.k8s-manifests =
    {
      cluster,
      routes,
      computeResources,
      charts,
      ...
    }:
    let
      state = retainedEntry computeResources "sabnzbd";
      route = fixedRoute {
        inherit routes app;
        name = "sabnzbd";
      };
      secretName = cluster.settings.kubernetes.services.media.configurationSecret;
      providers = checkedProviders cluster.settings.kubernetes.services.media.sabnzbd.providers;
      requiredKeys = ownSecretKeys ++ providerSecretKeys providers;
      mediaInstances =
        builtins.attrValues cluster.settings.kubernetes.services.media.radarr
        ++ builtins.attrValues cluster.settings.kubernetes.services.media.sonarr;
      downloadCategories = lib.unique (map (cfg: cfg.category) mediaInstances);
      libraryRoots = lib.unique (map (cfg: lib.removePrefix "/data/" cfg.root) mediaInstances);
      sabConfig = ''
        import json
        import os
        from configobj import ConfigObj
        os.umask(0o007)
        path = '/config/sabnzbd.ini'
        config = ConfigObj(path, encoding='utf-8')
        misc = config.setdefault('misc', {})
        # Empty username and password turn off SABnzbd's web login; the
        # Gateway's Kanidm sign-in is the only one. /api still needs api_key.
        # With no login, SABnzbd checks the Host header against
        # host_whitelist (DNS-rebinding guard). inet_exposure 4 gives the full
        # web interface to every address, including Gateway requests whose
        # X-Forwarded-For names an outside client. NetworkPolicy, not
        # SABnzbd, decides who reaches the port: the Gateway proxy and the
        # Arr instances (media.nix).
        misc.update({
            'host': '0.0.0.0', 'port': '${toString app.port}',
            'api_key': os.environ['${app.apiSecretKey}'],
            'username': "", 'password': "",
            'host_whitelist': ${
              builtins.toJSON (
                lib.concatStringsSep ", " (
                  route.hostnames
                  ++ [
                    app.service
                    "${app.service}.${app.namespace}.svc"
                  ]
                )
              )
            },
            # Preserve shared media-group inheritance on download directories.
            'inet_exposure': '4', 'permissions': '2770',
            'download_dir': '/data/downloads/usenet/incomplete',
            'complete_dir': '/data/downloads/usenet/complete',
        })
        for key in ${builtins.toJSON requiredKeys}:
            if not os.environ[key].strip():
                raise ValueError('Required runtime secret is empty: ' + key)
        for directory in ${builtins.toJSON libraryRoots} + ['downloads/usenet/incomplete', 'downloads/usenet/complete']:
            os.makedirs('/data/' + directory, mode=0o2770, exist_ok=True)
        categories = config.setdefault('categories', {})
        # Without '*', SAB recreates its suggestions and overwrites movies/tv.
        categories.setdefault('*', {'order': '0', 'pp': '3', 'script': 'None', 'priority': '0'})
        for name in ${builtins.toJSON downloadCategories}:
            category = categories.setdefault(name, {})
            category.update({
                'name': name, 'order': '0', 'priority': '-100', 'pp': '3',
                'script': 'Default', 'dir': name, 'newzbin': "",
            })
        providers = json.loads(${builtins.toJSON (builtins.toJSON providers)})
        managed = 'managed-by: homelab'
        servers = config.setdefault('servers', {})
        for name, provider in providers.items():
            env_name = name.replace('-', '_').replace('.', '_').upper()
            username_key = 'USENET_' + env_name + '_USERNAME'
            password_key = 'USENET_' + env_name + '_PASSWORD'
            server = servers.setdefault(name, {})
            server.setdefault('displayname', name)
            server.update({
                'host': provider['host'], 'port': str(provider['port']),
                'ssl': '1' if provider['ssl'] else '0',
                'connections': str(provider['connections']),
                'priority': str(provider['priority']),
                'username': os.environ[username_key],
                'password': os.environ[password_key],
                'enable': '1', 'notes': managed,
            })
        for name in list(servers):
            if name not in providers and servers[name].get('notes') == managed:
                del servers[name]
        config.filename = path + '.tmp'
        config.write()
        os.chmod(config.filename, 0o600)
        os.replace(config.filename, path)
      '';
    in
    {
      applications.sabnzbd = {
        namespace = app.namespace;
        annotations."argocd.argoproj.io/sync-wave" = "1";
        helm.releases.sabnzbd = {
          chart = charts.bjw-s-labs.app-template;
          values = lib.recursiveUpdate (import ./_linuxserver-media.nix mediaGid) {
            fullnameOverride = app.service;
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
                image = images.sabnzbd;
                env = {
                  TZ = "UTC";
                  PUID = toString identity.uid;
                  PGID = toString identity.gid;
                  UMASK = "007";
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
                probes = {
                  startup = {
                    enabled = true;
                    custom = true;
                    spec = {
                      tcpSocket.port = app.port;
                      periodSeconds = 10;
                      timeoutSeconds = 5;
                      failureThreshold = 60;
                    };
                  };
                  readiness = {
                    enabled = true;
                    custom = true;
                    spec = {
                      tcpSocket.port = app.port;
                      periodSeconds = 10;
                      timeoutSeconds = 5;
                    };
                  };
                  liveness = {
                    enabled = true;
                    custom = true;
                    spec = {
                      tcpSocket.port = app.port;
                      periodSeconds = 30;
                      timeoutSeconds = 5;
                    };
                  };
                };
              };
              initContainers.config = {
                image = images.sabnzbd;
                command = [
                  "/lsiopy/bin/python"
                  "-c"
                  sabConfig
                ];
                env = lib.genAttrs requiredKeys (secretRef secretName);
                securityContext = {
                  runAsUser = identity.uid;
                  runAsGroup = identity.gid;
                  runAsNonRoot = true;
                  allowPrivilegeEscalation = false;
                  capabilities.drop = [ "ALL" ];
                  seccompProfile.type = "RuntimeDefault";
                };
                resources = {
                  requests = {
                    cpu = "10m";
                    memory = "32Mi";
                  };
                  limits = {
                    cpu = "250m";
                    memory = "128Mi";
                  };
                };
              };
            };
            service.main = {
              controller = "main";
              ports.http.port = app.port;
            };
            persistence = {
              config = {
                type = "persistentVolumeClaim";
                existingClaim = "media-sabnzbd";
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
        };
      };
    };
}
