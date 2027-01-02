{ config, lib, ... }:
let
  inherit (config.den.sites.home) segments wireless;
  copper = {
    medium = "rj45";
    minMbps = 1000;
  };
  uplink = {
    medium = "sfp+";
    minMbps = 10000;
  };
  radio = copper // {
    minMbps = 2500;
    reservePoePlusPlus = true;
    note = "Home reserves PoE++ for this drop. The AP also accepts PoE+.";
  };
  broadcast = lib.unique (map (w: w.network) (lib.attrValues wireless));
in
{

  den.sites.home.portProfiles = {
    handoff.native = "wan";
    management.native = "oob";

    router.tagged = [
      "home"
      "iot"
      "guest"
      "infra"
      "services"
      "lab"
      "sync"
      "wan"
    ];
    distribution.tagged = [
      "home"
      "iot"
      "guest"
      "infra"
      "services"
      "lab"
    ];
    server.tagged = [
      "infra"
      "services"
      "lab"
    ];

    wireless = {
      native = "infra";
      tagged = lib.sort (a: b: segments.${a}.vlan < segments.${b}.vlan) broadcast;
    };
  };

  # Design constraints at the switch end. No physical assignments implied.
  den.sites.home.portRequirements = {
    "omada.ap" = radio;
    "omada.ap2" = radio;
    "omada.primary" = uplink;
    "omada.garage" = uplink;
    "icx.office" = uplink;
    "icx.server" = uplink;
    "icx.mgmt" = copper // {
      management = true;
    };
    "mikrotik.lan" = uplink;
    "mikrotik.primary" = uplink;
    "mikrotik.ont" = uplink // {
      note = "Verify the SFP+ ONT and host link mode.";
    };
    "mikrotik.backup" = uplink // {
      minMbps = 1000;
      note = "Needs a compatible module for the T730 copper NIC.";
    };
    "mikrotik.ether1" = copper;
    "netgear.icx" = copper;
    "netgear.server" = copper;
    "netgear.rescue" = copper;
    "netgear.office" = copper;
    "netgear.backup" = copper // {
      note = "Copper design needs media conversion on fiber4. Check the Netgear revision for an SFP alternative.";
    };
  };

  den.sites.home.cableProfiles = {
    handoff = "handoff";
    primary-lan = "router";
    backup-lan = "router";
    office-trunk = "distribution";
    distribution = "distribution";
    server = "server";
    wireless = "wireless";
    wireless2 = "wireless";
    recovery = "management";
    idrac = "management";
    console = "management";
    backup-mgmt = "management";
    alternate-power = "management";
  };
}
