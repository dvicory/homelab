{ lib, ... }:
let
  inherit (lib) escapeShellArg removeSuffix;
  keyPair =
    { pkgs, file, ... }:
    generate: ''
      (
        umask 077
        keyDir=$(${pkgs.coreutils}/bin/mktemp -d "''${TMPDIR:-/tmp}/agenix-XXXXXX") || exit $?
        trap '${pkgs.coreutils}/bin/rm -rf "$keyDir"' EXIT
        keyfile="$keyDir/key"
        # agenix-rekey invokes generators inside an OR-list, so errexit is not sufficient.
        ( ${generate} ) &&
          ${pkgs.coreutils}/bin/install -m 0644 "$keyfile.pub" ${
            escapeShellArg (removeSuffix ".age" file + ".pub")
          } &&
          ${pkgs.coreutils}/bin/cat "$keyfile"
      )
    '';
in
{
  den.aspects.secrets.agenix.os = { config, ... }: {
    age.generators = {
      ssh-key =
        args@{ pkgs, name, ... }:
        let
          target = config.networking.hostName or "host";
        in
        keyPair args ''
          ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 \
            -N "" -C ${escapeShellArg "${target}:${name}"} -f "$keyfile"
        '';

      # 32 hex characters for API keys consumed by platform integrations.
      api-key =
        { pkgs, ... }:
        ''
          export LC_ALL=C
          value="$(${pkgs.openssl}/bin/openssl rand -hex 16)" || exit $?
          if [ -z "$value" ] || [ "''${#value}" -ne 32 ]; then
            exit 1
          fi
          case "$value" in
            *[!0-9A-Fa-f]*) exit 1 ;;
          esac
          ${pkgs.coreutils}/bin/printf '%s' "$value"
        '';

      alnum-no-newline =
        { pkgs, ... }:
        ''
          export LC_ALL=C
          value="$(${pkgs.pwgen}/bin/pwgen -s 48 1)" || exit $?
          if [ -z "$value" ] || [ "''${#value}" -ne 48 ]; then
            exit 1
          fi
          case "$value" in
            *[![:alnum:]]*) exit 1 ;;
          esac
          ${pkgs.coreutils}/bin/printf '%s' "$value"
        '';

      # 4096 bytes of random data, suitable as a LUKS key file. The
      # amount of entropy is well above what LUKS considers secure and
      # exceeds the maximum key length, both of which are fine — LUKS
      # hashes the input to derive the actual slot key.
      luks-key =
        { pkgs, ... }:
        ''
          ${pkgs.coreutils}/bin/dd if=/dev/urandom bs=1 count=4096 status=none
        '';

      age-identity =
        args@{ pkgs, ... }:
        keyPair args ''
          ${pkgs.age}/bin/age-keygen -o "$keyfile" &&
            ${pkgs.age}/bin/age-keygen -y "$keyfile" > "$keyfile.pub"
        '';
    };
  };
}
