{ inputs, lib, ... }:
let
  version = "1.27.5";
  overlay = _final: prev: {
    # Match batchpass.txt so the plugin's five-second progress notice
    # doesn't trip pqc.txt's strict stderr checks on busy builders.
    age = prev.age.overrideAttrs (
      old:
      lib.optionalAttrs (old.version == "1.4.0") {
        preCheck = (old.preCheck or "") + ''
          substituteInPlace cmd/age/testdata/pqc.txt \
            --replace-fail 'env AGE_PASSPHRASE=password' \
              $'env AGE_PASSPHRASE_WORK_FACTOR=5\nenv AGE_PASSPHRASE=password'
        '';
      }
    );
    hoopsnake = inputs.hoopsnake.packages.${prev.stdenv.hostPlatform.system}.hoopsnake;
  };
in
{
  perSystem =
    { system, ... }:
    let
      pkgs = inputs.nixpkgs.legacyPackages.${system}.extend overlay;
      compiler = pkgs.hoopsnake.go;
    in
    {
      _module.args.pkgs = pkgs;
      checks.hoopsnake-go-security =
        assert lib.assertMsg (
          lib.versionAtLeast compiler.version version
          || (
            lib.versions.majorMinor compiler.version == "1.26" && lib.versionAtLeast compiler.version "1.26.12"
          )
        ) "Hoopsnake's independent compiler lacks the required Go security fixes";
        pkgs.runCommand "hoopsnake-go-security"
          {
            nativeBuildInputs = [
              compiler
              pkgs.jq
            ];
          }
          ''
            go version -m -json ${pkgs.hoopsnake}/bin/hoopsnake |
              jq -e --arg compiler "go${compiler.version}" '
                .GoVersion == $compiler
                and any(.Settings[]; .Key == "CGO_ENABLED" and .Value == "0")
              ' > "$out"
          '';
    };

  den.schema.host.includes = [
    {
      name = "security/go-toolchains";
      os.nixpkgs.overlays = [ overlay ];
    }
  ];
}
