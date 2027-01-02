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
    aarch64-darwin = "macos-26";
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
      # Apply the executor's grouping rule without opening any platform's outputs.
      packageGroups = map (system: {
        inherit system;
        runner = runners.${system};
        group = batchFor system "packages";
      }) ciSystems;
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

  # Share each lazy projection within one evaluation. Looking up a single
  # check must not revalidate the whole platform for every lookup.
  platformChecks = lib.genAttrs ciSystems checksFor;
  inventories = lib.genAttrs ciSystems checkInventory;
  applications = lib.genAttrs ciSystems nativeApplicationsFor;
  outputMembers = lib.genAttrs ciSystems membersFor;

  checksFor =
    system:
    let
      checks = self.checks.${system};
    in
    assert lib.assertMsg (lib.all lib.isDerivation (
      lib.attrValues checks
    )) "CI checks.${system} must contain only derivations";
    checks;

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
      checks = platformChecks.${system};
      obligations = withSystem system ({ config, ... }: config.verificationRequirements);
      native = applications.${system};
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
          portable =
            if (obligations.${name} or null) == "portable" then check.hostedPortable or null else null;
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
      satisfies =
        name: kind:
        let
          check = checks.${name};
          features = requiredFeaturesFor check;
          driver = check.driver or (check.driverInteractive or (check.config.driver or null));
        in
        if kind == "native" then
          lib.any (app: app.name == name && (app.requirements.docker or false)) native
        else if kind == "portable" then
          lib.any (entry: entry.name == name && entry.portable != null) fast
        else if kind == "fast" then
          lib.any (entry: entry.name == name) fast
        else
          lib.any (entry: entry.name == name) runtime
          && lib.elem (if kind == "vm" then "kvm" else "uid-range") features
          && lib.isDerivation driver;
    in
    assert lib.all (
      name:
      let
        kind = obligations.${name};
      in
      lib.assertMsg (satisfies name kind) "${system}: ${name} must provide ${kind} verification"
    ) (builtins.attrNames obligations);
    assert lib.all (
      entry:
      entry.sharedPolicy == null
      || lib.assertMsg (lib.any (
        binding: binding.name == entry.sharedPolicy && binding.sharedPolicy == null
      ) fast) "Missing independent policy binding for ${entry.name} on ${system}"
    ) fast;
    assert builtins.isList native;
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
        lib.filter (
          entry: system == "x86_64-linux" || (entry.sharedPolicy == null && entry.portable == null)
        ) inventories.${system}.fast
      );
    in
    lib.getAttrs names platformChecks.${system};

  ciEntries = lib.genAttrs ciSystems (system: {
    packages = project system "packages" ((self.packages or { }).${system} or { });
    checks = project system "checks" platformChecks.${system};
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
  });

  ciJobs = lib.mapAttrs (
    system: groups:
    withSystem system (
      { pkgs, ... }: lib.mapAttrs (name: entries: pkgs.linkFarm "ci-${name}" entries) groups
    )
  ) ciEntries;

  # Preserve the logical flake path as the identity even when several
  # categories share a runner. Don't force configuration builds in the plan.
  flatten =
    prefix: entries:
    lib.concatLists (
      lib.mapAttrsToList (
        name: value:
        let
          path = prefix ++ [ name ];
        in
        if lib.isDerivation value then
          [ (lib.nameValuePair (lib.showAttrPath path) value) ]
        else
          flatten path value
      ) entries
    );
  membersFor =
    system:
    lib.mapAttrs (
      group: entries:
      if lib.hasSuffix "Configurations" group then entries else lib.listToAttrs (flatten [ ] entries)
    ) (builtins.removeAttrs ciEntries.${system} [ "checks" ]);

  batchFor =
    system: category:
    let
      dedicated =
        if system == "aarch64-darwin" then
          [ "darwinConfigurations" ]
        else
          [
            "nixosConfigurations"
            "packages"
          ];
    in
    if lib.elem category dedicated then category else "development";

  batchesFor =
    system:
    lib.groupBy (batchFor system) (
      builtins.attrNames (lib.filterAttrs (_: group: group != { }) outputMembers.${system})
    );

  nativeApplicationsFor =
    system:
    let
      packages = (self.packages or { }).${system} or { };
      apps = (self.apps or { }).${system} or { };
      registrations = withSystem system ({ config, ... }: config.hostedNativeApplications);
      names = map (entry: entry.name) registrations;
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
      nativeApplications = applications.${system};
      priority = name: platformChecks.${system}.${name}.meta.schedulingPriority or 0;
      names = builtins.attrNames platformChecks.${system} ++ map (app: app.name) nativeApplications;
    in
    assert lib.assertMsg (
      builtins.length names == builtins.length (lib.unique names)
    ) "Hosted CI checks and native applications must be uniquely registered on ${system}";
    {
      inventory = builtins.mapAttrs (_: map (entry: builtins.removeAttrs entry [ "drvPath" ])) (
        inventories.${system}
      );
      groups = [ "checks" ] ++ builtins.attrNames (batchesFor system);
      outputMembers = lib.mapAttrs (_: builtins.attrNames) outputMembers.${system};
      verificationRequirements = withSystem system ({ config, ... }: config.verificationRequirements);
      verificationOwners = withSystem system ({ config, ... }: config.verificationOwners);
      priority = lib.sort (a: b: priority a > priority b) (
        lib.filter (name: priority name > 0) (map (e: e.name) inventories.${system}.runtime)
      );
      inherit nativeApplications;
      # Registration already forces each native program. Share that evaluation
      # with the planner instead of reopening the flake for reuse decisions.
      nativeArtifacts = self.hostedCiArtifacts.${system}.nativeApplications;
    };

  artifactFor = package: {
    inherit (package) drvPath;
    # Single-output derivations such as devshell expose only outputName.
    outputs = lib.genAttrs (package.outputs or [ package.outputName ]) (
      output: package.${output}.outPath
    );
  };

  nativeArtifact =
    system: package:
    assert lib.assertMsg (package.system == system) "Expected a native ${system} cache input: ${package.name}";
    artifactFor package;

  # Build and VM derivations stay lazy until their executor selects them.
  hostedArtifactsFor =
    system:
    let
      inventory = inventories.${system};
      members = outputMembers.${system};
      fast = lib.mapAttrs (_: artifactFor) (hostedChecksFor system);
      outputs = lib.mapAttrs (
        _: categories: lib.genAttrs categories (group: lib.mapAttrs (_: artifactFor) members.${group})
      ) (batchesFor system);
    in
    {
      inherit inventory fast outputs;
      # The x86 runtime workers supply their own inventory. Other platforms
      # still need all registrations, even when a runtime runs separately.
      prBatch = {
        inherit fast outputs;
        inventory =
          if system == "x86_64-linux" then { inherit (inventory) fast unsupported; } else inventory;
      };
      source = {
        path = self.outPath;
        inherit (self) narHash;
        revision = self.rev or self.dirtyRev or null;
      };
      checks = lib.listToAttrs (
        map (entry: lib.nameValuePair entry.name (artifactFor platformChecks.${system}.${entry.name})) (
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
        ) applications.${system}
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
    { pkgs, config, ... }:
    {
      options.hostedPublicPackages = lib.mkOption {
        type = lib.types.lazyAttrsOf lib.types.package;
        default = { };
        description = "Standalone packages whose complete runtime closures may be published before verification.";
      };
      config.packages = config.hostedPublicPackages;
      options.hostedSharedInputs = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = [ ];
        description = "Public software shared by hosted builds, independent of test results.";
      };
      # Only explicit, identical repository checks can share an executor.
      # Keep each native package runnable for local diagnosis.
      options.portableChecks = lib.mkOption {
        type = lib.types.lazyAttrsOf (
          lib.types.submodule {
            options = {
              tools = lib.mkOption { type = lib.types.listOf lib.types.str; };
              script = lib.mkOption { type = lib.types.lines; };
            };
          }
        );
        default = { };
      };
      config.checks = lib.mapAttrs (
        name: recipe:
        pkgs.runCommand name {
          nativeBuildInputs = map (tool: pkgs.${tool}) recipe.tools;
          passthru.hostedPortable = builtins.hashString "sha256" (builtins.toJSON recipe);
        } recipe.script
      ) config.portableChecks;
      config.portableChecks.ci-verification = {
        tools = [ "python3" ];
        script = ''
          python3 -B ${../../.github/ci}/test_ci.py
          touch "$out"
        '';
      };
      config.verificationRequirements = lib.mapAttrs (_: _: "portable") config.portableChecks;
      options.verificationRequirements = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.enum [
            "fast"
            "portable"
            "vm"
            "container"
            "native"
          ]
        );
        default = { };
        description = "Evidence independently required by the feature, even if its test is removed.";
      };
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
    hostedCiInventory = inventories;
    hostedCiPlan =
      let
        nativeNames = lib.concatMap (s: map (app: app.name) applications.${s}) ciSystems;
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
        registered = lib.unique (lib.concatMap (s: builtins.attrNames platformChecks.${s}) ciSystems);
        executable = lib.concatMap (
          s:
          let
            inv = inventories.${s};
          in
          map (entry: entry.name) (inv.fast ++ inv.runtime)
        ) ciSystems;
        uncovered = lib.subtractLists executable registered;
        portableFor =
          s:
          lib.listToAttrs (
            map (e: lib.nameValuePair e.name e.portable) (
              lib.filter (e: e.portable != null) inventories.${s}.fast
            )
          );
        portable = portableFor "x86_64-linux";
      in
      assert lib.assertMsg (lib.all (s: portableFor s == portable)
        ciSystems
      ) "Portable checks must use identical scripts, repository inputs and tool names on every platform";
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
    hostedCacheInputs = {
      packages = lib.genAttrs ciSystems (
        system:
        withSystem system (
          { config, ... }:
          lib.mapAttrs (_: nativeArtifact system) (lib.listToAttrs (flatten [ ] config.hostedPublicPackages))
        )
      );
      shared = withSystem "x86_64-linux" (
        { config, system, ... }:
        lib.listToAttrs (
          map (
            package:
            lib.nameValuePair (builtins.unsafeDiscardStringContext package.drvPath) (
              nativeArtifact system package
            )
          ) config.hostedSharedInputs
        )
      );
      rewind = map (experiment: experiment.qualified.outputs.out) (lib.attrValues self.hostedRewind);
    };
    # Keep the fast checks and the whole VM fleet out of the same evaluator.
    # Bound each heap even as more independent guest graphs are registered.
    hostedRuntime =
      let
        system = "x86_64-linux";
        p = self.hostedCiArtifacts.${system};
        entries = lib.imap0 (index: inventory: {
          inherit index inventory;
          inherit (inventory) name requirements;
          priority = platformChecks.${system}.${inventory.name}.meta.schedulingPriority or 0;
          rewind = platformChecks.${system}.${inventory.name}.rewindEligible or false;
          artifact = p.checks.${inventory.name};
        }) p.inventory.runtime;
      in
      {
        batches = builtins.groupBy (entry: toString (builtins.div entry.index 6)) entries;
        rewind = map (e: e.name) (lib.filter (e: e.rewind) entries);
      };
    hostedRewind = lib.genAttrs [ "amd" "intel" ] (
      vendor:
      withSystem "x86_64-linux" (
        { pkgs, ... }:
        let
          adapter = ../tests/_rewind-heartbeat.nix;
          experiment = import adapter { inherit pkgs vendor; };
          tests = lib.mapAttrs (_: artifactFor) experiment.tests;
          negative = artifactFor experiment.negative;
          # Bind qualification to the exact scenarios without building them
          # as dependencies (the negative control must fail).
          scenarios = builtins.unsafeDiscardStringContext (builtins.toJSON { inherit tests negative; });
        in
        assert lib.assertMsg (
          builtins.attrNames experiment.tests == self.hostedRuntime.rewind
        ) "Qualified Rewind variants must match the opt-in runtime checks";
        {
          inherit tests negative;
          qualified = artifactFor (
            pkgs.linkFarm "heartbeat-rewind-${vendor}" {
              inherit adapter;
              scenarios = pkgs.writeText "scenarios.json" scenarios;
              inherit (experiment) runtime;
            }
          );
        }
      )
    );
    ciBundles = lib.mapAttrs (
      system: jobs: withSystem system ({ pkgs, ... }: pkgs.linkFarm "ci-${system}" jobs)
    ) ciJobs;
    hostedCiJobs = lib.genAttrs ciSystems (
      system:
      withSystem system (
        { pkgs, ... }:
        {
          checks = pkgs.linkFarm "ci-checks-hosted" (project system "checks" (hostedChecksFor system));
        }
      )
    );
  };
}
