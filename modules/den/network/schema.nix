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
  optional = type: default: mkOption { inherit type default; };
  id = types.strMatching "[a-z][a-z0-9-]*";
  ids = types.addCheck (types.nonEmptyListOf id) lib.allUnique;
  vlan = types.ints.between 1 4094;
  entity = options: {
    isEntity = true;
    imports = [ { inherit options; } ];
  };
  registry = kind: description: mkInstanceRegistry kind { inherit description; };
in
{
  options.den = {
    sites = registry den.schema.site "Local networks and their services";
    infrastructure.guests = registry den.schema.guestPlacement "Guest placement and physical interface requirements";
    overlays = registry den.schema.overlay "VPN participants independent of physical sites";
  };
  config.den.schema = {
    site = entity {
      label = field types.str;
      segments = registry den.schema.networkSegment "Local broadcast domains";
      wireless = registry den.schema.wirelessNetwork "SSID to segment bindings";
      gateways = registry den.schema.networkGateway "Gateway providers in preference order";
      attachments = optional (types.attrsOf ids) { };
      portProfiles = registry den.schema.portProfile "VLAN membership on a link";
      portRequirements = optional (types.attrsOf (
        types.submodule {
          options = {
            medium = field (
              types.enum [
                "rj45"
                "sfp+"
                "sfp"
              ]
            );
            minMbps = field types.ints.positive;
            management = optional types.bool false;
            reservePoePlusPlus = optional types.bool false;
            note = optional (types.nullOr types.str) null;
          };
        }
      )) { };
      cableProfiles = optional (types.attrsOf id) { };
      wanTransit = optional (types.nullOr vlan) null;
    };
    networkSegment = entity {
      vlan = optional (types.nullOr vlan) null;
      ipv4 = optional (types.nullOr types.str) null;
      clients = optional types.bool false;
      internet = optional types.bool false;
    };
    portProfile = entity {
      native = optional (types.nullOr id) null;
      tagged = optional (types.listOf id) [ ];
    };
    wirelessNetwork = entity {
      network = field id;
      accessPoints = field ids;
    };
    networkGateway = entity {
      members = field ids;
      networks = field ids;
      upstream = optional (types.nullOr (
        types.submodule {
          options = {
            network = field id;
            endpoint = field id;
          };
        }
      )) null;
      sync = optional (types.nullOr id) null;
    };
    guestPlacement = entity {
      host = field id;
      interfaces = optional (types.attrsOf (types.submodule { options.requiresPort = field id; })) { };
    };
    overlay = entity {
      provider = field id;
      members = field (
        types.attrsOf (
          types.submodule {
            options.offerExit = optional types.bool false;
          }
        )
      );
    };
  };
}
