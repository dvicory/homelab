# Generates docs/storage.md from the evaluated Den storage declarations:
# LUKS data disks, mergerfs pools, and managed storage roots per host.
# Regenerate with `nix run .#write-files`; `nix run .#diff-files` reports
# drift.
{
  config,
  lib,
  ...
}:
let
  hosts = lib.concatLists (
    lib.mapAttrsToList (
      _system: byName: lib.mapAttrsToList (hostName: host: { inherit hostName host; }) byName
    ) config.den.hosts
  );

  hasData =
    entry:
    (entry.host.settings.disk.luks-storage.disks or { }) != { }
    || (entry.host.settings.services.mergerfs.pools or { }) != { }
    || (entry.host.settings.services.storage-roots.roots or { }) != { };

  diskSection =
    host:
    let
      disks = host.settings.disk.luks-storage.disks or { };
      rows = lib.mapAttrsToList (
        name: disk:
        lib.concatStringsSep " | " [
          "| `${name}`"
          "`${disk.device}`"
          "`${disk.mapperName}`"
          "`${disk.mountpoint}`"
          "`${disk.fsType}`"
          (if disk.discard then "yes" else "no")
          "${if disk.provisioned then "yes" else "no"} |"
        ]
      ) disks;
    in
    lib.optionalString (disks != { }) ''
      ### LUKS data disks

      | Disk | Declared device | Mapper | Mountpoint | Filesystem | Discard | Provisioned |
      | --- | --- | --- | --- | --- | --- | --- |
      ${lib.concatStringsSep "\n" rows}

      `Provisioned = no` declares only the wrapper and the agenix key path.
      `yes` adds the crypttab row and the direct mount. Neither value proves
      physical work ran.
    '';

  poolSection =
    host:
    let
      pools = host.settings.services.mergerfs.pools or { };
      poolBlock =
        poolPath: pool:
        let
          rows = lib.imap0 (
            i: branch:
            lib.concatStringsSep " | " [
              "| ${toString (i + 1)}"
              "`${branch.path}`"
              "${if branch.create then "yes" else "no"}"
              "${if branch.required then "yes" else "no"}"
              "${
                if branch.unit != null then
                  "`${branch.unit}`"
                else if branch.fileSystemMount or false then
                  "the `fileSystems` mount of `${
                    if (branch.mountPoint or null) == null then branch.path else branch.mountPoint
                  }`"
                else
                  "none"
              } |"
            ]
          ) pool.branches;
        in
        ''
          Pool `${poolPath}`:

          | # | Branch | Create | Required | Mount unit |
          | --- | --- | --- | --- | --- |
          ${lib.concatStringsSep "\n" rows}
        '';
    in
    lib.optionalString (pools != { }) ''
      ### mergerfs pools

      Branches are listed in declaration order. `Create = no` keeps existing
      content readable but excludes the branch from new writes.
      `Required = yes` makes an unmounted branch refuse the whole pool; the
      pool unit binds to each required branch's mount unit.

      ${lib.concatStringsSep "\n" (lib.mapAttrsToList poolBlock pools)}
    '';

  rootSection =
    host:
    let
      roots = host.settings.services.storage-roots.roots or { };
      rows = lib.mapAttrsToList (
        _name: root:
        lib.concatStringsSep " | " [
          "| `${root.path}`"
          "`${root.user}`"
          "`${root.group}`"
          "`${root.mode}`"
          "${
            if root.access == [ ] then
              "none"
            else
              "`" + lib.concatMapStringsSep "`, `" (entry: "${entry.group}:${entry.access}") root.access + "`"
          } |"
        ]
      ) roots;
    in
    lib.optionalString (roots != { }) ''
      ### Managed storage roots

      | Root | Owner | Group | Mode | Default access |
      | --- | --- | --- | --- | --- |
      ${lib.concatStringsSep "\n" rows}

      `Default access` lists the ACL entries a root declares so content
      created inside inherits them; `none` means the root declares owner,
      group, and mode only. Activation never rewrites ownership, modes, or
      access entries of existing content.
    '';

  hostSection =
    { hostName, host }:
    ''
      ## `${hostName}`

      ${diskSection host}
      ${poolSection host}
      ${rootSection host}
    '';

  hostSections = lib.concatMapStringsSep "\n" hostSection (builtins.filter hasData hosts);
in
{
  perSystem =
    { ... }:
    {
      files.file."docs/storage.md".text = ''
        <!-- provenance: generated from evaluated Den/Nix declarations by modules/flake/docs/storage.nix; keep the committed copy in sync. -->
        # Storage

        The declared storage layout per host, generated from evaluated
        configuration. It is not a source of authority. The current storage
        contract is
        [`storage-foundations`](../openspec/specs/storage-foundations/spec.md).
        Proposed placement rules are in
        [`storage-placement-contract`](../openspec/changes/storage-placement-contract/).
        Follow the current specs rather than treating an active proposal as adopted.
        The reasoning behind the namespace and the device encryption lives in [ADR-0006](architecture/decisions/0006-stable-semantic-storage-namespace.md)
        and [ADR-0007](architecture/decisions/0007-block-level-encryption-for-data-disks.md);
        the disk conversion procedure is in
        [`docs/operations/luks-storage-migration.md`](operations/luks-storage-migration.md).

        ## Update mirrored root boot files

        Keep `/boot` mounted for bootloader updates. The installer copies boot
        entries and pre-unlock credentials to each other available configured
        ESP in a private mount. An absent member is skipped; failure to mount
        an available member fails the update. Routine activation does not format
        either member. Investigate an update failure rather than formatting an
        ESP or bypassing its mount checks.

        An ESP that returns after missing an update must be synchronized before
        you rely on it. Keep `/boot` mounted on the member that received the last
        successful update, and confirm that the returning configured ESP is
        present and unmounted. Do not reboot or remount `/boot` onto the
        returning member first.

        Use the running generation's source or deployment record to confirm
        that its bootloader hook covers both configured ESPs. A pre-mirror
        rollback generation can return success without synchronizing the peer.
        If you cannot verify the hook, stop and arrange recovery to a known-good
        mirrored-root generation before using this procedure.

        Confirm that the running generation is the intended boot default, then
        run as root:

        ```sh
        NIXOS_INSTALL_BOOTLOADER=1 /run/current-system/bin/switch-to-configuration boot
        ```

        If `/boot` has already been remounted or you cannot identify the current
        boot files and pre-unlock credentials, stop and establish which copy is
        current before running the installer.

        Before changing remote unlock, run
        `nix build .#checks.x86_64-linux.root-esp-mirror` on a KVM builder.
        It exercises single-disk and offline console recovery, not live
        Tailscale access.

        Switching a running host to the mirrored layout remounts `/boot`.
        Before relying on redundancy, obtain authorization for a maintenance
        window and verify that firmware can select either physical ESP and that
        boot and unlock work with each disk independently absent. Configuration
        evaluation and disposable verification are not proof of the physical
        host's boot path. The current guarantees remain those in
        [`storage-foundations`](../openspec/specs/storage-foundations/spec.md).

        ${hostSections}
      '';
    };
}
