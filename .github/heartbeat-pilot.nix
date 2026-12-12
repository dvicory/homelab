# Standalone experiment: use the same driver and guest packages on both sides.
{ vendor }:
let
  system = "x86_64-linux";
  source = builtins.fetchTarball {
    url = "https://codeload.github.com/KiaraGrouwstra/nixpkgs/tar.gz/f766cc24a5d8087774eb943eeaa0e66c0c457d8b";
    sha256 = "sha256-Ii8lZyycYCIIEMTFg+CFgwpJknQFQR6A+UxNr7EKdd0=";
  };
  pkgs = import source {
    inherit system;
    config = { };
    overlays = [ ];
  };
  heartbeat = import ../modules/tests/monitoring-heartbeat.nix { inherit (pkgs) lib; };
  qemu = (heartbeat.perSystem { inherit pkgs system; }).checks;
in
{
  inherit qemu;
  rewind = builtins.mapAttrs (
    _: test:
    test.extend {
      modules = [
        {
          rewind.fromNodes = "machine";
          rewind.vm = {
            inherit vendor;
            clock = "exits";
            seed = 1;
          };
        }
      ];
    }
  ) qemu;
}
