{ den, ... }: {
  den.lib.networkLab.vmTest =
    { pkgs, plan }:
    let
      inherit (pkgs) lib;
      inherit (plan.segments) home services;
      clientSegments = lib.filterAttrs (_: s: s.clients) plan.segments;
      clientName = s: "client${toString s.vlan}";
      common = {
        virtualisation.restrictNetwork = true;
        networking.useDHCP = false;
        networking.enableIPv6 = false;
        system.stateVersion = "26.05";
      };
      router = node: {
        imports = [
          common
          (den.aspects.network-lab-router.nixos {
            inherit (pkgs) lib;
            labPlan = plan;
            labNode = node;
          })
        ];
        environment.systemPackages = [ pkgs.curl ];
        virtualisation.interfaces = {
          eth1.vlan = 1; # Simulated ISP
          eth2.vlan = 2; # 802.1Q trunk
        };
      };
      client = s: {
        imports = [ common ];
        virtualisation.interfaces.eth1.vlan = 2;
        networking.vlans.client = {
          id = s.vlan;
          interface = "eth1";
        };
        networking.interfaces.client.useDHCP = true;
        networking.firewall.allowPing = true;
        environment.systemPackages = [
          pkgs.curl
          pkgs.dig
        ];
      };
    in
    pkgs.testers.runNixOSTest {
      name = "home-network-failover";
      globalTimeout = 420;
      nodes = lib.mapAttrs' (_: s: lib.nameValuePair (clientName s) (client s)) clientSegments // {
        primary = router plan.primary;
        standby = router plan.standby;
        fresh = client home;
        application = {
          imports = [ common ];
          virtualisation.interfaces.eth1.vlan = 2;
          networking.vlans.service = {
            id = services.vlan;
            interface = "eth1";
          };
          networking.interfaces.service.ipv4.addresses = [
            {
              address = "${services.prefix}.10";
              prefixLength = 24;
            }
          ];
          networking.defaultGateway = {
            address = "${services.prefix}.1";
            interface = "service";
          };
          networking.firewall.allowedTCPPorts = [ 80 ];
          services.nginx = {
            enable = true;
            virtualHosts.default.locations."/".return = "200 'internal'";
          };
        };
        isp = {
          imports = [ common ];
          virtualisation.interfaces.eth1.vlan = 1;
          networking.interfaces.eth1.ipv4.addresses = [
            {
              address = "192.0.2.1";
              prefixLength = 24;
            }
            {
              address = "198.51.100.20";
              prefixLength = 32;
            }
          ];
          networking.firewall = {
            allowedUDPPorts = [
              53
              67
            ];
            allowedTCPPorts = [
              53
              80
            ];
          };
          services.dnsmasq = {
            enable = true;
            resolveLocalQueries = false;
            settings = {
              interface = "eth1";
              no-resolv = true;
              dhcp-range = "192.0.2.100,192.0.2.110,255.255.255.0,1h";
              dhcp-option = "option:router,192.0.2.1";
              address = "/probe.test/198.51.100.20";
            };
          };
          services.nginx = {
            enable = true;
            virtualHosts.default.locations."/".return = "200 '$remote_addr'";
          };
        };
      };

      testScript = ''
        vip = "ip -4 addr show dev v${toString home.vlan} | grep -F '${home.prefix}.1/24'"
        wan = "ip -4 -o addr show dev eth1 scope global | awk '{print $4}' | cut -d/ -f1"
        probe = "curl --fail --max-time 3 -s http://198.51.100.20/"

        import datetime
        timeout = datetime.timedelta(seconds=55)
        internal = "curl --fail --connect-timeout 2 --max-time 3 -s http://${services.prefix}.10/"
        address = "ip -4 -o addr show dev client | awk '{print $4}' | cut -d/ -f1"
        clients = [
          ${lib.concatStringsSep "\n  " (
            lib.mapAttrsToList (
              _: s: "(${clientName s}, '${s.prefix}', ${if s.internet then "True" else "False"}),"
            ) clientSegments
          )}
        ]
        assert len(clients) >= 2

        def check_client(machine, prefix, internet, outside):
            machine.wait_until_succeeds(f"ip route | grep -F 'default via {prefix}.1 '", timeout=timeout)
            machine.wait_until_succeeds(f"grep -F 'nameserver {prefix}.1' /etc/resolv.conf", timeout=timeout)
            machine.wait_until_succeeds(f"dig +short +tries=1 +time=2 @{prefix}.1 probe.test A | grep -Fx 198.51.100.20", timeout=timeout)
            if internet:
                machine.wait_until_succeeds(f"test \"$({probe})\" = '{outside}'", timeout=timeout)
            else:
                machine.fail(probe)
            lease = machine.succeed(address).strip()
            assert lease.startswith(prefix + ".")
            return lease

        def check_forwarding(router, outside):
            # Positive controls first. An unavailable target cannot prove isolation.
            router.wait_until_succeeds(internal, timeout=timeout)
            targets = [
                (machine, check_client(machine, prefix, internet, outside))
                for machine, prefix, internet in clients
            ]
            for machine, target in targets:
                router.succeed(f"ping -c1 -W2 {target}")
                machine.succeed("ip route get ${services.prefix}.10")
                code, output = machine.execute(internal)
                assert code == 28, (code, output)  # TCP timeout, not an HTTP error
                for other, other_ip in targets:
                    if other != machine:
                        other.succeed(f"ip route get {target} | grep -F 'src {other_ip}'")
                        code, output = other.execute(f"ping -c1 -W1 {target}")
                        assert code == 1, (code, output)  # no reply, not a local error

        def start_router(router):
            router.wait_until_succeeds("systemctl is-active keepalived", timeout=timeout)
            router.succeed("systemctl is-active systemd-networkd-wait-online.service")
            outside = router.succeed(wan).strip()
            assert outside.startswith("192.0.2.")
            return outside

        isp.wait_for_unit("dnsmasq")
        isp.wait_for_unit("nginx")
        first = start_router(primary)
        primary.wait_until_succeeds(vip, timeout=timeout)
        for machine, _, _ in clients:
            machine.start()
        application.wait_for_unit("nginx")
        with subtest("Every client VLAN has the intended reachability on the primary"):
            check_forwarding(primary, first)
        second = start_router(standby)
        assert second != first
        # Wait past the election interval so a peer that never sees
        # advertisements cannot pass just because it is still starting.
        standby.succeed("sleep 5; systemctl is-active keepalived")
        standby.fail(vip)
        primary.succeed(vip)

        with subtest("Primary crash, takeover and a fresh DHCP lease"):
            primary.crash()
            standby.wait_until_succeeds(vip, timeout=timeout)
            check_forwarding(standby, second)
            lease = check_client(fresh, "${home.prefix}", True, second)
            assert 150 <= int(lease.split(".")[-1]) <= 199

        with subtest("Returning primary leaves the healthy standby in charge"):
            primary.start()
            start_router(primary)
            primary.succeed("sleep 5; systemctl is-active keepalived")
            primary.fail(vip)
            standby.succeed(vip)
            check_client(fresh, "${home.prefix}", True, second)
      '';
    };
}
