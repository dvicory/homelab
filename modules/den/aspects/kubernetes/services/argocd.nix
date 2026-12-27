{ lib, ... }:
let
  validateLine = pkgs: pattern: ''
    set -eu
    [ "$(${pkgs.coreutils}/bin/wc -l < "$1")" -eq 0 ]
    ${pkgs.gnugrep}/bin/grep -aExq -- ${lib.escapeShellArg pattern} "$1"
  '';
in
{
  den.aspects.kubernetes.services.argocd.verification = {
    all.argocd-application-health = "fast";
    all.ssa-defaults-contracts = "fast";
    x86_64-linux.verify-kubernetes-api-argo = "native";
  };

  den.aspects.kubernetes.services.argocd = {
    route-metadata.routes.argocd = lib.mapAttrs (_: lib.mkDefault) {
      namespace = "argocd";
      service = "argocd-server";
      port = 80;
      backendPodSelector = {
        "app.kubernetes.io/instance" = "argocd";
        "app.kubernetes.io/name" = "argocd-server";
      };
      displayName = "Argo CD";
    };
    native-oidc =
      { cluster, ... }:
      lib.optionalAttrs (cluster.routes ? argocd) {
        argocd = {
          callbackPath = "/auth/callback";
          landingPath = "/auth/login";
          scopes = lib.mkDefault [
            "openid"
            "profile"
            "email"
            "groups_name"
          ];
          secret = {
            name = lib.mkDefault "argocd-kanidm-oidc";
            key = lib.mkDefault "clientSecret";
            labels."app.kubernetes.io/part-of" = "argocd";
          };
        };
      };
    compute-resources.runtimeSecrets = {
      "argocd--argocd-secret--admin.password" = {
        namespace = "argocd";
        name = "argocd-secret";
        key = "admin.password";
        format = "single-line";
        validator =
          pkgs:
          pkgs.writeShellScript "validate-argocd-bcrypt" (
            validateLine pkgs ''\$2[aby]\$(0[4-9]|[12][0-9]|3[01])\$[./A-Za-z0-9]{53}''
          );
      };
      "argocd--argocd-secret--admin.passwordMtime" = {
        namespace = "argocd";
        name = "argocd-secret";
        key = "admin.passwordMtime";
        format = "single-line";
        validator =
          pkgs:
          pkgs.writeShellScript "validate-argocd-password-time" ''
            ${validateLine pkgs "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:[0-9]{2})"}
            ${pkgs.coreutils}/bin/date -u -f "$1" +%s
          '';
      };
      "argocd--argocd-secret--server.secretkey" = {
        namespace = "argocd";
        name = "argocd-secret";
        key = "server.secretkey";
        generator = "alnum-no-newline";
        validator =
          pkgs:
          pkgs.writeShellScript "validate-argocd-server-key" (validateLine pkgs "[A-Za-z0-9+/=_-]{32,}");
      };
    };
    k8s-manifests =
      {
        cluster,
        config,
        charts,
        lib,
        routes,
        ...
      }:
      let
        identity = cluster.settings.kubernetes.services.identity;
        oidc = config.oidcClients.argocd;
        identityNormal = identity.phase == "normal";
        idmHostname = builtins.head routes.idm.hostnames;
        route = routes.${oidc.routeKey};
        urls = map (hostname: "https://${hostname}") route.hostnames;
        beforeWorkloads.metadata.annotations."argocd.argoproj.io/sync-wave" = "-1";
        # Argo CD parses oidc.config as YAML; JSON is valid YAML.
        # Kanidm 1.11 requires PKCE; Argo CD 3.5 performs it server-side
        # and still authenticates with the client secret.
        oidcConfig = {
          name = "Kanidm";
          issuer = "https://${idmHostname}/oauth2/openid/${oidc.clientID}";
          clientID = oidc.clientID;
          clientSecret = "$" + oidc.secret.name + ":" + oidc.secret.key;
          requestedScopes = oidc.scopes;
          enablePKCEAuthentication = true;
        };
      in
      {
        applications.argocd-retained = {
          namespace = "argocd";
          annotations."argocd.argoproj.io/sync-wave" = "-3";
          createNamespace = false;
          retained = true;
          objects = [
            {
              apiVersion = "v1";
              kind = "Namespace";
              metadata = {
                name = "argocd";
                annotations."argocd.argoproj.io/sync-options" = "Prune=false,Delete=false";
              };
            }
          ];
        };

        applications.argocd = {
          namespace = "argocd";
          createNamespace = false;
          annotations."argocd.argoproj.io/sync-wave" = "-2";
          # Keep the server isolated even before Gateway publication.
          resources.networkPolicies.argocd-server-local-ingress = beforeWorkloads // {
            spec = {
              podSelector.matchLabels = route.backendPodSelector;
              policyTypes = [ "Ingress" ];
              ingress = [
                {
                  from = [ { namespaceSelector.matchLabels."kubernetes.io/metadata.name" = route.namespace; } ];
                }
              ];
            };
          };
          helm.releases.argocd = {
            chart = charts.argoproj.argo-cd;
            transformer = map (
              object:
              if object.kind == "NetworkPolicy" then lib.recursiveUpdate object beforeWorkloads else object
            );
            values = {
              # Same-minor security fixes: GHSA-fmxq-cgp8-87wp and GHSA-j6cw-g6p4-7hch.
              global.image.tag = "v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335";
              redis.image.repository = "docker.io/library/redis";
              redis.image.tag = "8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763";
              nameOverride = "argocd";
              global.networkPolicy.create = false;
              controller.networkPolicy.create = true;
              redis.networkPolicy.create = true;
              # Application health and sync status for monitoring, plus
              # source comparison errors as argocd_app_condition.
              controller.metrics.enabled = true;
              controller.extraArgs = [
                "--metrics-application-conditions"
                "ComparisonError"
              ];
              repoServer.networkPolicy.create = true;
              crds = {
                install = true;
                keep = true;
              };
              configs = {
                cm = {
                  "application.resourceTrackingMethod" = "annotation";
                  "resource.customizations.health.argoproj.io_Application" = ''
                    hs = {}
                    hs.status = "Progressing"
                    hs.message = ""
                    if obj.status ~= nil then
                      for _, condition in ipairs(obj.status.conditions or {}) do
                        if condition.type == "ComparisonError" then
                          return {status = "Degraded", message = "Application source comparison failed"}
                        end
                      end
                      if obj.status.health ~= nil then
                        hs.status = obj.status.health.status
                        if obj.status.health.message ~= nil then
                          hs.message = obj.status.health.message
                        end
                      end
                    end
                    return hs
                  '';
                  # Argo CD picks the sign-in callback that matches the
                  # request's hostname from url and additionalUrls.
                  url = builtins.head urls;
                  additionalUrls = builtins.toJSON (builtins.tail urls);
                  # The local `admin` account exists only until Kanidm
                  # sign-in does. It cannot serve as break-glass: it sits
                  # behind the Gateway's Kanidm gate, so it is unreachable
                  # whenever Kanidm is down. Recovery uses kubectl on the
                  # host instead (docs/operations/identity.md).
                  "admin.enabled" = !identityNormal;
                }
                // lib.optionalAttrs identityNormal {
                  "oidc.config" = builtins.toJSON oidcConfig;
                };
                # Deny by default. Only the Kanidm administrator group, as
                # emitted in the `groups` claim, receives Argo CD's admin role.
                rbac = {
                  "policy.default" = "";
                  "policy.csv" = lib.optionalString identityNormal "g, ${identity.adminGroup}, role:admin\n";
                  scopes = "[groups]";
                };
                # Credentials are provisioned at runtime from host-staged files;
                # never generate or embed administrator values during evaluation.
                secret.createSecret = false;
                params."server.insecure" = true;
              };
              server = {
                replicas = 1;
                insecure = true;
                service.type = "ClusterIP";
                service.servicePortHttp = 80;
                networkPolicy.create = false;
              };
              dex.enabled = false;
              notifications.enabled = false;
              applicationSet.replicas = 1;
              redis-ha.enabled = false;
            };
          };
        };
      };
  };
}
