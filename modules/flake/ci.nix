{
  config,
  self,
  withSystem,
  lib,
  ...
}:
let
  # A runner is a capability, not a second inventory of the fleet.
  runners = {
    x86_64-linux = "ubuntu-24.04";
    aarch64-linux = "ubuntu-24.04-arm";
    aarch64-darwin = "macos-15";
  };
  ciSystems = lib.unique config.systems;
  topology =
    let
      unknown = lib.subtractLists (builtins.attrNames runners) ciSystems;
      darwin = lib.elem "aarch64-darwin" ciSystems;
    in
    assert lib.assertMsg (unknown == [ ]) "No hosted runner for: ${lib.concatStringsSep ", " unknown}";
    assert lib.assertMsg (lib.elem "x86_64-linux" ciSystems)
      "Required KVM and Docker checks need x86_64-linux";
    assert lib.assertMsg (
      !darwin || lib.elem "aarch64-linux" ciSystems
    ) "Darwin bootstrap needs aarch64-linux";
    {
      inherit darwin;
      linux = lib.filter (lib.hasSuffix "-linux") ciSystems;
      runners = lib.getAttrs ciSystems runners;
    };

  grouped =
    system: group: drv:
    drv
    // {
      meta = (drv.meta or { }) // {
        hestia = (drv.meta.hestia or { }) // {
          group = drv.meta.hestia.group or "${system}-${group}";
        };
      };
    };

  project =
    system: group: attrs:
    lib.filterAttrs (_: value: value != null) (
      lib.mapAttrs (
        _: value:
        if lib.isDerivation value then
          grouped system group value
        else if builtins.isAttrs value then
          let
            nested = project system group value;
          in
          if nested == { } then null else nested
        else
          null
      ) attrs
    );

  configurationsFor =
    system: output: build:
    lib.mapAttrs (_: configuration: grouped system output (build configuration)) (
      lib.filterAttrs (
        name: configuration:
        let
          target = configuration.pkgs.stdenv.hostPlatform.system;
        in
        assert lib.assertMsg (lib.elem target ciSystems)
          "${output}.${name} has no configured CI system: ${target}";
        target == system
      ) (self.${output} or { })
    );
  checksFor =
    system:
    let
      checks = self.checks.${system};
    in
    assert lib.assertMsg (lib.all lib.isDerivation (
      lib.attrValues checks
    )) "CI checks.${system} must contain only derivations";
    checks;

  # Mandatory identities are safety contracts, not executor-selection groups.
  requiredFastChecks = [
    "den-semantics"
    "compute-contracts"
    "placement-contracts"
    "storage-roots-contracts"
    "mergerfs-contracts"
    "identity-contracts"
    "homarr-contracts"
    "homarr-encryption-key"
    "public-edge-contracts"
    "idmap-fixtures"
    "ssa-defaults-contracts"
    "jellyfin-contracts"
    "media-contracts"
    "media-storage-contracts"
    "media-producer-exit"
    "seerr-credential-boundary"
    "alnum-no-newline"
    "generator-failure-closed"
    "compute-runtime"
    "household-bootstrap-generated"
    "prod-home-manifests-fresh"
    "prod-home-manifests-schema"
    "prod-home-manifests-policy"
    "prod-home-policy-binding"
    "argocd-application-health"
    "monitoring-contracts"
    "monitoring-rules"
    "monitoring-alertmanager"
    "monitoring-secret-scan"
    "verification-reports"
  ];
  requiredKubernetesApplications = [
    "public-edge-runtime"
    "media-ingress-runtime"
    "household-directory-runtime"
  ];
  requiredHostRecovery = [
    "agenix-restart-guard"
    "classify-legacy-media"
    "prepare-luks-storage-runtime"
    "mergerfs-capability"
    "runtime-secret-k3s"
    "compute-ingress-runtime"
    "compute-network-policy-runtime"
    "compute-guest-upgrade"
    "identity-provision-runtime"
    "incus-mount-isolation"
    "incus-security-runtime"
    "k3s-security-upgrade"
    "tailscale-security-runtime"
    "crowdsec-upgrade"
    "root-esp-mirror"
    "prod-home-replacement"
    "prod-home-consumer-resilience"
    "host-telemetry-runtime"
    "monitoring-k3s-runtime"
    "monitoring-grafana-runtime"
  ]
  ++ heartbeatChecks;
  heartbeatChecks = [
    "monitoring-heartbeat-ingestion-stop"
    "monitoring-heartbeat-storage-read-only"
    "monitoring-heartbeat-single-source-down"
  ];
  requiredNativeApplications = [
    "verify-kubernetes-api-argo"
    "verify-kubernetes-api-gateway"
    "verify-kubernetes-api-secret"
    "media-live-acceptance"
    "household-sign-in-runtime"
  ];

  requiredFeaturesFor =
    check:
    # Read the lazy test's feature declarations without forcing its raw derivation.
    if check ? config.requiredFeatures then
      builtins.attrNames (lib.filterAttrs (_: enabled: enabled) check.config.requiredFeatures)
    else
      check.requiredSystemFeatures or [ ];

  isRuntime =
    check:
    lib.elem "kvm" (requiredFeaturesFor check)
    || lib.elem "uid-range" (requiredFeaturesFor check)
    || lib.isDerivation (check.driver or (check.driverInteractive or (check.config.driver or null)));

  checkInventory =
    system:
    let
      checks = checksFor system;
      fastRequired =
        requiredFastChecks
        ++ lib.optionals (lib.hasSuffix "-linux" system) [
          "prepare-luks-storage"
          "incus-mount-isolation-decisions"
          "host-telemetry-converters"
        ]
        ++ lib.optional (system == "x86_64-linux") "prod-home-registry-failures";
      runtimeRequired =
        lib.optionals (system == "x86_64-linux") (requiredKubernetesApplications ++ requiredHostRecovery)
        ++ lib.optional (system == "aarch64-linux") "agenix-restart-guard";
      required = fastRequired ++ runtimeRequired;
      missing = lib.filter (name: !(builtins.hasAttr name checks)) required;
      inventory = lib.mapAttrsToList (
        name: check:
        let
          requiredSystemFeatures = requiredFeaturesFor check;
          linux = lib.hasSuffix "-linux" system;
          requirements = {
            kvm = lib.elem "kvm" requiredSystemFeatures;
            uidRange = lib.elem "uid-range" requiredSystemFeatures;
            cgroups = lib.elem "uid-range" requiredSystemFeatures;
          };
          supportedFeatures = [
            "benchmark"
            "big-parallel"
            "nixos-test"
          ]
          ++ lib.optional (system == "x86_64-linux") "kvm"
          ++ lib.optional linux "uid-range";
          unsupportedFeatures = lib.subtractLists supportedFeatures requiredSystemFeatures;
          hosted = unsupportedFeatures == [ ];
        in
        {
          inherit
            name
            requiredSystemFeatures
            requirements
            hosted
            ;
          # Unsupported Linux tests on Darwin must remain inspectable, not evaluated.
          drvPath = if hosted then check.drvPath else null;
          runtime = isRuntime check;
          sharedPolicy = check.hostedSharedPolicy or null;
          reason = lib.concatMapStringsSep "; " (
            feature:
            if feature == "kvm" then
              "hosted runner has no KVM"
            else if feature == "uid-range" then
              "hosted runner cannot run Linux UID-range containers"
            else
              "hosted runner lacks required system feature ${feature}"
          ) unsupportedFeatures;
        }
      ) checks;
      fast = builtins.filter (entry: !entry.runtime && entry.hosted) inventory;
      runtime = builtins.filter (entry: entry.runtime && entry.hosted) inventory;
      unsupported = builtins.filter (entry: !entry.hosted) inventory;
    in
    assert lib.assertMsg (
      missing == [ ]
    ) "Missing required CI checks for ${system}: ${lib.concatStringsSep ", " missing}";
    assert lib.assertMsg (lib.all (
      name: !isRuntime checks.${name}
    ) fastRequired) "Required fast CI checks for ${system} must not require a runtime driver";
    assert lib.assertMsg (lib.all (
      name: isRuntime checks.${name}
    ) runtimeRequired) "Required hosted runtime checks must retain their runtime boundary";
    assert lib.assertMsg (lib.all (
      name: (lib.findFirst (entry: entry.name == name) null inventory).hosted
    ) required) "Required CI checks for ${system} must remain hosted on their required platform";
    assert lib.all (
      entry:
      entry.sharedPolicy == null
      || lib.assertMsg (lib.any (
        binding: binding.name == entry.sharedPolicy && binding.sharedPolicy == null
      ) fast) "Missing independent policy binding for ${entry.name} on ${system}"
    ) fast;
    assert builtins.isList (nativeApplicationsFor system);
    assert lib.assertMsg (
      builtins.length (fast ++ runtime ++ unsupported) == builtins.length inventory
      &&
        lib.sort builtins.lessThan (map (entry: entry.name) (fast ++ runtime ++ unsupported))
        == builtins.attrNames checks
    ) "Hosted CI must partition every checks.${system} registration exactly once";
    {
      inherit
        inventory
        fast
        runtime
        unsupported
        ;
    };

  hostedChecksFor =
    system:
    let
      names = map (entry: entry.name) (
        lib.filter (entry: entry.sharedPolicy == null || system == "x86_64-linux")
          (checkInventory system).fast
      );
    in
    lib.filterAttrs (name: _: lib.elem name names) (checksFor system);

  ciJobs = lib.genAttrs ciSystems (
    system:
    withSystem system (
      { pkgs, ... }:
      lib.mapAttrs (name: entries: pkgs.linkFarm "ci-${name}" entries) {
        packages = project system "packages" ((self.packages or { }).${system} or { });
        checks = project system "checks" (checksFor system);
        devShells = project system "development" ((self.devShells or { }).${system} or { });
        formatters = project system "development" {
          default = (self.formatter or { }).${system} or null;
        };
        nixosConfigurations = configurationsFor system "nixosConfigurations" (
          configuration: configuration.config.system.build.toplevel
        );
        darwinConfigurations = configurationsFor system "darwinConfigurations" (
          configuration: configuration.system
        );
        homeConfigurations = configurationsFor system "homeConfigurations" (
          configuration: configuration.activationPackage
        );
      }
    )
  );

  nativeApplicationsFor =
    system:
    let
      packages = (self.packages or { }).${system} or { };
      apps = (self.apps or { }).${system} or { };
      registrations = withSystem system ({ config, ... }: config.hostedNativeApplications);
      names = map (entry: entry.name) registrations;
      missing = lib.subtractLists names requiredNativeApplications;
      appName = entry: entry.app or entry.name;
      valid =
        application:
        let
          name = appName application;
          inherit (application) requirements;
          docker = requirements.docker or false;
        in
        lib.hasSuffix "-linux" system
        && builtins.match "[a-zA-Z0-9_-]+" application.name != null
        && !(lib.hasInfix "." name)
        && builtins.hasAttr name packages
        && lib.isDerivation packages.${name}
        && builtins.hasAttr name apps
        && (apps.${name}.type or "") == "app"
        && (apps.${name}.program or "") == lib.getExe packages.${name}
        && lib.types.ints.positive.check application.timeoutSeconds
        && lib.all builtins.isString application.arguments
        && lib.all (
          key:
          lib.elem key [
            "docker"
            "root"
            "ownedStorage"
          ]
          && builtins.isBool requirements.${key}
        ) (builtins.attrNames requirements)
        && (requirements.ownedStorage or false -> docker)
        && (docker -> builtins.match "[a-zA-Z0-9_-]+" application.cleanupPrefix != null)
        && (application ? loopbackHost -> builtins.match "[a-zA-Z0-9.-]+" application.loopbackHost != null)
        && (application ? reportFile == application ? reportCheckArguments)
        && (
          application ? reportFile
          -> (
            builtins.match "[a-zA-Z0-9_-]+[.]json" application.reportFile != null
            && lib.all builtins.isString application.reportCheckArguments
          )
        );
    in
    assert lib.assertMsg (
      system != "x86_64-linux" || missing == [ ]
    ) "Missing required native CI apps: ${lib.concatStringsSep ", " missing}";
    assert lib.assertMsg (
      builtins.length names == builtins.length (lib.unique names)
    ) "Duplicate native CI app registration on ${system}";
    assert lib.all (
      application:
      lib.assertMsg (valid application) "Invalid native CI executable or execution requirements for ${application.name} on ${system}"
    ) registrations;
    map (
      application: application // { package = "packages.${system}.${appName application}"; }
    ) registrations;

  hostedPlanFor =
    system:
    let
      nativeApplications = nativeApplicationsFor system;
      names = builtins.attrNames (checksFor system) ++ map (app: app.name) nativeApplications;
    in
    assert lib.assertMsg (
      builtins.length names == builtins.length (lib.unique names)
    ) "Hosted CI checks and native applications must be uniquely registered on ${system}";
    {
      inventory = builtins.mapAttrs (_: map (entry: builtins.removeAttrs entry [ "drvPath" ])) (
        checkInventory system
      );
      groups = builtins.attrNames self.hostedCiJobs.${system};
      # Launch long cold builds ahead of small, usually substituted checks.
      priority = [
        "identity-provision-runtime"
        "prod-home-consumer-resilience"
        "prod-home-replacement"
        "compute-network-policy-runtime"
        "compute-guest-upgrade"
      ];
      inherit nativeApplications;
    };

  # Do not expose Rewind as a fleet package or as a replacement for local tests.
  rewindFor =
    vendor:
    withSystem "x86_64-linux" (
      { pkgs, ... }:
      let
        adapter = ../tests/_rewind-heartbeat.nix;
        experiment = import adapter { inherit pkgs vendor; };
        # Publish this vendor-specific closure only after the three unchanged
        # tests and the negative control have passed on a trusted main runner.
        qualified = pkgs.linkFarm "heartbeat-rewind-${vendor}" {
          inherit adapter;
          inherit (experiment) runtime;
        };
      in
      {
        qualified = artifactFor qualified;
        tests = lib.mapAttrs (_: artifactFor) experiment.tests;
        negative = artifactFor experiment.negative;
      }
    );

  artifactFor = package: {
    inherit (package) drvPath;
    outputs = lib.genAttrs package.outputs (output: package.${output}.outPath);
  };

  # Select one leaf on its executor, after platform/bootstrap preparation.
  # In particular, never serialize foreign or unsupported derivations in the plan.
  hostedArtifactsFor =
    system:
    let
      inventory = checkInventory system;
    in
    {
      inherit inventory;
      source = {
        path = self.outPath;
        inherit (self) narHash;
        revision = self.rev or self.dirtyRev or null;
      };
      groups = lib.mapAttrs (_: artifactFor) self.hostedCiJobs.${system};
      checks = lib.listToAttrs (
        map (entry: lib.nameValuePair entry.name (artifactFor (checksFor system).${entry.name})) (
          inventory.fast ++ inventory.runtime
        )
      );
      nativeApplications = lib.listToAttrs (
        map (
          application:
          lib.nameValuePair application.name (
            artifactFor (lib.getAttrFromPath (lib.splitString "." application.package) self)
            // {
              program = self.apps.${system}.${application.app or application.name}.program;
            }
          )
        ) (nativeApplicationsFor system)
      );
      bootstrap = lib.optionalAttrs (topology.darwin && system == "aarch64-linux") {
        darwinLinuxBuilder = withSystem system (
          { pkgs, ... }:
          let
            enabled = lib.filterAttrs (_: host: host.config.nix.linux-builder.enable) self.darwinConfigurations;
            builders = lib.mapAttrs (
              _: host: host.config.nix.linux-builder.package.nixosConfig.system.build.toplevel
            ) enabled;
          in
          artifactFor (pkgs.linkFarm "ci-darwin-builders" builders)
        );
      };
    };
in
{
  perSystem =
    { ... }:
    {
      options.hostedNativeApplications = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
        description = "Explicit native acceptance runs for this system's hosted CI executor.";
      };
    };

  flake = {
    # Pick up standard flake outputs without duplicating their inventory in CI.
    inherit ciJobs;
    hostedCiTopology = topology;
    hostedCiInventory = lib.genAttrs ciSystems checkInventory;
    hostedCiPlan =
      let
        nativeNames = lib.concatMap (s: map (app: app.name) (nativeApplicationsFor s)) ciSystems;
        unplanned = lib.subtractLists ciSystems (
          lib.unique (
            lib.concatMap (name: builtins.attrNames (self.${name} or { })) [
              "checks"
              "packages"
              "devShells"
              "formatter"
            ]
          )
        );
        registered = lib.unique (lib.concatMap (s: builtins.attrNames (checksFor s)) ciSystems);
        executable = lib.concatMap (
          s:
          let
            inv = checkInventory s;
          in
          map (entry: entry.name) (inv.fast ++ inv.runtime)
        ) ciSystems;
        uncovered = lib.subtractLists executable registered;
      in
      assert lib.assertMsg (
        lib.length nativeNames == lib.length (lib.unique nativeNames)
      ) "Native CI registration names must be unique across platforms";
      assert lib.assertMsg (
        unplanned == [ ]
      ) "Flake outputs have no CI platform: ${lib.concatStringsSep ", " unplanned}";
      assert lib.assertMsg (
        uncovered == [ ]
      ) "No capable hosted executor for: ${lib.concatStringsSep ", " uncovered}";
      lib.genAttrs (builtins.attrNames topology.runners) hostedPlanFor;
    hostedCiArtifacts = lib.genAttrs ciSystems hostedArtifactsFor;
    hostedRewind = lib.genAttrs [ "amd" "intel" ] rewindFor;
    hostedRuntime =
      let
        system = "x86_64-linux";
        p = self.hostedCiArtifacts.${system};
      in
      {
        inherit (p) source;
        inherit (self.hostedCiPlan.${system}) priority;
        checks = map (entry: {
          inherit (entry) name requirements;
          rewind = lib.elem entry.name heartbeatChecks;
          artifact = p.checks.${entry.name};
        }) p.inventory.runtime;
      };
    ciBundles = lib.mapAttrs (
      system: jobs: withSystem system ({ pkgs, ... }: pkgs.linkFarm "ci-${system}" jobs)
    ) ciJobs;
    hostedCiJobs = lib.genAttrs ciSystems (
      system:
      withSystem system (
        { pkgs, ... }:
        let
          jobs = ciJobs.${system};
          # Keep native system closures on dedicated runners. The opposite
          # platform's (normally empty) group still participates in the build.
          small = [
            "devShells"
            "formatters"
            "homeConfigurations"
            (if system == "aarch64-darwin" then "nixosConfigurations" else "darwinConfigurations")
          ];
        in
        builtins.removeAttrs jobs small
        // {
          development = pkgs.linkFarm "ci-development" (lib.genAttrs small (name: jobs.${name}));
          checks = pkgs.linkFarm "ci-checks-hosted" (project system "checks" (hostedChecksFor system));
        }
      )
    );
  };
}
