{ config, lib, ... }:
let
  site = config.den.infrastructure;
  inherit (site) catalog runs;
  locations = lib.mapAttrs (_: l: { inherit (l) label ups site; }) site.locations;
  cables = lib.mapAttrs (_: c: { inherit (c) a b run; }) site.cables;
  ends = c: [
    c.a
    c.b
  ];
  owner = end: builtins.head (lib.splitString "." end);
  ports = lib.concatMap ends (lib.attrValues cables);
  used = lib.filter (r: r != null) (map (c: c.run) (lib.attrValues cables));
  equipment = lib.mapAttrs (
    id: e:
    let
      model = catalog.${e.model} or (throw "Unknown model ${e.model} on ${id}");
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
      e.poe == null || catalog.${site.equipment.${peer e.poe}.model}.kind == "switch"
    ) "PoE input must come from a switch";
    assert lib.assertMsg (
      e.alternateFeed == null || runs.${cables.${e.alternateFeed}.run} == "copper"
    ) "Alternate feed needs copper";
    assert lib.assertMsg (locations ? ${e.location}) "Unknown location on ${id}";
    {
      inherit (e)
        model
        location
        host
        alternateFeed
        poe
        ;
      inherit alternateSource;
      inherit (model) label kind;
      poweredBy = if e.poe == null then null else peer e.poe;
      feeds = [
        e.location
      ]
      ++ lib.optional (alternateSource != null) "${alternateSource}-poe";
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
    assert lib.assertMsg (lib.allUnique ports) "A physical port has more than one cable";
    assert lib.assertMsg (lib.allUnique used) "Inter-room run reused";
    assert lib.assertMsg (lib.all validCable (
      lib.attrValues cables
    )) "Cable has invalid endpoints or run";
    {
      inherit
        locations
        catalog
        equipment
        runs
        cables
        ;
    };
in
{
  den.lib.infrastructure.inventory = inventory;
}
