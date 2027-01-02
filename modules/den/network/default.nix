# Adapt the home site to the two-peer NixOS router role and its isolated checks.
# Other sites do not need a gateway pair, VLANs or a particular switch.
{
  config,
  den,
  lib,
  ...
}:
let
  inherit (den.lib.infrastructure) inventory hosts fleet;
  site = config.den.sites.home;
  home = fleet.sites.home;
  local = device: inventory.locations.${device.location}.site == "home";
  equipment = lib.filterAttrs (_: d: local d) inventory.equipment;
  cables = home.links;
  access = inventory.catalog.${equipment.omada.model};
  peers = home.gateways.internet.members;
  primary = builtins.head peers;
  standby = builtins.elemAt peers 1;
  bindings = lib.filterAttrs (_: b: fleet.machines.${b.guest}.site == "home") fleet.bindings;
  required = lib.mapAttrs' (nic: b: lib.nameValuePair "${b.host}.${b.port}" nic) bindings;
  # Physical cables stay unchanged. Only the conditional home plan assumes
  # a dedicated attachment between each reserved port and its guest.
  projected = end: required.${end} or end;
  host = fleet.machines.${primary}.host;
  hostPorts = lib.concatMapAttrs (
    id: cable:
    lib.concatMapAttrs (
      port: _:
      lib.optionalAttrs (lib.elem "${host}.${port}" [
        cable.a
        cable.b
      ]) { ${port} = id; }
    ) hosts.${host}.ports
  ) cables;
  ends = lib.concatMap (c: [
    c.a
    c.b
  ]) (lib.attrValues cables);
  knownHostEnd =
    end:
    let
      parts = lib.splitString "." end;
      asset = builtins.head parts;
      port = lib.last parts;
    in
    !(hosts ? ${asset}) || port == "idrac" || hosts.${asset}.ports ? ${port};
  ssids = lib.mapAttrs (_: w: w.network) home.wireless;
  routed = removeAttrs site.segments [
    "wan"
    "oob"
  ];
  validSubnet =
    cidr:
    cidr != null
    && builtins.match "([0-9]{1,3}[.]){3}0/24" cidr != null
    && lib.all (octet: builtins.match "0|[1-9][0-9]*" octet != null && lib.toInt octet <= 255) (
      lib.splitString "." (lib.removeSuffix "/24" cidr)
    );
  devices =
    lib.mapAttrs (
      id: d:
      {
        inherit (d) location supplies;
        kind = if lib.elem id peers then "router" else d.kind;
        model = d.label;
        host = null;
      }
      // lib.optionalAttrs (d.kind == "ap") {
        inherit (inventory.catalog.${d.model}) maxWatts;
      }
    ) equipment
    //
      lib.mapAttrs
        (id: m: {
          inherit (equipment.${m.host}) location supplies;
          inherit (m) host;
          kind = if lib.elem id peers then "router" else "endpoint";
          model = "NixOS VM";
        })
        (lib.filterAttrs (id: _: lib.elem id (map (b: b.guest) (lib.attrValues bindings))) fleet.machines);
  physical = lib.mapAttrs (_: c: removeAttrs c [ "profile" ]) cables;
  network =
    assert lib.assertMsg (builtins.length peers == 2) "Home failover needs two gateway providers";
    assert lib.assertMsg (
      site.wanTransit != null && lib.all (s: s.vlan != null && validSubnet s.ipv4) (lib.attrValues routed)
    ) "Home router needs tagged /24 segments";
    assert lib.assertMsg (lib.allUnique (
      lib.attrValues ssids
    )) "Home router expects one SSID per wireless VLAN";
    assert lib.assertMsg (lib.all knownHostEnd ends) "Cabling references an unknown physical host port";
    assert lib.assertMsg (lib.all (port: lib.elem port ends) (
      builtins.attrNames required
    )) "Required guest port has no cable";
    {
      inherit
        primary
        standby
        hostPorts
        devices
        ssids
        ;
      inherit (site) wanTransit;
      bundleRuns = inventory.bundles.office-garage;
      terminals = lib.mapAttrs (_: builtins.attrNames) home.requirements;
      ups = builtins.attrNames (
        lib.filterAttrs (_: l: l.site == "home" && l.ups == true) inventory.locations
      );
      access = {
        inherit (access)
          sfpPlus
          poePlusPlus
          poeBudgetW
          copperMbps
          ;
      };
      segments = lib.mapAttrs (id: s: {
        inherit (s)
          vlan
          ipv4
          clients
          internet
          ;
        ssid = lib.findFirst (name: ssids.${name} == id) null (builtins.attrNames ssids);
      }) routed;
      links = lib.mapAttrs (
        _: c:
        c
        // {
          a = projected c.a;
          b = projected c.b;
        }
      ) physical;
    };
in
{
  den.lib.network.home = network;
  den.lib.network.physical = {
    inherit devices;
    links = physical;
  };
  flake.homeNetwork = (den.lib.network.compileHome { inherit lib network; }).plan;
}
