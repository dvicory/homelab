{
  lib,
  config,
  inputs,
  ...
}:
let
  network = config.den.networkLabs.home;
  inherit (import ./_plan.nix { inherit lib network; }) plan;
  inherit (import ./_layouts.nix { inherit lib network plan; }) layouts ports shared;
  test = import ./_test.nix {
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
  options.den.networkLabs = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule ./_schema.nix);
    default = { };
  };
  config = {
    den.networkLabs.home = import ./_candidate.nix;
    flake.homeNetworkLab = {
      inherit
        plan
        routers
        test
        layouts
        ports
        ;
      atlas =
        builtins.replaceStrings
          [ "@MODEL@" ]
          [ (builtins.replaceStrings [ "<" ] [ "\\u003c" ] (builtins.toJSON { inherit layouts ports; })) ]
          (builtins.readFile ./atlas.html);
      checks = import ./_checks.nix {
        inherit
          lib
          network
          plan
          routers
          layouts
          ports
          shared
          ;
      };
    };
  };
}
