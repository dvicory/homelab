{
  lib,
  writeShellApplication,
  zfs,
  iproute2,
  gnugrep,
  coreutils,
  systemd,
  util-linux,
}:
writeShellApplication {
  name = "initrd-zfs-setup";

  runtimeInputs = [
    zfs
    iproute2
    gnugrep
    coreutils
    systemd
    util-linux
  ];

  text = builtins.readFile ./initrd-zfs-setup.sh;

  meta.platforms = lib.platforms.linux;
}
