{
  config,
  den,
  inputs,
  lib,
  withSystem,
  ...
}:
let
  cluster = config.den.clusters.prod-home;
  environment = config.den.environments.${cluster.environment};
  # Exercise both guest types independently of the selected host configuration.
  rendererFor =
    vmState:
    (import ../../den/aspects/kubernetes/services/retained-storage.nix {
      inherit inputs;
      config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute = {
        inherit vmState;
      };
    }).den.aspects.kubernetes.services.retained-storage.k8s-manifests;
  retainedStorageRenderer = rendererFor null;
  rendererFixture = {
    instance = "compute-1";
    retainedPaths.kubernetes-volumes = {
      path = "/host-only/state/kubernetes-volumes";
      guestPath = "/srv/state/kubernetes-volumes";
      uid = 0;
      gid = 0;
      mode = "0700";
      readOnly = false;
    };
    stateRoot = {
      guestPath = "/srv/state";
      marker = ".homelab-state-root";
    };
    storageCapabilities = [ "media" ];
    runtimeSecrets = { };
  };
  rendererBoundaryAssertions =
    let
      render =
        retained:
        retainedStorageRenderer {
          computeResources = rendererFixture // {
            retainedPaths.kubernetes-volumes = retained;
            unrelatedProjectedCapability = "ignored";
          };
          inherit cluster lib;
        };
      nodePaths =
        retained:
        (render retained)
        .applications.local-path-provisioner.helm.releases.local-path-provisioner.values.nodePathMap;
      retained = rendererFixture.retainedPaths.kubernetes-volumes;
    in
    nodePaths retained == [
      {
        node = rendererFixture.instance;
        paths = [ retained.guestPath ];
      }
    ]
    &&
      lib.all
        (unsafe: !(builtins.tryEval (builtins.deepSeq (nodePaths (retained // unsafe)) true)).success)
        [
          { uid = 1000; }
          { gid = 1000; }
          { mode = "0755"; }
          { readOnly = true; }
        ];
  retainedObjects =
    paths:
    (retainedStorageRenderer {
      computeResources = rendererFixture // {
        retainedPaths = rendererFixture.retainedPaths // paths;
      };
      inherit cluster lib;
    }).applications.retained-storage.objects;
  isHook = object: (object.metadata.annotations or { }) ? "argocd.argoproj.io/hook";
  directoriesJob = lib.findFirst (
    object: object.kind == "Job" && object.metadata.name == "retained-directories"
  ) null;
  # Test the real VM parent without selecting an unpublished helper image.
  vmParent =
    filesystemUUID:
    let
      render = rendererFor { inherit filesystemUUID; };
      parent =
        (render {
          inherit cluster lib;
          computeResources = lib.recursiveUpdate rendererFixture {
            stateRoot = { inherit filesystemUUID; };
            retainedPaths.private = {
              uid = 1000;
              gid = 1000;
              mode = "0700";
            };
          };
        }).applications.retained-storage;
      compared = lib.findSingle (o: o.kind == "ConfigMap") null null parent.objects;
    in
    assert parent.annotations."argocd.argoproj.io/sync-wave" == "-3";
    assert builtins.fromJSON compared.data."directories.json" == {
      kubernetes-volumes = {
        uid = 0;
        gid = 0;
        mode = "0700";
      };
    };
    assert compared.metadata.annotations."homelab.danielvicory/state-filesystem" == filesystemUUID;
    {
      args = (builtins.head (directoriesJob parent.objects).spec.template.spec.containers).args;
      inherit filesystemUUID;
    };
  # Argo CD does not compare hook resources with Git. A retained path added
  # only to the hook Job would never make the Application OutOfSync, so the
  # Job would never run again to create the directory.
  retainedDirectoriesAssertions =
    let
      base = retainedObjects { };
      extended = retainedObjects {
        added = {
          path = "/host-only/state/added";
          guestPath = "/srv/state/added";
          uid = 751;
          gid = 751;
          mode = "0750";
          readOnly = false;
        };
      };
      before = vmParent "12345678-1234-1234-1234-123456789abc";
      after = vmParent "12345678-1234-1234-1234-123456789def";
      containerArgs = (builtins.head (directoriesJob base).spec.template.spec.containers).args;
    in
    isHook (directoriesJob base)
    && lib.filter (object: !isHook object) base != lib.filter (object: !isHook object) extended
    && (directoriesJob base).spec == (directoriesJob extended).spec
    && builtins.head containerArgs == rendererFixture.stateRoot.guestPath
    &&
      lib.all
        (
          parent:
          parent.args == [
            "guard"
            parent.filesystemUUID
          ]
          ++ containerArgs
        )
        [
          before
          after
        ];
  policiesFor =
    declared:
    (import ../../den/policies/clusters.nix {
      inherit
        den
        inputs
        lib
        withSystem
        ;
      config = config // {
        den = config.den // {
          clusters.prod-home = declared;
        };
      };
    }).config.den.policies;
  rejected = value: !(builtins.tryEval (builtins.length value)).success;
  policy = policiesFor cluster;
  policyAssertions =
    !rejected (policy.environment-to-clusters { inherit environment; })
    && rejected (
      (policiesFor (cluster // { environment = "missing-placement-environment"; }))
      .environment-to-clusters
        { inherit environment; }
    )
    && rejected (
      (policiesFor (cluster // { hostName = "missing-placement-host"; })).environment-to-clusters {
        inherit environment;
      }
    )
    && rejected (
      policy.cluster-aspect {
        cluster = cluster // {
          name = "missing-placement-aspect";
        };
      }
    );
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.placement-contracts =
        assert lib.assertMsg rendererBoundaryAssertions
          "Retained storage must project only its guest path and refuse unsafe parent ownership or access";
        assert lib.assertMsg retainedDirectoriesAssertions
          "A retained path must change a compared resource, not only the retained-directories hook Job";
        assert lib.assertMsg policyAssertions
          "Cluster policies must reject undeclared environments, hosts and application aspects";
        pkgs.writeText "placement-contracts" "ok\n";
    };
}
