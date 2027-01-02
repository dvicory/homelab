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
    segments = mkInstanceRegistry den.schema.networkSegment {
      description = "Routed VLANs and peer sync";
    };
    portProfiles = mkInstanceRegistry den.schema.portProfile {
      description = "VLAN membership on a link";
    };
    cableProfiles = field (types.attrsOf id);
    routerVM = {
      host = field id;
      uplink = field id;
      interface = field id;
    };
    routers.primary = field id;
    routers.standby = field id;
    wanTransit = field vlan;
    terminals = field (types.attrsOf (types.nonEmptyListOf id));
  };

  config.den.schema = {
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
  };
}
