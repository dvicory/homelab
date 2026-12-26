{
  config,
  inputs,
  lib,
  ...
}:
let
  namespace = "jellyfin";
  labels = {
    "app.kubernetes.io/controller" = "main";
    "app.kubernetes.io/instance" = "jellyfin";
    "app.kubernetes.io/name" = "jellyfin";
  };
  integration = {
    inherit namespace;
    service = "jellyfin";
    port = 8096;
    host = "jellyfin.jellyfin.svc.cluster.local";
    diagnostics = {
      inherit namespace;
      service = "jellyfin-diagnostics";
      port = 9707;
    };
    adminSecret = {
      name = "jellyfin-admin";
      key = "password";
    };
    # Jellarr creates one library per media class of the read-only /media
    # projection. requestable marks the video libraries Seerr offers for
    # requests; a later library (music, audiobooks) need not be.
    libraries = [
      {
        name = "Movies";
        collectionType = "movies";
        directory = "movies";
        requestable = true;
      }
      {
        name = "Shows";
        collectionType = "tvshows";
        directory = "tv";
        requestable = true;
      }
    ];
  };
  retain = {
    "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
  };
  identity = {
    uid = 751;
    gid = 751;
  };
  mediaGid = (config.den.groups or { }).media.gid;
  gpuRenderGid = (config.den.groups or { }).gpu-render.gid;
  # Jellarr writes only these keys; throttling, segment deletion, tone mapping
  # and every other encoding setting stay application-owned. Its codec-list
  # diff never removes an entry, so software mode leaves the list alone;
  # nothing reads it while the acceleration type is `none`.
  hardwareEncoding = renderNode: {
    intel = {
      enableHardwareEncoding = true;
      hardwareAccelerationType = "qsv";
      qsvDevice = renderNode;
      vaapiDevice = renderNode;
      hardwareDecodingCodecs = [
        "h264"
        "hevc"
        "mpeg2video"
        "vc1"
        "vp9"
        "av1"
      ];
      enableDecodingColorDepth10Hevc = true;
      enableDecodingColorDepth10Vp9 = true;
      enableDecodingColorDepth10HevcRext = true;
      enableDecodingColorDepth12HevcRext = true;
      allowHevcEncoding = false;
      allowAv1Encoding = false;
    };
  };
  softwareEncoding = {
    enableHardwareEncoding = false;
    hardwareAccelerationType = "none";
  };
in
{
  den.aspects.kubernetes.services.jellyfin.includes = [ config.den.aspects.tests.household-sign-in ];
  den.aspects.kubernetes.services.jellyfin.verification.all.jellyfin-contracts = "fast";
  den.aspects.kubernetes.services.jellyfin.verification.artifacts.jellyfin = [
    "jellyfin"
    "jellyfin-configuration"
  ];

  den.aspects.kubernetes.services.jellyfin.settings.integration = lib.mkOption {
    type = lib.types.attrs;
    readOnly = true;
    default = integration;
    description = "Read-only Jellyfin endpoint, administrator Secret reference and configured libraries for consumers.";
  };
  den.aspects.kubernetes.services.jellyfin.route-metadata = {
    routes.jellyfin =
      lib.mapAttrs (_: lib.mkDefault) {
        inherit (integration) namespace service port;
        backendPodSelector = labels;
      }
      // {
        timeouts = {
          request = lib.mkDefault "0s";
          backendRequest = lib.mkDefault "0s";
        };
      };
  };

  den.aspects.kubernetes.services.jellyfin.settings.administrator = lib.mkOption {
    # Jellyfin 12.1 UserManager.ThrowIfInvalidUsername accepts
    # ^(?!\s)[\w\ \-'._@+]+(?<!\s)$ except "." and "..". The patched
    # provisioner checks only that the name is not blank, then fails partway
    # through provisioning on any other name. Accept the ASCII subset of that
    # rule here so a bad name fails evaluation instead.
    type =
      lib.types.addCheck
        (lib.types.strMatching "[A-Za-z0-9_.'@+-]([A-Za-z0-9_ .'@+-]*[A-Za-z0-9_.'@+-])?")
        (name: name != "." && name != "..");
    default = "admin";
    description = "Local Jellyfin administrator used for provisioning and dependent setup.";
  };

  den.aspects.kubernetes.services.jellyfin.settings.transcoding = lib.mkOption {
    type = lib.types.enum [
      "hardware"
      "software"
    ];
    default = "hardware";
    description = ''
      Declared transcoding mode. `hardware` uses the compute guest's
      accelerator through its vendor's API (QSV on Intel); when the GPU is
      missing, transcodes fail visibly and direct play keeps working.
      `software` is the operator's fallback. Nothing changes the mode at
      runtime.
    '';
  };

  den.aspects.kubernetes.services.jellyfin.compute-resources = _: {
    retainedPaths.jellyfin-config = {
      inherit (identity) uid gid;
      mode = "0750";
    };
    runtimeSecrets."jellyfin--jellyfin-admin--password" = {
      inherit namespace;
      name = integration.adminSecret.name;
      key = integration.adminSecret.key;
    };
  };

  den.aspects.kubernetes.services.jellyfin.k8s-manifests =
    {
      cluster,
      routes,
      computeResources,
      ...
    }:
    let
      linuxSystem =
        inputs.self.nixosConfigurations.${computeResources.instance}.pkgs.stdenv.hostPlatform.system;
      selected = builtins.fromJSON (
        builtins.readFile (inputs.self + "/assets/helper-release/verified.json")
      );
      selectedSource = builtins.getFlake "github:dvicory/homelab/${selected.sourceSha}";
      provisioner = selectedSource.packages.${selected.system}.jellyfin-provisioner-image;
      provisionerRelease = provisioner.passthru.release;
      ldapPlugin = provisioner.ldapPlugin;
      provisionerArtifact = selected.artifacts.jellyfin-provisioner-image;
      jellarrArtifact = selected.artifacts.jellarr-image;
      provisionerImage = "${provisionerArtifact.repository}@${provisionerArtifact.digest}";
      runtimeImage = "${provisionerRelease.runtimeImage}@${provisionerRelease.runtimeDigest}";
      jellarrImage = "${jellarrArtifact.repository}@${jellarrArtifact.digest}";
      administrator = cluster.settings.kubernetes.services.jellyfin.administrator;
      transcoding = cluster.settings.kubernetes.services.jellyfin.transcoding;
      inherit (integration) diagnostics;
      inherit (computeResources) accelerator;
      encoding =
        if transcoding == "software" then
          softwareEncoding
        else if accelerator == null then
          throw "Jellyfin declares hardware transcoding, but ${computeResources.instance} has no accelerator"
        else
          (hardwareEncoding accelerator.path).${accelerator.vendor};
      mediaPath = computeResources.mediaPaths.library;
      # Household sign-in: Jellyfin's LDAP plugin asks Kanidm's LDAPS gateway
      # whether a person may sign in and whether they administer Jellyfin.
      # It binds anonymously to search, then as the person to check the
      # password, so it holds no directory credential. People Jellyfin
      # already knows by a local password keep it; see
      # docs/operations/jellyfin.md.
      identitySettings = cluster.settings.kubernetes.services.identity;
      directoryHost = builtins.head routes.idm.hostnames;
      directoryBase = lib.concatMapStringsSep "," (part: "dc=${part}") (
        lib.splitString "." directoryHost
      );
      memberOf = group: "(memberof=spn=${group}@${directoryHost},${directoryBase})";
      ldapConfiguration = {
        LdapServer = directoryHost;
        LdapPort = identitySettings.directory.port;
        UseSsl = true;
        UseStartTls = false;
        SkipSslVerify = false;
        # Empty: the server certificate is checked against the system trust store.
        LdapRootCaPath = "";
        LdapBindUser = "";
        LdapBindPassword = "";
        LdapBaseDn = directoryBase;
        LdapSearchFilter = "(&(class=person)(|${memberOf identitySettings.householdGroup}${memberOf identitySettings.adminGroup}))";
        LdapSearchAttributes = "name";
        LdapUidAttribute = "uuid";
        LdapUsernameAttribute = "name";
        LdapAdminBaseDn = "";
        LdapAdminFilter = "(&(class=person)${memberOf identitySettings.adminGroup})";
        EnableLdapAdminFilterMemberUid = false;
        CreateUsersFromLdap = true;
        AllowPassChange = false;
        EnableAllFolders = true;
        EnableLdapProfileImageSync = false;
      };
      initialSeerr = cluster.settings.kubernetes.services.seerr.phase == "initial";
      route = routes.jellyfin;
      prefix = lib.optionalString (route.pathPrefix != "/") (lib.removeSuffix "/" route.pathPrefix);
      configurationLabels = {
        "app.kubernetes.io/instance" = "jellyfin-configuration";
        "app.kubernetes.io/name" = "jellarr";
      };
      podSecurity = {
        runAsUser = identity.uid;
        runAsGroup = identity.gid;
        runAsNonRoot = true;
        seccompProfile.type = "RuntimeDefault";
      };
      containerSecurity = podSecurity // {
        allowPrivilegeEscalation = false;
        capabilities.drop = [ "ALL" ];
      };
      hardware = transcoding == "hardware";
      diagnosticContainer = {
        imagePullPolicy = "IfNotPresent";
        securityContext = containerSecurity // {
          readOnlyRootFilesystem = true;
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
      # Only the sampler needs the stock Intel driver stack. Publish each
      # sample atomically so a failed walk never refreshes an old cache size.
      sampleDiagnostics = ''
        publish() {
          now=$(date +%s) &&
            printf '%s %s\n' "$now" "$2" > "/diagnostics/$1.tmp" &&
            mv "/diagnostics/$1.tmp" "/diagnostics/$1"
        }
        ${lib.optionalString hardware ''
          node=${lib.escapeShellArg accelerator.path}
          usable() {
            [ -c "$node" ] && [ "$(stat -c '%g %a' "$node")" = "${toString gpuRenderGid} 660" ] || return 1
            info=$(timeout -k 2 10 /usr/lib/jellyfin-ffmpeg/vainfo --display drm --device "$node" 2>&1) || return 1
            printf '%s\n' "$info" | grep -Eq '^vainfo: Driver version: Intel iHD driver ' &&
              printf '%s\n' "$info" | grep -Eq '^[[:space:]]*VAProfile[[:alnum:]_]+[[:space:]]*:[[:space:]]+VAEntrypointEncSlice(LP)?[[:space:]]*$'
          }
        ''}
        tab=$(printf '\t')
        while :; do
          result=0
          ${lib.optionalString hardware ''if usable; then result=1; fi''}
          publish acceleration "$result"
          if usage=$(timeout -k 2 30 du -sx -B1 /cache 2>/dev/null); then
            bytes=''${usage%%[[:space:]]*}
            case "$bytes" in
              ""|*[!0-9]*) ;;
              *) [ "$usage" = "$bytes$tab"/cache ] && publish cache "$bytes" ;;
            esac
          fi
          sleep 60
        done
      '';
      # Serve only two fixed, numeric records. The HTTP process never sees
      # Jellyfin's devices, cache, library, configuration or credentials.
      serveDiagnostics = ''
        const fs = require('node:fs');
        const required = ${if hardware then "1" else "0"};
        function read(name) {
          let text;
          try {
            text = fs.readFileSync('/diagnostics/' + name, 'utf8');
          } catch (error) {
            if (error.code !== 'ENOENT') console.error(name, error.code);
            return;
          }
          const sample = /^([1-9]\d*) (0|[1-9]\d*)\n$/.exec(text);
          if (!sample) return;
          const timestamp = Number(sample[1]), value = Number(sample[2]);
          if (Number.isSafeInteger(value) && timestamp <= Date.now() / 1000) return {timestamp, value};
        }
        const server = require('node:http').createServer((req, res) => {
          if (req.method !== 'GET' || req.url !== '/metrics') return res.writeHead(404).end();
          const gpu = read('acceleration'), cache = read('cache');
          res.writeHead(200, {'Content-Type': 'text/plain; version=0.0.4; charset=utf-8'});
          res.write('homelab_jellyfin_acceleration_required ' + required + '\n');
          if (gpu && gpu.value <= required) {
            if (required) res.write('homelab_jellyfin_acceleration_usable ' + gpu.value + '\n');
            res.write('homelab_jellyfin_acceleration_observed_timestamp_seconds ' + gpu.timestamp + '\n');
          }
          if (cache) {
            res.write('homelab_jellyfin_cache_bytes ' + cache.value + '\n');
            res.write('homelab_jellyfin_cache_observed_timestamp_seconds ' + cache.timestamp + '\n');
          }
          res.end();
        });
        server.listen(${toString diagnostics.port});
      '';
      # JSON is valid YAML, and generating it keeps the libraries in one list.
      jellarrConfig = builtins.toJSON {
        version = 1;
        base_url = "http://${integration.host}:${toString integration.port}";
        system.enableMetrics = true;
        inherit encoding;
        library.virtualFolders = map (library: {
          inherit (library) name collectionType;
          libraryOptions.pathInfos = [ { path = "/media/${library.directory}"; } ];
        }) integration.libraries;
        # The plugins initContainer installs the plugin; Jellarr finds it by
        # the name the loaded plugin reports and reconciles only these keys.
        # The plugin's own LdapUsers links stay plugin-owned.
        plugins = [
          {
            name = ldapPlugin.serverName;
            configuration = ldapConfiguration;
          }
        ];
      };
      # Jellarr f94c24f accepts only pathInfos and creates missing libraries.
      # Keep it as the sole creator; extend its one-shot run with the one
      # library option its strict schema cannot express.
      enableRealtimeMonitor = "true";
      # Fail the Job rather than automatically retrying a partially saved repair.
      incompleteDiscoveryExit = 42;
      jellarrData = {
        "config.yml" = jellarrConfig;
        "bootstrap.mjs" = bootstrapScript;
        "jellarr.mjs" = ''
          import { execFileSync } from "node:child_process";
          import fs from "node:fs";

          execFileSync("/bin/jellarr", { stdio: "inherit" });

          const config = JSON.parse(fs.readFileSync("/config/config.yml", "utf8"));
          const enabled = JSON.parse(process.env.ENABLE_REALTIME_MONITOR);
          const key = fs.readFileSync("/run/jellarr/api-key", "utf8").trim();
          async function request(path, options = {}) {
            const response = await fetch(config.base_url + path, {
              headers: {
                "Content-Type": "application/json",
                Authorization: 'MediaBrowser Client="jellarr", Device="cli", DeviceId="jellarr", Version="0.1.0", Token="' + key + '"',
              },
              ...options,
            });
            if (!response.ok) throw new Error(path + " failed: " + response.status);
            if (response.status !== 204) return response.json();
          }

          // Library creation starts an asynchronous scan. It can take its
          // watcher snapshot between two option writes. Serialize the repair
          // with that scan, under the Job's deadline, without cancelling it.
          for (;;) {
            // Re-read after waiting: preserve edits made while a scan ran.
            const folders = await request("/Library/VirtualFolders");
            const managed = config.library.virtualFolders.map(({ name, collectionType, libraryOptions }) => {
              const matches = folders.filter(folder => folder.Name === name);
              const folder = matches[0];
              if (matches.length !== 1 || !folder.ItemId || !folder.LibraryOptions ||
                  folder.CollectionType !== collectionType ||
                  folder.Locations.length !== libraryOptions.pathInfos.length ||
                  !libraryOptions.pathInfos.every(({ path }) => folder.Locations.includes(path))) {
                throw new Error("Expected a unique Jellarr library with declared type and paths: " + name);
              }
              return folder;
            });
            const drift = managed.filter(folder => folder.LibraryOptions.EnableRealtimeMonitor !== enabled);
            const tasks = await request("/ScheduledTasks");
            const scan = tasks.find(task => task.Key === "RefreshLibrary");
            if (scan.State === "Running") {
              await new Promise(resolve => setTimeout(resolve, 5000));
              continue;
            }
            if (scan.State !== "Idle") throw new Error("Library scan is not available");
            // A rejected start leaves the *previous* successful result intact.
            // Every one-shot run must witness a new scan, even on retry.
            try {
              for (const { ItemId, LibraryOptions } of drift) {
                await request("/Library/VirtualFolders/LibraryOptions", {
                  method: "POST",
                  body: JSON.stringify({ Id: ItemId, LibraryOptions: { ...LibraryOptions, EnableRealtimeMonitor: enabled } }),
                });
              }
              // A 204 only acknowledges the request. Take the baseline after
              // the writes so an intervening scan cannot count as our repair.
              const taskPath = "/ScheduledTasks/" + scan.Id;
              const before = await request(taskPath);
              if (before.State !== "Idle") throw new Error("Library scan started during repair");
              await request("/ScheduledTasks/Running/" + scan.Id, { method: "POST" });
              for (;;) {
                const current = await request(taskPath);
                const result = current.LastExecutionResult;
                if (current.State === "Idle" && result?.EndTimeUtc &&
                    result.EndTimeUtc !== before.LastExecutionResult?.EndTimeUtc) {
                  if (result.Status !== "Completed") throw new Error("Library scan did not complete successfully");
                  break;
                }
                await new Promise(resolve => setTimeout(resolve, 5000));
              }
            } catch (error) {
              console.error("Discovery update incomplete. Check libraries and run Scan Media Library before retrying.", error.message);
              process.exitCode = ${toString incompleteDiscoveryExit};
            }
            break;
          }
        '';
      };
      bootstrapScript = ''
        import fs from "node:fs";

        const baseUrl = process.env.JELLYFIN_URL;
        const password = fs.readFileSync("/run/secrets/password", "utf8").replace(/\r?\n$/, "");
        const sleep = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

        async function request(path, options = {}) {
          const response = await fetch(baseUrl + path, options);
          const body = await response.text();
          if (!response.ok) {
            throw new Error("Jellyfin API request failed: " + response.status);
          }
          return body.trim() === "" ? null : JSON.parse(body);
        }

        let healthy = false;
        for (let attempt = 0; attempt < 60; attempt += 1) {
          try {
            const response = await fetch(baseUrl + "/health");
            if (response.ok && (await response.text()).trim() === "Healthy") {
              healthy = true;
              break;
            }
          } catch (_) {
            // The stock Service can exist before its Pod is ready.
          }
          await sleep(2000);
        }
        if (!healthy) {
          throw new Error("Jellyfin did not become healthy before the deadline");
        }

        const authentication = await request("/Users/AuthenticateByName", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Authorization: 'MediaBrowser Client="homelab-jellarr-bootstrap", Device="Kubernetes Job", DeviceId="jellarr-bootstrap", Version="1"',
          },
          body: JSON.stringify({ Username: process.env.JELLYFIN_ADMINISTRATOR, Pw: password }),
        });
        const administratorToken = authentication.AccessToken || authentication.accessToken;
        if (!administratorToken) {
          throw new Error("Jellyfin administrator authentication returned no token");
        }
        const headers = {
          "Content-Type": "application/json",
          Authorization: 'MediaBrowser Client="homelab-jellarr-bootstrap", Device="Kubernetes Job", DeviceId="jellarr-bootstrap", Version="1", Token="' + administratorToken + '"',
        };
        try {
          const keyName = "Jellarr";
          const namedKey = (response) =>
            (response.Items || response.items || []).filter(
              (key) => (key.AppName || key.appName) === keyName
            );
          let keys = namedKey(await request("/Auth/Keys", { headers }));
          if (keys.length > 1) {
            throw new Error("More than one Jellarr API key exists");
          }
          if (keys.length === 0) {
            await request("/Auth/Keys?app=Jellarr", { method: "POST", headers });
            keys = namedKey(await request("/Auth/Keys", { headers }));
          }
          if (keys.length !== 1) {
            throw new Error("Jellarr API key was not available after creation");
          }
          const apiKey = keys[0].AccessToken || keys[0].accessToken;
          if (!apiKey) {
            throw new Error("Jellarr API key response contained no token");
          }
          fs.writeFileSync("/run/jellarr/api-key", apiKey + "\n", { mode: 0o400 });
        } finally {
          try {
            await request("/Sessions/Logout", { method: "POST", headers });
          } catch (_) {
            // A failed logout must not hide a key-bootstrap failure.
          }
        }
      '';
    in
    assert lib.assertMsg (
      selected.system == linuxSystem
    ) "Selected helper release must target the Jellyfin compute guest's system";
    assert lib.assertMsg (
      route.namespace == namespace
      && route.service == integration.service
      && route.port == integration.port
      && !route.backendTLS
    ) "Jellyfin route must target its declared HTTP Service";
    # Validate the selected immutable release, independently of the current
    # producer. Its provisioner source and exact stock runtime stay coupled;
    # an unpublished producer update cannot change this selected runtime.
    # modules/tests/jellyfin-contracts.nix proves selected-release drift fails.
    assert lib.assertMsg (
      provisioner.passthru.provisioner.version == provisionerRelease.version
      && provisioner.passthru.provisioner.src.rev == provisionerRelease.sourceRev
    ) "Jellyfin provisioner build does not use the declared release source";
    assert lib.assertMsg (
      provisionerRelease.runtimeImage == "docker.io/jellyfin/jellyfin:${provisionerRelease.version}"
    ) "Jellyfin stock runtime image tag must equal the provisioner release version";
    assert lib.assertMsg (
      provisionerRelease == {
        version = "12.1";
        sourceRev = "ee91c75e777da41a9c4f4855e70adc604fbf2ef8";
        runtimeImage = "docker.io/jellyfin/jellyfin:12.1";
        runtimeDigest = "sha256:78d3ea1207d1322471fcac39a614f004f2ccf7e878f95ab2977d752f07e4dd7e";
        provisionPatchRev = "8b0a2c269d5a3d9d7084b5295fd818a8a67af6f2";
      }
    ) "Jellyfin release declaration differs from the reviewed coupled release";
    # A plugin built for another Jellyfin major release does not load.
    assert lib.assertMsg
      (lib.versions.major ldapPlugin.targetAbi == lib.versions.major provisionerRelease.version)
      "Jellyfin LDAP plugin targets Jellyfin ${ldapPlugin.targetAbi}, not ${provisionerRelease.version}";
    {
      applications.jellyfin-retained = {
        inherit namespace;
        retained = true;
        resources = {
          namespaces.jellyfin.metadata.annotations = retain;
          persistentVolumes.jellyfin-config = {
            metadata.annotations = retain;
            spec = {
              capacity.storage = "20Gi";
              accessModes = [ "ReadWriteOnce" ];
              persistentVolumeReclaimPolicy = "Retain";
              storageClassName = "";
              claimRef = {
                inherit namespace;
                name = "jellyfin-config";
              };
              local.path = computeResources.retainedPaths.jellyfin-config.guestPath;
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
          };
          persistentVolumeClaims.jellyfin-config = {
            metadata.annotations = retain;
            spec = {
              accessModes = [ "ReadWriteOnce" ];
              storageClassName = "";
              volumeName = "jellyfin-config";
              resources.requests.storage = "20Gi";
            };
          };
        };
      };

      applications.jellyfin = {
        inherit namespace;
        annotations."argocd.argoproj.io/sync-wave" = "1";
        finalizer = "foreground";
        objects = [
          {
            apiVersion = "apps/v1";
            kind = "Deployment";
            metadata = {
              name = "jellyfin";
              inherit namespace labels;
            };
            spec = {
              replicas = 1;
              strategy.type = "Recreate";
              selector.matchLabels = labels;
              template = {
                metadata.labels = labels;
                metadata.annotations."kubectl.kubernetes.io/default-container" = "jellyfin";
                spec = {
                  automountServiceAccountToken = false;
                  enableServiceLinks = false;
                  nodeSelector."kubernetes.io/hostname" = computeResources.instance;
                  securityContext = podSecurity // {
                    supplementalGroups = [
                      mediaGid
                      gpuRenderGid
                    ];
                  };
                  initContainers = [
                    {
                      name = "provision";
                      image = provisionerImage;
                      imagePullPolicy = "IfNotPresent";
                      command = [ "/bin/jellyfin-provision" ];
                      env = [
                        {
                          name = "JELLYFIN_ADMINISTRATOR";
                          value = administrator;
                        }
                      ];
                      resources = {
                        requests = {
                          cpu = "50m";
                          memory = "64Mi";
                        };
                        limits = {
                          cpu = "1";
                          memory = "512Mi";
                          ephemeral-storage = "128Mi";
                        };
                      };
                      securityContext = containerSecurity;
                      volumeMounts = [
                        {
                          name = "config";
                          mountPath = "/config";
                        }
                        {
                          name = "cache";
                          mountPath = "/cache";
                        }
                        {
                          name = "provision";
                          mountPath = "/run/provision";
                        }
                        {
                          name = "admin-password";
                          mountPath = "/run/secrets/password";
                          subPath = "password";
                          readOnly = true;
                        }
                      ];
                    }
                    # After provisioning: the provisioner refuses a /config
                    # that holds anything before setup completes.
                    {
                      name = "plugins";
                      image = provisionerImage;
                      imagePullPolicy = "IfNotPresent";
                      command = [ "/bin/${provisioner.pluginInstaller.meta.mainProgram}" ];
                      resources = {
                        requests = {
                          cpu = "10m";
                          memory = "16Mi";
                        };
                        limits = {
                          cpu = "250m";
                          memory = "64Mi";
                          ephemeral-storage = "16Mi";
                        };
                      };
                      securityContext = containerSecurity;
                      volumeMounts = [
                        {
                          name = "config";
                          mountPath = "/config";
                        }
                      ];
                    }
                  ];
                  containers = [
                    {
                      name = "jellyfin";
                      image = runtimeImage;
                      imagePullPolicy = "IfNotPresent";
                      # ffmpeg probing a new library alongside playback
                      # exceeded 2Gi and the kernel killed the server.
                      #
                      # Ephemeral storage is the cache emptyDir (see its
                      # sizeLimit below) plus this container's logs and
                      # writable layer. The limit adds 1Gi to the cache for
                      # logs and the writable layer, so the cache's own limit
                      # is what bounds the Pod.
                      #
                      # The request is a typical working set, not the whole
                      # cache. On this single-node cluster it only gates
                      # scheduling and ranks Pods for eviction when the node
                      # runs short of disk (below about 5% of nodefs free).
                      # The storage pool has far more free space than the
                      # 65Gi limit, so reserving all of it buys nothing, and a
                      # 64Gi request cannot schedule on a smaller node such
                      # as the 64 GiB prod-home-replacement fixture.
                      resources = {
                        requests = {
                          cpu = "500m";
                          memory = "1Gi";
                          ephemeral-storage = "8Gi";
                        };
                        limits = {
                          cpu = "2";
                          memory = "4Gi";
                          ephemeral-storage = "65Gi";
                        };
                      };
                      securityContext = containerSecurity;
                      startupProbe = {
                        httpGet = {
                          path = "${prefix}/Users/Public";
                          port = integration.port;
                        };
                        periodSeconds = 10;
                        timeoutSeconds = 5;
                        failureThreshold = 30;
                      };
                      readinessProbe = {
                        httpGet = {
                          path = "${prefix}/Users/Public";
                          port = integration.port;
                        };
                        periodSeconds = 10;
                        timeoutSeconds = 5;
                      };
                      livenessProbe = {
                        httpGet = {
                          path = "${prefix}/health";
                          port = integration.port;
                        };
                        periodSeconds = 30;
                        timeoutSeconds = 5;
                      };
                      volumeMounts = [
                        {
                          name = "config";
                          mountPath = "/config";
                        }
                        {
                          name = "cache";
                          mountPath = "/cache";
                        }
                        {
                          name = "media";
                          mountPath = "/media";
                          readOnly = true;
                          mountPropagation = "HostToContainer";
                        }
                        {
                          # Lets a running Pod see a node Incus adds later.
                          name = "dri";
                          mountPath = "/dev/dri";
                          mountPropagation = "HostToContainer";
                        }
                      ];
                    }
                    (diagnosticContainer // {
                      name = "jellyfin-diagnostics";
                      image = runtimeImage;
                      command = [
                        "/bin/sh"
                        "-c"
                      ];
                      args = [ sampleDiagnostics ];
                      volumeMounts = [
                        {
                          name = "diagnostics";
                          mountPath = "/diagnostics";
                        }
                        {
                          name = "cache";
                          mountPath = "/cache";
                          readOnly = true;
                        }
                      ]
                      ++ lib.optional hardware {
                        name = "dri";
                        mountPath = "/dev/dri";
                        readOnly = true;
                        mountPropagation = "HostToContainer";
                      };
                    })
                    (diagnosticContainer // {
                      name = "diagnostic-metrics";
                      image = jellarrImage;
                      command = [
                        "node"
                        "-e"
                      ];
                      args = [ serveDiagnostics ];
                      volumeMounts = [
                        {
                          name = "diagnostics";
                          mountPath = "/diagnostics";
                          readOnly = true;
                        }
                      ];
                    })
                  ];
                  volumes = [
                    {
                      name = "config";
                      persistentVolumeClaim.claimName = "jellyfin-config";
                    }
                    {
                      # Jellyfin writes transcodes to /cache/transcodes, its
                      # default. With throttling (300 s ahead) and segment
                      # deletion (900 s kept) set in Jellyfin, each stream
                      # holds at most about 1200 s of segments; Jellyfin
                      # throttles remuxes too. 64Gi holds four simultaneous
                      # 4K streams at remux-class bitrates (about 100 Mb/s,
                      # 14 GiB each) with headroom. Jellarr 0.1.0 cannot set
                      # those two options; docs/operations/jellyfin.md
                      # records them.
                      name = "cache";
                      emptyDir = {
                        sizeLimit = "64Gi";
                      };
                    }
                    {
                      name = "diagnostics";
                      emptyDir = {
                        medium = "Memory";
                        sizeLimit = "1Mi";
                      };
                    }
                    {
                      name = "media";
                      hostPath = {
                        path = mediaPath;
                        type = "Directory";
                      };
                    }
                    {
                      # The guest creates /dev/dri at boot, so a missing GPU
                      # never blocks the Pod.
                      name = "dri";
                      hostPath = {
                        path = "/dev/dri";
                        type = "Directory";
                      };
                    }
                    {
                      name = "provision";
                      emptyDir = {
                        medium = "Memory";
                        sizeLimit = "16Mi";
                      };
                    }
                    {
                      name = "admin-password";
                      secret = {
                        secretName = integration.adminSecret.name;
                        defaultMode = 292;
                        items = [
                          {
                            key = integration.adminSecret.key;
                            path = "password";
                          }
                        ];
                      };
                    }
                  ];
                };
              };
            };
          }
          {
            apiVersion = "v1";
            kind = "Service";
            metadata = {
              name = integration.service;
              inherit namespace labels;
            };
            spec = {
              type = "ClusterIP";
              selector = labels;
              ports = [
                {
                  name = "http";
                  port = integration.port;
                  targetPort = integration.port;
                  protocol = "TCP";
                }
              ];
            };
          }
          {
            apiVersion = "v1";
            kind = "Service";
            metadata = {
              name = diagnostics.service;
              inherit namespace;
            };
            spec = {
              type = "ClusterIP";
              selector = labels;
              ports = [
                {
                  name = "metrics";
                  inherit (diagnostics) port;
                  targetPort = diagnostics.port;
                  protocol = "TCP";
                }
              ];
            };
          }
          {
            apiVersion = "networking.k8s.io/v1";
            kind = "NetworkPolicy";
            metadata = {
              name = "${diagnostics.service}-ingress";
              inherit namespace;
            };
            spec = {
              podSelector.matchLabels = labels;
              policyTypes = [ "Ingress" ];
              ingress = [
                {
                  from = [ cluster.settings.kubernetes.services.monitoring.integration.scraper ];
                  ports = [
                    {
                      protocol = "TCP";
                      inherit (diagnostics) port;
                    }
                  ];
                }
              ];
            };
          }
          {
            apiVersion = "networking.k8s.io/v1";
            kind = "NetworkPolicy";
            metadata = {
              name = "seerr-configuration-jellyfin-ingress";
              inherit namespace;
            };
            spec = {
              podSelector.matchLabels = labels;
              policyTypes = [ "Ingress" ];
              ingress = [
                {
                  from = [
                    {
                      namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "media";
                      podSelector.matchLabels."app.kubernetes.io/name" = "media-config-seerr";
                    }
                  ];
                  ports = [
                    {
                      protocol = "TCP";
                      port = integration.port;
                    }
                  ];
                }
              ];
            };
          }
          # The Jellarr configuration Job runs in this same namespace; once a
          # policy selects the Jellyfin pod, this Application must admit the
          # Job itself because the replacement fixture deploys Jellyfin without
          # the gateway app's backend policy.
          {
            apiVersion = "networking.k8s.io/v1";
            kind = "NetworkPolicy";
            metadata = {
              name = "jellyfin-configuration-ingress";
              inherit namespace;
            };
            spec = {
              podSelector.matchLabels = labels;
              policyTypes = [ "Ingress" ];
              ingress = [
                {
                  from = [
                    {
                      namespaceSelector.matchLabels."kubernetes.io/metadata.name" = namespace;
                      podSelector.matchLabels = configurationLabels;
                    }
                  ];
                  ports = [
                    {
                      protocol = "TCP";
                      port = integration.port;
                    }
                  ];
                }
              ];
            };
          }
        ]
        ++ lib.optionals initialSeerr [
          # Only the initial PostSync first-owner helper can read this Secret.
          # Ready-state helpers and every periodic run use an unprivileged SA.
          {
            apiVersion = "rbac.authorization.k8s.io/v1";
            kind = "Role";
            metadata = {
              name = "seerr-jellyfin-admin-reader";
              inherit namespace;
            };
            rules = [
              {
                apiGroups = [ "" ];
                resources = [ "secrets" ];
                resourceNames = [ integration.adminSecret.name ];
                verbs = [ "get" ];
              }
            ];
          }
          {
            apiVersion = "rbac.authorization.k8s.io/v1";
            kind = "RoleBinding";
            metadata = {
              name = "seerr-jellyfin-admin-reader";
              inherit namespace;
            };
            roleRef = {
              apiGroup = "rbac.authorization.k8s.io";
              kind = "Role";
              name = "seerr-jellyfin-admin-reader";
            };
            subjects = [
              {
                kind = "ServiceAccount";
                name = "media-config-seerr-bootstrap";
                namespace = "media";
              }
            ];
          }
        ];
      };

      applications.jellyfin-configuration = {
        inherit namespace;
        annotations."argocd.argoproj.io/sync-wave" = "2";
        finalizer = "foreground";
        objects = [
          {
            apiVersion = "v1";
            kind = "ConfigMap";
            metadata = {
              name = "jellarr-configuration";
              inherit namespace;
              annotations."homelab.danielvicory/helper-image" = jellarrImage;
            };
            data = jellarrData;
          }
          {
            apiVersion = "batch/v1";
            kind = "Job";
            metadata = {
              name = "jellyfin-configuration";
              inherit namespace;
              labels = configurationLabels;
              annotations = {
                "argocd.argoproj.io/hook" = "PostSync";
                "argocd.argoproj.io/hook-delete-policy" = "BeforeHookCreation";
                "homelab.danielvicory/jellarr-config" = builtins.hashString "sha256" (
                  builtins.toJSON { inherit enableRealtimeMonitor jellarrData; }
                );
              };
            };
            spec = {
              backoffLimit = 4;
              activeDeadlineSeconds = 600;
              podFailurePolicy.rules = [
                {
                  action = "FailJob";
                  onExitCodes = {
                    containerName = "jellarr";
                    operator = "In";
                    values = [ incompleteDiscoveryExit ];
                  };
                }
              ];
              template = {
                metadata.labels = configurationLabels;
                spec = {
                  restartPolicy = "Never";
                  automountServiceAccountToken = false;
                  enableServiceLinks = false;
                  nodeSelector."kubernetes.io/hostname" = computeResources.instance;
                  securityContext = podSecurity // {
                    fsGroup = identity.gid;
                  };
                  initContainers = [
                    {
                      name = "bootstrap";
                      image = jellarrImage;
                      imagePullPolicy = "IfNotPresent";
                      command = [ "node" ];
                      args = [ "/config/bootstrap.mjs" ];
                      env = [
                        {
                          name = "JELLYFIN_URL";
                          value = "http://${integration.host}:${toString integration.port}";
                        }
                        {
                          name = "JELLYFIN_ADMINISTRATOR";
                          value = administrator;
                        }
                      ];
                      resources = {
                        requests = {
                          cpu = "10m";
                          memory = "32Mi";
                        };
                        limits = {
                          cpu = "250m";
                          memory = "128Mi";
                          ephemeral-storage = "64Mi";
                        };
                      };
                      securityContext = containerSecurity;
                      volumeMounts = [
                        {
                          name = "configuration";
                          mountPath = "/config";
                          readOnly = true;
                        }
                        {
                          name = "admin-password";
                          mountPath = "/run/secrets/password";
                          subPath = "password";
                          readOnly = true;
                        }
                        {
                          name = "api-key";
                          mountPath = "/run/jellarr";
                        }
                      ];
                    }
                  ];
                  containers = [
                    {
                      name = "jellarr";
                      image = jellarrImage;
                      imagePullPolicy = "IfNotPresent";
                      command = [ "node" ];
                      args = [ "/config/jellarr.mjs" ];
                      env = [
                        {
                          name = "ENABLE_REALTIME_MONITOR";
                          value = enableRealtimeMonitor;
                        }
                      ];
                      resources = {
                        requests = {
                          cpu = "10m";
                          memory = "32Mi";
                        };
                        limits = {
                          cpu = "500m";
                          memory = "256Mi";
                          ephemeral-storage = "128Mi";
                        };
                      };
                      securityContext = containerSecurity;
                      volumeMounts = [
                        {
                          name = "configuration";
                          mountPath = "/config";
                          readOnly = true;
                        }
                        {
                          name = "api-key";
                          mountPath = "/run/jellarr";
                          readOnly = true;
                        }
                      ];
                    }
                  ];
                  volumes = [
                    {
                      name = "configuration";
                      configMap = {
                        name = "jellarr-configuration";
                        defaultMode = 292;
                      };
                    }
                    {
                      name = "admin-password";
                      secret = {
                        secretName = integration.adminSecret.name;
                        defaultMode = 288;
                        items = [
                          {
                            key = integration.adminSecret.key;
                            path = "password";
                          }
                        ];
                      };
                    }
                    {
                      name = "api-key";
                      emptyDir = {
                        medium = "Memory";
                        sizeLimit = "1Mi";
                      };
                    }
                  ];
                };
              };
            };
          }
        ];
      };
    };
}
