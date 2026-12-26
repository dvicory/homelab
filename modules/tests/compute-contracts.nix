{
  config,
  den,
  extendModules,
  inputs,
  lib,
  self,
  ...
}:
let
  host = self.nixosConfigurations.hvn-hyp1.config;
  guest = self.nixosConfigurations.compute-1.config;
  tcpOnlyOn =
    firewall: interface: port:
    let
      admits =
        rules:
        builtins.elem port rules.allowedTCPPorts
        || builtins.any (range: range.from <= port && port <= range.to) rules.allowedTCPPortRanges;
    in
    firewall.enable
    && admits firewall.interfaces.${interface}
    && !(admits firewall)
    && builtins.all (name: name == interface || !(admits firewall.interfaces.${name})) (
      builtins.attrNames firewall.interfaces
    );
  hostEntity = config.den.hosts.x86_64-linux.hvn-hyp1;
  compute = hostEntity.settings.virtualization.compute;
  # The host's compute aspect and typed settings, evaluated with changed declarations.
  computeDefinition =
    (import ../den/aspects/virtualization/compute.nix {
      inherit
        den
        lib
        inputs
        config
        ;
    }).den.aspects.virtualization.compute;
  computeAspect = computeDefinition.nixos;
  rejectedSettings =
    change:
    let
      evaluate =
        overrides:
        (lib.evalModules {
          modules = [
            {
              imports = computeDefinition.settings.imports;
              options = removeAttrs computeDefinition.settings [ "imports" ];
            }
            {
              config = {
                inherit (compute) instance;
              }
              // overrides;
            }
          ];
        }).config.backend;
    in
    builtins.deepSeq (evaluate { }) (!(builtins.tryEval (evaluate change)).success);
  evaluateWith =
    change:
    computeAspect {
      host = hostEntity // {
        settings = hostEntity.settings // {
          virtualization = hostEntity.settings.virtualization // {
            compute = change compute;
          };
        };
      };
      config = host;
      inherit lib;
      inherit (self.nixosConfigurations.hvn-hyp1) pkgs;
    };
  rejected =
    change:
    !(builtins.tryEval (builtins.deepSeq (evaluateWith change).virtualisation.incus.preseed true))
    .success;
  withDevice =
    name: device: current:
    current
    // {
      devices = current.devices // {
        ${name} = device;
      };
    };
  ungranted =
    builtins.fromJSON
      (evaluateWith (current: current // { accelerator = null; }))
      .environment.etc."homelab/compute.json".text;
  preseed = host.virtualisation.incus.preseed;
  project = (lib.findFirst (p: p.name == compute.project) null preseed.projects).config;
  profile = lib.findFirst (
    p: p.name == compute.profile && p.project == compute.project
  ) null preseed.profiles;
  devices = profile.devices;
  baseDiskPaths = lib.filter (path: path != null) (
    lib.mapAttrsToList (
      _: entry: if (entry.type or null) == "disk" then entry.source or null else null
    ) compute.devices
  );
  descriptor = builtins.fromJSON host.environment.etc."homelab/compute.json".text;
  expectedDeviceNames = lib.sort builtins.lessThan (
    builtins.attrNames compute.devices
    ++ [
      "secrets"
      "state"
    ]
    ++ lib.optional (compute.accelerator != null) "gpu-render"
  );
  owners = builtins.attrNames (
    lib.filterAttrs (
      _: configuration: configuration.config.environment.etc ? "homelab/compute.json"
    ) self.nixosConfigurations
  );
  assertions = {
    intended-host-owns-compute = owners == [ "hvn-hyp1" ];
    backend-is-not-an-independent-host-choice = rejectedSettings { backend = compute.backend; };
    undeclared-guest-is-rejected = rejectedSettings { instance = "undeclared-compute-guest"; };
    vm-bundle-has-importable-metadata =
      let
        fixture = extendModules {
          modules = [
            ({ den, ... }: {
              den.hosts.x86_64-linux = {
                ${compute.instance}.aspect = lib.mkForce {
                  includes = [
                    den.aspects.${compute.instance}
                    den.aspects.virtualization.incus-guest.provides.virtual-machine
                  ];
                };
                hvn-hyp1.settings.virtualization.compute.accelerator = lib.mkForce null;
              };
            })
          ];
        };
        vm = fixture.config.flake.nixosConfigurations.${compute.instance}.config;
      in
      builtins.seq vm.system.build.computeBundle.drvPath (
        !vm.boot.isContainer && lib.hasSuffix ".tar.xz" vm.image.filePath
      );
    unmapped-vm-host-is-rejected =
      let
        vm = evaluateWith (
          current:
          current
          // {
            backend = "virtual-machine";
            accelerator = null;
          }
        );
      in
      builtins.any (check: !check.assertion) vm.assertions;
    mismatched-guest-boot-mode-is-rejected = builtins.deepSeq guest.system.build.computeBundle.drvPath (
      !(builtins.tryEval (
        (self.nixosConfigurations.compute-1.extendModules {
          modules = [ { boot.isContainer = lib.mkForce (!guest.boot.isContainer); } ];
        }).config.system.build.computeBundle.drvPath
      )).success
    );
    unprivileged-confinement =
      project.restricted == "true"
      && project."restricted.containers.lowlevel" == "block"
      && project."restricted.containers.interception" == "block"
      && project."restricted.containers.privilege" == "isolated"
      && profile.config."security.privileged" == "false"
      && profile.config."security.idmap.isolated" == "true"
      && profile.config."security.guestapi" == "false"
      &&
        lib.filter (name: lib.hasPrefix "raw." name) (builtins.attrNames profile.config) == [ "raw.idmap" ];
    fixed-nonroot-translation =
      # UID remains one contiguous subordinate range.
      descriptor.idmap.uid == [
        {
          nsid = 0;
          hostid = compute.idmapBase;
          range = compute.idmapSize;
        }
      ]
      # GID covers the whole guest range, interrupted only by declared capabilities
      && (builtins.foldl' (total: row: total + row.range) 0 descriptor.idmap.gid) == compute.idmapSize
      &&
        builtins.length (
          builtins.filter (row: row.nsid == row.hostid && row.range == 1) descriptor.idmap.gid
        ) == builtins.length descriptor.capabilityGids
      # every declared capability is identity-mapped
      && builtins.all (
        gid:
        builtins.elem {
          nsid = gid;
          hostid = gid;
          range = 1;
        } descriptor.idmap.gid
      ) descriptor.capabilityGids
      && !(project ? "restricted.idmap.uid")
      && project."restricted.idmap.gid" == lib.concatMapStringsSep "," toString descriptor.capabilityGids
      &&
        profile.config."raw.idmap"
        == lib.concatMapStringsSep "\n" (g: "gid ${toString g} ${toString g}") descriptor.capabilityGids
      &&
        host.users.users.root.subUidRanges == [
          {
            startUid = compute.idmapBase - 65536;
            count = 131072;
          }
        ]
      &&
        builtins.head host.users.users.root.subGidRanges == {
          startGid = compute.idmapBase - 65536;
          count = 131072;
        }
      # host authorization for each capability is one narrow ID, not a band
      && builtins.all (
        gid:
        builtins.elem {
          startGid = gid;
          count = 1;
        } host.users.users.root.subGidRanges
      ) descriptor.capabilityGids;
    no-management-device-exposure =
      lib.sort builtins.lessThan (builtins.attrNames devices) == expectedDeviceNames
      && builtins.all (
        d:
        builtins.elem d.type [
          "disk"
          "nic"
        ]
      ) (builtins.attrValues (removeAttrs devices [ "gpu-render" ]))
      && devices.root.pool == compute.pool
      && devices.identity.source == compute.identityPath
      && devices.identity.readonly == "true"
      && devices.eth0.network == compute.network
      && project."restricted.devices.nic" == "managed"
      && !(devices.eth0 ? host_name)
      &&
        project."restricted.devices.disk.paths" == lib.concatStringsSep "," (
          lib.unique (
            [
              compute.stateRoot
              compute.identityPath
            ]
            ++ baseDiskPaths
            ++ [ "/run/homelab-compute/secrets" ]
          )
        )
      && builtins.all (kind: project."restricted.devices.${kind}" == "block") [
        "gpu"
        "infiniband"
        "pci"
        "proxy"
        "unix-block"
        "unix-hotplug"
        "usb"
      ]
      &&
        project."restricted.devices.unix-char"
        == (if compute.accelerator != null then "allow" else "block");
    # gpu-render never enters the guest's ID map.
    accelerator-grant-leaves-id-map =
      descriptor.config."raw.idmap" == ungranted.config."raw.idmap"
      && descriptor.idmap == ungranted.idmap
      && project."restricted.idmap.gid" == ungranted.projectConfig."restricted.idmap.gid"
      && removeAttrs descriptor.devices [ "gpu-render" ] == ungranted.devices;
    character-devices-only-through-the-grant =
      !(rejected (current: current))
      && rejected (
        withDevice "kvm" {
          type = "unix-char";
          source = "/dev/kvm";
          path = "/dev/kvm";
        }
      )
      && rejected (
        withDevice "gpu" {
          type = "gpu";
          gputype = "physical";
        }
      );
    workload-state-outside-envelope =
      let
        allowed = lib.splitString "," project."restricted.devices.disk.paths";
        sources = lib.filter (source: source != null) (
          map (device: device.source or null) (builtins.attrValues devices)
        );
        retained = map (entry: entry.path) (builtins.attrValues compute.retainedPaths);
      in
      retained != [ ]
      && builtins.all (path: !(builtins.elem path allowed) && !(builtins.elem path sources)) retained
      && devices.state.source == compute.stateRoot
      && devices.state.required == "true";
    optional-media-device =
      let
        media = devices.media or null;
      in
      media == null
      || (
        (media.required or "true") == "false"
        && builtins.all (entry: entry.path != media.source) descriptor.requiredPaths
      );
    no-guest-secret-inputs =
      (guest.secretRequests or { }) == { }
      && (guest.age.secrets or { }) == { }
      && (guest.age.identityPaths or [ ]) == [ ];
    no-broad-network-trust =
      host.networking.firewall.enable
      && host.networking.nftables.enable
      && builtins.all (interface: !(builtins.elem interface host.networking.firewall.trustedInterfaces)) (
        [
          compute.network
          host.services.tailscale.interfaceName
          "*"
          "all"
        ]
        ++ builtins.attrNames config.den.hosts.x86_64-linux.hvn-hyp1.networking.interfaces
      );
    incus-tailnet-only =
      host.services.tailscale.enable
      && tcpOnlyOn host.networking.firewall host.services.tailscale.interfaceName 8443;
    tailscale-transport-present = builtins.elem host.services.tailscale.port host.networking.firewall.allowedUDPPorts;
    independent-ssh-recovery =
      host.services.openssh.enable
      && host.users.users.root.openssh.authorizedKeys.keys != [ ]
      && builtins.elem 22 host.networking.firewall.allowedTCPPorts;
    bridge-service-ports-present =
      builtins.elem 53 host.networking.firewall.interfaces.${compute.network}.allowedTCPPorts
      &&
        builtins.all
          (port: builtins.elem port host.networking.firewall.interfaces.${compute.network}.allowedUDPPorts)
          [
            53
            67
          ];
    # The namespace fixture exercises host filtering, not the guest firewall.
    kubelet-pod-bridge-only =
      tcpOnlyOn guest.networking.firewall "cni0" 10250
      && !(builtins.elem "eth0" guest.networking.firewall.trustedInterfaces);
    household-direct-ingress-ports =
      let
        ingress = config.den.clusters.prod-home.ingress;
      in
      ingress.public == null
      && tcpOnlyOn guest.networking.firewall "eth0" ingress.nodePort
      && !(builtins.elem ingress.nodePort host.networking.firewall.allowedTCPPorts)
      && !(builtins.elem 443 host.networking.firewall.allowedTCPPorts)
      && !(builtins.elem 80 host.networking.firewall.allowedTCPPorts)
      && !(builtins.elem 6443 host.networking.firewall.allowedTCPPorts);
    public-receiver-is-guest-only =
      let
        public = {
          nodePort = 30444;
          originAddress = "100.64.0.1";
          peerAddress = "100.64.0.2";
          peerIPv6Address = "fd7a:115c:a1e0::2";
        };
        fixture = extendModules {
          modules = [ { den.clusters.prod-home.ingress.public = lib.mkForce public; } ];
        };
        machines = fixture.config.flake.nixosConfigurations;
        origin = machines.${compute.instance}.config;
        hypervisor = machines.hvn-hyp1.config;
        tailnet = origin.services.tailscale;
        envelope = builtins.fromJSON hypervisor.environment.etc."homelab/compute.json".text;
        mappedRoot = toString compute.idmapBase;
      in
      tailnet.enable
      && tailnet.package.drvPath == hypervisor.services.tailscale.package.drvPath
      && tailnet.authKeyFile == "/srv/secrets/tailscale-auth-key"
      && !(builtins.elem tailnet.interfaceName origin.networking.firewall.trustedInterfaces)
      && tcpOnlyOn origin.networking.firewall tailnet.interfaceName public.nodePort
      && tcpOnlyOn origin.networking.firewall "eth0" config.den.clusters.prod-home.ingress.nodePort
      &&
        lib.sort builtins.lessThan origin.services.k3s.extraKubeProxyConfig.nodePortAddresses
        == lib.sort builtins.lessThan [
          "${compute.address}/32"
          "${public.originAddress}/32"
        ]
      && envelope.devices.tailscale-state.path == "/var/lib/tailscale"
      && lib.any (
        entry:
        entry.directory == envelope.devices.tailscale-state.source
        && entry.user == mappedRoot
        && entry.group == mappedRoot
        && entry.mode == "0700"
      ) hypervisor.environment.persistence."/persist".directories
      && !(envelope.runtimeSecrets ? tailscale-auth-key)
      && !(hypervisor.networking.nftables.tables ? public-transport)
      && lib.all (machine: machine.systemd.services.nftables.serviceConfig.ExecStop == [ ]) [
        origin
        hypervisor
      ];
    public-transport-disabled-on-fleet =
      config.den.clusters.prod-home.ingress.public == null
      && !guest.services.tailscale.enable
      && !(descriptor.devices ? tailscale-state)
      && !(host.secretRequests ? compute-1-tailscale-auth-key)
      && builtins.all (configuration: !(configuration.config.services.haproxy.enable or false)) (
        builtins.attrValues self.nixosConfigurations
      );
  };
  failures = builtins.attrNames (lib.filterAttrs (_: passed: !passed) assertions);
in
{
  perSystem = { pkgs, ... }: {
    checks.compute-contracts =
      assert lib.assertMsg (
        failures == [ ]
      ) "Compute boundary failures: ${lib.concatStringsSep ", " failures}";
      pkgs.writeText "compute-contracts" "ok\n";
  };
}
