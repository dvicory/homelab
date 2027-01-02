# Each named link has one anchor cable. Passive continuities can extend
# either end via patch cords. Forwarding starts only at the active endpoints.
{ lib, ... }:
{
  den.lib.infrastructure.trace =
    {
      equipment,
      panels,
      patches,
      cables,
      locations,
      ...
    }:
    let
      inherit (lib)
        attrNames
        attrValues
        all
        allUnique
        concatMap
        ;
      ends = c: [
        c.a
        c.b
      ];
      sockets = concatMap ends (attrValues cables ++ attrValues patches);
      join = lib.concatMapAttrs (id: c: {
        ${c.a} = {
          inherit id;
          next = c.b;
        };
        ${c.b} = {
          inherit id;
          next = c.a;
        };
      }) patches;
      through = lib.concatMapAttrs (
        panel: p:
        lib.mergeAttrsList (
          map (port: {
            "${panel}.front.${port}" = "${panel}.rear.${port}";
            "${panel}.rear.${port}" = "${panel}.front.${port}";
          }) p.ports
        )
      ) panels;
      owner = end: builtins.head (lib.splitString "." end);
      walk =
        seen: end:
        let
          other = through.${end} or null;
          step = join.${other} or (throw "Unpatched face ${other} on the declared link");
          rest = walk (seen ++ [ end ]) step.next;
        in
        assert lib.assertMsg (!(lib.elem end seen)) "Loop at ${end}";
        if other == null then
          assert lib.assertMsg (
            equipment ? ${owner end} && builtins.length (lib.splitString "." end) == 2
          ) "Unknown endpoint ${end}";
          {
            terminal = end;
            path = [ end ];
            cords = [ ];
          }
        else
          {
            inherit (rest) terminal;
            path = [
              end
              other
            ]
            ++ rest.path;
            cords = [ step.id ] ++ rest.cords;
          };
      trace =
        _: c:
        let
          a = walk [ ] c.a;
          b = walk [ ] c.b;
          path = lib.reverseList a.path ++ b.path;
          siteOf = end: locations.${(equipment // panels).${owner end}.location}.site;
        in
        assert lib.assertMsg (all (
          end: siteOf end == siteOf a.terminal
        ) path) "Physical path crosses sites";
        {
          inherit path;
          a = a.terminal;
          b = b.terminal;
          cords = lib.reverseList a.cords ++ b.cords;
          inherit (c)
            run
            color
            label
            lengthCm
            ;
        };
      links = lib.mapAttrs trace cables;
      used = concatMap (c: c.cords) (attrValues links);
    in
    assert lib.assertMsg (allUnique (attrNames equipment ++ attrNames panels)) "Panel shadows an asset";
    assert lib.assertMsg (all (
      p: allUnique p.ports && all (port: builtins.match "[a-zA-Z0-9_-]+" port != null) p.ports
    ) (attrValues panels)) "Invalid panel face labels";
    assert lib.assertMsg (allUnique sockets) "A physical socket has more than one cable";
    assert lib.assertMsg (
      lib.sort builtins.lessThan used == attrNames patches
    ) "Patch cords must belong to exactly one complete link";
    links;
}
