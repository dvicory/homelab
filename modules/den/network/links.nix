{ config, lib, ... }:
let
  inherit (config.den.sites.home) segments wireless;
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
