{
  lib,
  network,
  plan,
}:
let
  inherit (network) links;
  # Carry WAN and LAN on the existing spare SFP+ port. Only the router
  # trunk carries the WAN tag. No WAN membership on the Omada uplink.
  shared = network // {
    links = (removeAttrs links [ "primary-wan" ]) // {
      primary-lan = links.primary-lan // {
        a = links.primary-wan.a;
        b = "${network.primary}.trunk";
        run = links.primary-wan.run;
        tagged = links.primary-lan.tagged ++ [ "wan" ];
      };
      office-trunk = links.primary-lan // {
        a = "mikrotik.lan";
        b = links.primary-lan.a;
        run = null;
      };
    };
  };
  # The host takes only its own VLANs from this in-host virtual switch.
  lanBridge = network // {
    devices = network.devices // {
      bridge = network.devices.edge // {
        kind = "switch";
        model = "VLAN-aware host bridge";
      };
    };
    links = links // {
      primary-lan = links.primary-lan // {
        a = "bridge.router";
        run = null;
      };
      server = links.server // {
        a = "bridge.host";
      };
      uplink = links.primary-lan // {
        b = "bridge.uplink";
      };
    };
  };
  inventory =
    (builtins.fromJSON (builtins.readFile ../hosts/hvn-hyp1/facter.json)).hardware.network_controller;
  physical = lib.filter (nic: lib.hasPrefix "eno" nic.unix_device_name) inventory;
  ports = lib.listToAttrs (
    map (
      nic:
      lib.nameValuePair nic.unix_device_name {
        inherit (nic) driver;
        pci = nic.device.hex;
        gbps =
          {
            "10fb" = 10;
            "1521" = 1;
          }
          .${nic.device.hex} or null;
      }
    ) physical
  );
  candidate =
    (import ./_plan.nix {
      inherit lib;
      network = shared;
    }).plan;
in
{
  inherit ports shared;
  layouts = {
    split =
      (import ./_plan.nix {
        inherit lib;
        network = lanBridge;
      }).plan
      // {
        hostPorts = {
          eno1 = "uplink";
          eno2 = "primary-wan";
        };
      };
    stick = candidate // {
      hostPorts = {
        eno1 = "server";
        eno2 = "primary-lan";
      };
    };
    dedicated = plan // {
      hostPorts = {
        eno3 = "server";
        eno2 = "primary-wan";
        eno1 = "primary-lan";
      };
    };
  };
}
