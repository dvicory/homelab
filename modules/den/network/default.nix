{
  config,
  den,
  lib,
  ...
}:
let
  site = config.den.network;
  inherit (den.lib.infrastructure) inventory hosts;
  inherit (inventory) cables equipment catalog;
  vm = site.routerVM;
  hypervisor = equipment.${vm.host};
  access = catalog.${equipment.omada.model};
  ports = hosts.${vm.host}.ports;
  hostPorts = lib.concatMapAttrs (
    id: cable:
    lib.concatMapAttrs (
      port: _:
      lib.optionalAttrs (lib.elem "${vm.host}.${port}" [
        cable.a
        cable.b
      ]) { ${port} = id; }
    ) ports
  ) cables;
  # Resolve the logical router endpoint separately from the physical socket.
  logical =
    id: end:
    if id == vm.uplink && lib.hasPrefix "${vm.host}." end then
      "${site.routers.primary}.${vm.interface}"
    else
      end;
  wireless = lib.filterAttrs (_: s: s.ssid != null) site.segments;
  knownHostEnd =
    end:
    let
      parts = lib.splitString "." end;
      asset = builtins.head parts;
      port = lib.last parts;
    in
    !(hosts ? ${asset}) || port == "idrac" || hosts.${asset}.ports ? ${port};
  network =
    assert lib.assertMsg (lib.all (c: knownHostEnd c.a && knownHostEnd c.b) (
      lib.attrValues cables
    )) "Cabling references an unknown physical host port";
    assert lib.assertMsg (
      builtins.attrNames cables == builtins.attrNames site.cableProfiles
    ) "Each cable needs exactly one network profile";
    assert lib.assertMsg (lib.elem vm.uplink (
      lib.attrValues hostPorts
    )) "Router VM uplink must terminate on a known host NIC";
    assert lib.assertMsg (
      !(equipment ? ${site.routers.primary})
    ) "A VM cannot share a physical asset ID";
    {
      inherit (site) terminals wanTransit;
      inherit (site.routers) primary standby;
      inherit hostPorts;
      ups = builtins.attrNames (lib.filterAttrs (_: l: l.ups) inventory.locations);
      access = {
        inherit (access)
          sfpPlus
          poePlusPlus
          poeBudgetW
          copperMbps
          ;
      };
      devices =
        lib.mapAttrs (
          _: d:
          {
            inherit (d) location kind feeds;
            model = d.label;
            host = null;
          }
          // lib.optionalAttrs (d.kind == "ap") {
            inherit (catalog.${d.model}) maxWatts;
          }
        ) equipment
        // {
          ${site.routers.primary} = {
            inherit (hypervisor) location feeds;
            inherit (vm) host;
            kind = "router";
            model = "NixOS VM";
          };
        };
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
          profile = site.cableProfiles.${id};
          membership = site.portProfiles.${profile} or (throw "Unknown port profile ${profile} on ${id}");
        in
        {
          inherit (link) run;
          a = logical id link.a;
          b = logical id link.b;
          inherit (membership) tagged native;
        }
      ) cables;
    };
in
{
  den.lib.network.topology = network;
  flake.homeNetwork = (den.lib.network.compile { inherit lib network; }).plan;
}
