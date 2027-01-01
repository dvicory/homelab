{ den, ... }: {
  den.lib.networkTests.layouts =
    {
      lib,
      network,
    }:
    let
      # Derive comparison cases from the declared pair of router trunks.
      inherit (network) links;
      separateWan = a: b: {
        inherit a b;
        native = "wan";
        tagged = [ ];
        run = null;
      };
      lan = lib.remove "wan" links.primary-lan.tagged;
      stick = network // {
        links = links // {
          backup-wan = separateWan links.backup-lan.a links.backup-lan.b;
          backup-lan = links.backup-lan // {
            a = "omada.backup";
            b = "${network.standby}.quad2";
            tagged = lan;
          };
          office-trunk = links.office-trunk // {
            tagged = lan;
          };
        };
      };
      dedicated = network // {
        links = removeAttrs stick.links [ "office-trunk" ] // {
          primary-wan = (separateWan links.primary-lan.a "${network.primary}.wan") // {
            run = links.primary-lan.run;
          };
          primary-lan = links.primary-lan // {
            a = links.office-trunk.b;
            b = "${network.primary}.lan";
            tagged = lan;
            run = "fiber3";
          };
        };
      };
      # The host takes only its own VLANs from this in-host virtual switch.
      lanBridge = dedicated // {
        devices = network.devices // {
          bridge = network.devices.edge // {
            kind = "switch";
            model = "VLAN-aware host bridge";
          };
        };
        links = dedicated.links // {
          primary-lan = dedicated.links.primary-lan // {
            a = "bridge.router";
            run = null;
          };
          server = links.server // {
            a = "bridge.host";
          };
          uplink = dedicated.links.primary-lan // {
            b = "bridge.uplink";
          };
        };
      };
      inventory =
        (builtins.fromJSON (builtins.readFile ../../den/hosts/hvn-hyp1/facter.json))
        .hardware.network_controller;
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
        inherit dedicated stick;
        paired = network;
        split = lanBridge;
      };
      bindings = {
        paired = network.hostPorts;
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
      compiled = lib.mapAttrs (
        id: variant:
        let
          entry = den.lib.network.compile {
            inherit lib;
            network = variant // {
              hostPorts = bindings.${id};
            };
          };
          scenario = den.lib.networkTests.scenario variant entry.graph;
          inherit (entry.plan)
            primary
            standby
            shared
            access
            ;
        in
        entry
        // {
          inherit scenario;
          plan = entry.plan // {
            scenarios = builtins.mapAttrs (_: scenario) {
              intact = { };
              utilityDown.utilityLoss = [
                "office"
                "garage"
              ];
              syncPartition.syncLost = true;
              vmDown.down = [ primary ];
              standbyDown.down = [ standby ];
              primaryLink.broken = [ (if shared then "primary-lan" else "primary-wan") ];
              lanBreak.broken = [
                (
                  if shared then
                    "office-trunk"
                  else if entry.plan.links ? uplink then
                    "uplink"
                  else
                    "primary-lan"
                )
              ];
              oobDown.down = [ "netgear" ];
              hostDown.stoppedHosts = [ "hvn-hyp1" ];
              icxDown.down = [ "icx" ];
              oneApDown.down = [ (builtins.head access.aps) ];
              omadaDown.down = [ "omada" ];
              wanSwitchDown.down = [ "mikrotik" ];
              ispDown.down = [ "frontier" ];
              bundleCut.bundle = true;
              officeDarkBundleCut = {
                lostFeeds = [ "office" ];
                bundle = true;
              };
              garageDark.lostFeeds = [ "garage" ];
              officeDark.lostFeeds = [ "office" ];
              routersDown.down = [
                primary
                standby
              ];
            };
          };
        }
      ) variants;
    in
    {
      inherit ports compiled variants;
      layouts = lib.mapAttrs (_: entry: entry.plan) compiled;
    };
}
