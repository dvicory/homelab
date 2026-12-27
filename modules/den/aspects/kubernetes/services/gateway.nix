{ ... }:
{
  den.aspects.kubernetes.services.gateway.verification = {
    all.public-edge-contracts = "fast";
    x86_64-linux.public-edge-runtime = "vm";
    x86_64-linux.verify-kubernetes-api-gateway = "native";
  };

  den.aspects.kubernetes.services.gateway.k8s-manifests =
    {
      cluster,
      computeResources,
      charts,
      lib,
      routes,
      ...
    }:
    let
      namespace = "gateway";
      peers = cluster.ingress.trustedProxyCIDRs;
      gatewayImage = "docker.io/envoyproxy/gateway:v1.9.3@sha256:192fc9bdadb6d2462e8cf7bd702ce3dd9648f3310c6038787448a1f509b7cd9f";
      # v1.39.5's distroless bundle still trusted the compromised eMudhra CAs.
      # https://gateway.envoyproxy.io/news/releases/notes/v1.9.3/
      proxyImage = "docker.io/envoyproxy/envoy:distroless-v1.39.6@sha256:1cac8b3a2f72d5a0918f54d7b49e68aae0b0ba325c2d50c8a9a3fff7a4d1f994";
      listenerPort = 443;
      # Envoy Gateway binds a privileged listener port (below 1024) at the
      # port plus 10000 inside the proxy pod, so the pod never needs
      # CAP_NET_BIND_SERVICE. Pod-level rules must use this port.
      proxyContainerPort = listenerPort + 10000;
      originModeValid =
        (cluster.ingress.mode == "direct" && peers == [ ])
        || (cluster.ingress.mode == "trustedEdges" && peers != [ ]);
      identityNormal = cluster.settings.kubernetes.services.identity.phase == "normal";
      defaultTimeouts = {
        request = "15s";
        backendRequest = "15s";
      };
      publishedRoutes = lib.filterAttrs (
        name: route:
        route.auth != "admin-gateway"
        && (name != "requests" || cluster.settings.kubernetes.services.seerr.phase == "ready")
        && (
          name != "home" || (identityNormal && cluster.settings.kubernetes.services.homarr.phase == "ready")
        )
      ) routes;
      adminPublishedRoutes =
        if identityNormal then lib.filterAttrs (_: route: route.auth == "admin-gateway") routes else { };
      retained = {
        "argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
      };
      object = apiVersion: kind: name: ns: spec: {
        inherit apiVersion kind spec;
        metadata = {
          inherit name;
          namespace = ns;
        };
      };
      target = kind: name: {
        group = "gateway.networking.k8s.io";
        inherit kind name;
      };
      gatewayTarget = [ (target "Gateway" "household") ];
      proxySelector.matchLabels = {
        "gateway.envoyproxy.io/owning-gateway-namespace" = namespace;
        "gateway.envoyproxy.io/owning-gateway-name" = "household";
      };
      routeObjects =
        routeSet:
        lib.mapAttrsToList (
          name: route:
          let
            timeouts = if route.timeouts == null then defaultTimeouts else route.timeouts;
          in
          object "gateway.networking.k8s.io/v1" "HTTPRoute" name namespace {
            # Argo CD owns parentRefs, rules and backendRefs as whole atomic
            # lists and compares them without CRD defaults. Spell out every
            # Gateway API v1.6.1 default inside them (group, kind, weight), or
            # the API server's defaults show up as permanent OutOfSync.
            parentRefs = [
              {
                group = "gateway.networking.k8s.io";
                kind = "Gateway";
                name = "household";
              }
            ];
            inherit (route) hostnames;
            rules = [
              {
                matches = [
                  {
                    path = {
                      type = "PathPrefix";
                      value = route.pathPrefix;
                    };
                  }
                ];
                inherit timeouts;
                filters = [
                  {
                    type = "RequestHeaderModifier";
                    requestHeaderModifier.remove = [
                      "X-Real-IP"
                      "X-Forwarded-User"
                      "X-Forwarded-Email"
                      "X-Auth-Request-User"
                      "X-Auth-Request-Email"
                      "Remote-User"
                      "Forwarded"
                    ];
                  }
                ];
                backendRefs = [
                  {
                    group = "";
                    kind = "Service";
                    name = route.service;
                    inherit (route) namespace port;
                    weight = 1;
                  }
                ];
              }
            ];
          }
        ) routeSet;
      grantObjects =
        routeSet:
        lib.mapAttrsToList (
          name: route:
          object "gateway.networking.k8s.io/v1beta1" "ReferenceGrant" "gateway-${name}" route.namespace {
            from = [
              {
                group = "gateway.networking.k8s.io";
                kind = "HTTPRoute";
                inherit namespace;
              }
            ];
            to = [
              {
                group = "";
                kind = "Service";
                name = route.service;
              }
            ];
          }
        ) routeSet;
      tlsObjects =
        routeSet:
        lib.mapAttrsToList (
          name: route:
          object "gateway.networking.k8s.io/v1" "BackendTLSPolicy" name route.namespace {
            targetRefs = [
              {
                group = "";
                kind = "Service";
                name = route.service;
              }
            ];
            validation = {
              hostname = route.backendHostname;
              wellKnownCACertificates = "System";
            };
          }
        ) (lib.filterAttrs (_: route: route.backendTLS) routeSet);
      isolationObjects =
        routeSet:
        lib.mapAttrsToList (
          name: route:
          let
            backend = lib.optionalAttrs (route.backendPodPort != null) {
              ports = [
                {
                  protocol = "TCP";
                  port = route.backendPodPort;
                }
              ];
            };
          in
          object "networking.k8s.io/v1" "NetworkPolicy" "gateway-${name}-backend-ingress" route.namespace {
            podSelector.matchLabels = route.backendPodSelector;
            policyTypes = [ "Ingress" ];
            # This policy isolates the backend, so by default it keeps the
            # backend open to its own namespace, where its in-cluster clients
            # usually run. A route with sameNamespaceIngress = false leaves
            # those clients to the backend owner's own policy.
            ingress =
              lib.optional route.sameNamespaceIngress (backend // {
                from = [ { namespaceSelector.matchLabels."kubernetes.io/metadata.name" = route.namespace; } ];
              })
              ++ [
                (backend // {
                  from = [
                    {
                      namespaceSelector.matchLabels."kubernetes.io/metadata.name" = namespace;
                      podSelector = proxySelector;
                    }
                  ];
                })
              ];
          }
        ) (lib.filterAttrs (_: route: route.manageBackendIngress) routeSet);
      publishedRouteObjects = routeObjects publishedRoutes;
      backendGrants = grantObjects publishedRoutes;
      backendTLS = tlsObjects publishedRoutes;
      backendIsolation = isolationObjects publishedRoutes;
      adminObjects =
        map
          (
            resource:
            if resource.kind == "HTTPRoute" then
              resource
              // {
                metadata = resource.metadata // {
                  annotations."argocd.argoproj.io/sync-wave" = "0";
                };
              }
            else
              resource
          )
          (
            routeObjects adminPublishedRoutes
            ++ grantObjects adminPublishedRoutes
            ++ tlsObjects adminPublishedRoutes
            ++ isolationObjects adminPublishedRoutes
          );
      backendSelectorsValid = lib.all (
        route: route ? backendPodSelector && route.backendPodSelector != { }
      ) (builtins.attrValues routes);
    in
    assert lib.assertMsg backendSelectorsValid "Gateway routes require a non-empty backendPodSelector";
    assert lib.assertMsg (lib.all (route: !route.backendTLS || route.backendHostname != null) (
      builtins.attrValues routes
    )) "TLS Gateway routes require backendHostname";
    assert lib.assertMsg originModeValid "Gateway ingress mode and trusted edge CIDRs disagree";
    {
      applications.gateway-retained = {
        inherit namespace;
        annotations."argocd.argoproj.io/sync-wave" = "-2";
        retained = true;
        objects = [
          {
            apiVersion = "v1";
            kind = "Namespace";
            metadata = {
              name = namespace;
              annotations = retained;
            };
          }
        ];
      };
      applications.gateway-crds = {
        inherit namespace;
        annotations."argocd.argoproj.io/sync-wave" = "0";
        finalizer = "foreground";
        helm.releases.gateway-crds = {
          chart = charts.envoyproxy.gateway-crds-helm;
          values.crds = {
            gatewayAPI = {
              enabled = true;
              channel = "experimental";
            };
            envoyGateway.enabled = true;
          };
        };
        syncPolicy.syncOptions.serverSideApply = true;
      };
      applications.gateway-controller = {
        inherit namespace;
        annotations."argocd.argoproj.io/sync-wave" = "1";
        finalizer = "foreground";
        helm.releases.envoy-gateway = {
          # Keep the separately managed CRDs unchanged; this patch chart supplies
          # the controller's matching service-account/fullname environment.
          chart = lib.helm.downloadHelmChart {
            repo = "oci://registry-1.docker.io/envoyproxy";
            chart = "gateway-helm";
            version = "1.9.3";
            chartHash = "sha256-PAMhV2B9e2K1l8Ok6A8bTZBdBQAl1cMXv4+dflZGo0w=";
          };
          includeCRDs = false;
          values = {
            crds.enabled = false;
            global.images = {
              envoyGateway.image = gatewayImage;
              envoyProxy.image = proxyImage;
            };
            deployment.replicas = 1;
            config.envoyGateway = {
              provider.kubernetes.deploy.type = "GatewayNamespace";
              provider.kubernetes.shutdownManager.image = gatewayImage;
              extensionApis.enableBackend = true;
            };
          };
        };
      };
      applications.identity-gateway = lib.mkIf identityNormal {
        inherit namespace;
        annotations."argocd.argoproj.io/sync-wave" = "4";
        finalizer = "foreground";
        objects = adminObjects;
      };
      applications.gateway = {
        inherit namespace;
        annotations."argocd.argoproj.io/sync-wave" = "3";
        finalizer = "foreground";
        objects = [
          {
            apiVersion = "gateway.networking.k8s.io/v1";
            kind = "GatewayClass";
            metadata.name = "envoy";
            spec.controllerName = "gateway.envoyproxy.io/gatewayclass-controller";
          }
          (object "gateway.envoyproxy.io/v1alpha1" "EnvoyProxy" "household" namespace {
            provider = {
              type = "Kubernetes";
              kubernetes = {
                envoyDeployment = {
                  replicas = 1;
                  container.image = proxyImage;
                  pod.nodeSelector."kubernetes.io/hostname" = computeResources.instance;
                };
                envoyService = {
                  name = "household-origin";
                  type = "NodePort";
                  externalTrafficPolicy = "Local";
                  patch = {
                    type = "StrategicMerge";
                    value.spec.ports = [
                      {
                        name = "https";
                        port = listenerPort;
                        nodePort = cluster.ingress.nodePort;
                      }
                    ];
                  };
                };
              };
            };
            # Stock OAuth2 diagnostics can include credential material.
            logging.level = {
              default = "warn";
              oauth2 = "critical";
            };
            telemetry.accessLog.settings = [
              {
                format = {
                  type = "JSON";
                  json = {
                    timestamp = "%START_TIME%";
                    client = "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%";
                    method = "%REQ(:METHOD)%";
                    path = "%PATH(NQ)%";
                    host = "%REQ(:AUTHORITY)%";
                    status = "%RESPONSE_CODE%";
                    duration_ms = "%DURATION%";
                    request_id = "%REQ(X-REQUEST-ID)%";
                    response_flags = "%RESPONSE_FLAGS%";
                    upstream = "%UPSTREAM_HOST%";
                  };
                };
                sinks = [
                  {
                    type = "File";
                    file.path = "/dev/stdout";
                  }
                ];
              }
            ];
          })
          (object "gateway.networking.k8s.io/v1" "Gateway" "household" namespace {
            gatewayClassName = "envoy";
            infrastructure.parametersRef = {
              group = "gateway.envoyproxy.io";
              kind = "EnvoyProxy";
              name = "household";
            };
            listeners = [
              {
                name = "https";
                protocol = "HTTPS";
                port = listenerPort;
                allowedRoutes.namespaces.from = "Same";
                tls = {
                  mode = "Terminate";
                  certificateRefs = [
                    {
                      group = "";
                      kind = "Secret";
                      name = "gateway-tls";
                    }
                    {
                      group = "";
                      kind = "Secret";
                      namespace = routes.idm.namespace;
                      name = "kanidm-tls";
                    }
                  ];
                };
              }
            ];
          })
          (object "gateway.networking.k8s.io/v1beta1" "ReferenceGrant" "gateway-identity-certificate"
            routes.idm.namespace
            {
              from = [
                {
                  group = "gateway.networking.k8s.io";
                  kind = "Gateway";
                  inherit namespace;
                }
              ];
              to = [
                {
                  group = "";
                  kind = "Secret";
                  name = "kanidm-tls";
                }
              ];
            }
          )
          (object "gateway.envoyproxy.io/v1alpha1" "ClientTrafficPolicy" "trusted-edges" namespace {
            targetRefs = gatewayTarget;
            clientIPDetection =
              if cluster.ingress.mode == "direct" then
                { directSourceIP = { }; }
              else
                {
                  xForwardedFor.trustedCIDRs = peers;
                };
            headers.requestID =
              if cluster.ingress.mode == "trustedEdges" then "PreserveOrGenerate" else "Generate";
          })
        ]
        # An empty proxy allowlist selects direct-source mode. Omit the ingress
        # policy instead of rendering a policy that denies every NodePort client.
        ++ lib.optional (peers != [ ]) (
          object "networking.k8s.io/v1" "NetworkPolicy" "private-origin" namespace {
            podSelector = proxySelector;
            policyTypes = [ "Ingress" ];
            ingress = [
              {
                from = map (cidr: { ipBlock = { inherit cidr; }; }) peers;
                ports = [
                  {
                    protocol = "TCP";
                    port = proxyContainerPort;
                  }
                ];
              }
            ];
          }
        )
        ++ publishedRouteObjects
        ++ backendGrants
        ++ backendTLS
        ++ backendIsolation;
      };
    };
}
