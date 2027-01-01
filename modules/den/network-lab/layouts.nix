{ den, ... }: {
  den.lib.networkLab.layouts =
    {
      lib,
      network,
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
      # Each peer has one independently controllable trunk at the same
      # office switch. The AP switch sees neither the WAN nor peer sync.
      paired = shared // {
        links = (removeAttrs shared.links [ "backup-wan" ]) // {
          backup-lan = links.backup-lan // {
            a = links.backup-wan.a;
            b = links.backup-wan.b;
            tagged = links.backup-lan.tagged ++ [ "wan" ];
          };
          office-trunk = shared.links.office-trunk // {
            tagged = lib.remove "sync" shared.links.office-trunk.tagged;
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
      variants = {
        inherit paired;
        split = lanBridge;
        stick = shared;
        dedicated = network;
      };
      bindings = {
        paired = bindings.stick;
        split = {
          eno1 = "uplink";
          eno2 = "primary-wan";
        };
        stick = {
          eno1 = "server";
          eno2 = "primary-lan";
        };
        dedicated = {
          eno3 = "server";
          eno2 = "primary-wan";
          eno1 = "primary-lan";
        };
      };
      compiled = lib.mapAttrs (_: network: den.lib.networkLab.compile { inherit lib network; }) variants;
    in
    {
      inherit ports compiled variants;
      layouts = lib.mapAttrs (id: entry: entry.plan // { hostPorts = bindings.${id}; }) compiled;
    };
}
