# Rehearsal inputs. No entry changes a production ACL or starts a service.
_: {
  den.networkLabs.home = {
    migration = [
      {
        title = "Keep VyOS live";
        wan = "vyos";
        t730 = "live";
        gate = "Save the VyOS configuration, version, port map and recovery media offline. Verify console access and the restore procedure.";
        rollback = "Leave the T730 connected. No WAN change.";
      }
      {
        title = "Isolate the VM";
        wan = "vyos";
        t730 = "live";
        gate = "Use a simulated ISP or a private test uplink behind VyOS. Prove DHCP, DNS, NAT, guest isolation and host unlock. Keep lab DHCP off the home LAN.";
        rollback = "Stop the lab VM. VyOS still serves the house.";
      }
      {
        title = "Move the house";
        wan = "vm";
        t730 = "isolated";
        gate = "Disconnect VyOS from the handoff and household gateway duties before enabling the VM. Test a new lease, DNS, Wi-Fi, printing, AirPlay and a host restart with independent unlock.";
        rollback = "Disable the VM’s WAN and LAN gateway first. Reconnect the intact VyOS installation and verify the Frontier lease.";
      }
      {
        title = "Reinstall the T730";
        wan = "vm";
        t730 = "install";
        gate = "Proceed only after a stable VM trial and a tested VyOS restore. Expect Internet and DNS loss if the VM or host stops during the rebuild.";
        rollback = "Once the disk is overwritten, restore VyOS from offline media or recover the VM. Repatching alone no longer works.";
      }
      {
        title = "Prove the standby";
        wan = "vm";
        t730 = "standby";
        gate = "Keep automatic takeover off. Rehearse cold boot, failed sync, WAN loss, host loss and manual handback. Prove the old owner cannot transmit before granting the lease.";
        rollback = "Isolate the standby. Keep the VM as sole owner or perform a fenced manual transfer.";
      }
      {
        title = "Enable failover";
        wan = "elected";
        t730 = "standby";
        gate = "Require one owner through partitions. With the garage down, join Wi-Fi, obtain a fresh lease, resolve public names and open a new connection. Measure existing TCP sessions separately.";
        rollback = "Disable automatic promotion, confirm the other peer is fenced and select one known-good gateway. Hand back deliberately.";
      }
    ];

    household = {
      printing = {
        label = "Brother printer";
        timing = "initial";
        segment = "home";
        intent = "Start on the trusted household LAN. Test discovery and a print job from a phone and a laptop. Confirm the exact model’s AirPrint support.";
      };
      media = {
        label = "AirPlay";
        timing = "initial";
        segment = "home";
        intent = "Keep trusted receivers with senders initially. Test discovery, playback and reconnection. Avoid forwarding discovery into guest or camera networks.";
      };
      things = {
        label = "IoT devices";
        timing = "initial";
        segment = "iot";
        intent = "Allow Internet access. Add selected discovery and control flows only after identifying a device that needs them.";
      };
      guest = {
        label = "Visitors";
        timing = "initial";
        segment = "guest";
        intent = "Internet only. Keep private DNS answers, printers and receivers out of the guest view.";
      };
      applications = {
        label = "Private applications";
        timing = "initial";
        segment = "services";
        intent = "Give both routers local copies of approved DNS records. Allow household HTTPS only to the intended ingress. Application access can stop during host loss.";
      };
      cameras = {
        label = "PoE cameras";
        timing = "future";
        segment = null;
        intent = "Reserve a separate camera network at the garage ICX. Verify PoE capacity. Plan recorder access and block general Internet access by default.";
      };
      backup = {
        label = "Scheduled backup";
        timing = "future";
        segment = null;
        intent = "Connect a future backup box to the garage ICX. Measure the two inter-room LAN links during backup before changing the router layout.";
      };
      automation = {
        label = "Home Assistant";
        timing = "future";
        segment = null;
        intent = "Plan a second compute location, recoverable state and radio access. Test a restore before choosing automatic failover. Keep routing and DNS independent.";
      };
    };
  };
}
