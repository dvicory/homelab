# Isolated NixOS test guest. Both WAN leases belong to the fake ISP.
_: {
  den.aspects.network-lab-router.nixos =
    {
      lib,
      labPlan,
      labNode,
      ...
    }:

    let
      plan = labPlan;
      node = labNode;
      inherit (plan) segments;
      preferred = node == plan.primary;
      self = if preferred then "2" else "3";
      peer = if preferred then "3" else "2";
      clients = lib.filterAttrs (_: s: s.clients) segments;
      lan = lib.removeAttrs segments [ "sync" ];
      each = f: lib.mapAttrsToList f clients;
      interface = s: "v${toString s.vlan}";
      sync = interface segments.sync;
      peerIP = "${segments.sync.prefix}.${peer}";
      pool =
        if preferred then
          {
            start = "100";
            end = "149";
          }
        else
          {
            start = "150";
            end = "199";
          };
    in
    assert preferred || node == plan.standby;
    {
      boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
      networking = {
        useDHCP = false;
        useNetworkd = true;
        enableIPv6 = false;
        firewall = {
          enable = true;
          filterForward = true;
          allowPing = false;
          interfaces = lib.mapAttrs' (
            _: s:
            lib.nameValuePair (interface s) {
              allowedUDPPorts = [
                53
                67
              ];
              allowedTCPPorts = [ 53 ];
            }
          ) clients;
          extraInputRules = ''
            iifname "${sync}" ip saddr ${peerIP} ip ttl 255 ip protocol vrrp accept
          '';
          extraForwardRules = lib.concatStringsSep "\n" (
            lib.mapAttrsToList (
              _: s: ''iifname "${interface s}" oifname "eth1" ip saddr ${s.prefix}.0/24 accept''
            ) (lib.filterAttrs (_: s: s.internet) lan)
          );
        };
        nftables = {
          enable = true;
          tables.lab-nat = {
            family = "ip";
            content = ''
              chain postrouting {
                type nat hook postrouting priority srcnat; policy accept;
                oifname "eth1" masquerade
              }
            '';
          };
        };
      };

      systemd.network = {
        enable = true;
        # Wait for routable IPv4 on the simulated WAN and VLANs. The
        # underlying trunk and QEMU control NIC have no lab addresses.
        wait-online.extraArgs = [
          "--ipv4"
          "--interface=eth1:routable"
        ]
        ++ map (s: "--interface=${interface s}:routable") (lib.attrValues segments);
        netdevs = lib.mapAttrs' (
          _: s:
          lib.nameValuePair "20-${interface s}" {
            netdevConfig = {
              Kind = "vlan";
              Name = interface s;
            };
            vlanConfig.Id = s.vlan;
          }
        ) segments;
        networks = {
          "10-wan" = {
            matchConfig.Name = "eth1";
            networkConfig.DHCP = "ipv4";
          };
          "10-trunk" = {
            matchConfig.Name = "eth2";
            vlan = map interface (lib.attrValues segments);
          };
        }
        // lib.mapAttrs' (
          _: s:
          lib.nameValuePair "20-${interface s}" {
            matchConfig.Name = interface s;
            address = [ "${s.prefix}.${self}/24" ];
          }
        ) segments;
      };

      services.keepalived = {
        enable = true;
        openFirewall = false;
        vrrpInstances.home = {
          interface = sync;
          state = "BACKUP";
          noPreempt = true;
          priority = if preferred then 150 else 100;
          virtualRouterId = 42;
          unicastSrcIp = "${segments.sync.prefix}.${self}";
          unicastPeers = [ peerIP ];
          trackInterfaces = [
            "eth1"
            "eth2"
          ];
          virtualIps = lib.mapAttrsToList (_: s: {
            addr = "${s.prefix}.1/24";
            dev = interface s;
          }) lan;
        };
      };

      # Two disjoint pools make it possible to test a fresh client after a crash
      # without a lease database or any external service.
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          bind-dynamic = true;
          interface = each (_: interface);
          no-resolv = true;
          server = [ "192.0.2.1" ];
          dhcp-range = each (
            name: s: "set:${name},${s.prefix}.${pool.start},${s.prefix}.${pool.end},255.255.255.0,1h"
          );
          dhcp-option = lib.concatLists (
            each (
              name: s: [
                "tag:${name},option:router,${s.prefix}.1"
                "tag:${name},option:dns-server,${s.prefix}.1"
              ]
            )
          );
        };
      };
    };
}
