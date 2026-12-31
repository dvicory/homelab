<!-- Generated from den.networkLabs.home by _guide.nix. Regenerate with nix run .#write-files. -->
# Home network

**Current gateway — HP T730 running VyOS.** The diagram shows the proposed end state.
[Download the offline interactive guide](home-network.html) and open it locally to compare
wiring, recovery paths, VLANs and outages. Keep a copy on a laptop before cutover.

## Office and garage

```mermaid
flowchart LR
    subgraph office[Office]
      omada["omada"]
      t730["t730"]
      mikrotik["mikrotik"]
      frontier["frontier"]
      wifi["wifi"]
    end
    subgraph garage[Garage]
      icx["icx"]
      bridge["bridge"]
      edge["edge"]
      hvn-hyp1["hvn-hyp1"]
    end
    omada ---|backup-lan| t730
    mikrotik ---|backup-wan| t730
    omada ---|fiber2| icx
    frontier ---|handoff| mikrotik
    bridge ---|primary-lan| edge
    mikrotik ---|fiber1| edge
    bridge ---|server| hvn-hyp1
    omada ---|fiber3| bridge
    omada ---|wireless| wifi
```

The router VM (edge) and VLAN bridge run on hvn-hyp1. Keep WAN on eno2 and share
eno1 between the VM’s LAN and host applications. Both rooms assume UPS power.
A utility outage and an exhausted UPS are separate scenarios. Runtime is unknown.

## Migration

Only one gateway owns the Frontier handoff at a time. Complete each gate before advancing.

| Stage | WAN owner | Recovery |
| --- | --- | --- |
| 1. Keep VyOS live | T730 · VyOS | VyOS in service |
| 2. Isolate the VM | T730 · VyOS | VyOS in service |
| 3. Move the house | Router VM | VyOS intact |
| 4. Reinstall the T730 | Router VM | Restore required |
| 5. Prove the standby | Router VM | Manual only |
| 6. Enable failover | One elected peer | Fenced failover |

### 1. Keep VyOS live

Save the VyOS configuration, version, port map and recovery media offline. Verify console access and the restore procedure.

**Rollback** — Leave the T730 connected. No WAN change.

### 2. Isolate the VM

Use a simulated ISP or a private test uplink behind VyOS. Prove DHCP, DNS, NAT, guest isolation and host unlock. Keep lab DHCP off the home LAN.

**Rollback** — Stop the lab VM. VyOS still serves the house.

### 3. Move the house

Disconnect VyOS from the handoff and household gateway duties before enabling the VM. Test a new lease, DNS, Wi-Fi, printing, AirPlay and a host restart with independent unlock.

**Rollback** — Disable the VM’s WAN and LAN gateway first. Reconnect the intact VyOS installation and verify the Frontier lease.

### 4. Reinstall the T730

Proceed only after a stable VM trial and a tested VyOS restore. Expect Internet and DNS loss if the VM or host stops during the rebuild.

**Rollback** — Once the disk is overwritten, restore VyOS from offline media or recover the VM. Repatching alone no longer works.

### 5. Prove the standby

Keep automatic takeover off. Rehearse cold boot, failed sync, WAN loss, host loss and manual handback. Prove the old owner cannot transmit before granting the lease.

**Rollback** — Isolate the standby. Keep the VM as sole owner or perform a fenced manual transfer.

### 6. Enable failover

Require one owner through partitions. With the garage down, join Wi-Fi, obtain a fresh lease, resolve public names and open a new connection. Measure existing TCP sessions separately.

**Rollback** — Disable automatic promotion, confirm the other peer is fenced and select one known-good gateway. Hand back deliberately.

## Household access

These are proposed placements and acceptance tests. The current router lab blocks application forwarding.

| Device or service | Target | Intent |
| --- | --- | --- |
| Private applications | services · VLAN 30 | Give both routers local copies of approved DNS records. Allow household HTTPS only to the intended ingress. Application access can stop during host loss. |
| Home Assistant | Future | Plan a second compute location, recoverable state and radio access. Test a restore before choosing automatic failover. Keep routing and DNS independent. |
| Scheduled backup | Future | Connect a future backup box to the garage ICX. Measure the two inter-room LAN links during backup before changing the router layout. |
| PoE cameras | Future | Reserve a separate camera network at the garage ICX. Verify PoE capacity. Plan recorder access and block general Internet access by default. |
| Visitors | guest · VLAN 50 | Internet only. Keep private DNS answers, printers and receivers out of the guest view. |
| AirPlay | home · VLAN 20 | Keep trusted receivers with senders initially. Test discovery, playback and reconnection. Avoid forwarding discovery into guest or camera networks. |
| Brother printer | home · VLAN 20 | Start on the trusted household LAN. Test discovery and a print job from a phone and a laptop. Confirm the exact model’s AirPrint support. |
| IoT devices | iot · VLAN 40 | Allow Internet access. Add selected discovery and control flows only after identifying a device that needs them. |

[Lab commands and limitations](../modules/den/network-lab/README.md) · [Network inventory](../modules/den/network-lab/_candidate.nix) · [Household and migration inputs](../modules/den/network-lab/_household.nix)
