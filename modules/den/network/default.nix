{
  config,
  den,
  lib,
  ...
}:
let
  site = config.den.network;
  wireless = lib.filterAttrs (_: s: s.ssid != null) site.segments;
  network = {
    inherit (site)
      access
      terminals
      ups
      wanTransit
      ;
    inherit (site.routers) primary standby;
    hostPorts = site.hostPorts.hvn-hyp1;
    devices = lib.mapAttrs (_: d: {
      inherit (d)
        kind
        location
        model
        host
        feeds
        ;
    }) site.devices;
    segments = lib.mapAttrs (_: s: {
      inherit (s)
        vlan
        ipv4
        clients
        internet
        ssid
        ;
    }) site.segments;
    ssids = lib.mapAttrs' (id: s: lib.nameValuePair s.ssid id) wireless;
    links = lib.mapAttrs (
      id: link:
      let
        membership =
          site.portProfiles.${link.profile} or (throw "Unknown port profile ${link.profile} on ${id}");
      in
      {
        inherit (link) a b run;
        inherit (membership) tagged native;
      }
    ) site.links;
  };
in
{
  den.lib.network.topology = network;
  flake.homeNetwork = (den.lib.network.compile { inherit lib network; }).plan;
}
