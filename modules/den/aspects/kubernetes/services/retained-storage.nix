{ config, inputs, ... }:
let
  namespace = "local-path-storage";
  storageClassName = "retained-local";
  provisionerName = "rancher.io/local-path";
  chartVersion = "0.0.34";
  chartHash = "sha256-vkjwkF+QvTZ/PRaOanyXrXfYCSe/wBcRatga0SgDel0=";
  protect = {
    "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
  };
in
{
  den.aspects.kubernetes.services.retained-storage.compute-resources = _: {
    retainedPaths.kubernetes-volumes = {
      uid = 0;
      gid = 0;
      mode = "0700";
    };
  };
  den.aspects.kubernetes.services.retained-storage.k8s-manifests =
    {
      cluster,
      computeResources,
      lib,
      ...
    }:
    let
      compute =
        config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute;
      guarded = compute.vmState != null;
      retained = computeResources.retainedPaths."kubernetes-volumes";
      linuxSystem =
        inputs.self.nixosConfigurations.${computeResources.instance}.pkgs.stdenv.hostPlatform.system;
      selected = builtins.fromJSON (
        builtins.readFile (inputs.self + "/assets/helper-release/verified.json")
      );
      directories = selected.artifacts.retained-directories-image;
      helperImage =
        assert lib.assertMsg
          (
            !guarded
            || (
              directories.derivation == inputs.self.packages.${linuxSystem}.retained-directories-image.drvPath
              && builtins.match "sha256:[0-9a-f]{64}" directories.digest != null
            )
          )
          "VM retained storage needs a published, verified retained-directories-image matching the current guard and verifier";
        "${directories.repository}@${directories.digest}";
      chart = lib.helm.downloadHelmChart {
        repo = "oci://ghcr.io/rancher/local-path-provisioner/charts";
        chart = "local-path-provisioner";
        version = chartVersion;
        inherit chartHash;
      };
      nodeTopology = [
        {
          matchLabelExpressions = [
            {
              key = "kubernetes.io/hostname";
              values = [ computeResources.instance ];
            }
          ];
        }
      ];
      controllerResources = {
        requests = {
          cpu = "10m";
          memory = "32Mi";
        };
        limits = {
          cpu = "100m";
          memory = "128Mi";
        };
      };
      # Hooks do not make Argo OutOfSync. Keep both the directory list and
      # selected helper in the compared ConfigMap so either change reruns it.
      directoriesConfig = "retained-directories";
      directoriesKey = "directories.json";
      helperResources = {
        requests = {
          cpu = "10m";
          memory = "16Mi";
        };
        limits = {
          cpu = "100m";
          memory = "64Mi";
        };
      };
    in
    assert lib.assertMsg (
      selected.system == linuxSystem
    ) "Selected helper release must target the retained-storage compute guest's system";
    assert lib.assertMsg
      (retained.uid == 0 && retained.gid == 0 && retained.mode == "0700" && !retained.readOnly)
      "computeResources.retainedPaths.kubernetes-volumes must be a writable root-owned parent with mode 0700";
    {
      imports = lib.optional guarded config.den.aspects.kubernetes.retained-pods.k8s-manifests;
      applications.retained-storage = {
        inherit namespace;
        # Claim allocators use this namespace starting with identity at wave -2.
        annotations."argocd.argoproj.io/sync-wave" = if guarded then "-3" else "-2";
        createNamespace = false;
        retained = true;
        objects = [
          {
            apiVersion = "v1";
            kind = "Namespace";
            metadata = {
              name = namespace;
              annotations = protect;
            };
          }
          {
            apiVersion = "v1";
            kind = "ConfigMap";
            metadata = {
              name = directoriesConfig;
              inherit namespace;
              annotations =
                protect
                // {
                  "homelab.danielvicory/helper-image" = helperImage;
                }
                // lib.optionalAttrs guarded {
                  "homelab.danielvicory/state-filesystem" = computeResources.stateRoot.filesystemUUID;
                };
            };
            data.${directoriesKey} = builtins.toJSON (
              lib.mapAttrs (_: entry: {
                inherit (entry) uid gid mode;
              }) (if guarded then { kubernetes-volumes = retained; } else computeResources.retainedPaths)
            );
          }
          {
            apiVersion = "batch/v1";
            kind = "Job";
            metadata = {
              name = "retained-directories";
              inherit namespace;
              annotations = protect // {
                "argocd.argoproj.io/hook" = "Sync";
                "argocd.argoproj.io/hook-delete-policy" = "BeforeHookCreation";
                "argocd.argoproj.io/sync-wave" = "1";
              };
            };
            spec = {
              backoffLimit = 0;
              template.spec = {
                restartPolicy = "Never";
                automountServiceAccountToken = false;
                nodeSelector."kubernetes.io/hostname" = computeResources.instance;
                containers = [
                  {
                    name = "retained-directories";
                    image = helperImage;
                    imagePullPolicy = "IfNotPresent";
                    env = [
                      {
                        name = "RETAINED_DIRECTORIES";
                        valueFrom.configMapKeyRef = {
                          name = directoriesConfig;
                          key = directoriesKey;
                        };
                      }
                    ];
                    args =
                      lib.optionals guarded [
                        "guard"
                        computeResources.stateRoot.filesystemUUID
                      ]
                      ++ [
                        "/srv/state"
                        computeResources.stateRoot.marker
                        "$(RETAINED_DIRECTORIES)"
                      ];
                    securityContext = {
                      runAsUser = 0;
                      runAsGroup = 0;
                      allowPrivilegeEscalation = false;
                      readOnlyRootFilesystem = true;
                      capabilities = {
                        drop = [ "ALL" ];
                        add = [ "CHOWN" ];
                      };
                    };
                    resources = helperResources;
                    volumeMounts = [
                      {
                        name = "state";
                        mountPath = "/srv/state";
                      }
                    ];
                  }
                ];
                volumes = [
                  {
                    name = "state";
                    hostPath = {
                      path = computeResources.stateRoot.guestPath;
                      type = "Directory";
                    };
                  }
                ];
              };
            };
          }
          {
            apiVersion = "storage.k8s.io/v1";
            kind = "StorageClass";
            metadata = {
              name = storageClassName;
              annotations = protect // {
                defaultVolumeType = "local";
              };
            };
            provisioner = provisionerName;
            volumeBindingMode = "WaitForFirstConsumer";
            reclaimPolicy = "Retain";
            allowVolumeExpansion = false;
            allowedTopologies = nodeTopology;
          }
        ];
      };

      applications.local-path-provisioner = {
        inherit namespace;
        annotations."argocd.argoproj.io/sync-wave" = "-1";
        createNamespace = false;
        helm.releases.local-path-provisioner = {
          inherit chart;
          values = {
            image = {
              repository = "rancher/local-path-provisioner";
              # v0.0.37 removes the base-image/toolchain and validates HelperPod templates.
              tag = "v0.0.37@sha256:e757967a5ec338f6a9b371c5a9688bedaa8c3578ea3dd4db329ea0084be0a86f";
              pullPolicy = "IfNotPresent";
            };
            helperImage = {
              repository = "busybox";
              tag = "1.37.0@sha256:9db7b59979c38555a39def84a31fb98b5296952f9e3afd4f6f11f05b07adfab0";
            };
            storageClass = {
              create = false;
              name = storageClassName;
              provisionerName = provisionerName;
            };
            # No DEFAULT_PATH_FOR_NON_LISTED_NODES entry means unknown nodes
            # fail closed instead of receiving a substitute backing path.
            nodePathMap = [
              {
                node = computeResources.instance;
                paths = [ retained.guestPath ];
              }
            ];
            nodeSelector."kubernetes.io/hostname" = computeResources.instance;
            podSecurityContext = {
              runAsNonRoot = true;
              runAsUser = 65534;
              runAsGroup = 65534;
              seccompProfile.type = "RuntimeDefault";
            };
            securityContext = {
              allowPrivilegeEscalation = false;
              readOnlyRootFilesystem = true;
              capabilities.drop = [ "ALL" ];
            };
            resources = controllerResources;
            rbac.create = true;
            serviceAccount.create = true;
            helperPod.resources = helperResources;
            configmap = {
              name = "local-path-config";
              # v0.0.37 mounts only VOL_DIR's parent with DirectoryOrCreate.
              # A recreated empty parent lacks the allocator's protected receipt.
              setup =
                if guarded then
                  ''
                    set -eu
                    umask 077
                    parent=''${VOL_DIR%/*}
                    receipt="$parent/.homelab-receipt.json"
                    test "$(stat -c '%u:%g:%a' "$parent")" = 0:0:700
                    test ! -L "$receipt"
                    test -f "$receipt"
                    test -s "$receipt"
                    test "$(stat -c '%u:%g:%a:%h' "$receipt")" = 0:0:444:1
                    test ! -L "$VOL_DIR"
                    if test -d "$VOL_DIR"; then
                      test "$(stat -c '%u:%g:%a' "$VOL_DIR")" = 0:0:700
                    else
                      mkdir -m 0700 "$VOL_DIR"
                    fi
                  ''
                else
                  ''
                    set -eu
                    umask 077
                    mkdir -m 0700 -p "$VOL_DIR"
                  '';
              teardown = ''
                set -eu
                rm -rf "$VOL_DIR"
              '';
            };
          };
        };
      };
    };
}
