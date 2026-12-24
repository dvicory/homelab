{
  config,
  inputs,
  lib,
  self,
  ...
}:
{
  # Full replacement acceptance is x86_64/KVM-only. Other systems keep the
  # static and package checks without exposing a non-authoritative VM fixture.
  perSystem =
    { pkgs, system, ... }:
    lib.optionalAttrs (system == "x86_64-linux") (
      let
        inherit
          (import ./_compute-configurations.nix {
            inherit self lib system;
            hostName = config.den.clusters.prod-home.hostName;
          })
          hostConfig
          guest
          ;
        # Freeze the existing guest declaration AND its complete input
        # graph. Importing today's guest with an "old" label is not a baseline.
        baselineSource = builtins.fetchTree {
          type = "github";
          owner = "dvicory";
          repo = "homelab";
          rev = "90920bac376c6640478c1c45feaf6afa2c1c3900";
          narHash = "sha256-2KHmKX0smBDl3Pk554o30z44RxN2sAP1yX5gPvImSBM=";
        };
        baselineFlake = builtins.getFlake "github:dvicory/homelab/${baselineSource.rev}";
        baselineGuest = baselineFlake.nixosConfigurations.compute-1;
        baselineLock = builtins.fromJSON (builtins.readFile "${baselineSource.outPath}/flake.lock");
        baselineRoot = baselineLock.nodes.${baselineLock.nodes.root.inputs.nixpkgs}.locked;
        descriptor = builtins.fromJSON hostConfig.environment.etc."homelab/compute.json".text;
        poolPath = descriptor.poolPath;
        renderNodeRule =
          let
            rule = ''SUBSYSTEM=="drm", KERNEL=="renderD*", GROUP="render", MODE="0660"'';
          in
          assert lib.assertMsg (lib.hasInfix rule hostConfig.services.udev.extraRules)
            "hvn-hyp1 no longer carries the render-node rule the fixture reproduces";
          rule;
        accelerationCheck = ../../docs/operations/jellyfin-acceleration-check.sh;
        mergerfs = import ../den/aspects/services/_mergerfs.nix { inherit lib; };
        cluster = config.den.clusters.prod-home;
        mediaPoolPath = "${descriptor.devices.media.source}/data";
        mediaPoolUnit = hostConfig.systemd.services.${mergerfs.serviceNameFor mediaPoolPath};
        mediaPoolBranches =
          config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.services.mergerfs.pools.${mediaPoolPath}.branches;
        bridgeAddress = lib.head (lib.splitString "/" descriptor.networkConfig."ipv4.address");
        nftables =
          lib.mapAttrsToList
            (name: table: {
              inherit name;
              inherit (table) family content;
            })
            (
              lib.filterAttrs (
                name: _:
                lib.elem name [
                  "homelab-compute-boundary"
                  "homelab-compute-bridge-boundary"
                ]
              ) hostConfig.networking.nftables.tables
            );
        fixtureFor =
          family:
          pkgs.writeText "prod-home-replacement-fixture.json" (
            builtins.toJSON (
              {
                inherit
                  descriptor
                  nftables
                  bridgeAddress
                  ;
                jellyfinAdministrator = cluster.settings.kubernetes.services.jellyfin.administrator;
                preseedCommand = hostConfig.systemd.services.incus-preseed.serviceConfig.ExecStart;
                preseedPath = lib.makeBinPath hostConfig.systemd.services.incus-preseed.path;
                mediaPool = {
                  path = mediaPoolPath;
                  # A subtree branch (a disk's pool/) lives below its mount point.
                  branches = map (branch: {
                    inherit (branch) path;
                    mount = if (branch.mountPoint or null) == null then branch.path else branch.mountPoint;
                  }) mediaPoolBranches;
                  start = mediaPoolUnit.serviceConfig.ExecStart;
                  stop = mediaPoolUnit.serviceConfig.ExecStop;
                };
                mediaRootScript = hostConfig.systemd.services.media-namespace.script;
                stateMarkerScript = hostConfig.systemd.services.compute-state-marker.script;
                secretStageScript = hostConfig.systemd.services.compute-stage-secrets.script;
                secretStagePath = lib.makeBinPath hostConfig.systemd.services.compute-stage-secrets.path;
              }
              // lib.optionalAttrs (family == "consumer-resilience") {
                inherit accelerationCheck;
                acceleratorSourceCheck =
                  hostConfig.systemd.services.compute-accelerator-source.serviceConfig.ExecStart;
              }
            )
          );
        scenario = ./prod-home-replacement.py;
        smoke = ./jellyfin_smoke.py;
        # The fixture media is built by Nix so the acceptance never depends on
        # runtime waveform generation; a real H.264/AAC track under movies/
        # exercises the same Jellarr-owned Movies library path as production.
        fixtureMedia =
          pkgs.runCommand "recovery.mkv"
            {
              nativeBuildInputs = [ pkgs.ffmpeg-headless ];
            }
            ''
              ffmpeg -hide_banner -loglevel error                 -f lavfi -i color=c=black:s=64x64:d=1                 -f lavfi -i anullsrc=r=8000:cl=mono                 -t 1 -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest                 "$out"
            '';
        computeGuest = pkgs.callPackage (inputs.self + "/pkgs/by-name/compute-runtime/package.nix") { };
        selected = builtins.fromJSON (
          builtins.readFile (inputs.self + /assets/helper-release/verified.json)
        );
        selectedSource = builtins.getFlake "github:dvicory/homelab/${selected.sourceSha}";
        # Reuse the image's single-command build for the genuine compiled B capability.
        helperRuntimeB = selectedSource.packages.${system}.compute-runtime.overrideAttrs (old: {
          pname = "retained-directories";
          subPackages = [ "cmd/retained-directories" ];
          postInstall = "";
          postPatch = (old.postPatch or "") + ''
            substituteInPlace cmd/retained-directories/main.go --replace-fail 'func main() {' 'func main() {
              if len(os.Args) == 2 && os.Args[1] == "--version" {
                fmt.Println("fixture-v2")
                return
              }'
          '';
        });
        helperImageB =
          pkgs.callPackage (selectedSource + "/pkgs/by-name/retained-directories-image/package.nix")
            {
              compute-runtime = helperRuntimeB;
            };
        # Public test-only key and fixed validity keep independently cached guest
        # trust and registry identity identical when this derivation is rebuilt.
        helperTls = pkgs.runCommand "argo-helper-selection-tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
          mkdir -p "$out/client"
          cp ${./prod-home-replacement-test-key.pem} "$out/server.key"
          openssl req -x509 -new -key "$out/server.key" -sha256 -set_serial 1 \
            -not_before 20250101000000Z -not_after 21250101000000Z \
            -subj /CN=argo-helper-selection \
            -addext subjectAltName=IP:${bridgeAddress} \
            -addext basicConstraints=critical,CA:TRUE \
            -out "$out/server.crt"
          cp "$out/server.crt" "$out/client/ca.crt"
          chmod 0444 "$out/server.key"
        '';
        # Identical disposable registry trust is the only extension of either
        # guest; each keeps its own full input graph and selected K3s package.
        withFixtureTrust =
          configuration:
          configuration.extendModules {
            modules = [
              { security.pki.certificateFiles = [ "${helperTls}/client/ca.crt" ]; }
            ];
          };
        baselineFixtureGuest = withFixtureTrust baselineGuest;
        candidateFixtureGuest = withFixtureTrust guest;
        # Add only the new transport marker; keep the actual old payload and input graph.
        baselineBundle = pkgs.linkFarm "compute-baseline-bundle" (
          [
            {
              name = "backend";
              path = pkgs.writeText "baseline-compute-backend" "container";
            }
          ]
          ++
            map
              (name: {
                inherit name;
                path = "${baselineFixtureGuest.config.system.build.computeBundle}/${name}";
              })
              [
                "metadata.tar.xz"
                "rootfs.tar.xz"
                "system"
              ]
        );
        helperGuestBundle = candidateFixtureGuest.config.system.build.computeBundle;
        replacementVersions = pkgs.writeText "prod-home-replacement-versions.json" (
          builtins.toJSON {
            baseline = {
              source = baselineSource.rev;
              sourceNarHash = baselineSource.narHash;
              root = baselineRoot.rev;
              rootNarHash = baselineRoot.narHash;
              bundle = baselineBundle;
              system = "${baselineBundle}/system";
              package = baselineFixtureGuest.config.services.k3s.package;
              serverPackage = baselineFixtureGuest.config.services.k3s.package.k3sBundle;
              version = baselineFixtureGuest.config.services.k3s.package.version;
            };
            candidate = {
              root = inputs.nixpkgs.rev or null;
              rootNarHash = inputs.nixpkgs.narHash;
              bundle = helperGuestBundle;
              system = "${helperGuestBundle}/system";
              package = candidateFixtureGuest.config.services.k3s.package;
              serverPackage = candidateFixtureGuest.config.services.k3s.package.k3sBundle;
              version = candidateFixtureGuest.config.services.k3s.package.version;
            };
          }
        );
        canonical = lib.fileset.toSource {
          root = ../../generated/manifests/prod-home;
          fileset = lib.fileset.unions [
            ../../generated/manifests/prod-home/apps/Application-retained-storage.yaml
            ../../generated/manifests/prod-home/apps/Application-jellyfin.yaml
            ../../generated/manifests/prod-home/apps/Application-jellyfin-retained.yaml
            ../../generated/manifests/prod-home/apps/Application-jellyfin-configuration.yaml
            ../../generated/manifests/prod-home/apps/AppProject-prod-home.yaml
            ../../generated/manifests/prod-home/retained-storage
            ../../generated/manifests/prod-home/jellyfin
            ../../generated/manifests/prod-home/jellyfin-retained
            ../../generated/manifests/prod-home/jellyfin-configuration
            ../../generated/manifests/prod-home/bootstrap.yaml
          ];
        };
        seedManifests = self.packages.${system}.household-bootstrap-manifests;
        # Canonical seed inputs are Argo namespace, CRDs, controllers and root
        # handoff only. Initial recovery uses canonical registry images; the
        # later helper-only transition selects disposable compiled B, then A.
        testRepo = pkgs.runCommand "prod-home-recovery-repo" { } ''
          mkdir -p "$out"/{apps,retained-storage,jellyfin,jellyfin-retained,jellyfin-configuration}
          cp ${canonical}/apps/Application-retained-storage.yaml ${canonical}/apps/Application-jellyfin.yaml ${canonical}/apps/Application-jellyfin-retained.yaml ${canonical}/apps/Application-jellyfin-configuration.yaml "$out/apps/"
          cp ${canonical}/apps/AppProject-prod-home.yaml "$out/apps/"
          cp ${canonical}/retained-storage/*.yaml "$out/retained-storage/"
          cp ${canonical}/jellyfin/*.yaml "$out/jellyfin/"
          cp ${canonical}/jellyfin-retained/*.yaml "$out/jellyfin-retained/"
          cp ${canonical}/jellyfin-configuration/*.yaml "$out/jellyfin-configuration/"
          cp ${canonical}/bootstrap.yaml "$out/canonical-bootstrap.yaml"
        '';
        # Rewrite only the root Application and its AppProject source allowlist
        # for the disposable Git origin. Bootstrap still uses the shipped seed.
        testSeed = pkgs.runCommand "prod-home-test-seed" { nativeBuildInputs = [ pkgs.yq-go ]; } ''
          mkdir -p "$out"
          cp ${seedManifests}/* "$out/"
          chmod -R u+w "$out"
          yq -i '
            (select(.kind == "Application") | .metadata.name) = "recovery-test-apps"
            | (select(.kind == "Application") | .spec.source.repoURL) = "git://${bridgeAddress}/recovery.git"
            | (select(.kind == "Application") | .spec.source.path) = "./apps"
            | (select(.kind == "AppProject") | .spec.sourceRepos) = ["git://${bridgeAddress}/recovery.git"]
          ' "$out/root.yaml"
        '';
        bootstrapHost = self.packages.${system}.household-bootstrap-host;
        mkTest =
          family:
          let
            fixture = fixtureFor family;
            guestBundle =
              if family == "replacement" then helperGuestBundle else guest.config.system.build.computeBundle;
          in
          assert lib.assertMsg
            (
              family != "replacement"
              || (
                baselineRoot.rev == "801bef6abd86b91e51083066b83fb354a11fc640"
                && baselineFixtureGuest.config.services.k3s.package.version == "1.35.8+k3s1"
                && lib.hasPrefix "1.36." candidateFixtureGuest.config.services.k3s.package.version
              )
            )
            "Replacement requires frozen main 90920/root 801bef6 K3s 1.35.8+k3s1 and the selected candidate K3s 1.36 guest";
          (pkgs.testers.runNixOSTest {
            name = "prod-home-${family}";
            globalTimeout = 4 * 60 * 60;
            requiredFeatures.kvm = true;

            nodes.fixture-host =
              { pkgs, ... }:
              {
                system.stateVersion = "26.05";
                networking.hostId = "c057a9e2";

                # Production hosts materialize the storage-capability groups
                # from the group registry; the media-namespace layout script
                # installs paths owned by group media (GID 505, see
                # modules/den/groups/default.nix).
                users.groups.media.gid = 505;

                # Host render-node access: one host user production would
                # declare in `render`, and one it would not.
                services.udev.extraRules = renderNodeRule;
                users.groups.render-probe = { };
                users.users.render-declared = {
                  isSystemUser = true;
                  group = "render-probe";
                  extraGroups = [ "render" ];
                };
                users.users.render-undeclared = {
                  isSystemUser = true;
                  group = "render-probe";
                };

                users.users.root = {
                  subUidRanges = lib.mkForce hostConfig.users.users.root.subUidRanges;
                  subGidRanges = lib.mkForce hostConfig.users.users.root.subGidRanges;
                };

                virtualisation = {
                  cores = 4;
                  memorySize = 5120;
                  diskSize = 65536;
                  # The recovery path pulls pinned registry images, so this
                  # integration test keeps normal network access. Deterministic
                  # contract checks stay in evaluation-time tests.
                  restrictNetwork = false;
                  useNixStoreImage = true;
                  writableStore = true;
                  writableStoreUseTmpfs = false;
                  additionalPaths = [
                    computeGuest
                    fixture
                    guestBundle
                    testRepo
                    testSeed
                    bootstrapHost
                  ]
                  ++ lib.optionals (family == "replacement") [
                    helperImageB
                    helperRuntimeB
                    helperTls
                    baselineBundle
                    replacementVersions
                  ];

                  incus = {
                    enable = true;
                    package = hostConfig.virtualisation.incus.package;
                    # The scenario deliberately exercises a fresh native preseed.
                    preseed = null;
                  };
                };

                environment.etc."homelab/compute.json".text = builtins.toJSON descriptor;

                environment.systemPackages = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.findutils
                  pkgs.git
                  pkgs.gnugrep
                  pkgs.gnused
                  pkgs.gnutar
                  pkgs.iproute2
                  pkgs.iputils
                  pkgs.jq
                  pkgs.kubectl
                  pkgs.mergerfs
                  pkgs.nftables
                  pkgs.nix
                  pkgs.openssh
                  pkgs.python3
                  pkgs.util-linux
                  hostConfig.boot.zfs.package
                  pkgs.xz
                  pkgs.yq-go
                  computeGuest
                ]
                ++ lib.optionals (family == "replacement") [
                  pkgs.curl
                  pkgs.distribution
                  pkgs.skopeo
                ];

                # Exercise the exact production substrate rather than the
                # nixpkgs default kernel/filesystem packages.
                boot.kernelPackages = hostConfig.boot.kernelPackages;
                boot.zfs.package = hostConfig.boot.zfs.package;
                boot.supportedFilesystems = [ "zfs" ];
                boot.kernelModules = [ "zfs" ];

                boot.kernel.sysctl = lib.filterAttrs (
                  name: _: lib.hasPrefix "net.bridge.bridge-nf-call-" name
                ) hostConfig.boot.kernel.sysctl;
                networking.useNetworkd = hostConfig.networking.useNetworkd;
                networking.dhcpcd.enable = hostConfig.networking.dhcpcd.enable;
                networking.firewall.interfaces.${descriptor.network} =
                  hostConfig.networking.firewall.interfaces.${descriptor.network};
                # The disposable Git origin fixture serves the guest over the
                # Incus bridge; registry pulls use normal outbound access.
                networking.firewall.allowedTCPPorts = [ 9418 ] ++ lib.optional (family == "replacement") 5000;
                networking.nftables.enable = true;

                # Bootstrap restages through this unit, not the direct script.
                systemd.services."compute-stage-secrets-current@" = {
                  path = hostConfig.systemd.services."compute-stage-secrets-current@".path;
                  serviceConfig.Type = "oneshot";
                  serviceConfig.ExecStart =
                    hostConfig.systemd.services."compute-stage-secrets-current@".serviceConfig.ExecStart;
                };

                systemd.tmpfiles.rules = [
                  "d /var/lib/incus-storage-pools 0755 root root -"
                  "d /var/lib/incus-storage-pools/incus-compute 0755 root root -"
                ];
              };

            testScript = ''
              start_all()
              # This is a production-host prerequisite, not a fixture repair:
              # Incus must consume the evaluated host's shared root mount.
              fixture_host.succeed(
                  "findmnt -n -o PROPAGATION / | grep -Eq "
                  "'(^|,)shared(:[0-9]+)?(,|$)'"
              )
              fixture_host.wait_for_unit("incus.service", timeout=600)
              fixture_host.succeed("modprobe zfs")
              fixture_host.succeed("mkdir -p ${poolPath}")
              fixture_host.succeed("truncate -s 28G /var/lib/incus-storage-pools.vdev")
              fixture_host.succeed(
                  "zpool create -f -o ashift=12 -O mountpoint=none "
                  "prod-home-replacement /var/lib/incus-storage-pools.vdev"
              )
              fixture_host.succeed(
                  "zfs create -o mountpoint=${poolPath} "
                  "prod-home-replacement/incus-compute"
              )
              fixture_host.succeed(
                  "findmnt -n -o FSTYPE -M ${poolPath} | grep -qx zfs"
              )
              fixture_host.succeed(
                  "findmnt -n -o SOURCE -M ${poolPath} | grep -qx "
                  "prod-home-replacement/incus-compute"
              )
              console = "/dev/${
                (import "${pkgs.path}/nixos/lib/qemu-common.nix" {
                  inherit (pkgs) lib stdenv;
                }).qemuSerialDevice
              }"
              fixture_host.succeed(f"echo 'Replacement serial output ready' > {console}")
              fixture_host.wait_for_console_text("Replacement serial output ready", timeout=10)
              fixture_host.copy_from_host("${scenario}", "/tmp/prod-home-replacement.py")
              fixture_host.copy_from_host("${./compute_fixture.py}", "/tmp/compute_fixture.py")
              fixture_host.copy_from_host("${smoke}", "/tmp/jellyfin_smoke.py")
              fixture_host.copy_from_host("${fixtureMedia}", "/tmp/recovery.mkv")
              # The driver streams the VM console while execute waits for exit.
              (status, _) = fixture_host.execute(
                  "python3 -u /tmp/prod-home-replacement.py"
                  " --scenario ${family}"
                  " --bundle ${guestBundle}"
                  " --fixture ${fixture}"
                  " --repo ${testRepo}"
                  " --seed ${testSeed}"
                  " --smoke /tmp/jellyfin_smoke.py"
                  " --fixture-media /tmp/recovery.mkv"
                  " --bootstrap-host ${bootstrapHost}/bin/household-bootstrap-host"
                  " --helper ${computeGuest}/bin/compute-guest"
                  ${lib.optionalString (family == "replacement") ''
                    " --baseline-bundle ${baselineBundle}"
                    " --versions ${replacementVersions}"
                    " --helper-image-b ${helperImageB}"
                    " --helper-b ${helperRuntimeB}/bin/retained-directories"
                    " --helper-tls ${helperTls}"
                  ''}
                  f" < /dev/null > {console} 2>&1",
                  timeout=4 * 60 * 60,
              )
              assert status == 0, "${family} scenario failed"
            '';
          }).overrideTestDerivation
            (_: {
              # Registry pulls are part of this online recovery acceptance.
              # Builders must explicitly permit this with sandbox = relaxed.
              __noChroot = true;
            });
        replacementTest = mkTest "replacement";
        consumerTest = mkTest "consumer-resilience";
        mediaBootTest = mkTest "media-boot";
      in
      {
        checks.prod-home-registry-failures =
          pkgs.runCommand "prod-home-registry-failures"
            {
              nativeBuildInputs = [ pkgs.python3 ];
            }
            ''
              ln -s ${./compute_fixture.py} compute_fixture.py
              PYTHONPATH="$PWD" python3 ${./prod-home-registry-check.py} ${scenario}
              touch "$out"
            '';
        # Only replacement starts from the frozen 1.35 guest.
        legacyPackages.prod-home-replacement-test = replacementTest // {
          inherit
            testRepo
            testSeed
            baselineBundle
            replacementVersions
            ;
          fixture = fixtureFor "replacement";
          guestBundle = helperGuestBundle;
        };
        legacyPackages.prod-home-consumer-resilience-test = consumerTest;
        checks.prod-home-replacement = replacementTest // {
          # A substituted test can leave even expensive build inputs unrealized.
          hostedCacheRoots =
            let
              incus = hostConfig.virtualisation.incus.package;
            in
            [
              computeGuest.go
              incus.client
            ]
            ++ map (output: incus.${output}) incus.outputs;
          meta = replacementTest.meta // {
            hestia.group = "${system}-prod-home-replacement";
            schedulingPriority = 3;
          };
        };
        checks.prod-home-consumer-resilience = consumerTest // {
          meta = consumerTest.meta // {
            hestia.group = "${system}-prod-home-consumer-resilience";
            schedulingPriority = 4;
          };
        };
        checks.prod-home-media-boot = mediaBootTest // {
          meta = mediaBootTest.meta // {
            hestia.group = "${system}-prod-home-media-boot";
            schedulingPriority = 4;
          };
        };
      }
    );
}
