{
  config,
  inputs,
  lib,
  ...
}:
{
  perSystem =
    { pkgs, system, ... }:
    let
      cluster = config.den.clusters.prod-home // {
        routes = config.flake.clusterRoutes.prod-home.routes;
      };
      compute =
        config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute;
      filesystemUUID = compute.vmState.filesystemUUID or "12345678-1234-1234-1234-123456789abc";
      computeResources = {
        inherit (compute) instance retainedPaths;
        stateRoot = {
          guestPath = compute.stateGuestPath;
          marker = compute.stateMarker;
          inherit filesystemUUID;
        };
        inherit (config.flake.clusterResources.prod-home) mediaPaths;
      };
      charts = inputs.nixhelm.chartsDerivations.${system};
      fixtureCluster = cluster // {
        settings = lib.recursiveUpdate cluster.settings {
          kubernetes.services.media = {
            radarr.radarr.root = "/data/library/movies/edition";
            sonarr.sonarr.root = "/data/library/tv/anime";
          };
        };
      };
      sab = config.den.aspects.kubernetes.services.sabnzbd."k8s-manifests";
      render =
        declared:
        (sab {
          cluster = declared;
          routes = declared.routes;
          inherit computeResources charts;
        }).applications.sabnzbd;
      # Exercise the VM transform against real merged workloads, without
      # selecting a VM or publishing an image in the production environment.
      guarded =
        (config.flake.nixidyEnvs.${system}.prod-home.override (args: {
          extraSpecialArgs = lib.recursiveUpdate args.extraSpecialArgs {
            computeResources.stateRoot = { inherit filesystemUUID; };
          };
          modules =
            args.modules
            ++ lib.optionals (compute.vmState == null) [
              config.den.aspects.kubernetes.retained-pods.k8s-manifests
              { applications.retained-storage.annotations."argocd.argoproj.io/sync-wave" = lib.mkForce "-3"; }
            ];
        })).config.applications;
      object =
        app: kind: name:
        lib.findSingle (
          o: o.kind == kind && o.metadata.name == name
        ) (throw "Missing ${kind}/${name}") (throw "Duplicate ${kind}/${name}") app.objects;
      allocator = object guarded.radarr-storage "Job" "retained-media-radarr";
      parent = object guarded.retained-storage "Job" "retained-directories";
      guard = builtins.head allocator.spec.template.spec.containers;
      role = object guarded.radarr-storage "Role" "retained-media-radarr";
      radarr = (object guarded.radarr "Deployment" "radarr").spec.template.spec;
      seerr = (object guarded.seerr "StatefulSet" "seerr").spec.template.spec;
      job = (object guarded.media-configuration "Job" "media-configarr").spec.template.spec;
      cron =
        (object guarded.media-configuration "CronJob" "media-config-seerr")
        .spec.jobTemplate.spec.template.spec;
      metrics = (object guarded.monitoring "Deployment" "victoriametrics").spec.template.spec;
      binding =
        lib.findSingle (o: o.kind == "RoleBinding" && o.roleRef.name == role.metadata.name)
          (throw "Missing verifier authorization")
          (throw "Duplicate verifier authorization")
          guarded.radarr.objects;
      verified =
        pod:
        let
          init = builtins.head pod.initContainers;
          writers = builtins.tail pod.initContainers ++ pod.containers;
          child = lib.head (lib.attrNames (builtins.fromJSON (lib.last init.args)));
          history = lib.findSingle (m: m.mountPath == "/history") null null init.volumeMounts;
        in
        !pod.automountServiceAccountToken
        && pod.serviceAccountName != "default"
        &&
          lib.take 3 init.args == [
            "verify"
            filesystemUUID
            "/payload"
          ]
        && init.securityContext.runAsNonRoot
        && init.securityContext.runAsUser == compute.retainedPaths.${child}.uid
        && init.securityContext.runAsUser > 0
        && history != null
        && history.readOnly
        && lib.any (
          v:
          v.name == history.name
          &&
            v.hostPath == {
              type = "File";
              path = "${compute.stateGuestPath}/.homelab-history/${child}";
            }
        ) pod.volumes
        && lib.any (m: m.name == "retained-api" && m.readOnly) init.volumeMounts
        && lib.any (
          v:
          v.name == "retained-api"
          && lib.any (s: (s.serviceAccountToken.expirationSeconds or null) == 600) v.projected.sources
        ) pod.volumes
        && lib.any (
          m:
          m.mountPath == "/payload"
          && m.readOnly
          && lib.any (v: v.name == m.name && v ? persistentVolumeClaim) pod.volumes
        ) init.volumeMounts
        && lib.all (
          c: lib.all (m: m.name != "retained-api" && m.name != history.name) (c.volumeMounts or [ ])
        ) writers;
      # Exercise a new client without adding its name to the transform.
      transform =
        (config.den.aspects.kubernetes.retained-pods.k8s-manifests {
          inherit computeResources;
        }).options.applications.apply;
      data = {
        name = "data";
        persistentVolumeClaim.claimName = "media-radarr";
      };
      reader = {
        kind = "Pod";
        metadata.name = "reader";
        spec = {
          serviceAccountName = "reader";
          volumes = [ data ];
          containers = [
            {
              volumeMounts = [
                {
                  name = "data";
                  mountPath = "/data";
                }
              ];
            }
          ];
        };
      };
      writer =
        {
          peers ? [ ],
          foreign ? [ ],
          account ? { },
          ...
        }@changes:
        let
          result = transform {
            inherit (guarded) retained-storage;
            inherit (config.flake.nixidyEnvs.${system}.prod-home.config.applications) radarr-storage;
            monitoring = {
              namespace = "monitoring";
              objects = foreign;
            };
            writer = {
              namespace = "media";
              annotations."argocd.argoproj.io/sync-wave" = "1";
              objects = [
                (
                  account
                  // {
                    kind = "ServiceAccount";
                    metadata.name = "reader";
                  }
                )
                (lib.recursiveUpdate reader (
                  removeAttrs changes [
                    "peers"
                    "foreign"
                    "account"
                  ]
                ))
              ]
              ++ peers;
            };
          };
        in
        result.writer;
      accepts = changes: (builtins.tryEval (builtins.deepSeq (writer changes).objects true)).success;
      rendered = changes: (object (writer changes) "Pod" "reader").spec;
      longNames =
        let
          prefix = lib.concatStrings (lib.replicate 62 "a");
          names = [
            "${prefix}x"
            "${prefix}y"
          ];
          pod = rendered {
            spec = {
              volumes = map (name: data // { inherit name; }) names;
              containers = [
                {
                  volumeMounts = map (name: {
                    inherit name;
                    mountPath = "/${name}";
                  }) names;
                }
              ];
            };
          };
          allocatorName =
            pvName:
            let
              volume = kind: object guarded.radarr-storage kind "media-radarr";
              result = transform {
                inherit (guarded) retained-storage;
                radarr-storage = guarded.radarr-storage // {
                  objects = [
                    (lib.recursiveUpdate (volume "PersistentVolume") { metadata.name = pvName; })
                    (lib.recursiveUpdate (volume "PersistentVolumeClaim") { spec.volumeName = pvName; })
                  ];
                };
              };
              app = result.radarr-storage;
              job = lib.findFirst (o: o.kind == "Job") null app.objects;
              name = job.metadata.name;
            in
            assert job.spec.template.spec.serviceAccountName == name;
            assert (object app "RoleBinding" name).roleRef.name == name;
            assert (builtins.head (object app "Role" name).rules).resourceNames == [ "media-radarr" ];
            name;
          valid =
            labels: lib.length (lib.unique labels) == 2 && lib.all (n: builtins.stringLength n <= 63) labels;
        in
        valid (map (c: c.name) pod.initContainers)
        && valid (map (v: v.name) (lib.filter (v: v ? hostPath) pod.volumes))
        && valid (map allocatorName names);
      longAccounts =
        let
          # The 253-byte Pod names differ only at the end. Truncation hits a dot.
          segment = lib.concatStrings (lib.replicate 38 "a");
          prefix = lib.concatStrings (lib.replicate 6 "${segment}.");
          names = map (suffix: "${prefix}abcdefghijklmnopqr${suffix}") [
            "x"
            "y"
          ];
          app = writer {
            peers = map (
              name:
              reader
              // {
                metadata.name = name;
                spec = removeAttrs reader.spec [ "serviceAccountName" ];
              }
            ) names;
          };
          accounts = map (name: (object app "Pod" name).spec.serviceAccountName) names;
        in
        lib.length (lib.unique accounts) == 2
        && lib.all (
          name:
          builtins.stringLength name <= 253
          && builtins.match "[a-z0-9-]+" name != null
          && !(object app "ServiceAccount" name).automountServiceAccountToken
          && (builtins.head (object app "RoleBinding" "${name}-data").subjects).name == name
        ) accounts;
      earlyMount = mount: {
        spec.automountServiceAccountToken = false;
        spec.initContainers = [ { volumeMounts = [ (mount // { mountPath = "/early"; }) ]; } ];
      };
      direct = path: {
        spec.volumes = [
          {
            name = "data";
            hostPath = {
              inherit path;
              type = "Directory";
            };
          }
        ];
      };
      guardedStorage =
        let
          payload = builtins.fromJSON (lib.last guard.args);
        in
        lib.all verified [
          radarr
          seerr
          job
          cron
        ]
        && radarr.serviceAccountName == "radarr"
        && cron.serviceAccountName == "media-config-seerr"
        && (rendered { }).automountServiceAccountToken
        && !(rendered {
          account.automountServiceAccountToken = true;
          spec.automountServiceAccountToken = false;
        }).automountServiceAccountToken
        && !(rendered { account.automountServiceAccountToken = false; }).automountServiceAccountToken
        && (rendered {
          account.automountServiceAccountToken = false;
          spec.automountServiceAccountToken = true;
        }).automountServiceAccountToken
        && longNames
        && longAccounts
        && accepts (direct "/srv/media/data")
        && accepts (earlyMount {
          name = "data";
          mountPropagation = "None";
        })
        && !accepts {
          peers = [
            {
              kind = "StatefulSet";
              metadata.name = "implicit-storage";
              spec = {
                volumeClaimTemplates = [ { metadata.name = "data"; } ];
                template.spec.containers = reader.spec.containers;
              };
            }
          ];
        }
        && lib.all (changes: !accepts changes) [
          (direct compute.retainedPaths.radarr.guestPath)
          (direct compute.stateGuestPath)
          (earlyMount {
            name = "data";
            mountPropagation = "HostToContainer";
          })
          (earlyMount {
            name = "data";
            subPath = "missing";
          })
          (earlyMount {
            name = "data";
            subPathExpr = "missing";
          })
          (earlyMount { name = "history-data"; })
          (earlyMount { name = "retained-api"; })
          { spec.serviceAccountName = "default"; }
          { peers = [ (lib.recursiveUpdate reader { metadata.name = "other"; }) ]; }
          { spec.containers = reader.spec.containers ++ [ { name = "unrelated"; } ]; }
          {
            foreign = [
              {
                kind = "Pod";
                metadata = {
                  name = "other";
                  namespace = "media";
                };
                spec = {
                  serviceAccountName = "reader";
                  containers = [ { name = "other"; } ];
                };
              }
            ];
          }
          {
            spec.volumes = [
              data
              {
                name = "alias";
                hostPath.path = "${compute.stateGuestPath}/.homelab-history";
              }
            ];
          }
          {
            spec.volumes = [
              data
              (data // { name = "unused"; })
            ];
          }
          { metadata.annotations."argocd.argoproj.io/sync-wave" = "-1"; }
        ]
        && metrics.automountServiceAccountToken
        && metrics.serviceAccountName == "victoriametrics"
        && builtins.head (builtins.head metrics.initContainers).args == "verify"
        &&
          binding.subjects == [
            {
              kind = "ServiceAccount";
              name = radarr.serviceAccountName;
              namespace = "media";
            }
          ]
        &&
          (builtins.head parent.spec.template.spec.containers).securityContext.capabilities.add == [ "CHOWN" ]
        &&
          guard.securityContext.capabilities == {
            drop = [ "ALL" ];
            add = [
              "CHOWN"
              "DAC_OVERRIDE"
            ];
          }
        &&
          lib.take 4 guard.args == [
            "guard"
            filesystemUUID
            compute.stateGuestPath
            compute.stateMarker
          ]
        && payload.radarr.claim == "media-radarr"
        && payload.radarr.namespace == "media"
        && payload.radarr.pv == "media-radarr"
        && payload == builtins.fromJSON (lib.last (builtins.head radarr.initContainers).args)
        &&
          role.rules == [
            {
              apiGroups = [ "" ];
              resources = [ "persistentvolumeclaims" ];
              resourceNames = [ "media-radarr" ];
              verbs = [ "get" ];
            }
          ];
      fixture = pkgs.writeText "media-storage-contract.json" (
        # The cross-platform CI inventory must not render another runner's Helm charts.
        assert lib.assertMsg guardedStorage
          "Retained media writers need a matching allocation and private, first-running verifier";
        builtins.toJSON {
          script = builtins.elemAt (render fixtureCluster).helm.releases.sabnzbd.values.controllers.main.initContainers.config.command 2;
          removedScript = builtins.elemAt (render cluster).helm.releases.sabnzbd.values.controllers.main.initContainers.config.command 2;
          roots = [
            "/data/library/movies/edition"
            "/data/library/tv/anime"
          ];
        }
      );
    in
    {
      checks.media-storage-contracts =
        pkgs.runCommand "media-storage-contracts"
          {
            nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.configobj ])) ];
          }
          ''
            python - ${fixture} <<'PY'
            import json
            import os
            from pathlib import Path
            import stat
            import sys
            import tempfile

            contract = json.loads(Path(sys.argv[1]).read_text())

            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                data = root / 'data'
                data.mkdir()
                existing = data / 'library/movies/edition'
                existing.mkdir(parents=True)
                existing.chmod(0o750)
                media_file = existing / 'operator-owned-media'
                media_file.write_bytes(b'preserved across root declaration removal')
                config_path = root / 'sabnzbd.ini'
                values = {
                    'SABNZBD_API_KEY': 'fixture-key',
                }
                before = os.environ.copy()
                os.environ.update(values)
                try:
                    for script in (contract['script'], contract['removedScript']):
                        translated = script.replace("path = '/config/sabnzbd.ini'", f'path = {str(config_path)!r}').replace('/data', str(data))
                        exec(compile(translated, '<sabnzbd-init>', 'exec'), {'__name__': '__main__'})
                finally:
                    os.environ.clear()
                    os.environ.update(before)
                assert all((data / path.removeprefix('/data/')).is_dir() for path in contract['roots'])
                assert (data / 'downloads/usenet/incomplete').is_dir()
                assert (data / 'downloads/usenet/complete').is_dir()
                assert stat.S_IMODE(existing.stat().st_mode) == 0o750
                assert media_file.read_bytes() == b'preserved across root declaration removal'
            PY
            touch "$out"
          '';
    };
}
