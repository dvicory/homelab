{ lib, ... }:
{
  # Join the merged objects (including Helm output), before nixidy emits YAML.
  # Allocation belongs to the PV's Application, not to a one-time guest boot.
  den.aspects.kubernetes.retained-pods.k8s-manifests =
    { computeResources, ... }:
    let
      inherit (computeResources) retainedPaths stateRoot;
      wave = app: lib.toInt (app.annotations."argocd.argoproj.io/sync-wave" or "0");
      rbac = "rbac.authorization.k8s.io";
      token = {
        name = "retained-api";
        projected.sources = [
          {
            serviceAccountToken = {
              path = "token";
              expirationSeconds = 600;
            };
          }
          {
            configMap = {
              name = "kube-root-ca.crt";
              items = [
                {
                  key = "ca.crt";
                  path = "ca.crt";
                }
              ];
            };
          }
        ];
      };
      tokenMount = {
        inherit (token) name;
        mountPath = "/var/run/secrets/kubernetes.io/serviceaccount";
        readOnly = true;
      };
      account = namespace: name: {
        apiVersion = "v1";
        kind = "ServiceAccount";
        metadata = { inherit namespace name; };
        automountServiceAccountToken = false;
      };
      binding = namespace: name: subject: role: {
        apiVersion = "${rbac}/v1";
        kind = "RoleBinding";
        metadata = { inherit namespace name; };
        roleRef = {
          apiGroup = rbac;
          kind = "Role";
          name = role;
        };
        subjects = [ (subject // { kind = "ServiceAccount"; }) ];
      };
      podPath =
        kind:
        if kind == "Pod" then
          [ "spec" ]
        else if kind == "CronJob" then
          [
            "spec"
            "jobTemplate"
            "spec"
            "template"
            "spec"
          ]
        else if
          lib.elem kind [
            "Deployment"
            "StatefulSet"
            "DaemonSet"
            "ReplicaSet"
            "Job"
            "ReplicationController"
          ]
        then
          [
            "spec"
            "template"
            "spec"
          ]
        else
          null;
      apply =
        applications:
        let
          storage = applications.retained-storage;
          template =
            lib.findSingle (o: o.kind == "Job" && o.metadata.name == "retained-directories")
              (throw "Missing retained directory allocator")
              (throw "Ambiguous retained directory allocator")
              storage.objects;
          allocator = template.spec.template.spec;
          helper = builtins.head allocator.containers;
          # A storage Application owns both halves of a static binding. Do not
          # infer claim names from paths: e.g. media-radarr uses /srv/state/radarr.
          allocations =
            app:
            map (
              pv:
              let
                inherit (pv.spec.claimRef) namespace name;
                path = pv.spec.local.path;
                child = baseNameOf path;
                entry = retainedPaths.${child};
                pvc =
                  lib.findSingle
                    (
                      o:
                      o.kind == "PersistentVolumeClaim"
                      && o.metadata.name == name
                      && (o.metadata.namespace or app.namespace) == namespace
                    )
                    (throw "Missing PVC ${namespace}/${name}")
                    (throw "Duplicate PVC ${namespace}/${name}")
                    app.objects;
              in
              assert lib.assertMsg (
                app.retained
                && app.namespace == namespace
                && wave app > wave storage
                && wave pv.metadata < 1
                && wave pvc.metadata < 1
                && child != "kubernetes-volumes"
                && entry.uid > 0
                && entry.guestPath == path
                && path == "${stateRoot.guestPath}/${child}"
                && !entry.readOnly
                && (pv.spec.persistentVolumeReclaimPolicy or "Retain") == "Retain"
                && pv.spec.storageClassName == ""
                && pvc.spec.storageClassName == ""
                && pvc.spec.volumeName == pv.metadata.name
                && (pv.spec.volumeMode or "Filesystem") == "Filesystem"
                && (pvc.spec.volumeMode or "Filesystem") == "Filesystem"
              ) "Invalid retained binding for ${namespace}/${name}";
              {
                ownerWave = wave app;
                inherit child;
                key = "${namespace}/${name}";
                role = label "retained-${pv.metadata.name}";
                payload.${child} = {
                  inherit (entry) uid gid mode;
                  inherit namespace;
                  claim = name;
                  pv = pv.metadata.name;
                };
                inherit namespace name;
              }
            ) (lib.filter (o: o.kind == "PersistentVolume" && o.spec ? local) app.objects);
          # The app-of-apps and bootstrap depend on the other Applications.
          byApp = lib.mapAttrs (_: allocations) (
            removeAttrs applications [
              "apps"
              "__bootstrap"
            ]
          );
          # Only storage owners feed the lookup. Monitoring renders its Helm
          # values from other Applications' routes, not from the claim index.
          all = lib.concatLists (
            lib.attrValues (lib.filterAttrs (name: _: applications.${name}.retained or false) byApp)
          );
          unique =
            lib.length all == lib.length (lib.attrNames claims)
            && lib.length all == lib.length (lib.unique (map (a: a.role) all))
            && lib.length all == lib.length (lib.unique (map (a: a.child) all));
          claims = lib.listToAttrs (map (a: lib.nameValuePair a.key a) all);
          allocate =
            a:
            assert lib.assertMsg unique "Retained PVCs must map one-to-one to local directories";
            let
              inherit (a) role namespace;
              subject = {
                name = role;
                namespace = storage.namespace;
              };
              entries = builtins.toJSON a.payload;
            in
            [
              # The Sync hook is ignored in Argo diffs. Track its inputs here.
              (lib.recursiveUpdate (account storage.namespace role) {
                metadata.annotations = {
                  "homelab.danielvicory/helper-image" = helper.image;
                  "homelab.danielvicory/state-filesystem" = stateRoot.filesystemUUID;
                  "homelab.danielvicory/allocation" = entries;
                };
              })
              {
                apiVersion = "${rbac}/v1";
                kind = "Role";
                metadata = {
                  name = role;
                  inherit namespace;
                };
                rules = [
                  {
                    apiGroups = [ "" ];
                    resources = [ "persistentvolumeclaims" ];
                    verbs = [ "get" ];
                    resourceNames = [ a.name ];
                  }
                ];
              }
              (binding namespace role subject role)
              (lib.recursiveUpdate template {
                metadata.name = role;
                spec.template.spec = {
                  serviceAccountName = role;
                  volumes = allocator.volumes ++ [ token ];
                  containers = [
                    (lib.recursiveUpdate (removeAttrs helper [ "env" ]) {
                      # Only claim allocators traverse workload-owned 0700 directories.
                      securityContext.capabilities.add = [
                        "CHOWN"
                        "DAC_OVERRIDE"
                      ];
                      args = [
                        "guard"
                        stateRoot.filesystemUUID
                        stateRoot.guestPath
                        stateRoot.marker
                        entries
                      ];
                      volumeMounts = helper.volumeMounts ++ [ tokenMount ];
                    })
                  ];
                };
              })
            ];
          localVolumes = pod: lib.filter (v: v ? persistentVolumeClaim) (pod.volumes or [ ]);
          projectedTokens =
            pod:
            lib.filter (v: lib.any (s: s ? serviceAccountToken) (v.projected.sources or [ ])) (
              pod.volumes or [ ]
            );
          label =
            name:
            if builtins.stringLength name <= 63 then
              name
            else
              "${lib.replaceStrings [ "." ] [ "-" ] (builtins.substring 0 50 name)}-${
                builtins.substring 0 12 (builtins.hashString "sha256" name)
              }";
          historyName = v: label "history-${v.name}";
          # A direct hostPath would bypass the claim check entirely. The only
          # workload-visible file outside a claim is the read-only root marker.
          allowedHostPath =
            mounts: v:
            let
              path = /. + v.hostPath.path;
              root = /. + stateRoot.guestPath;
            in
            !(v ? hostPath)
            || !(lib.path.hasPrefix path root || lib.path.hasPrefix root path)
            || (
              path == root + "/${stateRoot.marker}"
              && (v.hostPath.type or "") == "File"
              && lib.all (m: m.name != v.name || (m.readOnly or false)) mounts
            );
          verifierName = o: label "verify-${lib.toLower o.kind}-${o.metadata.name}";
          protect =
            appName: app: object:
            let
              lookup =
                v:
                let
                  a = claims."${namespace}/${v.persistentVolumeClaim.claimName}";
                in
                assert lib.assertMsg (a.ownerWave < wave app) "Allocate ${a.key} before ${name}";
                a;
              path = podPath object.kind;
              pod = lib.getAttrFromPath path object;
              namespace = object.metadata.namespace or app.namespace;
              volumes = pod.volumes or [ ];
              containers = (pod.initContainers or [ ]) ++ pod.containers;
              mounts = lib.concatMap (c: c.volumeMounts or [ ]) containers;
              local = localVolumes pod;
              private = [ token.name ] ++ map historyName local;
              name = verifierName object;
              sa = pod.serviceAccountName or name;
              inNamespace = owner: o: (o.metadata.namespace or owner.namespace) == namespace;
              matches = o: o.kind == "ServiceAccount" && o.metadata.name == sa;
              existing = lib.findSingle (
                o: inNamespace app o && matches o
              ) null (throw "Duplicate service account ${namespace}/${sa}") app.objects;
              # Kubernetes defaults existing accounts to true; generated verifier
              # accounts are tokenless outside the private projection.
              automounts =
                p:
                p.automountServiceAccountToken
                  or (existing != null && (existing.automountServiceAccountToken or true));
              automount = automounts pod;
              tokens = map (v: v.name) (projectedTokens pod);
              client = automount || tokens != [ ];
              uses = c: volume: lib.any (m: m.name == volume) (c.volumeMounts or [ ]);
              # A projected token isolates a mount, not an RBAC grant. An
              # existing API client must itself consume every authorized PVC.
              consumers = lib.filter (c: automount || lib.any (uses c) tokens) containers;
              mounted =
                v:
                if client then
                  consumers != [ ] && lib.all (c: uses c v.name) consumers
                else
                  lib.any (c: uses c v.name) containers;
              # A hook and its periodic form may intentionally use the same
              # tokenless identity, but neither may add grants to the other.
              claimNames = p: map (v: v.persistentVolumeClaim.claimName) (localVolumes p);
              dedicated =
                otherName:
                let
                  other = applications.${otherName};
                  sameApp = otherName == appName;
                  compatible =
                    o:
                    let
                      otherPath = podPath o.kind;
                      p = lib.getAttrFromPath otherPath o;
                    in
                    otherPath == null
                    || (p.serviceAccountName or (p.serviceAccount or (verifierName o))) != sa
                    || (
                      sameApp
                      && o.metadata.name == object.metadata.name
                      && (
                        o.kind == object.kind
                        || (
                          !client
                          && !automounts p
                          &&
                            lib.sort builtins.lessThan [
                              o.kind
                              object.kind
                            ] == [
                              "CronJob"
                              "Job"
                            ]
                          && projectedTokens p == [ ]
                          && claimNames p == claimNames pod
                        )
                      )
                    );
                  objects = lib.filter (inNamespace other) other.objects;
                in
                (sameApp || !lib.any matches objects) && lib.all compatible objects;
              history = v: {
                name = historyName v;
                hostPath = {
                  path = "${stateRoot.guestPath}/.homelab-history/${(lookup v).child}";
                  type = "File";
                };
              };
              verify =
                v:
                let
                  a = lookup v;
                  entry = a.payload.${a.child};
                in
                {
                  name = label "verify-${v.name}";
                  inherit (helper) image imagePullPolicy resources;
                  args = [
                    "verify"
                    stateRoot.filesystemUUID
                    "/payload"
                    (builtins.toJSON a.payload)
                  ];
                  securityContext = {
                    runAsUser = entry.uid;
                    runAsGroup = entry.gid;
                    runAsNonRoot = true;
                    readOnlyRootFilesystem = true;
                    allowPrivilegeEscalation = false;
                    capabilities.drop = [ "ALL" ];
                    seccompProfile.type = "RuntimeDefault";
                  };
                  volumeMounts = [
                    tokenMount
                    {
                      name = historyName v;
                      mountPath = "/history";
                      readOnly = true;
                    }
                    {
                      inherit (v) name;
                      mountPath = "/payload";
                      readOnly = true;
                    }
                  ];
                };
            in
            assert lib.assertMsg (
              object.kind != "StatefulSet" || (object.spec.volumeClaimTemplates or [ ]) == [ ]
            ) "${name}: use explicit retained claims; generated claims cannot be verified before startup";
            assert lib.assertMsg (
              path == null
              || (appName == "retained-storage" && object == template)
              || lib.all (allowedHostPath mounts) volumes
            ) "${name}: use the retained claim, not a hostPath into the state root";
            if path == null || local == [ ] then
              [ object ]
            else
              assert lib.assertMsg
                (
                  !(pod ? securityContext.fsGroup)
                  && lib.all (
                    m:
                    !(lib.elem m.name private)
                    && (
                      !(lib.elem m.name (map (v: v.name) local))
                      || (!(m ? subPath) && !(m ? subPathExpr) && (m.mountPropagation or "None") == "None")
                    )
                  ) mounts
                  && lib.all (v: !(lib.elem v.name private)) volumes
                )
                "${name}: retained storage requires whole private mounts, no fsGroup and private verifier credentials";
              assert lib.assertMsg (
                namespace == app.namespace
                && wave object.metadata >= 0
                && lib.elem (object.metadata.annotations."argocd.argoproj.io/hook" or "Sync") [
                  "Sync"
                  "PostSync"
                ]
              ) "${name}: verifier RBAC must be available before the writer";
              assert lib.assertMsg (
                sa != "default"
                && sa != ""
                && (pod.serviceAccount or sa) == sa
                && (!client || pod ? serviceAccountName)
                && (pod ? serviceAccountName) == (existing != null)
                && lib.all mounted local
                && lib.all dedicated (lib.attrNames byApp)
              ) "${name}: retained PVC access requires a dedicated service account and mounted claims";
              lib.optional (!(pod ? serviceAccountName)) (account namespace sa)
              ++ map (
                v:
                binding namespace "${name}-${v.name}" {
                  inherit namespace;
                  name = sa;
                } (lookup v).role
              ) local
              ++ [
                (lib.recursiveUpdate object (
                  lib.setAttrByPath path {
                    serviceAccountName = sa;
                    automountServiceAccountToken = automount;
                    volumes = volumes ++ [ token ] ++ map history local;
                    initContainers = map verify local ++ (pod.initContainers or [ ]);
                  }
                ))
              ];
        in
        lib.mapAttrs (
          name: app:
          app
          // {
            objects =
              lib.concatMap (protect name app) app.objects ++ lib.concatMap allocate (byApp.${name} or [ ]);
          }
        ) applications;
    in
    {
      options.applications = lib.mkOption { inherit apply; };
    };
}
