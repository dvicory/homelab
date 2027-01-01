# Remove links and equipment from the graph without modifying declared devices.
{ lib, ... }: {
  den.lib.networkTests.scenario =
    network: graph:
    let
      inherit (builtins) attrNames elem filter;
      inherit (network)
        primary
        standby
        devices
        segments
        links
        ;
      inherit (lib) filterAttrs;
      routers = [
        primary
        standby
      ];
      aps = attrNames (filterAttrs (_: d: d.kind == "ap") devices);
      nodes =
        link:
        map (end: builtins.head (lib.splitString "." end)) [
          link.a
          link.b
        ];
    in
    {
      down ? [ ],
      stoppedHosts ? [ ],
      bundle ? false,
      lostFeeds ? [ ],
      utilityLoss ? [ ],
      broken ? [ ],
      syncLost ? false,
    }:
    let
      unavailable = lostFeeds ++ lib.subtractLists network.ups utilityLoss;
      alive =
        name:
        let
          d = devices.${name};
        in
        !(elem name down)
        && !(elem d.host down)
        && !(elem d.host stoppedHosts)
        && lib.any (
          feed:
          !(elem feed unavailable)
          && !(
            feed == "garage-poe"
            && (bundle || elem "garage" unavailable || links.alternate-power.run != "copper")
          )
        ) d.feeds;
      failedLinks = attrNames (
        filterAttrs (
          name: l: elem name broken || (bundle && l.run != null) || !(lib.all alive (nodes l))
        ) links
      );
      path = graph.reachable failedLinks;
      apPaths = lib.genAttrs aps (ap: filter (r: path "home" ap r) routers);
      fromWifi = r: lib.any (ap: elem r apPaths.${ap}) aps;
      sync = !syncLost && path "sync" primary standby;
      wanPeers = filter (r: path "wan" r "frontier") routers;
    in
    {
      officeInternetPaths = filter (
        r: segments.home.internet && fromWifi r && path "wan" r "frontier"
      ) routers;
      inherit failedLinks stoppedHosts apPaths;
      offline = filter (d: !(alive d)) (attrNames devices);
      inherit sync wanPeers;
      # A sufficient warning condition, never a decision to promote a peer.
      competingWan = !sync && wanPeers == routers;
      clientPaths = filter (r: fromWifi r) routers;
      # Physical path to the proposed ingress only. Host OS and application
      # availability are separate from a powered iDRAC.
      servicePaths = filter (
        r: !(elem "hvn-hyp1" stoppedHosts) && fromWifi r && path "services" r "hvn-hyp1"
      ) routers;
      garageRecovery = filter (d: path "oob" "rescue" d) [
        "hvn-hyp1"
        "icx"
        "mikrotik"
        standby
      ];
      mikrotikPowered = alive "mikrotik";
    };
}
