# Derive what each endpoint needs without consulting any cable or port profile.
{ lib, ... }:
{
  den.lib.network.requirements =
    site:
    let
      require =
        network: kind: source: endpoints:
        map (endpoint: {
          inherit network endpoint;
          reason = { inherit kind source; };
        }) endpoints;
      collect = f: attrs: lib.concatLists (lib.mapAttrsToList f attrs);
      requests =
        collect (
          name: gateway:
          lib.concatMap (network: require network "gateway" name gateway.members) gateway.networks
          ++ lib.optionals (gateway.sync != null) (require gateway.sync "sync" name gateway.members)
          ++ lib.optionals (gateway.upstream != null) (
            require gateway.upstream.network "upstream" name (gateway.members ++ [ gateway.upstream.endpoint ])
          )
        ) site.gateways
        ++ collect (ssid: w: require w.network "ssid" ssid w.accessPoints) site.wireless
        ++ collect (network: require network "attachment" null) site.attachments;
    in
    assert lib.assertMsg (lib.all (r: site.segments ? ${r.network}) requests) "Unknown local network";
    lib.mapAttrs (
      network: _:
      lib.mapAttrs (_: entries: map (r: r.reason) entries) (
        lib.groupBy (r: r.endpoint) (builtins.filter (r: r.network == network) requests)
      )
    ) site.segments;
}
