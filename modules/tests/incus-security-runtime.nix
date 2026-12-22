{ inputs, lib, ... }:
{
  perSystem =
    { pkgs, system, ... }:
    lib.optionalAttrs (system == "x86_64-linux") (
      let
        # Production's exact package set, independent of the candidate root.
        baseline = import ./_security-baseline.nix { inherit system; };
        # Reproduce the deployed 7.4 adjacent-range fix, not a stock daemon
        # that cannot allocate the first isolated guest with the old raw map.
        legacy = baseline.incus.overrideAttrs (
          old:
          let
            src = baseline.applyPatches {
              inherit (old) src;
              patches = [ ./incus-adjacent-idmap.patch ];
            };
          in
          {
            inherit src;
            passthru = old.passthru // {
              client = old.passthru.client.overrideAttrs (client: {
                inherit src;
                postInstall =
                  builtins.replaceStrings
                    [ "$out/bin/incus completion" ]
                    [ "$out/bin/incus --force-local completion" ]
                    client.postInstall;
              });
            };
          }
        );
        host = inputs.self.nixosConfigurations.hvn-hyp1.config;
        descriptor = host.environment.etc."homelab/compute.json".text;
        stageInputs = pkgs.writeText "incus-security-inputs.py" ''
          import json
          import runpy
          from pathlib import Path

          fixture = runpy.run_path("${./prod-home-replacement.py}")
          descriptor = json.loads(Path("${pkgs.writeText "compute.json" descriptor}").read_text())
          sources = Path("/run/agenix")
          sources.mkdir(mode=0o700)
          for name, entry in descriptor["runtimeSecrets"].items():
              target = sources / name
              target.write_bytes(fixture["fixture_secret_value"](entry))
              target.chmod(0o400)
          print(fixture["stage_identity"](descriptor, Path(descriptor["identityPath"])))
        '';
        selected = host.virtualisation.incus;
        compute = {
          inherit (selected.preseed)
            projects
            profiles
            storage_pools
            networks
            ;
        };
        # Incus release binaries report major.minor; Nixpkgs includes the patch level.
        identity = package: client: ui: {
          package = toString package;
          client = toString client;
          ui = toString ui;
          package_version = package.version;
          client_package_version = client.version;
          daemon_version = lib.versions.majorMinor package.version;
          client_version = lib.versions.majorMinor client.version;
        };
        busybox = pkgs.busybox;
        closure = pkgs.closureInfo { rootPaths = [ busybox ]; };
        image = pkgs.runCommand "incus-security-image.tar.gz" { } ''
          mkdir -p image/rootfs/{bin,sbin,dev,proc,sys,tmp,etc,nix/store}
          cp -a $(cat ${closure}/store-paths) image/rootfs/nix/store/
          ln -s ${busybox}/bin/busybox image/rootfs/bin/sh
          ln -s ${busybox}/bin/busybox image/rootfs/bin/cat
          printf '#!${busybox}/bin/sh\nexec ${busybox}/bin/sleep 2147483647\n' > image/rootfs/sbin/init
          chmod 0755 image/rootfs/sbin/init
          printf 'architecture: x86_64\ncreation_date: 1\nproperties:\n  description: security recovery fixture\n' > image/metadata.yaml
          tar -C image --owner=0 --group=0 --numeric-owner -czf $out metadata.yaml rootfs
        '';
        test = pkgs.testers.runNixOSTest {
          name = "incus-security-runtime";
          globalTimeout = 20 * 60;
          requiredFeatures.kvm = true;
          nodes.machine = {
            system.stateVersion = "26.05";
            networking.nftables.enable = true;
            virtualisation = {
              cores = 2;
              memorySize = 1536;
              diskSize = 4096;
              restrictNetwork = true;
              incus = {
                enable = true;
                package = legacy;
                clientPackage = legacy.client;
                ui.enable = true;
                ui.package = baseline.incus-ui-canonical;
                preseed = {
                  config."core.https_address" = "127.0.0.1:8443";
                  storage_pools = [
                    {
                      name = "default";
                      driver = "dir";
                      config.source = "/var/lib/incus-storage-pools/fixture";
                    }
                  ];
                  profiles = [
                    {
                      name = "default";
                      devices.root = {
                        path = "/";
                        pool = "default";
                        type = "disk";
                      };
                    }
                  ];
                };
              };
            };
            users.users.root.subGidRanges = [
              {
                startGid = 1000000;
                count = 65536;
              }
              {
                startGid = 505;
                count = 1;
              }
            ];
            systemd.tmpfiles.rules = [
              "d /var/lib/incus-storage-pools/fixture 0755 root root -"
            ];
            systemd.services.compute-stage-secrets = {
              inherit (host.systemd.services.compute-stage-secrets)
                description
                path
                serviceConfig
                script
                ;
            };
            environment.systemPackages = [
              pkgs.curl
              pkgs.openssh
              pkgs.openssl
              (pkgs.callPackage (inputs.self + "/pkgs/by-name/compute-runtime/package.nix") { })
            ];
            specialisation.security-update.configuration = {
              virtualisation.incus = {
                package = lib.mkForce selected.package;
                clientPackage = lib.mkForce selected.clientPackage;
                ui.package = lib.mkForce selected.ui.package;
              };
              users.users.root = {
                subUidRanges = lib.mkForce host.users.users.root.subUidRanges;
                subGidRanges = lib.mkForce host.users.users.root.subGidRanges;
              };
            };
          };
          testScript = ''
            image = "${image}"
            normal: dict = ${builtins.toJSON compute}
            descriptor_json = ${builtins.toJSON descriptor}
            stage_inputs = "${pkgs.python3}/bin/python ${stageInputs}"
            baseline_identity = ${builtins.toJSON (identity legacy legacy.client baseline.incus-ui-canonical)}
            selected_identity = ${
              builtins.toJSON (identity selected.package selected.clientPackage selected.ui.package)
            }
            ${builtins.readFile ./incus-security-runtime.py}
          '';
        };
      in
      {
        checks.incus-security-runtime =
          assert lib.assertMsg (lib.versionOlder legacy.version selected.package.version)
            "Incus upgrade fixture requires a production candidate newer than the frozen daemon";
          assert lib.assertMsg (
            legacy.client.version == legacy.version
          ) "Incus baseline client must match the frozen daemon";
          assert lib.assertMsg (
            selected.clientPackage.version == selected.package.version
          ) "Incus production client must match the selected daemon";
          test
          // {
            meta = test.meta // {
              hestia.group = "${system}-incus-runtime";
            };
          };
      }
    );
}
