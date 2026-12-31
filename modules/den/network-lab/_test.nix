{ pkgs, plan }:
let
  inherit (plan.segments) home guest services;
  common = {
    virtualisation.restrictNetwork = true;
    networking.useDHCP = false;
    networking.enableIPv6 = false;
    system.stateVersion = "26.05";
  };
  router = node: {
    imports = [
      common
      (import ./_router.nix { inherit plan node; })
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
  nodes = {
    primary = router plan.primary;
    standby = router plan.standby;
    household = client home;
    visitor = client guest;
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

    def check_client(machine, prefix, outside):
        machine.wait_until_succeeds(f"ip route | grep -F 'default via {prefix}.1 '")
        machine.wait_until_succeeds(f"grep -F 'nameserver {prefix}.1' /etc/resolv.conf")
        machine.wait_until_succeeds(f"dig +short +tries=1 +time=2 @{prefix}.1 probe.test A | grep -Fx 198.51.100.20")
        machine.wait_until_succeeds(f"test \"$({probe})\" = '{outside}'")

    internal = "curl --fail --connect-timeout 2 --max-time 3 -s http://${services.prefix}.10/"
    isp.wait_for_unit("dnsmasq")
    isp.wait_for_unit("nginx")
    primary.wait_until_succeeds("systemctl is-active keepalived")
    primary.wait_until_succeeds(vip)
    first = primary.succeed(wan).strip()
    assert first.startswith("192.0.2.")
    check_client(household, "${home.prefix}", first)
    standby.wait_until_succeeds("systemctl is-active keepalived")
    second = standby.succeed(wan).strip()
    assert second.startswith("192.0.2.") and first != second
    check_client(visitor, "${guest.prefix}", first)
    standby.fail(vip)
    application.wait_for_unit("nginx")
    primary.wait_until_succeeds(internal)
    household.fail(internal)
    visitor.fail(internal)
    target = household.succeed("ip -4 -o addr show dev client | awk '{print $4}' | cut -d/ -f1").strip()
    assert target.startswith("${home.prefix}.")
    primary.succeed(f"ping -c1 -W2 {target}")
    visitor.fail(f"ping -c1 -W2 {target}")

    with subtest("Primary VM disappears, existing and new clients can open new connections"):
        primary.crash()
        standby.wait_until_succeeds(vip)
        check_client(household, "${home.prefix}", second)
        check_client(visitor, "${guest.prefix}", second)
        visitor.fail(f"ping -c1 -W2 {target}")
        standby.succeed(internal)
        household.fail(internal)
        visitor.fail(internal)
        check_client(fresh, "${home.prefix}", second)
        lease = fresh.succeed("ip -4 -o addr show dev client | awk '{print $4}' | cut -d/ -f1").strip()
        assert 150 <= int(lease.split(".")[-1]) <= 199
  '';
}
