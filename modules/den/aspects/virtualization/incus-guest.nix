{
  den,
  config,
  inputs,
  lib,
  ...
}:
let
  clusterHosts = map (
    cluster: config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute
  ) (lib.attrValues config.den.clusters);
in
{
  den.aspects.virtualization.provides.incus-guest = {
    provides = {
      container = {
        includes = [ den.aspects.virtualization.incus-guest ];
        # system.build.images.lxc imports the native container module in its
        # image configuration, without adding image-only options to the node.
        nixos.boot.isContainer = true;
      };
      virtual-machine = {
        includes = [ den.aspects.virtualization.incus-guest ];
        nixos = {
          imports = [
            (inputs.nixpkgs + "/nixos/modules/virtualisation/incus-virtual-machine.nix")
          ];
          boot.isContainer = false;
          # Only metadata uses image.filePath. Incus converts repart's
          # intermediate .raw disk to a separate .qcow2 named by baseName.
          image.extension = lib.mkForce "tar.xz";
        };
      };
    };

    nixos =
      {
        host,
        config,
        lib,
        pkgs,
        ...
      }:
      let
        platforms = den.aspects.virtualization.incus-guest.provides;
        selected = builtins.filter (name: host.hasAspect platforms.${name}) [
          "container"
          "virtual-machine"
        ];
        backend =
          assert lib.assertMsg (
            builtins.length selected == 1
          ) "Incus guests must select exactly one container or virtual-machine platform aspect.";
          builtins.head selected;
        isContainer = backend == "container";
        vmState =
          let
            owners = lib.filter (compute: compute.instance == host.name) clusterHosts;
          in
          assert lib.assertMsg (builtins.length owners == 1) "Expected one compute owner for ${host.name}.";
          (builtins.head owners).vmState;
        staging = {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [
            "mode=0700"
            "nodev"
            "nosuid"
            "noexec"
          ];
        };
        rootfs = config.system.build.images.lxc;
        metadata =
          if isContainer then config.system.build.images."lxc-metadata" else config.system.build.metadata;
        rootfsPath =
          if isContainer then
            "${rootfs.override { compressCommand = "pixz -0 -t"; }}/${rootfs.passthru.filePath}"
          else
            "${config.system.build.repartImage}/${config.image.baseName}.qcow2";
        metadataPath =
          if isContainer then
            "${metadata}/${metadata.passthru.filePath}"
          else
            "${metadata}/${config.image.filePath}";
      in
      {
        assertions = [
          {
            assertion = config.boot.isContainer == isContainer;
            message = "Incus guest boot mode must match its selected platform aspect.";
          }
        ];
        hardware.enableAllHardware = false;
        # The native Incus VM image otherwise permits an empty root console password.
        users.users.root.initialHashedPassword = lib.mkIf (!isContainer) (lib.mkForce "!");
        networking.useHostResolvConf = false;

        fileSystems = lib.mkIf (!isContainer) {
          "/srv/identity" = staging;
          "/srv/secrets" = staging;
        };
        systemd.services.incus-agent = lib.mkIf (!isContainer) {
          unitConfig.RequiresMountsFor = "/srv/identity /srv/secrets";
        };
        systemd.services.kubernetes-runtime-secrets.unitConfig.RequiresMountsFor = lib.mkIf (
          !isContainer
        ) "/srv/secrets";

        # Keep the bare mount point empty and immutable, including on boots
        # without the volume. Never change permissions on a mounted payload.
        systemd.services.compute-state-guard = lib.mkIf (!isContainer) {
          requiredBy = [ "k3s.service" ];
          before = [ "k3s.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          path = [
            pkgs.e2fsprogs
            pkgs.util-linux
          ];
          script = ''
            set -eu
            test ! -L /srv/state
            mkdir -p /srv/state
            if mountpoint -q /srv/state; then exit 1; fi
            contents="$(ls -A /srv/state)"
            test -z "$contents"
            chattr +i /srv/state
          '';
        };
        # Let the bounded mount attempt finish, but keep K3s available for recovery.
        systemd.services.k3s.after = lib.optionals (!isContainer && vmState != null) [
          "srv-state.mount"
        ];
        systemd.mounts = lib.optionals (!isContainer && vmState != null) [
          {
            what = "/dev/disk/by-uuid/${vmState.filesystemUUID}";
            where = "/srv/state";
            type = "ext4";
            options = "nofail,nodev,nosuid";
            wantedBy = [ "multi-user.target" ];
            requires = [ "compute-state-guard.service" ];
            after = [ "compute-state-guard.service" ];
            unitConfig.JobTimeoutSec = "20s";
          }
        ];

        services.openssh = {
          enable = true;
          startWhenNeeded = false;
          generateHostKeys = false;
          hostKeys = [
            {
              path = "/srv/identity/ssh_host_ed25519_key";
              type = "ed25519";
            }
          ];
          settings = {
            PermitRootLogin = "no";
            PasswordAuthentication = false;
            KbdInteractiveAuthentication = false;
          };
        };

        # The VM agent receives the pair before the manager starts sshd.
        # Check it again on every start, including after a rotation.
        systemd.services.sshd.wantedBy = lib.mkIf (!isContainer) (lib.mkForce [ ]);
        systemd.services.compute-ssh-host-key-check = {
          description = "Verify the staged compute guest SSH identity";
          requiredBy = [ "sshd.service" ];
          before = [ "sshd.service" ];
          unitConfig.RequiresMountsFor = lib.mkIf (!isContainer) "/srv/identity";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = pkgs.writeShellScript "verify-compute-ssh-host-key" ''
              set -euo pipefail
              private=/srv/identity/ssh_host_ed25519_key
              public=/srv/identity/ssh_host_ed25519_key.pub
              test -s "$private"
              test -s "$public"
              actual="$(${pkgs.openssh}/bin/ssh-keygen -y -f "$private" | ${pkgs.coreutils}/bin/cut -d ' ' -f 1-2)"
              declared="$(${pkgs.coreutils}/bin/cut -d ' ' -f 1-2 "$public")"
              test "$actual" = "$declared"
            '';
          };
        };

        # The immutable image carries its platform, checked before deletion.
        system.build.computeBundle =
          assert lib.assertMsg (
            config.boot.isContainer == isContainer
          ) "Incus guest boot mode must match its selected platform aspect.";
          pkgs.linkFarm "${host.name}-bundle" (
            [
              {
                name = "backend";
                path = pkgs.writeText "compute-backend" backend;
              }
              {
                name = "metadata.tar.xz";
                path = metadataPath;
              }
              {
                name = if isContainer then "rootfs.tar.xz" else "rootfs.qcow2";
                path = rootfsPath;
              }
              {
                name = "system";
                path =
                  if isContainer then rootfs.passthru.config.system.build.toplevel else config.system.build.toplevel;
              }
            ]
            ++ lib.optional (!isContainer) {
              name = "vm-state.json";
              path = pkgs.writeText "compute-vm-state" (builtins.toJSON vmState);
            }
          );
      };
  };
}
