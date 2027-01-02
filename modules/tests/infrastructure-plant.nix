# Use the same Den option types, including the defaults for optional inventory data.
{
  config,
  den,
  inputs,
  lib,
  ...
}:
let
  schema = import ../den/infrastructure/schema.nix { inherit inputs lib den; };
  fixture = {
    inherit (config.den.infrastructure) catalog;
    locations = {
      closet = {
        site = "test";
        label = "Closet";
      };
      room = {
        site = "test";
        label = "Ceiling";
      };
    };
    racks.r = {
      location = "closet";
      units = 12;
    };
    equipment = {
      sw = {
        model = "sg3218xp-m2-v2";
        location = "closet";
        rack = "r";
        unit = 2;
        sockets.ap = "1";
      };
      radio = {
        model = "eap787";
        location = "room";
        poe = "drop";
      };
    };
    runs.drop = "copper";
    cables.drop = {
      a = "sw.ap";
      b = "radio.uplink";
      run = "drop";
    };
  };
  compile =
    data:
    let
      plant =
        (lib.evalModules {
          modules = [
            {
              options.plant = schema.options.den.infrastructure;
              config.plant = data;
            }
          ];
        }).config.plant;
      result = den.lib.infrastructure.inspectPlant plant;
    in
    builtins.deepSeq result result;
  direct = compile fixture;
  patched = lib.recursiveUpdate fixture {
    panels.panel = {
      location = "closet";
      rack = "r";
      unit = 3;
      height = 2;
      ports = [ "07" ];
    };
    patches.lead = {
      a = "sw.ap";
      b = "panel.front.07";
      color = "blue";
      lengthCm = 50;
    };
    cables.drop.a = "panel.rear.07";
  };
  terminated = lib.recursiveUpdate patched {
    panels.jack = {
      location = "room";
      ports = [ "1" ];
    };
    cables.drop.b = "jack.rear.1";
    patches.tail = {
      a = "jack.front.1";
      b = "radio.uplink";
    };
  };
  left = compile patched;
  both = compile terminated;
  reject = patch: !(builtins.tryEval (compile (lib.recursiveUpdate patched patch))).success;
  checks = {
    direct =
      direct.cables.drop.path == [
        "sw.ap"
        "radio.uplink"
      ];
    single =
      left.cables.drop.path == [
        "sw.ap"
        "panel.front.07"
        "panel.rear.07"
        "radio.uplink"
      ];
    double =
      both.cables.drop.path == [
        "sw.ap"
        "panel.front.07"
        "panel.rear.07"
        "jack.rear.1"
        "jack.front.1"
        "radio.uplink"
      ];
    continuity =
      lib.all
        (
          plant:
          plant.equipment.radio.supplies == [
            {
              device = "sw";
              cable = "drop";
            }
          ]
          && plant.cables.drop.a == "sw.ap"
          && plant.cables.drop.b == "radio.uplink"
        )
        [
          direct
          left
          both
        ];
    reversed =
      (compile (
        lib.recursiveUpdate terminated {
          patches.lead = {
            a = "panel.front.07";
            b = "sw.ap";
          };
        }
      )).cables.drop == both.cables.drop;
    missingFace = reject { cables.drop.a = "panel.rear.08"; };
    unusedPatch = reject { cables.drop.a = "sw.other"; };
    doubleBooked = reject {
      patches.extra = {
        a = "sw.ap";
        b = "radio.other";
      };
    };
    invalidPort = reject { equipment.sw.sockets.ap = "99"; };
    invalidMount = reject { equipment.sw.unit = 4; };
    tooHigh = reject { panels.panel.unit = 12; };
    wrongRack = reject { equipment.radio.rack = "r"; };
    opticalPower = reject { runs.drop = "fiber"; };
  };
in
{
  perSystem = { pkgs, ... }: {
    checks.infrastructure-plant =
      assert lib.all (name: lib.assertMsg checks.${name} "Physical inventory check failed: ${name}") (
        lib.attrNames checks
      );
      pkgs.writeText "infrastructure-plant.json" (builtins.toJSON checks);
  };
}
