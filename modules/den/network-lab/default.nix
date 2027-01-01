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
  guide = lab.guide {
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
            inherit layouts ports coverage;
            inherit (guide) stages devices layoutNames;
            inherit (network) ups;
          }
        ))
      ]
      (builtins.readFile ./atlas.html);
  test = lab.vmTest {
    inherit plan;
    pkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
  };
  inspect = node: {
    inherit (node.networking.firewall) filterForward extraInputRules extraForwardRules;
    inherit (node.networking.nftables.tables.lab-nat) content;
    inherit (node.services.dnsmasq.settings) dhcp-option dhcp-range;
    inherit (node.services.keepalived.vrrpInstances.home)
      priority
      noPreempt
      unicastPeers
      unicastSrcIp
      virtualIps
      ;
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
      inherit atlas;
      reference = guide.markdown;
      inherit checks coverage;
    };
  };
}
