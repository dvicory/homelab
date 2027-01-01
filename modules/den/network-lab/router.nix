# Candidate role shared by both peers. The caller binds hardware, DNS and
# DHCP identity. Only the isolated harness currently selects this aspect.
_: {
  den.aspects.home-router.nixos =
    {
      lib,
      pkgs,
      homeRouter,
      ...
    }:

    let
      inherit (homeRouter)
        plan
        node
        wan
        trunk
        wanVlan
        resolvers
        mac
        ;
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
      localIP = "${segments.sync.prefix}.${self}";
      ct = "${pkgs.conntrack-tools}/sbin/conntrackd";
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
    {
      assertions = [
        {
          assertion = preferred || node == plan.standby;
          message = "Select a declared home router peer.";
        }
        {
          assertion =
            wan != trunk
            && lib.all (name: builtins.match "[a-zA-Z0-9_.-]{1,15}" name != null) [
              wan
              trunk
            ];
          message = "Give the home router distinct WAN and trunk interface names.";
        }
      ];
      boot.kernelModules = [ "nf_conntrack" ];
      boot.kernel.sysctl = {
        "net.ipv4.ip_forward" = 1;
        # A surviving connection must use replicated state, not midstream pickup.
        "net.netfilter.nf_conntrack_tcp_loose" = 0;
      };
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
            iifname "${sync}" ip saddr ${peerIP} udp dport 3780 accept
          '';
          extraForwardRules = lib.concatStringsSep "\n" (
            lib.mapAttrsToList (
              _: s: ''iifname "${interface s}" oifname "${wan}" ip saddr ${s.prefix}.0/24 accept''
            ) (lib.filterAttrs (_: s: s.internet) lan)
          );
        };
        nftables = {
          enable = true;
          tables.home-nat = {
            family = "ip";
            content = ''
              chain postrouting {
                type nat hook postrouting priority srcnat; policy accept;
                oifname "${wan}" masquerade fully-random
              }
            '';
          };
        };
      };

      systemd.network = {
        enable = true;
        # Both peers need sync before either may acquire the WAN.
        wait-online.extraArgs = [
          "--ipv4"
        ]
        ++ map (s: "--interface=${interface s}:routable") (lib.attrValues segments);
        netdevs =
          lib.mapAttrs' (
            _: s:
            lib.nameValuePair "20-${interface s}" {
              netdevConfig = {
                Kind = "vlan";
                Name = interface s;
              };
              vlanConfig.Id = s.vlan;
            }
          ) segments
          // lib.optionalAttrs (wanVlan != null) {
            "20-${wan}" = {
              netdevConfig = {
                Kind = "vlan";
                Name = wan;
              };
              vlanConfig.Id = wanVlan;
            };
          };
        networks = {
          "10-wan" = {
            matchConfig.Name = wan;
            linkConfig.ActivationPolicy = "manual";
            networkConfig.DHCP = "ipv4";
            dhcpV4Config = {
              ClientIdentifier = "mac";
              SendRelease = false;
            };
          };
          "10-trunk" = {
            matchConfig.Name = trunk;
            vlan = map interface (lib.attrValues segments) ++ lib.optional (wanVlan != null) wan;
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

      environment.systemPackages = [ pkgs.conntrack-tools ];
      environment.etc."conntrackd/conntrackd.conf".text = ''
        Sync {
          Mode FTFW {
            DisableExternalCache Off
          }
          UDP {
            IPv4_address ${localIP}
            IPv4_Destination_Address ${peerIP}
            Port 3780
            Interface ${sync}
          }
        }
        General {
          LockFile /run/conntrackd/lock
          UNIX {
            Path /run/conntrackd/control
          }
          Filter From Userspace {
            Protocol Accept {
              TCP
            }
          }
        }
      '';
      systemd.services.conntrackd = {
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          RuntimeDirectory = "conntrackd";
          ExecStart = "${ct} -C /etc/conntrackd/conntrackd.conf";
          Restart = "on-failure";
        };
      };

      # Both units are opt-in. The caller must fence the previous owner
      # before starting the WAN and then the LAN gateways, in that order.
      systemd.timers.keepalived-boot-delay.enable = false;
      systemd.services.home-wan = {
        requires = [ "conntrackd.service" ];
        after = [ "conntrackd.service" ];
        path = [
          pkgs.iproute2
          pkgs.systemd
          pkgs.gnugrep
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStartSec = 35;
        };
        script = ''
          ip link set ${wan} down
          ip link set ${wan} address ${mac}
          ip link set ${wan} up
          networkctl reconfigure ${wan}
          until ip -4 route show default dev ${wan} | grep -q '^default via '; do sleep 0.2; done
          ${ct} -C /etc/conntrackd/conntrackd.conf -c
        '';
        postStop = "ip link set ${wan} down";
      };
      systemd.services.keepalived = {
        requisite = [ "home-wan.service" ];
        after = [ "home-wan.service" ];
        partOf = [ "home-wan.service" ];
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
            wan
            trunk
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
          server = resolvers;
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
