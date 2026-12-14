{ pkgs, vendor }:
assert builtins.elem vendor [
  "amd"
  "intel"
];
let
  system = "x86_64-linux";
  source = builtins.fetchTarball {
    url = "https://codeload.github.com/KiaraGrouwstra/nixpkgs/tar.gz/f766cc24a5d8087774eb943eeaa0e66c0c457d8b";
    sha256 = "sha256-Ii8lZyycYCIIEMTFg+CFgwpJknQFQR6A+UxNr7EKdd0=";
  };
  fork = import source {
    inherit system;
    config = { };
    overlays = [ ];
  };
  heartbeat = import ./monitoring-heartbeat.nix { inherit (pkgs) lib; };
  # Replace only the runner. Fixtures, workload packages and scripts stay on Homelab's pin.
  tests =
    (heartbeat.perSystem {
      inherit system;
      pkgs = pkgs // {
        testers.runNixOSTest =
          module:
          fork.testers.runNixOSTest {
            imports = [ module ];
            rewind.fromNodes = "machine";
            rewind.vm = {
              inherit vendor;
              clock = "exits";
              seed = 1;
            };
          };
      };
    }).checks;
in
{
  inherit tests;
  runtime = fork.rewindvm;
  # Misdirect real pings to the critical receiver. The unmodified cadence check must fail.
  negative = tests.monitoring-heartbeat-ingestion-stop.extend {
    modules = [
      {
        nodes.machine.environment.etc."alertmanager/delivery/heartbeat-url".text =
          pkgs.lib.mkForce "http://127.0.0.1:9002/ping\n";
      }
    ];
  };
}
