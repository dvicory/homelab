{
  lib,
  writeShellApplication,
  zfs,
}:
writeShellApplication {
  name = "initrd-zfs-rollback";

  runtimeInputs = [
    zfs
  ];

  text = builtins.readFile ./initrd-zfs-rollback.sh;

  meta.platforms = lib.platforms.linux;
}
