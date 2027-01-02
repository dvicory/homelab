{
  config,
  den,
  lib,
  ...
}:
let
  inherit (lib)
    all
    attrNames
    attrValues
    mapAttrs
    filterAttrs
    ;
  inherit (den.lib.infrastructure) inventory hosts environments;
  resolve =
    {
      sites,
      equipment,
      locations,
      hosts,
      guests,
      overlays,
      environments,
      cables,
    }:
    let
      siteOf = id: locations.${equipment.${id}.location}.site;
      physical = mapAttrs (id: device: {
        site = siteOf id;
        kind = "physical";
        environment = if device.host == null then null else environments.${device.host};
      }) (filterAttrs (_: device: device.host != null || device.kind == "machine") equipment);

      imported = lib.concatMapAttrs (
        host: facts:
        mapAttrs (name: guest: {
          inherit host;
          kind = guest.backend;
          site = siteOf host;
          environment = environments.${name} or null;
        }) facts.guests
      ) hosts;
      placed = mapAttrs (name: guest: {
        inherit (guest) host;
        site = siteOf guest.host;
        kind = "virtual machine";
        environment = environments.${name} or null;
      }) guests;
      machines = physical // imported // placed;
      bindings = lib.concatMapAttrs (
        name: guest:
        lib.mapAttrs' (
          nic: iface:
          lib.nameValuePair "${name}.${nic}" {
            inherit (guest) host;
            guest = name;
            interface = nic;
            port = iface.requiresPort;
            state = "unresolved";
          }
        ) guest.interfaces
      ) guests;

      localSite =
        id: site:
        let
          local =
            endpoint:
            if machines ? ${endpoint} then
              machines.${endpoint}.site == id
            else
              equipment ? ${endpoint} && siteOf endpoint == id;
          requirements = den.lib.network.requirements site;
          localCables = filterAttrs (_: c: local (builtins.head (lib.splitString "." c.a))) cables;
          links = mapAttrs (
            name: c:
            let
              profile = site.cableProfiles.${name};
              membership = site.portProfiles.${profile};
              carried = membership.tagged ++ lib.optional (membership.native != null) membership.native;
            in
            assert lib.assertMsg (
              carried != [ ] && lib.allUnique carried && all (n: site.segments ? ${n}) carried
            ) "Invalid VLAN membership on ${name} in ${id}";
            {
              inherit (c) a b run;
              inherit profile;
              inherit (membership) tagged native;
            }
          ) localCables;
          vlans = lib.remove null (map (s: s.vlan) (attrValues site.segments) ++ [ site.wanTransit ]);
        in
        assert lib.assertMsg (
          attrNames localCables == attrNames site.cableProfiles
        ) "Each cable must have exactly one profile in ${id}";
        assert lib.assertMsg (lib.allUnique vlans) "Repeated VLAN in ${id}";
        assert lib.assertMsg (all (g: all (m: machines ? ${m} && local m) g.members) (
          attrValues site.gateways
        )) "Gateway provider outside ${id} or missing";
        assert lib.assertMsg (all (w: all (ap: (equipment.${ap}.kind or null) == "ap") w.accessPoints) (
          attrValues site.wireless
        )) "Expected access point in ${id}";
        assert lib.assertMsg (all (r: all local (attrNames r)) (
          attrValues requirements
        )) "Unresolved or remote endpoint in ${id}";
        {
          inherit (site) label;
          inherit requirements links;
          segments = mapAttrs (_: s: { inherit (s) vlan ipv4; }) site.segments;
          gateways = mapAttrs (_: g: {
            inherit (g)
              members
              networks
              sync
              upstream
              ;
          }) site.gateways;
          wireless = mapAttrs (_: w: { inherit (w) network accessPoints; }) site.wireless;
        };
      checked = {
        sites = mapAttrs localSite sites;
        inherit machines bindings;
        overlays = mapAttrs (
          id: overlay:
          assert lib.assertMsg (all (m: machines ? ${m}) (
            attrNames overlay.members
          )) "Unknown participant in ${id}";
          {
            inherit (overlay) provider members;
          }
        ) overlays;
      };
    in
    assert lib.assertMsg (all (l: sites ? ${l.site}) (attrValues locations)) "Unknown site";
    assert lib.assertMsg (lib.allUnique (
      attrNames equipment ++ attrNames guests ++ lib.concatMap (h: attrNames h.guests) (attrValues hosts)
    )) "Duplicate equipment or guest ID";
    assert lib.assertMsg (all (d: locations ? ${d.location}) (
      attrValues equipment
    )) "Unknown asset location";
    assert lib.assertMsg (all (g: hosts ? ${g.host}) (attrValues guests)) "Unknown guest host";
    assert lib.assertMsg (all (b: hosts.${b.host}.ports ? ${b.port}) (
      attrValues bindings
    )) "Unknown host port for guest";
    assert lib.assertMsg (lib.allUnique (
      map (b: "${b.host}.${b.port}") (attrValues bindings)
    )) "Conflicting guest port requirements";
    builtins.deepSeq checked checked;
in
{
  den.lib.infrastructure = {
    inherit resolve;
    fleet = resolve {
      inherit (config.den) sites overlays;
      inherit (config.den.infrastructure) guests;
      inherit (inventory) equipment locations cables;
      inherit hosts environments;
    };
  };
}
