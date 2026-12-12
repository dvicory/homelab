{ lib }:
let
  namespace = "dependency-track";
  labels = name: { "app.kubernetes.io/name" = "dependency-track-${name}"; };
  backend = name: {
    inherit namespace;
    service = "dependency-track-${name}";
    port = 8080;
    backendPodSelector = labels name;
    sameNamespaceIngress = false;
    manageBackendIngress = false;
  };
  registration = {
    displayName = "Dependency-Track";
    callbackPath = "/static/oidc-callback.html";
    public = true;
    scopes = [
      "openid"
      "profile"
      "email"
      "groups_name"
    ];
  };
  ready =
    services:
    (services.dependency-track.privateAccess or false)
    && services.dependency-track.databasePhase == "restore"
    && services.identity.phase == "normal";
  login =
    services: routes: config:
    let
      enabled = ready services;
      client = if enabled then config.oidcClients.dependency-track else registration;
      issuer = "https://${builtins.head routes.idm.hostnames}/oauth2/openid/${client.clientID}";
    in
    {
      frontend = {
        API_BASE_URL =
          if enabled then
            "https://${builtins.head routes.dependency-track-api.hostnames}"
          else
            services.dependency-track.apiBaseUrl;
        OIDC_CLIENT_ID = if enabled then client.clientID else "";
        OIDC_FLOW = "code";
        OIDC_ISSUER = if enabled then issuer else "";
        OIDC_LOGIN_BUTTON_TEXT = if enabled then "Kanidm" else "";
        OIDC_SCOPE = lib.concatStringsSep " " client.scopes;
      };
      api = lib.mapAttrsToList lib.nameValuePair {
        DT_OIDC_ENABLED = "true";
        DT_OIDC_ISSUER = issuer;
        DT_OIDC_CLIENT_ID = client.clientID;
        DT_OIDC_USERNAME_CLAIM = "preferred_username";
        DT_OIDC_USER_PROVISIONING = "true";
        DT_OIDC_TEAM_SYNCHRONIZATION = "true";
        DT_OIDC_TEAMS_CLAIM = "groups";
      };
    };
in
{
  inherit
    namespace
    labels
    backend
    registration
    ready
    login
    ;
  active =
    {
      services,
      config,
      routes,
    }:
    let
      app = config.applications.dependency-track;
      client = config.oidcClients.dependency-track;
      expected = login services routes config;
      object =
        kind: name:
        lib.findSingle (item: item.kind == kind && item.metadata.name == "dependency-track-${name}")
          (throw "Missing Dependency-Track ${kind} ${name}")
          (throw "Ambiguous Dependency-Track ${kind} ${name}")
          app.objects;
      matches =
        name: route:
        let
          target = backend name;
          service = object "Service" name;
          deployment = object "Deployment" name;
        in
        lib.matchAttrs target route
        && route.backendPodSelector == target.backendPodSelector
        && route.auth == "app-managed"
        && route.exposure == "private"
        && route.pathPrefix == "/"
        && !route.backendTLS
        && service.metadata.namespace == namespace
        && service.spec.selector == target.backendPodSelector
        && lib.any (port: port.port == target.port && port.targetPort == target.port) service.spec.ports
        && deployment.metadata.namespace == namespace
        && lib.matchAttrs target.backendPodSelector deployment.spec.template.metadata.labels;
      frontend = builtins.fromJSON (object "ConfigMap" "frontend-config").data."config.json";
      api = builtins.head (object "Deployment" "api").spec.template.spec.containers;
      oidcEnv = lib.filter (entry: lib.hasPrefix "DT_OIDC_" entry.name) api.env;
      enabled = ready services;
    in
    assert lib.assertMsg (
      !(services.dependency-track.privateAccess or false) || config.applications ? dependency-track
    ) "Dependency-Track private access requires the service to be selected, not only settings";
    assert lib.assertMsg
      (
        !enabled
        || (
          config.oidcClients ? dependency-track
          && app.namespace == namespace
          && matches "frontend" routes.dependency-track
          && matches "api" routes.dependency-track-api
          && lib.matchAttrs registration client
          && client.secret == null
          && client.eligibleGroup == services.identity.adminGroup
          && client.routeKey == namespace
          && client.clientID == namespace
          && lib.matchAttrs expected.frontend frontend
          && lib.length oidcEnv == lib.length expected.api
          && lib.all (entry: builtins.elem entry oidcEnv) expected.api
        )
      )
      "Dependency-Track native registration requires matching selected private routes and OIDC configuration";
    enabled;
}
