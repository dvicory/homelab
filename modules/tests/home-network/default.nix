{
  lib,
  inputs,
  den,
  ...
}:
let
  network = den.lib.network.topology;
  tests = den.lib.networkTests;
  inherit (tests.layouts { inherit lib network; })
    layouts
    ports
    compiled
    variants
    ;
  inherit (compiled.dedicated) plan;
  verification = tests.verify {
    inherit
      network
      layouts
      compiled
      variants
      ports
      routers
      ;
  };
  inherit (verification) checks coverage;
  guests = builtins.attrNames test.nodes;
  fenceGuests = builtins.attrNames fencing.nodes;
  test = tests.vmTest {
    inherit plan;
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
  };
  fencing = tests.vmTest {
    plan = layouts.paired;
    fenced = true;
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
  };
  inspect = node: {
    inherit (node.networking.firewall) filterForward extraInputRules extraForwardRules;
    inherit (node.networking.nftables.tables.home-nat) content;
    inherit (node.services.dnsmasq.settings) dhcp-option dhcp-range;
    inherit (node.services.keepalived.vrrpInstances.home)
      priority
      noPreempt
      unicastPeers
      unicastSrcIp
      virtualIps
      ;
    # Inspect the merged NixOS guest, including defaults and overrides.
    inherit (node.services.dnsmasq.settings) interface server;
    inherit (node.systemd.network.networks."10-wan".dhcpV4Config) ClientIdentifier SendRelease;
    activation = node.systemd.network.networks."10-wan".linkConfig.ActivationPolicy;
    vlanIds = lib.mapAttrs' (_: d: lib.nameValuePair d.netdevConfig.Name d.vlanConfig.Id) (
      lib.filterAttrs (_: d: d.netdevConfig.Kind == "vlan") node.systemd.network.netdevs
    );
    trunk = node.systemd.network.networks."10-trunk".vlan;
    wan = node.systemd.network.networks."10-wan".networkConfig.DHCP;
  };
  routers = {
    ${plan.primary} = inspect test.nodes.primary;
    ${plan.standby} = inspect test.nodes.standby;
  };
in
{
  # Opt-in data only. No deployment target, host default or scope edge.
  config = {
    perSystem = { pkgs, system, ... }: {
      checks = {
        home-network-graph = pkgs.writeText "home-network-graph.json" (
          builtins.toJSON { inherit checks coverage; }
        );
      }
      // lib.optionalAttrs (system == "x86_64-linux") {
        home-network-failover = test;
        home-network-fencing = fencing;
      };
    };
    flake.homeNetworkChecks = {
      inherit
        checks
        coverage
        layouts
        ports
        routers
        guests
        fenceGuests
        ;
    };
  };
}
