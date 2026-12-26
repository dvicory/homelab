# Project the selected service aspects' integration facts, including private
# instances. Configuration, ingress and monitoring must agree on each target.
{ cluster, routes, lib }:
let
  inherit (cluster.settings.kubernetes) services;
  routePrefix =
    route:
    if route == null || route.pathPrefix == "/" then "" else lib.removeSuffix "/" route.pathPrefix;
  endpoint =
    routeKey: cfg:
    let
      route = if routeKey == null then null else routes.${routeKey};
      prefix = routePrefix route;
    in
    cfg.integration
    // {
      routePrefix = prefix;
      externalUrl = if route == null then null else "https://${builtins.head route.hostnames}${prefix}";
    };
  arr = kind: lib.mapAttrs (_: cfg: endpoint cfg.routeKey cfg // { inherit (cfg) role; }) services.media.${kind};
  radarr = arr "radarr";
  sonarr = arr "sonarr";
  prowlarr = endpoint "prowlarr" services.prowlarr;
  sabnzbd = endpoint "sabnzbd" services.sabnzbd;
  exporter = app: target: {
    inherit app target;
    inherit (target) namespace;
    service = "exportarr-${target.service}";
    port = 9707;
  };
in
{
  inherit routePrefix radarr sonarr prowlarr sabnzbd;
  seerr = endpoint "requests" services.seerr;
  exporters =
    map (exporter "radarr") (builtins.attrValues radarr)
    ++ map (exporter "sonarr") (builtins.attrValues sonarr)
    ++ [
      (exporter "prowlarr" prowlarr)
      (exporter "sabnzbd" sabnzbd)
    ];
  appPods = service: {
    "app.kubernetes.io/controller" = "main";
    "app.kubernetes.io/instance" = service;
    "app.kubernetes.io/name" = service;
  };
}
