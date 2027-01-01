{
  lib,
  writeShellApplication,
  coreutils,
  cryptsetup,
  gptfdisk,
  python3,
  rsync,
  util-linux,
  systemdMinimal,
  xfsprogs,
  runCommand,
  bash,
  findutils,
  gnugrep,
  gnused,
}:
writeShellApplication {
  name = "prepare-luks-storage";
  meta = {
    description = "Read-only disk preflight with separately approved LUKS2 format and verified copy";
    platforms = lib.platforms.linux;
  };
  runtimeInputs = [
    coreutils
    cryptsetup
    gptfdisk
    python3
    rsync
    util-linux
    systemdMinimal
    xfsprogs
  ];
  text = builtins.readFile ./prepare-luks-storage.sh;
  passthru.tests =
    runCommand "prepare-luks-storage-check"
      {
        nativeBuildInputs = [
          bash
          coreutils
          findutils
          gnugrep
          gnused
          python3
          rsync
        ];
      }
      ''
        ${bash}/bin/bash ${./.}/test.sh
        touch "$out"
      '';
}
