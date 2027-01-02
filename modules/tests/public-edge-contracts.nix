{
  config,
  extendModules,
  lib,
  ...
}:
let
  clusterFor =
    {
      identity ? "normal",
      seerr ? "ready",
      homarr ? "ready",
    }:
    let
      fixture = extendModules {
        modules = [
          {
            den.clusters.prod-home.settings.kubernetes.services = {
              identity.phase = lib.mkForce identity;
              seerr.phase = lib.mkForce seerr;
              homarr.phase = lib.mkForce homarr;
            };
          }
        ];
      };
    in
    fixture.config.den.clusters.prod-home
    // {
      routes = fixture.config.flake.clusterRoutes.prod-home.routes;
      ingress = fixture.config.den.clusters.prod-home.ingress // {
        mode = "trustedEdges";
        trustedProxyCIDRs = peerCIDRs;
      };
    };
  environment = config.den.environments.${testCluster.environment};
  inherit (testCluster) routes;
  peerCIDRs = [
    "10.0.0.11/32"
    "10.0.0.12/32"
  ];
  testCluster = clusterFor { };
  sourceFor =
    inventory:
    import ../den/aspects/services/public-edge.nix {
      config = {
        den = {
          clusters."prod-home" = inventory;
          environments.${inventory.environment} = environment;
        };
        flake.clusterRoutes.prod-home.routes = inventory.routes;
      };
      inherit lib;
    };
  edge = sourceFor testCluster;
  inherit (config.den.aspects.kubernetes.services) gateway;
  remoteAspect = edge.den.aspects.services.remote-edge;
  homeAspect = edge.den.aspects.services.home-edge;
  tls = {
    primary = {
      certificate = "/run/edge/primary.crt";
      key = "/run/edge/primary.key";
    };
    backup = {
      certificate = "/run/edge/backup.crt";
      key = "/run/edge/backup.key";
    };
    identity = {
      certificate = "/run/edge/identity.crt";
      key = "/run/edge/identity.key";
    };
  };
  baseSettings = {
    enable = true;
    originHost = "10.0.0.10";
    originPort = 30443;
    originServerName = "origin.internal";
    originCA = "/run/edge/origin-ca.crt";
    bareRoute = "argocd";
    inherit tls;
  };
  remoteSettings = baseSettings // {
    peerAddress = "10.0.0.11";
  };
  homeSettings = baseSettings // {
    peerAddress = "10.0.0.12";
  };
  mkHost = name: settings: {
    settings = {
      services = {
        ${name} = settings;
      };
    };
  };
  unwrap = module: if module ? content then module.content else module;
  roleModule = aspect: host: unwrap (aspect.nixos { inherit host; });
  remoteModule = roleModule remoteAspect (mkHost "remote-edge" remoteSettings);
  homeModule = roleModule homeAspect (mkHost "home-edge" homeSettings);
  initialCluster = clusterFor {
    identity = "initial";
    seerr = "initial";
  };
  initialEdge = sourceFor initialCluster;
  initialRemoteModule = roleModule initialEdge.den.aspects.services.remote-edge (
    mkHost "remote-edge" remoteSettings
  );
  initialHomeModule = roleModule initialEdge.den.aspects.services.home-edge (
    mkHost "home-edge" homeSettings
  );
  provisioningCluster = clusterFor {
    identity = "provisioning";
    seerr = "initial";
  };
  provisioningEdge = sourceFor provisioningCluster;
  provisioningRemoteModule = roleModule provisioningEdge.den.aspects.services.remote-edge (
    mkHost "remote-edge" remoteSettings
  );
  provisioningHomeModule = roleModule provisioningEdge.den.aspects.services.home-edge (
    mkHost "home-edge" homeSettings
  );
  initialIdmHomeModule = roleModule initialEdge.den.aspects.services.home-edge (
    mkHost "home-edge" (homeSettings // { bareRoute = "idm"; })
  );
  provisioningIdmRemoteModule = roleModule provisioningEdge.den.aspects.services.remote-edge (
    mkHost "remote-edge" (remoteSettings // { bareRoute = "idm"; })
  );
  privatePhaseEdge =
    module:
    let
      virtualHosts = module.services.nginx.virtualHosts;
    in
    allAssertions module
    && builtins.attrNames virtualHosts == [ "_" ]
    && virtualHosts."_".default
    && virtualHosts."_".rejectSSL
    && virtualHosts."_".locations."/".return == "404";
  invalidBareRouteModule = roleModule initialEdge.den.aspects.services.remote-edge (
    mkHost "remote-edge" (remoteSettings // { bareRoute = "not-in-inventory"; })
  );
  publicRoutes = lib.filterAttrs (_: route: route.exposure == "public") routes;
  routeHosts =
    variant:
    lib.mapAttrsToList (
      name: route: builtins.elemAt route.hostnames (if name == "idm" then 0 else variant)
    ) publicRoutes;
  sorted = values: lib.sort builtins.lessThan values;
  allAssertions = module: lib.all (assertion: assertion.assertion) module.assertions;
  seerrInitialCluster = clusterFor { seerr = "initial"; };
  seerrInitialEdge = sourceFor seerrInitialCluster;
  seerrInitialRemote = roleModule seerrInitialEdge.den.aspects.services.remote-edge (
    mkHost "remote-edge" remoteSettings
  );
  seerrInitialHome = roleModule seerrInitialEdge.den.aspects.services.home-edge (
    mkHost "home-edge" homeSettings
  );
  seerrPhaseContract =
    lib.all
      (
        module:
        !(builtins.hasAttr (builtins.head routes.requests.hostnames) module.services.nginx.virtualHosts)
        && !(builtins.hasAttr (builtins.elemAt routes.requests.hostnames 1) module.services.nginx.virtualHosts)
      )
      [
        seerrInitialRemote
        seerrInitialHome
      ]
    && builtins.hasAttr (builtins.head routes.requests.hostnames) remoteModule.services.nginx.virtualHosts
    && builtins.hasAttr (builtins.elemAt routes.requests.hostnames 1) homeModule.services.nginx.virtualHosts;
  publicHome =
    inventory:
    sourceFor (
      lib.recursiveUpdate inventory {
        routes.home.exposure = "public";
      }
    );
  homarrInitialEdge = publicHome (clusterFor {
    homarr = "initial";
  });
  homarrReadyEdge = publicHome testCluster;
  homarrPhaseContract =
    lib.all
      (
        module:
        lib.all (
          hostname: !(builtins.hasAttr hostname module.services.nginx.virtualHosts)
        ) routes.home.hostnames
      )
      [
        remoteModule
        homeModule
        (roleModule homarrInitialEdge.den.aspects.services.remote-edge (
          mkHost "remote-edge" remoteSettings
        ))
        (roleModule homarrInitialEdge.den.aspects.services.home-edge (mkHost "home-edge" homeSettings))
      ]
    && builtins.hasAttr (builtins.head routes.home.hostnames) (roleModule homarrReadyEdge.den.aspects.services.remote-edge (
      mkHost "remote-edge" remoteSettings
    )).services.nginx.virtualHosts
    && builtins.hasAttr (builtins.elemAt routes.home.hostnames 1) (roleModule homarrReadyEdge.den.aspects.services.home-edge (
      mkHost "home-edge" homeSettings
    )).services.nginx.virtualHosts;
  gatewayRenderSucceeds =
    inventory:
    (builtins.tryEval (
      builtins.seq (gateway.k8s-manifests {
        cluster = inventory;
        routes = inventory.routes;
        computeResources.instance = "compute-1";
        charts = { };
        inherit lib;
      }) true
    )).success;
  emptySelectorCluster = testCluster // {
    routes = routes // {
      argocd = routes.argocd // {
        backendPodSelector = { };
      };
    };
  };
  missingSelectorCluster = testCluster // {
    routes = routes // {
      argocd = builtins.removeAttrs routes.argocd [ "backendPodSelector" ];
    };
  };
  proxyContract =
    {
      module,
      settings,
      variant,
      domain,
      tlsFamily,
    }:
    let
      virtualHosts = module.services.nginx.virtualHosts;
      hosts = routeHosts variant;
      expectedHosts = hosts ++ [
        "_"
        domain
      ];
      locations = map (hostname: virtualHosts.${hostname}.locations."/") hosts;
      tlsHosts = hosts ++ [
        domain
      ];
      tlsFor =
        hostname: if hostname == builtins.head routes.idm.hostnames then tls.identity else tlsFamily;
      target = builtins.elemAt routes.${settings.bareRoute}.hostnames (
        if settings.bareRoute == "idm" then 0 else variant
      );
    in
    module.services.nginx.enable
    && sorted (builtins.attrNames virtualHosts) == sorted expectedHosts
    && lib.all (
      location: location.proxyPass == "https://${settings.originHost}:${toString settings.originPort}"
    ) locations
    && lib.all (
      hostname:
      virtualHosts.${hostname}.sslCertificate == (tlsFor hostname).certificate
      && virtualHosts.${hostname}.sslCertificateKey == (tlsFor hostname).key
    ) tlsHosts
    && virtualHosts.${domain}.locations."/".return == "308 https://${target}$request_uri"
    && virtualHosts."_".default
    && virtualHosts."_".rejectSSL
    && virtualHosts."_".locations."/".return == "404";
  routeProxyBijection =
    proxyContract {
      module = remoteModule;
      settings = remoteSettings;
      variant = 0;
      domain = environment.domain;
      tlsFamily = tls.primary;
    }
    && proxyContract {
      module = homeModule;
      settings = homeSettings;
      variant = 1;
      domain = environment.backupDomain;
      tlsFamily = tls.backup;
    };
  rejectedEdge =
    module: !allAssertions module && builtins.attrNames module.services.nginx.virtualHosts == [ "_" ];
  identityTLSPairsRejected =
    lib.all
      (
        identity:
        lib.all rejectedEdge [
          (roleModule remoteAspect (
            mkHost "remote-edge" (
              remoteSettings
              // {
                tls = tls // {
                  inherit identity;
                };
              }
            )
          ))
          (roleModule homeAspect (
            mkHost "home-edge" (
              homeSettings
              // {
                tls = tls // {
                  inherit identity;
                };
              }
            )
          ))
        ]
      )
      [
        {
          certificate = null;
          key = null;
        }
        {
          certificate = tls.identity.certificate;
          key = null;
        }
        {
          certificate = null;
          key = tls.identity.key;
        }
        {
          certificate = "";
          key = tls.identity.key;
        }
        {
          certificate = tls.identity.certificate;
          key = "";
        }
      ];
  rejectedRoute =
    name: changes:
    let
      inventory = testCluster // {
        routes = routes // {
          ${name} = routes.${name} // changes;
        };
      };
      invalidEdge = sourceFor inventory;
    in
    lib.all rejectedEdge [
      (roleModule invalidEdge.den.aspects.services.remote-edge (mkHost "remote-edge" remoteSettings))
      (roleModule invalidEdge.den.aspects.services.home-edge (mkHost "home-edge" homeSettings))
    ];
  identityShapesRejected = lib.all (hostnames: rejectedRoute "idm" { inherit hostnames; }) [
    [ ]
    [ "" ]
    [
      "id.bzfx.net"
      "id.backup.test"
    ]
    [
      "id.bzfx.net"
      "id.bzfx.net"
    ]
  ];
  applicationShapesRejected = lib.all (hostnames: rejectedRoute "argocd" { inherit hostnames; }) [
    [ ]
    [ (builtins.head routes.argocd.hostnames) ]
    [
      ""
      (builtins.elemAt routes.argocd.hostnames 1)
    ]
    [
      (builtins.head routes.argocd.hostnames)
      (builtins.head routes.argocd.hostnames)
    ]
    (lib.reverseList routes.argocd.hostnames)
    [
      "argocd.other.test"
      (builtins.elemAt routes.argocd.hostnames 1)
    ]
  ];
  identityCollisionsRejected =
    lib.all
      (
        entry:
        lib.all
          (
            hostname:
            let
              collisionEdge = sourceFor (
                testCluster
                // {
                  routes = routes // {
                    idm = routes.idm // {
                      hostnames = [ hostname ];
                    };
                  };
                }
              );
            in
            rejectedEdge (
              roleModule collisionEdge.den.aspects.services.${entry.name} (mkHost entry.name entry.settings)
            )
          )
          [
            entry.domain
            (builtins.elemAt routes.argocd.hostnames entry.variant)
          ]
      )
      [
        {
          name = "remote-edge";
          settings = remoteSettings;
          domain = environment.domain;
          variant = 0;
        }
        {
          name = "home-edge";
          settings = homeSettings;
          domain = environment.backupDomain;
          variant = 1;
        }
      ];
  identityBareRouteContract =
    lib.all
      (
        entry:
        let
          module = roleModule entry.aspect (mkHost entry.name (entry.settings // { bareRoute = "idm"; }));
        in
        allAssertions module
        &&
          module.services.nginx.virtualHosts.${entry.domain}.locations."/".return
          == "308 https://${builtins.head routes.idm.hostnames}$request_uri"
      )
      [
        {
          aspect = remoteAspect;
          name = "remote-edge";
          settings = remoteSettings;
          domain = environment.domain;
        }
        {
          aspect = homeAspect;
          name = "home-edge";
          settings = homeSettings;
          domain = environment.backupDomain;
        }
      ];
  noIdentityTLS = tls // {
    identity = {
      certificate = null;
      key = null;
    };
  };
  gatedIdentityNeedsNoTLS =
    lib.all
      (
        phaseEdge:
        lib.all allAssertions [
          (roleModule phaseEdge.den.aspects.services.remote-edge (
            mkHost "remote-edge" (remoteSettings // { tls = noIdentityTLS; })
          ))
          (roleModule phaseEdge.den.aspects.services.home-edge (
            mkHost "home-edge" (homeSettings // { tls = noIdentityTLS; })
          ))
        ]
      )
      [
        initialEdge
        provisioningEdge
      ];
  privateIdentityEdge = sourceFor (
    testCluster
    // {
      routes = routes // {
        idm = routes.idm // {
          exposure = "private";
        };
      };
    }
  );
  privateIdentityUnpublished =
    lib.all
      (
        module:
        allAssertions module
        && !(builtins.hasAttr (builtins.head routes.idm.hostnames) module.services.nginx.virtualHosts)
      )
      [
        (roleModule privateIdentityEdge.den.aspects.services.remote-edge (
          mkHost "remote-edge" (remoteSettings // { tls = noIdentityTLS; })
        ))
        (roleModule privateIdentityEdge.den.aspects.services.home-edge (
          mkHost "home-edge" (homeSettings // { tls = noIdentityTLS; })
        ))
      ];
  homeWithoutPrimaryTLS = roleModule homeAspect (
    mkHost "home-edge" (
      homeSettings
      // {
        tls = tls // {
          primary = {
            certificate = null;
            key = null;
          };
        };
      }
    )
  );
  badOriginModule = roleModule remoteAspect (
    mkHost "remote-edge" (remoteSettings // { originHost = "198.51.100.10"; })
  );
  badPeerModule = roleModule remoteAspect (
    mkHost "remote-edge" (remoteSettings // { peerAddress = "10.0.0.99"; })
  );
  badModeCluster = testCluster // {
    ingress = testCluster.ingress // {
      mode = "direct";
    };
  };
  badTrustedModeCluster = testCluster // {
    ingress = testCluster.ingress // {
      trustedProxyCIDRs = [ ];
    };
  };
  badModeModule = roleModule ((sourceFor badModeCluster).den.aspects.services.remote-edge) (
    mkHost "remote-edge" remoteSettings
  );
  badTLSModule = roleModule remoteAspect (
    mkHost "remote-edge" (
      remoteSettings
      // {
        tls = tls // {
          primary = {
            certificate = "/run/edge/primary.crt";
            key = null;
          };
        };
      }
    )
  );
  badPathCluster = testCluster // {
    routes = routes // {
      argocd = routes.argocd // {
        pathPrefix = "/unsupported";
      };
    };
  };
  badPathModule = roleModule ((sourceFor badPathCluster).den.aspects.services.remote-edge) (
    mkHost "remote-edge" remoteSettings
  );
  badTrustedCluster = testCluster // {
    ingress = testCluster.ingress // {
      trustedProxyCIDRs = peerCIDRs ++ [ "198.51.100.10/32" ];
    };
  };
  badTrustedModule = roleModule ((sourceFor badTrustedCluster).den.aspects.services.remote-edge) (
    mkHost "remote-edge" remoteSettings
  );
  failures = lib.filterAttrs (_: value: !value) {
    route-proxy-bijection = routeProxyBijection;
    valid-origin-and-peer-configuration = allAssertions remoteModule && allAssertions homeModule;
    initial-private-edge-rejects-unmatched =
      privatePhaseEdge initialRemoteModule && privatePhaseEdge initialHomeModule;
    provisioning-private-edge-rejects-unmatched =
      privatePhaseEdge provisioningRemoteModule && privatePhaseEdge provisioningHomeModule;
    gated-identity-bare-route-rejects-unmatched =
      privatePhaseEdge initialIdmHomeModule && privatePhaseEdge provisioningIdmRemoteModule;
    invalid-bare-route-inventory-key-rejected = !allAssertions invalidBareRouteModule;
    seerr-native-auth-phase-boundary = seerrPhaseContract;
    homarr-private-and-onboarding-unpublished = homarrPhaseContract;
    public-origin-rejected = !allAssertions badOriginModule;
    undeclared-peer-rejected = !allAssertions badPeerModule;
    incomplete-tls-rejected = !allAssertions badTLSModule;
    invalid-identity-tls-fails-closed = identityTLSPairsRejected;
    malformed-identity-routes-fail-closed = identityShapesRejected;
    malformed-application-routes-fail-closed = applicationShapesRejected;
    identity-hostname-collisions-fail-closed = identityCollisionsRejected;
    unsupported-identity-prefix-rejected = rejectedRoute "idm" { pathPrefix = "/unsupported"; };
    identity-bare-domain-redirect = identityBareRouteContract;
    gated-identity-needs-no-certificate = gatedIdentityNeedsNoTLS;
    private-identity-unpublished = privateIdentityUnpublished;
    home-identity-independent-of-primary-tls = allAssertions homeWithoutPrimaryTLS;
    unsupported-prefix-rejected = !allAssertions badPathModule;
    direct-mode-edge-rejected = !allAssertions badModeModule;
    gateway-direct-with-peers-rejected = !gatewayRenderSucceeds badModeCluster;
    gateway-trusted-without-peers-rejected = !gatewayRenderSucceeds badTrustedModeCluster;
    non-private-trusted-peer-rejected = !allAssertions badTrustedModule;
    empty-backend-selector-rejected = !gatewayRenderSucceeds emptySelectorCluster;
    missing-backend-selector-rejected = !gatewayRenderSucceeds missingSelectorCluster;
  };
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.public-edge-contracts =
        assert lib.assertMsg (failures == { })
          "Public-edge contract checks failed: ${builtins.concatStringsSep ", " (builtins.attrNames failures)}";
        pkgs.writeText "public-edge-contracts" "ok\n";
    };
}
