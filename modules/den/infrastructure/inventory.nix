{
  config,
  lib,
  den,
  ...
}:
let
  evaluate =
    site:
    let
      inherit (site)
        catalog
        runs
        racks
        panels
        patches
        bundles
        ;
      locations = lib.mapAttrs (_: l: { inherit (l) label ups site; }) site.locations;
      cables = den.lib.infrastructure.trace site;
      ends = c: [
        c.a
        c.b
      ];
      owner = end: builtins.head (lib.splitString "." end);
      mounted = lib.attrValues site.equipment ++ lib.attrValues panels;
      occupies =
        d:
        if d.unit == null then
          [ ]
        else
          map (n: "${d.rack}.${toString n}") (
            lib.range d.unit (d.unit + (if d.height == null then 1 else d.height) - 1)
          );
      validMount =
        d:
        locations ? ${d.location}
        && (
          if d.rack == null then
            d.unit == null
          else
            racks ? ${d.rack}
            && racks.${d.rack}.location == d.location
            && (
              d.unit == null
              || racks.${d.rack}.units == null
              || d.unit + builtins.length (occupies d) - 1 <= racks.${d.rack}.units
            )
        );
      ports = lib.concatMap ends (lib.attrValues cables);
      used = lib.filter (r: r != null) (map (c: c.run) (lib.attrValues cables));
      equipment = lib.mapAttrs (
        id: e:
        let
          model = catalog.${e.model} or (throw "Unknown model ${e.model} on ${id}");
          poweredBy = if e.poe == null then null else peer e.poe;
          alternateSource =
            if e.alternateFeed == null then null else site.equipment.${peer e.alternateFeed}.location;
          peer =
            cable:
            let
              endpoints = map owner (ends cables.${cable});
            in
            assert lib.assertMsg (lib.elem id endpoints) "Power feed ${cable} misses ${id}";
            builtins.head (lib.remove id endpoints);
        in
        assert lib.assertMsg (
          lib.allUnique (lib.attrValues e.sockets)
          && lib.all (alias: lib.elem "${id}.${alias}" ports && model.ports ? ${e.sockets.${alias}}) (
            lib.attrNames e.sockets
          )
        ) "Unresolved or duplicate socket mapping on ${id}";
        assert lib.assertMsg (
          e.poe == null
          || (
            catalog.${site.equipment.${poweredBy}.model}.kind == "switch"
            && (cables.${e.poe}.run == null || runs.${cables.${e.poe}.run} == "copper")
          )
        ) "PoE input must come from a switch";
        assert lib.assertMsg (
          e.alternateFeed == null || runs.${cables.${e.alternateFeed}.run} == "copper"
        ) "Alternate feed needs copper";
        assert lib.assertMsg (locations ? ${e.location}) "Unknown location on ${id}";
        {
          inherit (e)
            model
            rack
            unit
            height
            serial
            transceivers
            sockets
            location
            host
            alternateFeed
            poe
            ;
          inherit alternateSource poweredBy;
          inherit (model) label kind;
          # No power equipment inventory required. Local supply is the existing
          # room assumption. A remote PoE input replaces that default.
          supplies = [
            (
              if poweredBy == null then
                { location = e.location; }
              else
                {
                  device = poweredBy;
                  cable = e.poe;
                }
            )
          ]
          ++ lib.optional (alternateSource != null) {
            location = alternateSource;
            cable = e.alternateFeed;
          };

        }
      ) site.equipment;
      validCable =
        c:
        let
          a = equipment.${owner c.a};
          b = equipment.${owner c.b};
        in
        owner c.a != owner c.b
        && locations.${a.location}.site == locations.${b.location}.site
        && (a.location != b.location) == (c.run != null)
        && (c.run == null || runs ? ${c.run});
      inventory =
        assert lib.assertMsg (lib.all (r: locations ? ${r.location}) (
          lib.attrValues racks
        )) "Unknown rack location";
        assert lib.assertMsg (
          lib.all validMount mounted && lib.allUnique (lib.concatMap occupies mounted)
        ) "Invalid or overlapping rack placement";
        assert lib.assertMsg (lib.all (rs: lib.allUnique rs && lib.all (r: runs ? ${r}) rs) (
          lib.attrValues bundles
        )) "Unknown or repeated run in bundle";
        assert lib.assertMsg (lib.allUnique used) "Inter-room run reused";
        assert lib.assertMsg (lib.all validCable (
          lib.attrValues cables
        )) "Cable has invalid endpoints or run";
        {
          inherit
            locations
            racks
            panels
            patches
            bundles
            catalog
            equipment
            runs
            cables
            ;
        };
    in
    inventory;
in
{
  den.lib.infrastructure.inspectPlant = evaluate;
  den.lib.infrastructure.inventory = evaluate config.den.infrastructure;
}
