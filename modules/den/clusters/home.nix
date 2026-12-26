{
  den,
  config,
  inputs,
  lib,
  ...
}:
let
  cluster = config.den.clusters.prod-home;
  inherit (config.den.environments.${cluster.environment}) domain backupDomain;
  hosts = name: [
    "${name}.${domain}"
    "${name}.${backupDomain}"
  ];
  kubeVersion = builtins.head (
    lib.splitString "+" inputs.nixpkgs.legacyPackages.${cluster.hostSystem}.k3s.version
  );
  route = key: auth: exposure: {
    inherit auth exposure;
    hostnames = hosts key;
  };
in
{
  perSystem =
    { system, ... }:
    {
      verificationRequirements = {
        placement-contracts = "fast";
        household-bootstrap-generated = "fast";
        prod-home-manifests-fresh = "fast";
        prod-home-manifests-schema = "fast";
        prod-home-manifests-policy = "fast";
        prod-home-policy-binding = "fast";
        verification-reports = "fast";
      }
      // lib.optionalAttrs (system == "x86_64-linux") {
        verify-kubernetes-api-secret = "native";
      };
    };

  den.clusters.prod-home = {
    environment = "prod";
    inherit domain backupDomain;
    hostSystem = "x86_64-linux";
    hostName = "hvn-hyp1";
    inherit kubeVersion;
    k8sVersion = lib.versions.majorMinor kubeVersion;
    repository = "https://github.com/dvicory/homelab.git";
    branch = "main";
    ingress = {
      mode = "direct";
      nodePort = 30443;
      trustedProxyCIDRs = [ ];
    };
    settings.kubernetes.services.identity.phase = "normal";
    settings.kubernetes.services.seerr.phase = "ready";
    settings.kubernetes.services.homarr.phase = "ready";
    routes = {
      home = route "home" "app-managed" "private" // {
        sameNamespaceIngress = false;
        # Homarr owns admission even while first-run onboarding is private.
        manageBackendIngress = false;
      };
      argocd = route "argocd" "admin-gateway" "public";
      grafana = route "grafana" "admin-gateway" "public" // {
        # Nothing in the monitoring namespace connects to Grafana.
        sameNamespaceIngress = false;
      };
      # These apps have no login of their own. Media owns in-cluster admission;
      # their Gateway policies admit only the Gateway proxy.
      radarr = route "radarr" "admin-gateway" "public" // {
        sameNamespaceIngress = false;
      };
      sonarr = route "sonarr" "admin-gateway" "public" // {
        sameNamespaceIngress = false;
      };
      sonarr-4k = route "sonarr-4k" "admin-gateway" "public" // {
        sameNamespaceIngress = false;
      };
      prowlarr = route "prowlarr" "admin-gateway" "public" // {
        sameNamespaceIngress = false;
      };
      sabnzbd = route "sabnzbd" "admin-gateway" "public" // {
        sameNamespaceIngress = false;
      };
      requests = route "requests" "app-managed" "public";
      jellyfin = route "jellyfin" "app-managed" "private";
      idm = {
        hostnames = [ "id.bzfx.net" ];
        auth = "app-managed";
        exposure = "public";
        # Kanidm owns port-specific HTTPS and LDAPS admission.
        manageBackendIngress = false;
      };
    };
    # The existing Arr instances intentionally share the host-owned media
    # namespace. Private configuration remains on each instance's own claim.
    settings.kubernetes.services.media.radarr.radarr.sharedWritablePaths = [ "/data" ];
    settings.kubernetes.services.media.sonarr = {
      sonarr.sharedWritablePaths = [ "/data" ];
      "4k" = {
        role = "4k";
        state = "sonarr-4k";
        routeKey = "sonarr-4k";
        # Both Sonarr tiers use the same administrator credential.
        apiSecretKey = "SONARR_API_KEY";
        root = "/data/library/tv-4k";
        category = "tv-4k";
        sharedWritablePaths = [ "/data" ];
        qualityProfiles = [
          "uhd-preferred"
          "web-2160p"
          "remux-web-2160p"
        ];
        defaultQualityProfile = "uhd-preferred";
      };
    };
  };

  den.aspects.prod-home = {
    includes = with den.aspects.kubernetes.services; [
      argocd
      cert-manager
      cluster-dns
      network-policy
      retained-storage
      media
      jellyfin
      homarr
      gateway
      identity
      monitoring
    ];
  };
}
