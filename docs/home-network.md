<!-- Generated from den.networkLabs.home by guide.nix. Regenerate with nix run .#write-files. -->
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

The diagram shows **Separate WAN**. The router VM (edge) and VLAN
bridge run on hvn-hyp1. The bridge shares the LAN between the
router and host applications. Assumed UPS coverage includes office and garage.
A utility outage and an exhausted UPS are separate scenarios. Runtime is unknown.

### Proposed host connections

| Layout | NIC | Link | Logical endpoints | Inter-room run |
| --- | --- | --- | --- | --- |
| 1 Gb app uplink | eno1 | primary-lan | omada.primary ↔ edge.lan | fiber3 |
| 1 Gb app uplink | eno2 | primary-wan | mikrotik.primary ↔ edge.wan | fiber1 |
| 1 Gb app uplink | eno3 | server | icx.server ↔ hvn-hyp1.trunk | — |
| Separate WAN | eno1 | uplink | omada.primary ↔ bridge.uplink | fiber3 |
| Separate WAN | eno2 | primary-wan | mikrotik.primary ↔ edge.wan | fiber1 |
| Router on a stick | eno1 | server | icx.server ↔ hvn-hyp1.trunk | — |
| Router on a stick | eno2 | primary-lan | mikrotik.primary ↔ edge.trunk | fiber1 |

### Switch ports for Separate WAN

These are logical names. Verify the socket labels and management interfaces on each device.
A dash means the model assigns no value. On a tagged-only trunk, drop untagged traffic.
Keep the WAN and out-of-band networks isolated even where the plan has no numeric PVID.

| Port | Peer | Inter-room run | Untagged network | PVID | Tagged VLANs |
| --- | --- | --- | --- | ---: | --- |
| bridge.host | hvn-hyp1.trunk | — | — | — | 10, 30, 60 |
| bridge.router | edge.lan | — | — | — | 20, 40, 50, 10, 30, 60, 90 |
| bridge.uplink | omada.primary | fiber3 | — | — | 20, 40, 50, 10, 30, 60, 90 |
| icx.mgmt | netgear.icx | — | oob | — |  |
| icx.office | omada.garage | fiber2 | — | — | 20, 40, 50, 10, 30, 60 |
| mikrotik.backup | t730.quad1 | — | wan | — |  |
| mikrotik.ether1 | netgear.office | copper | oob | — |  |
| mikrotik.ont | frontier.ont | — | wan | — |  |
| mikrotik.primary | edge.wan | fiber1 | wan | — |  |
| netgear.backup | t730.onboard | fiber4 | oob | — |  |
| netgear.icx | icx.mgmt | — | oob | — |  |
| netgear.office | mikrotik.ether1 | copper | oob | — |  |
| netgear.rescue | rescue.nic | — | oob | — |  |
| netgear.server | hvn-hyp1.idrac | — | oob | — |  |
| omada.ap | wifi.uplink | — | infra | 10 | 20, 40, 50 |
| omada.backup | t730.quad2 | — | — | — | 20, 40, 50, 10, 30, 60, 90 |
| omada.garage | icx.office | fiber2 | — | — | 20, 40, 50, 10, 30, 60 |
| omada.primary | bridge.uplink | fiber3 | — | — | 20, 40, 50, 10, 30, 60, 90 |

## Graph verification

Every layout is checked against declared endpoint groups. The sweep removes each
modeled link and device individually. For each permitted pair it compares reachability
in both directions with the paths left after that failure.

| Layout | Connected pairs | Isolated pairs | Single failures | Directional checks after cuts |
| --- | ---: | ---: | ---: | ---: |
| 1 Gb app uplink | 35 | 113 | 23 | 1610 |
| Separate WAN | 35 | 113 | 25 | 1750 |
| Router on a stick | 35 | 113 | 23 | 1610 |

| Layout | Single failures that cut both Internet paths from Wi-Fi | Single failures that leave two WAN paths without peer contact |
| --- | --- | --- |
| 1 Gb app uplink | device/frontier, device/mikrotik, device/omada, device/wifi, link/handoff, link/wireless | device/omada, link/backup-lan, link/primary-lan |
| Separate WAN | device/frontier, device/mikrotik, device/omada, device/wifi, link/handoff, link/wireless | device/bridge, device/omada, link/backup-lan, link/primary-lan, link/uplink |
| Router on a stick | device/frontier, device/mikrotik, device/omada, device/wifi, link/handoff, link/wireless | device/omada, link/backup-lan, link/office-trunk |

These counts cover the layer-2 model. They do not report a VM run.

## Isolated router rehearsal

The [NixOS test](../modules/den/network-lab/test.nix) runs up to **8 VMs**
(application, client20, client40, client50, fresh, isp, primary, standby). The ISP guest offers just `192.0.2.100`
for 300 seconds. This is a conservative simulation.
The number and lifetime of leases on the live Frontier circuit are unknown.

The test checks DHCP, DNS, NAT and isolation before and after the primary crashes.
The driver confirms the old VM has stopped before granting the standby the shared DHCP
identity. The standby restores replicated TCP state before taking the LAN gateways.
One numbered HTTP stream must continue on its original socket through takeover and
the primary’s return. A pause is allowed. Reconnecting fails the test.

Real deployment still needs independent fencing, ISP validation and a controlled handback.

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

[Lab commands and limitations](../modules/den/network-lab/README.md) · [Network inventory](../modules/den/network-lab/candidate.nix) · [Household and migration inputs](../modules/den/network-lab/household.nix)
