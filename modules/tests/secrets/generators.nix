{ lib, self, ... }:
{
  perSystem =
    { pkgs, ... }:
    let
      generators = self.nixosConfigurations.hvn-hyp1.config.age.generators;
      generate =
        packages: name:
        generators.${name} {
          pkgs = packages;
          inherit name;
          file = "${name}.age";
        };
      run = generate pkgs;
    in
    {
      checks.secret-generators = pkgs.runCommand "secret-generators" { } ''
        umask 077
        set -o pipefail
        export LC_ALL=C
        ( ${run "alnum-no-newline"} ) > password
        test "$(wc -c < password)" -eq 48
        grep -Eq '^[[:alnum:]]{48}$' password
        ( ${run "api-key"} ) > api
        test "$(wc -c < api)" -eq 32
        grep -Eq '^[[:xdigit:]]{32}$' api
        ( ${run "luks-key"} ) > disk
        test "$(wc -c < disk)" -eq 4096

        ( ${run "ssh-key"} ) > ssh
        ${pkgs.openssh}/bin/ssh-keygen -y -f ssh | cut -d ' ' -f 1-2 > derived
        cut -d ' ' -f 1-2 ssh-key.pub | cmp - derived
        ( ${run "age-identity"} ) > identity
        echo message | ${pkgs.rage}/bin/rage -r "$(cat age-identity.pub)" -o encrypted
        ${pkgs.rage}/bin/rage -d -i identity encrypted | grep -qx message
        : > "$out"
      '';
      checks.generator-failure-closed =
        let
          # Valid output must not mask a producer's nonzero exit.
          failAfterOutput =
            package: command:
            pkgs.writeShellScriptBin command ''
              ${package}/bin/${command} "$@"
              exit 1
            '';
          broken = generate (
            pkgs
            // {
              pwgen = failAfterOutput pkgs.pwgen "pwgen";
              openssl = failAfterOutput pkgs.openssl "openssl";
              openssh = failAfterOutput pkgs.openssh "ssh-keygen";
              age = failAfterOutput pkgs.age "age-keygen";
            }
          );
        in
        pkgs.runCommand "generator-failure-closed" { } ''
          echo previous > ssh-key.pub
          echo previous > age-identity.pub
          ${lib.concatMapStringsSep "\n"
            (name: ''
              if ( ${broken name} ) > output; then
                echo "${name} accepted a failed producer" >&2
                exit 1
              fi
              test ! -s output
            '')
            [
              "alnum-no-newline"
              "api-key"
              "ssh-key"
              "age-identity"
            ]
          }
          grep -qx previous ssh-key.pub
          grep -qx previous age-identity.pub
          : > "$out"
        '';
    };
}
