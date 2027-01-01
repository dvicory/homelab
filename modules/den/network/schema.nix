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
  endpoint = types.strMatching "[a-z][a-z0-9-]*[.][a-z][a-z0-9-]*";
  room = types.enum [
    "office"
    "garage"
  ];
  vlan = types.ints.between 1 4094;
  # The router role allocates gateway, peer addresses and DHCP pools inside a /24.
  subnet = types.addCheck (types.strMatching "([0-9]{1,3}[.]){3}0/24") (
    cidr:
    lib.all (octet: builtins.match "0|[1-9][0-9]*" octet != null && lib.toInt octet <= 255) (
      lib.splitString "." (lib.removeSuffix "/24" cidr)
    )
  );
in
{
  options.den.network = {
    devices = mkInstanceRegistry den.schema.networkDevice {
      description = "Network endpoints and switches";
    };
    segments = mkInstanceRegistry den.schema.networkSegment {
      description = "Routed VLANs and peer sync";
    };
    portProfiles = mkInstanceRegistry den.schema.portProfile {
      description = "VLAN membership on a link";
    };
    links = mkInstanceRegistry den.schema.networkLink {
      description = "Connections between named ports";
    };
    hostPorts = field (types.attrsOf (types.attrsOf id));
    routers.primary = field id;
    routers.standby = field id;
    wanTransit = field vlan;
    terminals = field (types.attrsOf (types.nonEmptyListOf id));
    ups = field (types.listOf room);
    access = lib.genAttrs [ "sfpPlus" "poePlusPlus" "poeBudgetW" "apMaxW" "copperMbps" ] (
      _: field types.ints.positive
    );
  };

  config.den.schema = {
    networkDevice = {
      isEntity = true;
      imports = [
        ({ config, ... }: {
          options = {
            location = field room;
            kind = field (
              types.enum [
                "switch"
                "router"
                "ap"
                "endpoint"
              ]
            );
            model = field types.str;
            host = optional (types.nullOr id) null;
            feeds = optional (types.nonEmptyListOf (
              types.enum [
                "office"
                "garage"
                "garage-poe"
              ]
            )) [ config.location ];
          };
        })
      ];
    };
    networkSegment = {
      isEntity = true;
      imports = [
        {
          options = {
            vlan = field vlan;
            ipv4 = field subnet;
            clients = optional types.bool false;
            internet = optional types.bool false;
            ssid = optional (types.nullOr types.str) null;
          };
        }
      ];
    };
    portProfile = {
      isEntity = true;
      imports = [
        {
          options = {
            native = optional (types.nullOr id) null;
            tagged = optional (types.listOf id) [ ];
          };
        }
      ];
    };
    networkLink = {
      isEntity = true;
      imports = [
        {
          options = {
            a = field endpoint;
            b = field endpoint;
            profile = field id;
            run = optional (types.nullOr (
              types.enum [
                "fiber1"
                "fiber2"
                "fiber3"
                "fiber4"
                "copper"
              ]
            )) null;
          };
        }
      ];
    };
  };
}
