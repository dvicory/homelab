{
  lib,
  inputs,
  den,
  ...
}:
let
  inherit (lib) mkOption types;
  inherit (inputs.gen-schema.lib) mkInstanceRegistry;
  field = type: mkOption { inherit type; };
  id = types.strMatching "[a-z][a-z0-9-]*";
  endpoint = types.strMatching "[a-z][a-z0-9-]*[.][a-z][a-z0-9-]*";
  optional =
    type:
    mkOption {
      type = types.nullOr type;
      default = null;
    };
in
{
  options.den.infrastructure = {
    catalog = field (
      types.attrsOf (
        types.submodule {
          options = {
            label = field types.str;
            kind = field (
              types.enum [
                "switch"
                "machine"
                "ap"
                "endpoint"
              ]
            );
          }
          // lib.genAttrs [ "sfpPlus" "poePlusPlus" "poeBudgetW" "copperMbps" "maxWatts" ] (
            _: optional types.ints.positive
          );
        }
      )
    );
    locations = mkInstanceRegistry den.schema.location {
      description = "Equipment locations and UPS coverage";
    };
    equipment = mkInstanceRegistry den.schema.equipment { description = "Physical assets"; };
    cables = mkInstanceRegistry den.schema.cable { description = "Physical port connections"; };
    runs = field (
      types.attrsOf (
        types.enum [
          "fiber"
          "copper"
        ]
      )
    );
  };
  config.den.schema = {
    location = {
      isEntity = true;
      imports = [
        {
          options = {
            label = field types.str;
            site = field id;
            ups = field types.bool;
          };
        }
      ];
    };
    equipment = {
      isEntity = true;
      imports = [
        {
          options = {
            model = field id;
            location = field id;
            host = optional id;
            alternateFeed = optional id;
            poe = optional id;
          };
        }
      ];
    };
    cable = {
      isEntity = true;
      imports = [
        {
          options = {
            a = field endpoint;
            b = field endpoint;
            run = optional id;
          };
        }
      ];
    };
  };
}
