{
  config,
  den,
  inputs,
  lib,
  ...
}:
let
  clusterResources = config.flake.clusterResources.prod-home;
  legacyMediaDisks = {
    media1 = "/dev/disk/by-id/wwn-0x5000cca270846370";
    media2 = "/dev/disk/by-id/wwn-0x5000cca270607128";
    media3 = "/dev/disk/by-id/wwn-0x5000cca26f7c1a74";
  };
  media4 = "/dev/disk/by-id/wwn-0x5000cca27061f6b4";
in
{
  perSystem =
    { system, ... }:
    {
      verificationRequirements = lib.optionalAttrs (system == "x86_64-linux") {
        root-esp-mirror = "vm";
        prepare-luks-storage-runtime = "vm";
        classify-legacy-media = "vm";
        mergerfs-capability = "vm";
        host-telemetry-runtime = "vm";

        prod-home-registry-failures = "fast";
        prod-home-replacement = "vm";
        prod-home-consumer-resilience = "vm";
        prod-home-media-boot = "vm";
      };
    };

  fleet.preserve.household =
    let
      owner = config.den.hosts.x86_64-linux.hvn-hyp1;
      inherit (owner.settings.virtualization.compute) retainedPaths;
      datasets = lib.mapAttrsToList (role: entry: lib.nameValuePair "household/${role}" {
        consistency = "filesystem";
        source = {
          inherit (entry) path;
          dataset = "${owner.zfs.rootPool.name}/${entry.dataset}";
        };
      }) den.lib.homelab.retainedDatasets;
      applications = lib.mapAttrsToList (key: boundary:
        let requirement = clusterResources.preserve.${key} or { }; in
        lib.nameValuePair (requirement.state or "retained/${key}") (
          removeAttrs requirement [ "state" ] // {
            source.path = boundary.path;
          }
        )
      ) retainedPaths;
      sources = builtins.groupBy (entry: entry.name) (datasets ++ applications);
      states = lib.mapAttrs (name: entries:
        assert lib.assertMsg (builtins.length entries == 1) "Preserve: multiple sources for ${name}";
        (builtins.head entries).value
      ) sources;
    in
    assert lib.assertMsg (
      lib.all (key: retainedPaths ? ${key}) (builtins.attrNames (clusterResources.retainedPaths // clusterResources.preserve))
    ) "Preserve: a retained application declaration has no host mapping";
    config.fleet.preserve.compile {
      inherit states;
      protectedPaths = [ owner.settings.services.storage-roots.roots.media.path ];
    };

  den.hosts.x86_64-linux.hvn-hyp1 = {
    environment = "prod";
    system-access-groups = [
      "server-access"
      "workload-access"
    ];

    settings = {
      core.nix.gc.enable = false;
      virtualization.compute = rec {
        stateRoot = "/var/lib/homelab/compute-1/state";
        stateGuestPath = "/srv/state";
        address = "10.210.0.10";
        pool = "incus-compute";
        network = "incus-compute";
        idmapBase = 1000000;
        idmapSize = 65536;
        identityPath = "/var/lib/homelab/compute-1/identity";
        project = "compute";
        instance = "compute-1";
        profile = "compute-1";
        retainedPaths = lib.mapAttrs (
          name: entry:
          entry
          // {
            path = "${stateRoot}/${name}";
            guestPath = "${stateGuestPath}/${name}";
          }
        ) clusterResources.retainedPaths;
        runtimeSecrets = clusterResources.runtimeSecrets;
        storageCapabilities = [ "media" ];
        instanceConfig = {
          "boot.autostart" = "true";
          # Room for the media workloads (SABnzbd unpacking, Jellyfin
          # transcoding) beside the platform services. Incus applies both
          # limits to a running container; K3s reports the new node capacity
          # only after it restarts.
          "limits.cpu" = "12";
          "limits.memory" = "32GiB";
          "security.guestapi" = "false";
        };
        devices = {
          root = {
            path = "/";
            inherit pool;
            type = "disk";
          };
          eth0 = {
            name = "eth0";
            inherit network;
            type = "nic";
            "ipv4.address" = address;
          };
          media = {
            path = "/srv/media";
            propagation = "rslave";
            recursive = "true";
            required = "false";
            source = "/srv/media";
            type = "disk";
          };
          identity = {
            path = "/srv/identity";
            readonly = "true";
            required = "true";
            source = identityPath;
            type = "disk";
          };
        };
        # Arc Pro A40/A50 (DG2), driven by i915.
        accelerator = {
          vendor = "intel";
          pciAddress = "0000:85:00.0";
          source = "/dev/dri/renderD128";
        };
      };
      services.storage-roots.roots.media = {
        path = "/srv/media";
        user = "root";
        group = "media";
        mode = "2770";
      };
      # Revision B: media4's pool/ tree is the whole pool. media1 stays mounted
      # outside mergerfs as the rollback copy until a later approved revision.
      # media2 and media3 still hold the old layout, so they stay mounted but
      # outside the pool; each joins only after its own conversion puts its
      # canonical content in pool/ with the shared group and default ACL.
      services.mergerfs.pools."/srv/media/data".branches = [
        {
          path = "/mnt/storage-clear/media4/pool";
          mountPoint = "/mnt/storage-clear/media4";
          # The pool requires the mount unit systemd generates for media4's
          # disk.luks-storage fileSystems entry; the name is derived, not typed.
          fileSystemMount = true;
          required = true;
          create = true;
        }
      ];
      services.hermes.agent = {
        model.default = "opencode-go/mimo-v2.5-pro";
      };
      services.hermes.dependencyGroups = [ "messaging" ];
      workloads.hermes.deploy = {
        enable = true;
        # Enable only after required CI and main branch protection are live.
        polling.enable = false;
      };
      disk.luks-storage.disks.media4 = {
        # See docs/operations/luks-storage-migration.md for the gated
        # preparation that must finish before provisioned = true.
        device = "${media4}-part1";
        mountpoint = "/mnt/storage-clear/media4";
        fsType = "xfs";
        provisioned = true;
      };
      # Required aliases retain their names and missing-disk alerts. SMART also
      # discovers newly attached non-USB physical disks without new entries.
      # WWNs name SAS/SATA disks; serial-free PCI paths name these NVMe drives.
      # USB and virtual devices are excluded from automatic discovery.
      services.host-telemetry.expectedDisks = legacyMediaDisks // {
        inherit media4;
        rpool-a = "/dev/disk/by-path/pci-0000:88:00.0-nvme-1";
        rpool-b = "/dev/disk/by-path/pci-0000:87:00.0-nvme-1";
        # Unused: former ZFS pool members (bulk-2, bulk-3) and a blank SATA disk.
        spare-a = "/dev/disk/by-id/wwn-0x5000cca200080000";
        spare-b = "/dev/disk/by-id/wwn-0x5000cca26f7cf7cc";
        spare-c = "/dev/disk/by-id/wwn-0x5000cca253dd0dc5";
      };
    };

    zfs = {
      rootPool = {
        name = "rpool";
        disk1 = "/dev/disk/by-id/nvme-SSDPELKX010T8L_PHLJ952201X91P0I_1";
        disk2 = "/dev/disk/by-id/nvme-SSDPELKX010T8L_PHLJ952202FT1P0I_1";
        espSizeGiB = 2;
        tailReserveGiB = 64;
      };
      swap = {
        enable = true;
        sizeGiB = 32;
      };
    };

    networking.interfaces.eno1 = {
      ipv4 = "172.27.50.17/24";
      gateway = "172.27.50.1";
      initrd.enable = true;
    };
  };

  den.aspects.hvn-hyp1 = {
    includes = [
      den.aspects.core.facter
      den.aspects.core.base
      den.aspects.virtualization.incus
      den.aspects.virtualization.compute
      den.aspects.disk.zfs
      den.aspects.disk.zfs.provides.pool
      den.aspects.disk.impermanence
      den.aspects.disk.luks-storage
      den.aspects.roles.server
      den.aspects.core."remote-unlock"
      den.aspects.services.mergerfs
      den.aspects.services.storage-roots
      den.aspects.services.kubernetes-runtime-secrets
      den.aspects.services.media-namespace
      den.aspects.secrets.agenix
      den.aspects.core.network.tailscale
      den.aspects.services.hermes
      den.aspects.workloads.hermes.deploy
      den.aspects.services.host-telemetry
    ];

    nixos =
      {
        config,
        pkgs,
        lib,
        ...
      }:
      let
        mkGocryptfsMount =
          disk: byId:
          let
            name = "/mnt/storage-clear/${disk}";
            device = "/mnt/storage-crypt/${disk}";
            service = "gocryptfs-${disk}";
            passfile = config.age.secrets.${service}.path;
          in
          {
            fileSystems.${device} = {
              device = "${byId}-part1";
              fsType = "btrfs";
              options = [ "noatime" ];
            };

            # Apply a changed passfile on the next unlock, not by unmounting a live disk.
            secretRequests.${service} = {
              provider = "agenix";
              ageFile = inputs.self + "/.secrets/hosts/hvn-hyp1/${service}.age";
              mode = "0400";
            };

            systemd.services.${service} = {
              description = "gocryptfs mount ${name}";
              wantedBy = [ "multi-user.target" ];
              unitConfig.RequiresMountsFor = device;
              serviceConfig = {
                Type = "simple";
                Restart = "on-failure";
                RestartSec = "5s";
                ExecStartPre = pkgs.writeShellScript "prepare-${service}" ''
                  if ${pkgs.util-linux}/bin/mountpoint -q ${lib.escapeShellArg name}; then
                    ${pkgs.fuse3}/bin/fusermount3 -uz ${lib.escapeShellArg name}
                  fi
                  ${pkgs.coreutils}/bin/install -d ${lib.escapeShellArg name}
                '';
                ExecStart = "${pkgs.gocryptfs}/bin/gocryptfs -fg -allow_other -passfile=${passfile} ${lib.escapeShellArg "${device}/crypt"} ${lib.escapeShellArg name}";
                ExecStartPost = pkgs.writeShellScript "wait-${service}" ''
                  for _ in $(${pkgs.coreutils}/bin/seq 1 50); do
                    ${pkgs.util-linux}/bin/mountpoint -q ${lib.escapeShellArg name} && exit 0
                    ${pkgs.coreutils}/bin/sleep 0.1
                  done
                  echo "gocryptfs mount did not become ready: ${name}" >&2
                  exit 1
                '';
                ExecStop = "${pkgs.fuse3}/bin/fusermount3 -uz ${lib.escapeShellArg name}";
              };
            };
          };
      in
      lib.mkMerge [
        {
          networking = {
            hostName = "hvn-hyp1";
            hostId = "2f618214";
          };

          boot.kernelParams = [
            "console=tty0"
            "random.trust_cpu=on"
            "random.trust_bootloader=on"
          ];

          boot.initrd.availableKernelModules = [ ];
          hardware.enableAllHardware = false;

          systemd.services."getty@tty1".enable = true;
          systemd.services."serial-getty@ttyS0".enable = true;

          environment.systemPackages = [ pkgs.gocryptfs ];

          # Migration tooling for disks seeded from the old media pool: one
          # wrapper per LUKS data disk, bound to its descriptor, the media
          # group, and the namespace's library classes. Build it with
          # `nix build .#nixosConfigurations.hvn-hyp1.config.system.build.classify-legacy-media.<disk>`;
          # it is not installed, and goes away with the last old disk.
          system.build.classify-legacy-media =
            let
              classify = pkgs.callPackage (inputs.self + "/pkgs/by-name/classify-legacy-media/package.nix") { };
              classes = lib.concatMapStringsSep " " (
                path: "--library-class ${lib.removePrefix "library/" path}"
              ) (lib.filter (lib.hasPrefix "library/") config.system.build.media-namespace-layout);
            in
            lib.mapAttrs (
              name: descriptor:
              pkgs.writeShellApplication {
                name = "classify-legacy-media-${name}";
                text = ''
                  exec ${classify}/bin/classify-legacy-media "$@" --descriptor ${descriptor} \
                    --group ${toString config.users.groups.media.gid} ${classes}
                '';
              }
            ) config.system.build.luks-storage-descriptors;

          deployment = {
            enable = true;
            target = "172.27.50.17";
            sshUser = "daniel";
            knownHostsPath = "modules/den/hosts/hvn-hyp1/known_hosts";
          };
        }

        (lib.mkMerge (lib.mapAttrsToList mkGocryptfsMount legacyMediaDisks))
      ];
  };
}
