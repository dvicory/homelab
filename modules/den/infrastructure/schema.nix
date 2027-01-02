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
  endpoint = types.strMatching "[a-z][a-z0-9-]*[.]((front|rear)[.])?[a-zA-Z0-9_-]+";
  optional =
    type:
    mkOption {
      type = types.nullOr type;
      default = null;
    };
  mounting = {
    location = field id;
    rack = optional id;
    unit = optional types.ints.positive;
    height = optional types.ints.positive;
  };
  connection = {
    a = field endpoint;
    b = field endpoint;
    color = optional types.str;
    lengthCm = optional types.ints.positive;
    label = optional types.str;
  };
  registry =
    options:
    mkOption {
      type = types.attrsOf (types.submodule { inherit options; });
      default = { };
    };
in
{
  options.den.infrastructure = {
    racks = registry {
      location = field id;
      units = optional types.ints.positive;
    };
    panels = registry (mounting // { ports = field (types.nonEmptyListOf types.str); });
    patches = registry connection;
    bundles = mkOption {
      type = types.attrsOf (types.nonEmptyListOf id);
      default = { };
    };
    catalog = field (
      types.attrsOf (
        types.submodule {
          options = {
            label = field types.str;
            variants = mkOption {
              type = types.listOf id;
              default = [ ];
            };
            note = optional types.str;
            poeRequired = optional (
              types.enum [
                "at"
                "bt"
              ]
            );
            ports = registry {
              management = mkOption {
                type = types.bool;
                default = false;
              };
              poeIn = mkOption {
                type = types.bool;
                default = false;
              };
              medium = field (
                types.enum [
                  "rj45"
                  "sfp+"
                  "sfp"
                ]
              );
              mbps = field types.ints.positive;
              poe = optional (
                types.enum [
                  "at"
                  "bt"
                ]
              );
            };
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
            ups = optional types.bool;
          };
        }
      ];
    };
    equipment = {
      isEntity = true;
      imports = [
        {
          options = mounting // {
            model = field id;
            serial = optional types.str;
            sockets = mkOption {
              type = types.attrsOf types.str;
              default = { };
            };
            transceivers = registry {
              model = field types.str;
              serial = optional types.str;
            };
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
          options = connection // {
            run = optional id;
          };
        }
      ];
    };
  };
}
