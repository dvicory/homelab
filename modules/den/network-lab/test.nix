{ den, ... }: {
  den.lib.networkLab.vmTest =
    { pkgs, plan }:
    let
      inherit (pkgs) lib;
      inherit (plan) handoff;
      inherit (plan.segments) home services;
      clientSegments = lib.filterAttrs (_: s: s.clients) plan.segments;
      clientName = s: "client${toString s.vlan}";
      # One socket, one HTTP/1.1 connection, monotonically increasing replies.
      # An EOF, reset, changed NAT tuple or silent reconnect fails the test.
      stream = pkgs.writeText "stream.py" ''
        import http.client, itertools, socket, time
        sock = socket.create_connection(("198.51.100.20", 80), timeout=50)
        for n in itertools.count(1):
            sock.sendall(b"GET /stream HTTP/1.1\r\nHost: probe.test\r\n\r\n")
            reply = http.client.HTTPResponse(sock)
            reply.begin()
            addr, port, connection, index = reply.read().decode().split()
            assert reply.status == 200 and addr == "${handoff.address}" and int(index) == n
            if n == 1:
                original = port, connection
            assert (port, connection) == original
            print(n, time.monotonic(), port, connection, *sock.getsockname(), flush=True)
            time.sleep(0.25)
      '';
      common = {
        virtualisation.restrictNetwork = true;
        networking.useDHCP = false;
        networking.enableIPv6 = false;
        system.stateVersion = "26.05";
      };
      router = node: {
        imports = [
          common
          den.aspects.home-router.nixos
        ];
        _module.args.homeRouter = {
          inherit node plan;
          inherit (handoff) mac;
          wan = "eth1";
          trunk = "eth2";
          resolvers = [ "192.0.2.1" ];
        };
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
          pkgs.python3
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
              dhcp-range = "${handoff.address},${handoff.address},255.255.255.0,${toString handoff.leaseSeconds}s";
              log-dhcp = true;
              dhcp-option = "option:router,192.0.2.1";
              address = "/probe.test/198.51.100.20";
            };
          };
          services.nginx = {
            enable = true;
            virtualHosts.default.locations = {
              "/".return = "200 '$remote_addr'";
              "/stream".return = "200 '$remote_addr $remote_port $connection $connection_requests'";
            };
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

        lease_file = "cat /var/lib/dnsmasq/dnsmasq.leases"
        ct = "conntrackd -C /etc/conntrackd/conntrackd.conf"
        stream_host = ${clientName home}
        outside = "${handoff.address}"
        identity = "${handoff.mac}"

        def passive(router):
            router.wait_for_unit("conntrackd.service")
            router.succeed("systemctl is-active systemd-networkd-wait-online.service")
            router.fail("systemctl is-active keepalived")
            router.fail(vip)
            assert not router.succeed(wan).strip()

        def binding():
            rows = isp.succeed(lease_file).strip().splitlines()
            assert len(rows) == 1, rows
            expiry, mac, ip, _, client_id = rows[0].split()
            assert (mac, ip, client_id) == (identity, outside, "01:" + identity), rows
            return int(expiry)

        def grant(router):
            router.succeed("systemctl start home-wan.service")
            assert router.succeed(wan).strip() == outside
            router.succeed("systemctl start keepalived")
            router.wait_until_succeeds(vip, timeout=timeout)
            return binding()

        def progress(after):
            stream_host.wait_until_succeeds(f"test $(wc -l < /tmp/replies) -gt {after + 2}", timeout=timeout)
            return int(stream_host.succeed("wc -l < /tmp/replies").strip())

        isp.wait_for_unit("dnsmasq")
        isp.wait_for_unit("nginx")
        passive(primary)
        first = grant(primary)
        for machine, _, _ in clients:
            machine.start()
        application.wait_for_unit("nginx")
        with subtest("Every client VLAN has the intended reachability on the primary"):
            check_forwarding(primary, outside)
        passive(standby)

        with subtest("A different DHCP identity cannot get a second lease"):
            other = standby.succeed("cat /sys/class/net/eth1/address").strip()
            assert other != identity
            standby.succeed("ip link set eth1 up")
            isp.wait_until_succeeds(f"journalctl -u dnsmasq -o cat | grep -F '{other}' | grep -F 'no address available'", timeout=timeout)
            standby.succeed("ip link set eth1 down")
            passive(standby)
            assert binding() == first

        with subtest("Sync partition does not grant ownership"):
            # Blackhole the peer VLAN while both NICs and the active gateway stay up.
            sync = "v${toString plan.segments.sync.vlan}"
            standby.succeed("nft add table inet cut")
            for hook, direction in [("input", "iifname"), ("output", "oifname")]:
                standby.succeed(f"nft 'add chain inet cut {hook} {{ type filter hook {hook} priority -100; }}'")
                standby.succeed(f"nft add rule inet cut {hook} {direction} {sync} counter drop")
            standby.succeed("sleep 5")
            standby.succeed("nft list chain inet cut input | grep -E 'counter packets [1-9]'")
            standby.fail("systemctl start keepalived")
            passive(standby)
            primary.succeed(vip)
            standby.succeed("nft delete table inet cut")
            check_client(stream_host, "${home.prefix}", True, outside)

        with subtest("Replicate an established NAT flow before the crash"):
            stream_host.succeed("systemd-run --unit=stream -p StandardOutput=file:/tmp/replies ${pkgs.python3}/bin/python ${stream}")
            progress(0)
            _, _, nat_port, _, lan_ip, lan_port = stream_host.succeed("head -1 /tmp/replies").split()
            # The external cache displays only the original tuple. The kernel
            # shows both directions, including the ISP-observed translated port.
            original = f"src={lan_ip} dst=198.51.100.20 sport={lan_port} dport=80 "
            reply = f"src=198.51.100.20 dst={outside} sport=80 dport={nat_port} "
            flow = f"grep ESTABLISHED | grep -F '{original}'"
            mapped = f"conntrack -L -p tcp | {flow} | grep -F '{reply}'"
            primary.succeed(mapped)
            standby.wait_until_succeeds(f"{ct} -e | {flow}", timeout=timeout)
            standby.succeed("conntrack -L -p tcp")
            standby.fail(f"conntrack -L -p tcp | {flow}")
            progress(3)

        with subtest("Confirmed crash, same lease and TCP connection, fresh LAN client"):
            primary.crash()
            # The test driver is the external arbiter. It has observed QEMU exit.
            acquired = grant(standby)
            assert acquired > first
            standby.succeed(mapped)
            after = progress(int(stream_host.succeed("wc -l < /tmp/replies").strip()))
            check_forwarding(standby, outside)
            lease = check_client(fresh, "${home.prefix}", True, outside)
            assert 150 <= int(lease.split(".")[-1]) <= 199

        with subtest("A restarted primary cannot reclaim the identity"):
            primary.start()
            passive(primary)
            primary.succeed("sleep 5")
            passive(primary)
            standby.succeed(vip)
            check_client(fresh, "${home.prefix}", True, outside)
            standby.succeed("networkctl renew eth1")
            isp.wait_until_succeeds(f"test $(cut -d ' ' -f1 /var/lib/dnsmasq/dnsmasq.leases) -gt {acquired}", timeout=timeout)
            assert binding() > acquired
            progress(progress(after))
            rows = stream_host.succeed("cat /tmp/replies").splitlines()
            stamps = [float(row.split()[1]) for row in rows]
            print("Same connection:", len(rows), "replies, max gap", max(b-a for a,b in zip(stamps, stamps[1:])))
      '';
    };
}
