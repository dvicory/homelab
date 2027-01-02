{ lib, ... }:
let
  inherit (lib) escapeShellArg removeSuffix;
in
{
  den.aspects.secrets.agenix.os = { config, ... }: {
    age.generators = {
      ssh-key =
        {
          pkgs,
          file,
          name,
          ...
        }:
        let
          target = config.networking.hostName or "host";
        in
        ''
          publicKeyFile=${escapeShellArg (removeSuffix ".age" file + ".pub")}
          (
            # The private key exists unencrypted only during generation. A
            # created, mode-700 directory avoids the race inherent in mktemp -u.
            umask 077
            keyDir=$(${pkgs.coreutils}/bin/mktemp -d "''${TMPDIR:-/tmp}/ssh-key-XXXXXX")
            trap '${pkgs.coreutils}/bin/rm -rf "$keyDir"' EXIT
            keyfile="$keyDir/ssh-key"

            ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 \
              -N "" -C ${escapeShellArg "${target}:${name}"} \
              -f "$keyfile" >/dev/null 2>&1
            cat "$keyfile"
            cp "$keyfile.pub" "$publicKeyFile"
            ${pkgs.coreutils}/bin/chmod 0644 "$publicKeyFile"
          )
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

      # age x25519 identity. The public key is written to a `.pub`
      # file adjacent to the .age file; the secret key is on stdout
      # and gets encrypted into the .age file.
      age-identity =
        {
          pkgs,
          file,
          ...
        }:
        ''
          publicKeyFile=${escapeShellArg (removeSuffix ".age" file + ".pub")}
          ${pkgs.age}/bin/age-keygen 2> "$publicKeyFile"
        '';
    };
  };
}
