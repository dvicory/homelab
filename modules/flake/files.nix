{ inputs, config, ... }:
let
  inherit (config) flake-file;
in
{
  flake-file.inputs.files.url = "github:sini/files";
  imports = [ inputs.files.flakeModules.default ];
  perSystem =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      sources = lib.mapAttrs (name: _: ../.. + "/${lib.removePrefix "files/" name}") config.files.checks;
      app = { drv, exeFilename, ... }: {
        type = "app";
        program = lib.getExe (
          pkgs.writeShellApplication {
            name = exeFilename;
            runtimeInputs = [
              pkgs.gitMinimal
              pkgs.jujutsu
            ];
            text = ''
              # The nearest checkout owns the destination, not inherited Git state
              # or a different VCS's enclosing repository.
              unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
              root=$(pwd -P)
              while true; do
                if [[ -e "$root/.git" || -L "$root/.git" ]]; then
                  GIT_DIR=$(git --git-dir="$root/.git" rev-parse --absolute-git-dir)
                  break
                elif [[ -e "$root/.jj" || -L "$root/.jj" ]]; then
                  GIT_DIR=$(jj --ignore-working-copy --repository "$root" git root)
                  break
                elif [[ "$root" == / ]]; then
                  printf '%s\n' '${exeFilename}: no Git or JJ checkout found' >&2
                  exit 1
                fi
                root=''${root%/*}
                root=''${root:-/}
              done
              export GIT_DIR GIT_WORK_TREE="$root"
              exec ${lib.getExe drv} "$@"
            '';
          }
        );
      };
    in
    {
      verificationFiles = sources;
      # Keep each upstream comparison, but give it only its checked-in file.
      checks =
        lib.mapAttrs (
          name: check:
          lib.mkForce (
            check.overrideAttrs {
              toplevel = lib.fileset.toSource {
                root = ../..;
                fileset = sources.${name};
              };
            }
          )
        ) config.files.checks
        # Upstream's check embeds the entire checkout. Run its actual writer
        # in isolation unless it needs the lock file or repository hooks.
        //
          lib.optionalAttrs
            (
              !flake-file.auto-follow.enable
              && flake-file.check-hooks == [ ]
              && flake-file.write-hooks == [ ]
              && flake-file.intoPath == "."
            )
            {
              check-flake-file = lib.mkForce (
                pkgs.runCommandLocal "check-flake-file" { nativeBuildInputs = [ pkgs.diffutils ]; } ''
                  ${lib.getExe config.packages.write-flake}
                  diff -u ${../../flake.nix} flake.nix
                  touch "$out"
                ''
              );
            };

      apps.write-files = app config.files.writer;
      apps.diff-files = app config.files.diff;
    };
}
