{
  den,
  lib,
  inputs,
  config,
  ...
}:
let
  inherit (lib) mkOption types;
  # The fleet group registry belongs to Den's configuration scope, not to the
  # resulting NixOS configuration, so it is captured here where the compute
  # aspect can resolve a declared capability name to its stable GID.
  fleetGroups = config.den.groups or { };
  fleetHosts = config.den.hosts;
  guestFor =
    instance:
    let
      guests = lib.filter (guest: guest.name == instance) (
        lib.concatMap lib.attrValues (lib.attrValues fleetHosts)
      );
    in
    assert lib.assertMsg (
      builtins.length guests == 1
    ) "Compute instance ${instance} must name exactly one declared Den guest entity.";
    builtins.head guests;
  prodHomeIngress = config.den.clusters.prod-home.ingress;
  idmap = import ./_idmap.nix { inherit lib; };
  planFor =
    cfg:
    idmap.plan {
      inherit (cfg) idmapBase idmapSize;
      capabilityGids = map (
        name:
        let
          group = fleetGroups.${name} or null;
        in
        if group == null || (group.gid or null) == null then
          throw "declared storage capability is not a fleet POSIX group: ${name}"
        else
          group.gid
      ) cfg.storageCapabilities;
    };
  requiredPathType = types.submodule {
    options = {
      uid = mkOption { type = types.ints.unsigned; };
      gid = mkOption { type = types.ints.unsigned; };
      mode = mkOption { type = types.str; };
      readOnly = mkOption {
        type = types.bool;
        default = false;
      };
    };
  };
  deviceType = types.submodule {
    freeformType = types.attrsOf types.anything;
    options.requiredPath = mkOption {
      type = types.nullOr requiredPathType;
      default = null;
      description = "Host ownership metadata for a required source-backed disk device.";
    };
  };
in
{
  den.lib.homelab.computeGuest = guestFor;

  den.aspects.virtualization.compute.verification = {
    all.compute-contracts = "fast";
    all.compute-runtime = "fast";
    all.idmap-fixtures = "fast";
    linux.incus-mount-isolation-decisions = "fast";
    x86_64-linux.incus-mount-isolation = "vm";
    x86_64-linux.compute-guest-upgrade = "vm";
    x86_64-linux.compute-ingress-runtime = "vm";
    x86_64-linux.compute-network-policy-runtime = "vm";
    x86_64-linux.runtime-secret-k3s = "vm";
  };

  den.aspects.virtualization.compute = {
    includes = [ den.aspects.virtualization.compute-credentials ];
    settings = {
      imports = [
        (
          { config, ... }:
          let
            guest = guestFor config.instance;
            platforms = den.aspects.virtualization.incus-guest.provides;
            selected = lib.filter (name: guest.hasAspect platforms.${name}) [
              "container"
              "virtual-machine"
            ];
          in
          {
            config.backend =
              assert lib.assertMsg (
                builtins.length selected == 1
              ) "Compute instance ${config.instance} must select exactly one Incus guest platform aspect.";
              builtins.head selected;
          }
        )
      ];
      backend = mkOption {
        type = types.enum [
          "container"
          "virtual-machine"
        ];
        readOnly = true;
        description = "Incus guest type derived from the declared instance's selected Den platform aspect.";
      };
      project = mkOption {
        type = types.str;
        description = "Incus project owning the compute envelope.";
      };
      instance = mkOption {
        type = types.str;
        description = "Incus instance name for the replaceable guest.";
      };
      profile = mkOption {
        type = types.str;
        description = "Incus profile containing the guest envelope.";
      };
      pool = mkOption {
        type = types.str;
        description = "Incus storage pool for the guest root.";
      };
      network = mkOption {
        type = types.str;
        description = "Private Incus network for the guest NIC.";
      };
      address = mkOption {
        type = types.str;
        description = "Fixed DHCP address requested by the guest NIC.";
      };
      idmapBase = mkOption {
        type = types.ints.positive;
        description = "Fixed host UID/GID base reserved for the guest.";
      };
      idmapSize = mkOption {
        type = types.ints.positive;
        description = "Fixed UID/GID map size reserved for the guest.";
      };
      storageCapabilities = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = ''
          Fleet group names whose stable POSIX GID crosses this compute
          boundary as an identity mapping, so a workload can hold the
          capability under the same number inside and outside the guest.

          Only capabilities that actually have to cross belong here. Each one
          becomes a hole in the guest's otherwise contiguous GID map and needs
          matching host subordinate-GID authorization and a project range that
          permits it; the guest's UID map and its other GIDs stay ordinary
          translated ones.
        '';
      };
      vmState = mkOption {
        type = types.nullOr (
          types.submodule {
            options = {
              volume = mkOption { type = types.strMatching "[A-Za-z0-9_-]+"; };
              filesystemUUID = mkOption {
                type = types.strMatching "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
              };
            };
          }
        );
        default = null;
        description = "Existing exclusive Incus custom block volume and ext4 UUID for VM /srv/state.";
      };
      stateRoot = mkOption {
        type = types.str;
        description = "Host-owned parent for the selected services' retained state.";
      };
      stateGuestPath = mkOption {
        type = types.str;
        default = "/srv/state";
        description = "Where the guest sees the state root.";
      };
      stateMarker = mkOption {
        type = types.str;
        default = ".homelab-state-root";
        description = "File that exists only on the persistent side of the state root.";
      };
      retainedPaths = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              path = mkOption { type = types.str; };
              guestPath = mkOption { type = types.str; };
              uid = mkOption { type = types.ints.unsigned; };
              gid = mkOption { type = types.ints.unsigned; };
              mode = mkOption { type = types.str; };
              readOnly = mkOption {
                type = types.bool;
                default = false;
              };
            };
          }
        );
        description = "Retained host directories and their guest ownership and attachment boundary.";
      };
      identityPath = mkOption {
        type = types.str;
        description = "Persistent guest identity directory on the host.";
      };
      instanceConfig = mkOption {
        type = types.attrsOf types.str;
        description = "Complete desired Incus instance configuration.";
      };
      devices = mkOption {
        type = types.attrsOf deviceType;
        description = "Complete desired Incus instance device map.";
      };
    };

    persist =
      { host, ... }:
      let
        cfg = host.settings.virtualization.compute;
        mapPlan = planFor cfg;
      in
      [
        {
          directories = [ "/var/lib/incus-storage-pools/${cfg.pool}" ];
          user = "root";
          group = "root";
        }
        {
          directories = [ cfg.identityPath ];
          user = toString (mapPlan.hostUid 0);
          group = toString (mapPlan.hostGid 0);
          mode = "0700";
        }
      ]
      ++ lib.optionals (cfg.backend == "container") [
        {
          directories = [ cfg.stateRoot ];
          user = toString (mapPlan.hostUid 0);
          group = toString (mapPlan.hostGid 0);
          mode = "0755";
        }
      ];

    firewall = { host, ... }: [
      {
        networking.firewall.interfaces.${host.settings.virtualization.compute.network} = {
          allowedUDPPorts = [
            53
            67
          ];
          allowedTCPPorts = [ 53 ];
        };
      }
    ];

    nixos =
      {
        host,
        config,
        lib,
        pkgs,
        ...
      }:
      let
        cfg = host.settings.virtualization.compute;
        isContainer = cfg.backend == "container";
        # Direct household ingress DNATs tcp/443 from the LAN uplink and
        # Tailscale to the guest's declared gateway NodePort. No TLS
        # termination and no SNAT: the peer connection keeps the client
        # source address.
        directIngress = prodHomeIngress.mode == "direct";
        ingressNodePort = prodHomeIngress.nodePort;
        ingressLanInterfaces = lib.attrNames (
          lib.filterAttrs (_: iface: (iface.gateway or null) != null) (host.networking.interfaces or { })
        );
        ingressInterfaces =
          ingressLanInterfaces
          ++ lib.optional (config.services.tailscale.enable or false) (
            config.services.tailscale.interfaceName or "tailscale0"
          );
        computeRuntime = pkgs.local.compute-runtime;
        lifecycleLock = "/run/lock/compute-${cfg.project}-${cfg.instance}.lock";
        # Must match adoption.OwnerKey in compute-runtime.
        adoptionOwnerKey = "user.homelab.owner";
        runtimeSecrets = cfg.runtimeSecrets or { };
        secretPath = "/run/homelab-compute/secrets";
        secretNames = builtins.attrNames runtimeSecrets;
        retainedNames = builtins.attrNames cfg.retainedPaths;
        inherit (cfg) stateGuestPath;
        hasImpermanence = host.hasAspect den.aspects.disk.impermanence;
        persistentStateRoot = lib.optionalString hasImpermanence "/persist" + cfg.stateRoot;
        misplacedRetained = lib.filter (
          name:
          cfg.retainedPaths.${name}.path != "${cfg.stateRoot}/${name}"
          || cfg.retainedPaths.${name}.guestPath != "${stateGuestPath}/${name}"
        ) retainedNames;
        readOnlyRetained = lib.filter (name: cfg.retainedPaths.${name}.readOnly) retainedNames;
        reservedDeviceNames = [
          "secrets"
          "state"
        ]
        ++ lib.optional (grant != null) "gpu-render";
        # Incus sets gpu-render on the guest's node itself, so the group stays
        # out of storageCapabilities and needs no hole in the guest's ID map.
        grant = cfg.accelerator;
        grantDevices = lib.optionalAttrs (grant != null) {
          gpu-render = {
            type = "unix-char";
            inherit (grant) source path;
            # The guest starts without the node; Incus adds it when it appears.
            required = "false";
            uid = "0";
            gid = toString fleetGroups.gpu-render.gid;
            mode = "0660";
          };
        };
        characterDevices = lib.attrNames (
          lib.filterAttrs (
            _: entry:
            builtins.elem (entry.type or null) [
              "gpu"
              "unix-char"
            ]
          ) cfg.devices
        );
        baseDeviceNames = builtins.attrNames cfg.devices;
        reservedCollisions = lib.filter (name: builtins.elem name baseDeviceNames) reservedDeviceNames;
        invalidRetainedIds = lib.filter (
          name:
          let
            entry = cfg.retainedPaths.${name};
          in
          entry.uid >= cfg.idmapSize || entry.gid >= cfg.idmapSize
        ) retainedNames;

        # Crossing storage capabilities. A declared capability keeps its fleet
        # GID on both sides of the boundary: its number is mapped identically,
        # which turns the guest's ordinary contiguous GID shift into that range
        # minus one hole per capability. The host authorization, the project
        # range, and the map the lifecycle tool expects all derive from this one
        # set, so a capability cannot be half-declared.
        groupRegistry = fleetGroups;
        capabilityEntries = map (name: {
          inherit name;
          group = groupRegistry.${name} or null;
        }) cfg.storageCapabilities;
        unknownCapabilities = map (entry: entry.name) (
          builtins.filter (entry: entry.group == null) capabilityEntries
        );
        invalidCapabilities = map (entry: entry.name) (
          builtins.filter (
            entry:
            entry.group != null
            && (
              (entry.group.gid or null) == null
              || !(builtins.elem "posix" (entry.group.labels or [ ]))
              || entry.group.gid < 1
              || entry.group.gid >= cfg.idmapSize
            )
          ) capabilityEntries
        );
        capabilityGids = lib.sort builtins.lessThan (
          map (entry: entry.group.gid) (builtins.filter (entry: entry.group != null) capabilityEntries)
        );
        capabilityGidsUnique = capabilityGids == lib.unique capabilityGids;
        capabilityNamesUnique = cfg.storageCapabilities == lib.unique cfg.storageCapabilities;
        idmapPlan = idmap.plan {
          inherit (cfg) idmapBase idmapSize;
          inherit capabilityGids;
        };
        instanceConfig =
          assert lib.assertMsg (unknownCapabilities == [ ])
            "Declared storage capabilities are not fleet groups: ${lib.concatStringsSep ", " unknownCapabilities}";
          assert lib.assertMsg (invalidCapabilities == [ ])
            "Storage capabilities must be POSIX groups with a GID between 1 and idmapSize: ${lib.concatStringsSep ", " invalidCapabilities}";
          assert lib.assertMsg capabilityNamesUnique "Storage capability names must be unique.";
          assert lib.assertMsg capabilityGidsUnique "Storage capabilities resolve to the same GID.";
          assert lib.assertMsg (
            !(cfg.instanceConfig ? "raw.idmap")
          ) "raw.idmap is derived from storageCapabilities and must not be declared directly on the instance";
          (lib.optionalAttrs isContainer {
            "limits.processes" = "8192";
            "security.idmap.isolated" = "true";
            "security.nesting" = "true";
            "security.privileged" = "false";
          })
          // (lib.optionalAttrs (!isContainer) {
            "agent.nic_config" = "true";
            # The upstream NixOS EFI image does not carry a Secure Boot chain.
            "security.secureboot" = "false";
          })
          // cfg.instanceConfig
          // lib.optionalAttrs (capabilityGids != [ ]) { "raw.idmap" = idmapPlan.rawIdmap; };
        # A VM may attach only its managed root through the profile. In
        # particular, do not expose the host's credential staging directories.
        profileDevices =
          if isContainer then
            cfg.devices
          else
            lib.filterAttrs (_: entry: (entry.type or null) != "disk" || !(entry ? source)) cfg.devices;
        vmShares = lib.filterAttrs (
          name: entry: name != "identity" && (entry.type or null) == "disk" && entry ? source
        ) cfg.devices;
        baseDevices = lib.mapAttrs (_: entry: removeAttrs entry [ "requiredPath" ]) profileDevices;
        requiredDeviceEntries = lib.filterAttrs (
          _: entry:
          (entry.type or null) == "disk"
          && (entry.required or "false") == "true"
          && (entry.source or null) != null
          && (entry.source or null) != cfg.identityPath
        ) profileDevices;
        missingRequiredPathMetadata = lib.attrNames (
          lib.filterAttrs (_: entry: (entry.requiredPath or null) == null) requiredDeviceEntries
        );
        deviceRequiredPaths = lib.mapAttrsToList (_: entry: {
          path = entry.source;
          inherit (entry.requiredPath)
            uid
            gid
            mode
            readOnly
            ;
        }) requiredDeviceEntries;
        deviceDiskPaths = lib.filter (path: path != null) (
          lib.mapAttrsToList (
            _: entry: if (entry.type or null) == "disk" then entry.source or null else null
          ) profileDevices
        );
        devices =
          assert lib.assertMsg (
            if isContainer then cfg.vmState == null else cfg.vmState != null && stateGuestPath == "/srv/state"
          ) "Compute VMs require vmState at /srv/state; containers use the host state directory instead.";
          assert lib.assertMsg (
            isContainer || grant == null
          ) "Compute VM accelerator delivery is not qualified; remove the accelerator grant for a VM.";
          assert lib.assertMsg (
            reservedCollisions == [ ]
          ) "Incus device map uses reserved names: ${lib.concatStringsSep ", " reservedCollisions}";
          assert lib.assertMsg (characterDevices == [ ])
            "Only the accelerator grant adds character or GPU devices: ${lib.concatStringsSep ", " characterDevices}";
          assert lib.assertMsg (
            invalidRetainedIds == [ ]
          ) "Retained path IDs must be below idmapSize: ${lib.concatStringsSep ", " invalidRetainedIds}";
          assert lib.assertMsg (missingRequiredPathMetadata == [ ])
            "Required source-backed disk devices need requiredPath metadata: ${lib.concatStringsSep ", " missingRequiredPathMetadata}";
          assert lib.assertMsg (misplacedRetained == [ ])
            "Retained paths must be ${cfg.stateRoot}/<name> on the host and ${stateGuestPath}/<name> in the guest: ${lib.concatStringsSep ", " misplacedRetained}";
          assert lib.assertMsg (readOnlyRetained == [ ])
            "Retained paths share one writable state root; a read-only source needs its own attachment: ${lib.concatStringsSep ", " readOnlyRetained}";
          baseDevices
          // grantDevices
          // lib.optionalAttrs isContainer {
            state = {
              type = "disk";
              source = cfg.stateRoot;
              path = stateGuestPath;
              propagation = "rprivate";
              readonly = "false";
              required = "true";
            };
            secrets = {
              type = "disk";
              source = secretPath;
              path = "/srv/secrets";
              readonly = "true";
              required = "true";
            };
          };
        projectConfig = {
          ${adoptionOwnerKey} = "${host.name}/${cfg.instance}";
          "features.images" = "true";
          "features.networks" = "false";
          ${if isContainer then null else "features.storage.volumes"} = "true";
          restricted = "true";
          "restricted.containers.interception" = "block";
          "restricted.containers.lowlevel" = "block";
          ${if capabilityGids == [ ] then null else "restricted.idmap.gid"} =
            idmapPlan.permittedHostGidRanges;
          "restricted.containers.nesting" = "allow";
          "restricted.containers.privilege" = "isolated";
          "restricted.devices.disk" = if isContainer then "allow" else "managed";
          ${if isContainer then "restricted.devices.disk.paths" else null} = lib.concatStringsSep "," (
            lib.unique (
              [
                cfg.stateRoot
                cfg.identityPath
              ]
              ++ deviceDiskPaths
              ++ [ secretPath ]
            )
          );
          "restricted.devices.gpu" = "block";
          "restricted.devices.infiniband" = "block";
          "restricted.devices.nic" = "managed";
          "restricted.devices.pci" = "block";
          "restricted.devices.proxy" = "block";
          "restricted.devices.unix-block" = "block";
          # Incus then admits any character device. The device assertion and
          # the adoption gate keep the granted render node the only one.
          "restricted.devices.unix-char" = if grant != null then "allow" else "block";
          "restricted.devices.unix-hotplug" = "block";
          "restricted.devices.usb" = "block";
          "restricted.networks.access" = cfg.network;
        };
        identityAge = inputs.self + "/.secrets/hosts/${cfg.instance}/runtime_host_key.age";
        identityPub = inputs.self + "/.secrets/hosts/${cfg.instance}/runtime_host_key.pub";
        hasIdentity = builtins.pathExists identityAge && builtins.pathExists identityPub;
        publicKey =
          if builtins.pathExists identityPub then lib.trim (builtins.readFile identityPub) else null;
        publicKeyFile = pkgs.writeText "${cfg.instance}-public-key" (
          if publicKey == null then "" else publicKey
        );
        poolPath = "/var/lib/incus-storage-pools/${cfg.pool}";
        networkConfig = {
          "ipv4.address" = "10.210.0.1/24";
          "ipv4.dhcp" = "true";
          "ipv4.dhcp.ranges" = "${cfg.address}-${cfg.address}";
          "ipv4.nat" = "true";
          "ipv6.address" = "none";
        };
        preseed = {
          projects = [
            {
              name = cfg.project;
              config = projectConfig;
            }
          ];
          storage_pools = [
            {
              name = cfg.pool;
              driver = "dir";
              config.source = poolPath;
            }
          ];
          networks = [
            {
              # Incus managed bridges live in the default network project.
              project = "default";
              name = cfg.network;
              type = "bridge";
              config = networkConfig;
            }
          ];
          profiles = [
            {
              project = cfg.project;
              name = cfg.profile;
              description = "Unprivileged private compute envelope";
              config = instanceConfig;
              inherit devices;
            }
          ];
        };
        lockedPreseed = pkgs.writeShellScript "locked-compute-preseed" ''
          set -eu
          umask 077
          export INCUS_SOCKET=/var/lib/incus/unix.socket
          exec 9>${lib.escapeShellArg lifecycleLock}
          # Activation restarts compute-stage-secrets beside this unit; it
          # holds the lock for seconds. A lifecycle operation holds it longer.
          if ! ${pkgs.util-linux}/bin/flock -w 120 9; then
            echo "compute lifecycle lock is held; refusing preseed before mutation." >&2
            exit 1
          fi
          result="$(${computeRuntime}/bin/compute-guest --spec /etc/homelab/compute.json --lock-fd 9 adopt)"
          echo "$result; applying native preseed."
          ${config.systemd.services.incus-preseed.script}
        '';

        requiredPaths =
          lib.optional isContainer {
            path = cfg.stateRoot;
            uid = idmapPlan.hostUid 0;
            gid = idmapPlan.hostGid 0;
            mode = "0755";
            readOnly = false;
          }
          ++ [
            {
              path = cfg.identityPath;
              uid = idmapPlan.hostUid 0;
              gid = idmapPlan.hostGid 0;
              mode = "0700";
              readOnly = false;
            }
            {
              path = secretPath;
              uid = idmapPlan.hostUid 0;
              gid = idmapPlan.hostGid 0;
              mode = "0700";
              readOnly = true;
              fsType = "tmpfs";
            }
          ]
          ++ deviceRequiredPaths;
        descriptor =
          lib.optionalAttrs (!isContainer) {
            inherit (cfg) vmState;
            inherit secretPath;
          }
          // {
            inherit
              publicKey
              projectConfig
              poolPath
              networkConfig
              requiredPaths
              devices
              ;
            inherit (cfg)
              project
              instance
              profile
              pool
              network
              address
              idmapBase
              idmapSize
              retainedPaths
              identityPath
              backend
              ;
            # Generation and input formatting happen before the guest receives the Secret.
            runtimeSecrets = lib.mapAttrs (_: entry: {
              inherit (entry)
                namespace
                name
                key
                type
                ;
            }) cfg.runtimeSecrets;
            # The profile is rendered from the effective config, so the descriptor
            # must carry that same value or the adoption gate compares the desired
            # envelope against something the same evaluation never produced.
            config = instanceConfig;
            baseConfig = cfg.instanceConfig;
            inherit capabilityGids;
            idmap = {
              inherit (idmapPlan) uid gid;
            };
          };
      in
      {
        environment.systemPackages = [ computeRuntime ];
        # Replace the Incus module's billion-ID default, rather than appending
        # a second range that the daemon would not use for its first allocation.
        users.users.root = {
          subUidRanges = lib.mkForce idmapPlan.subordinateUidRanges;
          subGidRanges = lib.mkForce idmapPlan.subordinateGidRanges;
        };
        virtualisation.incus.preseed = preseed;
        # Keep the read-only adoption check and any native preseed in one
        # lifecycle lock; a conflict therefore aborts before preseed mutation.
        systemd.services.incus-preseed.serviceConfig.ExecStart = lib.mkForce lockedPreseed;

        systemd.tmpfiles.rules = lib.optional isContainer "d ${persistentStateRoot} 0755 ${toString (idmapPlan.hostUid 0)} ${toString (idmapPlan.hostGid 0)} -";
        # A tmpfiles rule would also write the marker onto the root filesystem
        # whenever /persist is not mounted.
        systemd.services.compute-state-marker = lib.mkIf isContainer {
          description = "Mark the persistent compute state root";
          wantedBy = [ "multi-user.target" ];
          after = [ "systemd-tmpfiles-setup.service" ];
          unitConfig.ConditionPathIsMountPoint = lib.mkIf hasImpermanence "/persist";
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            set -eu
            marker=${persistentStateRoot}/${cfg.stateMarker}
            if [ ! -e "$marker" ]; then
              printf '%s\n' ${cfg.instance} > "$marker.new"
              chmod 0444 "$marker.new"
              mv -T "$marker.new" "$marker"
            fi
          '';
        };

        environment.etc."homelab/compute.json" = {
          mode = "0444";
          text = builtins.toJSON descriptor + "\n";
        };

        secretRequests."${cfg.instance}-host-key" = {
          provider = "agenix";
          ageFile = identityAge;
          mode = "0400";
          restartUnits = [ "compute-stage-identity.service" ];
          generator.script = "ssh-key";
        };
        systemd.services.compute-stage-identity = {
          description = "Stage the declared compute SSH identity";
          wantedBy = lib.optional hasIdentity "multi-user.target";
          before = [ "incus.service" ];
          path = [
            pkgs.coreutils
            pkgs.util-linux
            pkgs.openssh
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            Restart = "on-failure";
            RestartSec = "15s";
            UMask = "0077";
          };
          script = ''
            set -eu
            exec 9>${lib.escapeShellArg lifecycleLock}
            # A failed or timed-out lock attempt would release Incus before the retry.
            flock 9
            test -s ${publicKeyFile}
            key=/run/agenix/${cfg.instance}-host-key
            actual="$(ssh-keygen -y -f "$key" | cut -d ' ' -f 1-2)"
            expected="$(cut -d ' ' -f 1-2 ${publicKeyFile})"
            test "$actual" = "$expected"
            install -m 0400 -o ${toString cfg.idmapBase} -g ${toString cfg.idmapBase} "$key" ${cfg.identityPath}/.key-new
            install -m 0444 -o ${toString cfg.idmapBase} -g ${toString cfg.idmapBase} ${publicKeyFile} ${cfg.identityPath}/.pub-new
            mv -T ${cfg.identityPath}/.key-new ${cfg.identityPath}/ssh_host_ed25519_key
            mv -T ${cfg.identityPath}/.pub-new ${cfg.identityPath}/ssh_host_ed25519_key.pub
          '';
        };

        # Native nftables bridge rules own L2 filtering. A second br_netfilter
        # pass through inet conntrack invalidates DHCP packets before host input.
        boot.kernel.sysctl = {
          "net.bridge.bridge-nf-call-iptables" = 0;
          "net.bridge.bridge-nf-call-ip6tables" = 0;
          "net.bridge.bridge-nf-call-arptables" = 0;
        };

        # Incus 7.4 supports NIC ACLs, but its preseed API has no ACL object
        # field. Keep the host boundary declarative until a native ACL owner is
        # available; this catches routed and same-bridge ingress early.
        networking.nftables.tables."homelab-compute-boundary" = {
          family = "inet";
          content = ''
            chain forward {
              type filter hook forward priority -50; policy accept;
              oifname "${cfg.network}" ct state { established, related } accept
              ${lib.optionalString directIngress ''
                oifname "${cfg.network}" ip daddr ${cfg.address} tcp dport ${toString ingressNodePort} accept
              ''}
              oifname "${cfg.network}" drop
            }
          '';
        };

        networking.nftables.tables."homelab-compute-bridge-boundary" = {
          family = "bridge";
          content = ''
            chain forward {
              type filter hook forward priority -50; policy accept;
              # Incus names the ports. Match their dedicated bridge and allow
              # address resolution in both directions before filtering traffic.
              meta obrname "${cfg.network}" arp operation { request, reply } accept
              meta obrname "${cfg.network}" ct state { established, related } accept
              ${lib.optionalString directIngress ''
                meta obrname "${cfg.network}" ip daddr ${cfg.address} tcp dport ${toString ingressNodePort} accept
              ''}
              meta obrname "${cfg.network}" drop
            }
          '';
        };

        networking.nftables.tables."homelab-compute-ingress" = lib.mkIf directIngress {
          family = "inet";
          content = ''
            chain ingress {
              type nat hook prerouting priority dstnat; policy accept;
              iifname { ${
                lib.concatMapStringsSep ", " (name: ''"${name}"'') ingressInterfaces
              } } tcp dport 443 dnat ip to ${cfg.address}:${toString ingressNodePort}
            }
          '';
        };

        # Forwarding is required for the DNAT path; Incus also enables it at
        # runtime for the NAT'd bridge, this declaration keeps the invariant
        # visible and independent of Incus internals.
        boot.kernel.sysctl."net.ipv4.ip_forward" = lib.mkIf directIngress 1;

        assertions = [
          {
            assertion = isContainer || (vmShares == { } && capabilityGids == [ ]);
            message = "Cannot activate ${cfg.instance} as a VM: host filesystem shares and media ID maps are not qualified in the restricted Incus project.";
          }
          {
            assertion = !directIngress || builtins.length ingressLanInterfaces == 1;
            message = "direct cluster ingress requires exactly one LAN interface carrying a default gateway on host ${host.name}";
          }
        ];
      };
  };
}
