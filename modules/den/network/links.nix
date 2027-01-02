{ config, lib, ... }:
let
  inherit (config.den.network) segments;
  broadcast = lib.filterAttrs (_: s: s.ssid != null) segments;
in
{

  den.network.portProfiles = {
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
      tagged = lib.sort (a: b: segments.${a}.vlan < segments.${b}.vlan) (builtins.attrNames broadcast);
    };
  };

  den.network.routers = {
    primary = "edge";
    standby = "t730";
  };

  # Placement and reachability intent only. The VM's attachment method is unresolved.
  den.network.routerVM = {
    host = "hvn-hyp1";
    uplink = "primary-lan";
    interface = "trunk";
  };

  den.network.cableProfiles = {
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
