{
  den,
  self,
  lib,
  ...
}:
{
  perSystem =
    { system, ... }:
    {
      verificationRequirements = lib.optionalAttrs (lib.hasSuffix "-linux" system) {
        prepare-luks-storage = "fast";
      };
    };

  den.aspects.disk.luks-storage = {
    settings.disks = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }: {
            options = {
              # Device path that cryptsetup will open. Typically
              # `/dev/disk/by-id/<suffix>` for a whole disk or
              # `/dev/disk/by-id/<suffix>-part1` for a partitioned disk.
              # The path is used verbatim in the crypttab row, so users
              # with non-default layouts (multiple partitions, LVM PVs,
              # ZFS labels) can point at whatever device holds the LUKS
              # header.
              device = lib.mkOption {
                type = lib.types.str;
                example = "/dev/disk/by-id/wwn-0x5000cca27061f6b4-part1";
                description = "Full device path that cryptsetup will open.";
              };
              mapperName = lib.mkOption {
                type = lib.types.str;
                default = "crypt-${name}";
                defaultText = lib.literalExpression ''"crypt-${"\${name}"}"'';
                description = "Device-mapper name (becomes /dev/mapper/<name>).";
              };
              mountpoint = lib.mkOption {
                type = lib.types.str;
                description = "Where to mount the unlocked filesystem.";
              };
              fsType = lib.mkOption {
                # prepare-luks-storage creates and checks only XFS; widen this
                # together with the tool when another filesystem is needed.
                type = lib.types.enum [ "xfs" ];
                default = "xfs";
                description = "Filesystem inside the LUKS2 container. Only XFS is supported.";
              };
              discard = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = ''
                  Pass discards through the LUKS2 mapping. Off by default:
                  spinning disks gain nothing, and discards reveal which blocks
                  are free. Enable per device for solid-state members.
                '';
              };
              mountOptions = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [
                  "defaults"
                  "noatime"
                ];
                description = "Mount options for the unlocked filesystem.";
              };
              # Two-phase provisioning: false (the default) emits only the
              # agenix secret; true adds the crypttab row and fileSystems
              # entry. The disk must be fully realized between the two
              # deploys.
              provisioned = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = ''
                  Set true only after the disk is fully realized: the LUKS2
                  container is formatted, it holds the declared filesystem, and
                  the agenix key file unlocks a keyslot. `prepare-luks-storage
                  format` creates only the container; the filesystem and the
                  agenix keyslot are separate steps.
                '';
              };
            };
          }
        )
      );
      default = { };
      description = "LUKS-encrypted data disks managed by this aspect.";
    };

    nixos =
      {
        host,
        config,
        pkgs,
        lib,
        ...
      }:
      let
        cfg = host.settings.disk.luks-storage.disks or { };
        readyDisks = lib.filterAttrs (_: d: d.provisioned) cfg;
        formatter = pkgs.callPackage (self + "/pkgs/by-name/prepare-luks-storage/package.nix") { };
        # Receipts are bound to the descriptor's bytes, so its text must not
        # change for a disk whose migration is in progress.
        descriptors = lib.mapAttrs (
          name: d:
          pkgs.writeText "luks-storage-${name}-descriptor" ''
            VERSION=1
            DISK_NAME=${name}
            DECLARED_DEVICE=${d.device}
            MAPPER=${d.mapperName}
            KEY_FILE=/run/agenix/luks-${name}-key
            MOUNTPOINT=${d.mountpoint}
            FS_TYPE=${d.fsType}
          ''
        ) cfg;
        formatterWrappers = lib.mapAttrsToList (
          name: descriptor:
          pkgs.writeShellApplication {
            name = "prepare-luks-storage-${name}";
            runtimeInputs = [ formatter ];
            text = ''
              exec ${formatter}/bin/prepare-luks-storage "$@" --descriptor ${lib.escapeShellArg descriptor}
            '';
          }
        ) descriptors;
      in
      lib.mkIf (cfg != { }) {
        environment.systemPackages = formatterWrappers;
        # For disk-specific migration steps that source the tool.
        system.build.luks-storage-descriptors = descriptors;
        secretRequests = lib.mapAttrs' (name: _: {
          name = "luks-${name}-key";
          value = {
            provider = "agenix";
            ageFile = self + "/.secrets/hosts/${host.name}/luks-${name}-key.age";
            mode = "0400";
            # No restartUnits: a changed keyfile applies on the next unlock, and
            # restarting systemd-cryptsetup would close the mounted volume.
            # Generator defined in modules/den/aspects/secrets/_generators.nix
            generator.script = "luks-key";
          };
        }) cfg;

        environment.etc."crypttab".text =
          lib.concatStringsSep "\n" (
            lib.mapAttrsToList (
              name: d:
              lib.concatStringsSep " " [
                d.mapperName
                d.device
                "/run/agenix/luks-${name}-key"
                (lib.concatStringsSep "," ([ "luks" ] ++ lib.optional d.discard "discard" ++ [ "nofail" ]))
              ]
            ) readyDisks
          )
          + "\n";

        fileSystems = lib.mapAttrs' (
          _: d:
          lib.nameValuePair d.mountpoint {
            device = "/dev/mapper/${d.mapperName}";
            fsType = d.fsType;
            options = d.mountOptions ++ [ "nofail" ];
          }
        ) readyDisks;
      };
  };
}
