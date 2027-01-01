{
  lib,
  writeShellApplication,
  iproute2,
  coreutils,
}:
writeShellApplication {
  name = "initrd-show-ip";

  runtimeInputs = [
    iproute2
    coreutils
  ];

  text = builtins.readFile ./initrd-show-ip.sh;

  meta.platforms = lib.platforms.linux;
}
