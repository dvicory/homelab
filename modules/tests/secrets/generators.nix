{ lib, self, ... }:
{
  perSystem =
    { pkgs, ... }:
    let
      generator = self.nixosConfigurations.hvn-hyp1.config.age.generators."alnum-no-newline" {
        inherit pkgs;
      };
    in
    {
      checks.alnum-no-newline = pkgs.runCommand "alnum-no-newline" { } ''
        value="$TMPDIR/value"
        (
          ${generator}
        ) > "$value"
        test "$(${pkgs.coreutils}/bin/wc -c < "$value")" -eq 48
        test "$(LC_ALL=C ${pkgs.coreutils}/bin/tr -cd '[:alnum:]' < "$value" | ${pkgs.coreutils}/bin/wc -c)" -eq 48
        : > "$out"
      '';
      checks.generator-failure-closed =
        let
          failingProducer = pkgs.writeShellScript "failing-pwgen" "exit 1";
          script = lib.replaceStrings [ "${pkgs.pwgen}/bin/pwgen" ] [ "${failingProducer}" ] generator;
        in
        pkgs.runCommand "generator-failure-closed" { } ''
          if output="$(${pkgs.bash}/bin/bash -eu -c ${lib.escapeShellArg script})"; then
            echo "failing entropy producer was accepted" >&2
            exit 1
          fi
          test -z "$output"
          : > "$out"
        '';
    };
}
