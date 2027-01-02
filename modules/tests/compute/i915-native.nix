{ lib, ... }:
{
  perSystem =
    { pkgs, system, ... }:
    let
      gpu = pkgs.local.gpu-native-context;
    in
    {
      checks = lib.optionalAttrs (system == "x86_64-linux") {
        i915-native-compiler = gpu.compilerCheck;
        i915-native-oracles = pkgs.runCommand "i915-native-cpu-oracles" { } ''
          ${gpu.testTools}/bin/i915-native-check self-test
          touch "$out"
        '';
      };
    };
}
