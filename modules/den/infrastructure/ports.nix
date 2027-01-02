# Socket capacity is independent of VLAN forwarding and gateway ownership.
{ lib, ... }:
let
  inherit (lib)
    attrNames
    attrValues
    mapAttrs
    filterAttrs
    ;
  # Try the most constrained drop first. Discard the witness so a successful
  # match can never be confused with a recorded patch.
  fits =
    choices:
    let
      ordered = lib.sort (a: b: builtins.length a < builtins.length b) choices;
      search =
        free: remaining:
        remaining == [ ]
        || (
          builtins.length remaining <= builtins.length free
          && lib.any (n: lib.elem n free && search (lib.remove n free) (builtins.tail remaining)) (
            builtins.head remaining
          )
        );
    in
    search (lib.unique (lib.concatLists choices)) ordered;
in
{
  den.lib.infrastructure.planPorts =
    {
      inventory,
      requirements,
      switches,
    }:
    let
      inherit (inventory) equipment catalog cables;
      links = lib.concatMapAttrs (name: c: {
        ${c.a} = name;
        ${c.b} = name;
      }) cables;
      endpoints = lib.concatLists (
        lib.mapAttrsToList (id: ports: map (alias: "${id}.${alias}") (attrNames ports)) switches
      );
      plan =
        id: ports:
        let
          device = equipment.${id};
          family = catalog.${device.model};
          models = if family.variants == [ ] then [ device.model ] else family.variants;
          needs = mapAttrs (
            alias: port:
            let
              endpoint = "${id}.${alias}";
              cable = links.${endpoint};
              peer = equipment.${builtins.head (lib.splitString "." port.physicalPeer)};
              consumer = catalog.${peer.model};
              powered = peer.poe == cable;
            in
            requirements.${endpoint}
            // {
              inherit cable;
              poe =
                if requirements.${endpoint}.reservePoePlusPlus then
                  "bt"
                else if powered then
                  consumer.poeRequired
                else
                  null;
              watts = if powered then consumer.maxWatts else 0;
              inherit powered;
            }
          ) ports;
          load = map (n: n.watts) (attrValues needs);
          watts = if lib.elem null load then null else lib.foldl' builtins.add 0 load;
          evaluate =
            model:
            let
              spec = catalog.${model};
              eligible = mapAttrs (
                alias: need:
                let
                  assigned = ports.${alias}.socket;
                  compatible =
                    socket: p:
                    (if assigned != null then socket == assigned else !(lib.elem socket (attrValues device.sockets)))
                    && p.medium == need.medium
                    && p.mbps >= need.minMbps
                    && p.management == need.management
                    && (!need.powered || p.poe != null)
                    && (need.poe == null || p.poe == "bt" || p.poe == need.poe);
                in
                attrNames (filterAttrs compatible spec.ports)
              ) needs;
              powerFits =
                if watts == 0 then
                  true
                else if watts == null || spec.poeBudgetW == null then
                  null
                else
                  watts <= spec.poeBudgetW;
            in
            {
              inherit eligible powerFits;
              socketsFit = fits (attrValues eligible);
            };
        in
        {
          inherit needs watts;
          candidates = lib.genAttrs models evaluate;
        };
    in
    assert lib.assertMsg (
      lib.sort builtins.lessThan endpoints == attrNames requirements
    ) "Switch port requirements and wired endpoints disagree";
    mapAttrs plan switches;
}
