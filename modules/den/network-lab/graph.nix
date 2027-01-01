# Device and cable vertices keep parallel links distinct. A cable is
# traversable only on one of its declared broadcast domains.
{ lib, inputs, ... }:
let
  engine = inputs.gen-scope.lib;
  graph = inputs.gen-scope.inputs.gen-graph.lib;
in
{
  den.lib.networkLab.graph =
    { devices, links, ... }:
    let
      deviceOf = endpoint: builtins.head (lib.splitString "." endpoint);
      wire = id: "wire:${id}";
      cables = lib.mapAttrs' (
        id: link:
        lib.nameValuePair (wire id) {
          inherit id;
          carries = link.tagged ++ lib.optional (link.native != null) link.native;
        }
      ) links;
      scope = engine.buildRoots {
        decls = devices // cables;
        edgeGraphs = [
          {
            label = "wired";
            graph = engine.overlays (
              lib.concatLists (
                lib.mapAttrsToList (
                  id: link:
                  lib.concatMap
                    (
                      endpoint:
                      let
                        d = deviceOf endpoint;
                        w = wire id;
                      in
                      [
                        (engine.edge d w)
                        (engine.edge w d)
                      ]
                    )
                    [
                      link.a
                      link.b
                    ]
                ) links
              )
            );
          }
        ];
      };
      evaluated = engine.eval {
        inherit scope;
        attributes = {
          edges-wired = self: id: (self.node id).decls.__edges.wired or [ ];
          neighbours = self: id: engine.followEdge "wired" self id;
        };
      };
      adjacent = lib.mapAttrs (id: _: evaluated.get id "neighbours") scope.nodes;
      walk = failed: segment: source: {
        edges =
          id:
          if cables ? ${id} then
            adjacent.${id}
          else if id != source && devices.${id}.kind != "switch" then
            [ ]
          else
            builtins.filter (
              next:
              let
                c = cables.${next};
              in
              builtins.elem segment c.carries && !(builtins.elem c.id failed)
            ) adjacent.${id};
      };
    in
    {
      # Recompute connectivity after outages. All simple paths are enumerated
      # separately only for small intact rehearsal graphs, as test witnesses.
      reachable =
        failed: segment: src: dst:
        graph.canReach (walk failed segment src) src dst;
      paths =
        segment: src: dst:
        map (path: map (v: cables.${v}.id) (builtins.filter (v: cables ? ${v}) path)) (
          graph.pathsBetween (walk [ ] segment src) src dst
        );
    };
}
