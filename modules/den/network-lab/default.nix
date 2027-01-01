{
  lib,
  config,
  inputs,
  den,
  ...
}:
let
  network = config.den.networkLabs.home;
  lab = den.lib.networkLab;
  inherit (lab.layouts { inherit lib network; })
    layouts
    ports
    compiled
    variants
    ;
  inherit (compiled.dedicated) plan;
  verification = lab.verify {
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
  guide = lab.guide {
    inherit guests fenceGuests;
    inherit
      lib
      network
      layouts
      coverage
      ;
  };
  atlas =
    builtins.replaceStrings
      [ "@MODEL@" ]
      [
        (builtins.replaceStrings [ "<" ] [ "\\u003c" ] (
          builtins.toJSON {
            inherit
              layouts
              ports
              coverage
              guests
              fenceGuests
              ;
            inherit (guide)
              stages
              devices
              layoutNames
              transfer
              ;
            inherit (network) ups;
          }
        ))
      ]
      (builtins.readFile ./atlas.html);
  test = lab.vmTest {
    inherit plan;
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
  };
  fencing = lab.vmTest {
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
      files.file."docs/home-network.html".text = atlas;
      files.file."docs/home-network.md".text = guide.markdown;
    };

    flake.homeNetworkLab = {
      inherit
        plan
        routers
        test
        layouts
        ports
        ;
      inherit
        atlas
        guests
        fencing
        fenceGuests
        ;
      reference = guide.markdown;
      inherit checks coverage;
    };
  };
}
