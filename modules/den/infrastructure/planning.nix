# A second, narrowly scoped evaluation. No plan is imported by the Den fleet.
{
  den,
  inputs,
  lib,
  ...
}:
let
  inherit (den.lib.infrastructure)
    fleet
    inventory
    inspectPlant
    resolve
    ;
  inherit (inputs.gen-schema.lib) mkInstanceRegistry;
  plantSchema = (import ./schema.nix { inherit den lib inputs; }).options.den.infrastructure;
  add =
    kind: base: extra:
    let
      collisions = lib.intersectLists (builtins.attrNames base) (builtins.attrNames extra);
    in
    assert lib.assertMsg (
      collisions == [ ]
    ) "Plan replaces ${kind}: ${lib.concatStringsSep ", " collisions}";
    base // extra;
  extend =
    fragment:
    let
      extra =
        (lib.evalModules {
          modules = [
            {
              options = {
                sites = mkInstanceRegistry den.schema.site { };
                overlays = mkInstanceRegistry den.schema.overlay { };
                infrastructure = plantSchema;
              };
              config.infrastructure.runs = lib.mkDefault { };
              config.infrastructure.catalog = lib.mkDefault { };
            }
            fragment
          ];
        }).config;
      plant = inspectPlant extra.infrastructure;
      # Resolve the additions independently so no local link, placement or gateway
      # can reach into the base. Only the overlay membership crosses this boundary.
      delta = resolve {
        inherit (extra) sites overlays;
        inherit (plant) equipment locations cables;
        hosts = { };
        environments = { };
        guests = { };
      };
      overlays =
        fleet.overlays
        // lib.mapAttrs (
          id: overlay:
          let
            original =
              fleet.overlays.${id} or {
                inherit (overlay) provider;
                members = { };
              };
          in
          assert lib.assertMsg (original.provider == overlay.provider) "Provider changed on ${id}";
          overlay // { members = add "member" original.members overlay.members; }
        ) delta.overlays;
      combined = fleet // {
        inherit overlays;
        sites = add "site" fleet.sites delta.sites;
        machines = add "machine" fleet.machines delta.machines;
      };
      checked = lib.mapAttrs (key: values: builtins.attrNames (add key inventory.${key} values)) plant;
      result = {
        inherit combined;
        added = {
          inherit (delta) sites overlays machines;
          inherit (plant) equipment locations;
        };
      };
    in
    assert lib.assertMsg (lib.all (d: d.host == null) (
      lib.attrValues plant.equipment
    )) "Plans cannot bind Den hosts";
    builtins.deepSeq checked (builtins.deepSeq result result);
in
{
  den.lib.infrastructure.extendSites = extend;
}
