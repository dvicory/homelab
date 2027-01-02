# Compare a physical-only walk with the home plan's conditional guest links.
# A NIC assigned to a guest does not prove access by either its host or guest.
{ lib, den, ... }:
let
  inherit (den.lib.network) graph physical home;
  comparePaths =
    wiredPlan: assumedPlan:
    let
      reserved = builtins.attrNames (
        lib.filterAttrs (
          id: c: c.a != assumedPlan.links.${id}.a || c.b != assumedPlan.links.${id}.b
        ) wiredPlan.links
      );
      wired = graph wiredPlan;
      projected = graph assumedPlan;
      paths =
        network: members:
        lib.concatMap (
          src:
          map (
            dst:
            let
              physicalPath = wired.reachable reserved network src dst;
              assumed = projected.reachable [ ] network src dst;
            in
            {
              inherit src dst;
              status =
                if physicalPath then
                  "wired"
                else if assumed then
                  "conditional"
                else
                  "missing";
            }
          ) (lib.filter (dst: src < dst) members)
        ) members;
    in
    lib.mapAttrs paths assumedPlan.terminals;
in
{
  den.lib.network = {
    inherit comparePaths;
    homePaths = comparePaths physical home;
  };
}
