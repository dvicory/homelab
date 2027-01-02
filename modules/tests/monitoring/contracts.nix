# Inspect canonical output at build time, as media-contracts does. The independent
# prod-home-manifests-fresh gate checks it against each native renderer; importing
# application.objects here would force foreign-platform Helm during inventory.
{
  config,
  lib,
  self,
  ...
}:
let
  cluster = config.den.clusters.prod-home;
  hvn = self.nixosConfigurations.${cluster.hostName}.config;
  telemetry = hvn.homelab.monitoring;
  compute = config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute;
  bridgeAddress = builtins.head (
    lib.splitString "/"
      (lib.findFirst (
        network: network.name == compute.network
      ) null hvn.virtualisation.incus.preseed.networks).config."ipv4.address"
  );
  hostChecks = {
    "the host exporter listens beyond the compute bridge address" =
      hvn.systemd.sockets.host-telemetry-node-exporter.socketConfig.ListenStream
      == "${bridgeAddress}:9100"
      && telemetry.listenAddress == bridgeAddress;
    "the host firewall admits something other than the guest on the compute bridge" =
      hvn.networking.firewall.extraInputRules
      == ''iifname "${compute.network}" ip saddr ${compute.address} tcp dport 9100 accept'';
    "a host telemetry unit is wanted by a target that activation waits on" =
      lib.all (unit: hvn.systemd.services.${unit}.wantedBy == [ ])
        [
          "host-telemetry-node-exporter"
          "host-telemetry-zpool-status"
          "host-telemetry-smart-status"
        ];
  };
in
{
  perSystem =
    { pkgs, ... }:
    let
      rendered = ../../../generated/manifests + "/${cluster.name}";
      python = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      collector = pkgs.victoriametrics;
      contractInputs = pkgs.writeText "monitoring-contract-inputs.json" (
        builtins.toJSON {
          inherit hostChecks;
          collectorVersion = collector.version;
          routes = config.flake.clusterRoutes.${cluster.name}.routes;
          probeOrigin = "https://${compute.address}:${toString cluster.ingress.nodePort}";
          adminGroup = cluster.settings.kubernetes.services.identity.adminGroup;
          metricsPath = compute.retainedPaths.monitoring-metrics.guestPath;
          metricsOwner = {
            inherit (compute.retainedPaths.monitoring-metrics) uid gid;
          };
          markerPath = "${compute.stateGuestPath}/${compute.stateMarker}";
        }
      );
    in
    {
      checks.monitoring-contracts =
        pkgs.runCommand "monitoring-contracts"
          {
            nativeBuildInputs = [
              python
              pkgs.openssl
              collector
            ];
            # The real collector talks only to loopback TLS fixtures.
            __darwinAllowLocalNetworking = true;
          }
          ''
            python ${./_monitoring-contracts.py} ${rendered} ${contractInputs}
            python ${./_monitoring-kubelet-tls.py} ${rendered}/monitoring
            touch $out
          '';
    };
}
