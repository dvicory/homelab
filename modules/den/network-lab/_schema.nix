{ lib, ... }:
let
  inherit (lib) mkOption types;
  field = type: mkOption { inherit type; };
  id = types.strMatching "[a-z][a-z0-9-]*";
  registry = options: field (types.attrsOf (types.submodule { inherit options; }));
in
{
  options = {
    segments = registry {
      vlan = field (types.ints.between 1 4094);
      # Lab-only addressing convention, 10.77.<subnet>.0/24.
      subnet = field types.ints.u8;
      clients = field types.bool;
      internet = field types.bool;
    };
    devices = registry {
      location = field (
        types.enum [
          "office"
          "garage"
        ]
      );
      kind = field (
        types.enum [
          "switch"
          "router"
          "ap"
          "endpoint"
        ]
      );
      model = field types.str;
      # Any remaining feed suffices. Power dependencies are explicit, even for PoE.
      feeds = field (
        types.nonEmptyListOf (
          types.enum [
            "garage"
            "office"
            "garage-poe"
          ]
        )
      );
      host = mkOption {
        type = types.nullOr id;
        default = null;
      };
    };
    links = registry {
      a = field (types.strMatching "[a-z][a-z0-9-]*[.][a-z][a-z0-9-]*");
      b = field (types.strMatching "[a-z][a-z0-9-]*[.][a-z][a-z0-9-]*");
      run = mkOption {
        type = types.nullOr (
          types.enum [
            "fiber1"
            "fiber2"
            "fiber3"
            "fiber4"
            "copper"
          ]
        );
        default = null;
      };
      native = mkOption {
        type = types.nullOr id;
        default = null;
      };
      tagged = mkOption {
        type = types.listOf id;
        default = [ ];
      };
    };
    ssids = field (types.attrsOf id);
    # Local fabric VLAN for the untagged handoff, never a Frontier setting.
    wanTransit = field (types.ints.between 1 4094);
    primary = field id;
    standby = field id;
  };
}
