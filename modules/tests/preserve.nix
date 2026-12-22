{ config, lib, ... }:
let
  inherit (config.fleet.preserve) compile;
  example = {
    states = {
      production = {
        source.path = "/data";
        policy = "daily";
        enabled = true;
      };
      test = {
        source.path = "/test";
        policy = "drop";
      };
    };
    policies = {
      daily.copies = {
        primary = {
          target = "vault";
          maxAge = 300;
          timeout = 1;
          rehearseAfter = 3600;
        };
        sibling = {
          target = "repository";
          maxAge = 300;
        };
      };
      drop.disposable = true;
    };
    targets = {
      vault = {
        domain = "one";
        backend = "external";
        path = "/vault";
        consistencies = [ "live" ];
      };
      repository = {
        domain = "one";
        backend = "external";
        path = "/repository";
      };
    };
    scratch = "/scratch";
    receipts = "/receipts";
  };
  rejects =
    declarations:
    let
      result = compile declarations;
    in
    !(builtins.tryEval (builtins.head result.jobs).state).success
    && !(builtins.tryEval (builtins.deepSeq result.inventory true)).success;
  invalid = [
    (example // { policies.daily.copies = { }; })
    (
      example
      // {
        states.production = {
          enabled = true;
          policy = "daily";
        };
      }
    )
    (lib.recursiveUpdate example {
      states.production.policy = [
        "daily"
        "drop"
      ];
    })
    (lib.recursiveUpdate example { states.production.consistency = "filesystem"; })
    (lib.recursiveUpdate example { states.production.source.subpath = "db/../other"; })
    (lib.recursiveUpdate example { states.production.source.requiredChildren = [ "/data/nested" ]; })
    (lib.recursiveUpdate example { states.other = example.states.production; })
    (lib.recursiveUpdate example { policies.daily.disposable = true; })
    (lib.recursiveUpdate example { policies.daily.copies.sibling.target = "absent"; })
    (lib.recursiveUpdate example { policies.daily.copies.sibling.source.path = "/override"; })
  ];
in
{
  perSystem =
    { pkgs, config, ... }:
    let
      # Independently packaged operations use the same CLI as native services.
      commands = pkgs.writers.writePython3 "independent-preserve" { doCheck = false; } (
        builtins.readFile ./preserve-example.py
      );
      plan = compile (
        example
        // {
          operations =
            job:
            {
              points = "${commands}";
            }
            // lib.optionalAttrs (job.copy == "primary") {
              restore = "${commands}";
              verify = "${commands}";
            };
        }
      );
      inventory = pkgs.writeText "test-inventory.json" (builtins.toJSON plan.inventory);
    in
    {
      checks.preserve-operations =
        assert lib.assertMsg (builtins.all rejects invalid) "invalid enabled Preserve policy reached a job";
        pkgs.runCommand "preserve-operations"
          {
            nativeBuildInputs = [
              pkgs.python3
              config.packages.preserve
            ];
          }
          ''
            python ${./preserve-test.py} ${inventory}
            touch "$out"
          '';
    };
}
