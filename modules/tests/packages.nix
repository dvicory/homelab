{ lib, ... }:
{
  perSystem =
    { config, pkgs, ... }:
    {
      checks = {
        compute-runtime = config.packages.compute-runtime;
        helper-source =
          pkgs.runCommand "helper-source-authorization" { nativeBuildInputs = [ pkgs.python3 ]; }
            ''
              python ${../../.github/release/test_verify_source.py} ${../../.github/release/verify_source.py}
              touch "$out"
            '';
        helper-release = config.packages.helper-release.passthru.tests;
      }
      // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        prepare-luks-storage = config.packages.prepare-luks-storage.passthru.tests;
      };
    };
}
