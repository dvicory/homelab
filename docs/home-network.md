<!-- Generated from den.sites.home. Regenerate with nix run .#write-files. -->
# Home network

[Offline wiring and failure map](home-network.html) · [Cutover and recovery](home-network-cutover.md) · [Isolated tests](../modules/tests/home-network/README.md)

This revision declares wiring and network intent. It does not report live device state.
Switch socket labels and some models still need confirmation.
[Explore the inventory, Incus guest and application paths](../modules/den/infrastructure/README.md).

## Segments

| Segment | VLAN | IPv4 | SSID | Client DHCP | Internet |
| --- | ---: | --- | --- | --- | --- |
| guest | 50 | 10.77.50.0/24 | visitors | Yes | Yes |
| home | 20 | 10.77.20.0/24 | household | Yes | Yes |
| infra | 10 | 10.77.10.0/24 | — | No | No |
| iot | 40 | 10.77.40.0/24 | things | Yes | Yes |
| lab | 60 | 10.77.60.0/24 | — | No | No |
| services | 30 | 10.77.30.0/24 | — | No | No |
| sync | 90 | 10.77.90.0/24 | — | No | No |

## Required endpoints

[Gateway, wireless and local attachment declarations](../modules/den/network/services.nix) determine which endpoints need each network. The port profiles determine what the cables carry.

| Network | Required endpoints |
| --- | --- |
| guest | edge, t730, wifi, wifi2 |
| home | edge, t730, wifi, wifi2 |
| infra | edge, hvn-hyp1, t730, wifi, wifi2 |
| iot | edge, t730, wifi, wifi2 |
| lab | edge, hvn-hyp1, t730 |
| oob | hvn-hyp1, icx, mikrotik, rescue, t730 |
| services | edge, hvn-hyp1, t730 |
| sync | edge, t730 |
| wan | edge, frontier, t730 |

Across these networks, 28 endpoint pairs have a declared cable path, 20 require an unresolved guest attachment and 0 lack a path even with that assumption. These counts describe the home design before any simulated failure. They do not establish firewall access or live connectivity.

## Physical locations

| Rack | Room | Height in units |
| --- | --- | --- |
| garage | Garage | — |
| office | Office closet | — |

Room assignments do not imply rack mounting. The structured drops plug directly into the APs. Closet patch labels and numbered switch assignments are unconfirmed.

| AP | Room | Drop | PoE source | Source room |
| --- | --- | --- | --- | --- |
| wifi | Kitchen | kitchen-ap | omada | Office closet |
| wifi2 | Hallway | hallway-ap | omada | Office closet |

The office-to-garage bundle contains fiber1, fiber2, fiber3, fiber4, copper. The AP drops are separate.


```mermaid
flowchart LR
    subgraph office[Office closet]
      mikrotik["mikrotik"]
      t730["t730"]
      omada["omada"]
      frontier["frontier"]
    end
    subgraph garage[Garage]
      icx["icx"]
      hvn-hyp1["hvn-hyp1"]
    end
    subgraph kitchen[Kitchen]
      wifi["wifi"]
    end
    subgraph hallway[Hallway]
      wifi2["wifi2"]
    end
    mikrotik ---|backup-lan| t730
    omada ---|fiber2| icx
    frontier ---|handoff| mikrotik
    mikrotik ---|office-trunk| omada
    mikrotik ---|fiber1| hvn-hyp1
    icx ---|server| hvn-hyp1
    omada ---|kitchen-ap| wifi
    omada ---|hallway-ap| wifi2
```

Each router has its own trunk to the MikroTik. The application
host keeps its own ICX connection. Fiber 3 stays spare. Office and garage assume UPS
coverage. Runtime and wireless coverage after losing an AP remain unmeasured.

The proposed Omada SG3218XP-M2 V2 uses 2 of 2 SFP+
uplinks and 2 of 4 PoE++ ports for Omada EAP787 APs.
Each AP gets a 2500 Mb/s link. Combined maximum AP draw is
58 W against a 240 W switch budget, before cable losses and other loads.

### Router ownership

The primary is **edge** on **hvn-hyp1**.
The standby is **t730**. Only the active router may carry WAN and household
traffic. The switch table lists eligible VLANs. A passive peer needs only state sync.
The WAN tag 3900 stays on the router trunks. The ONT receives untagged frames.

The router uplink ends at the hypervisor. The attachment to the VM is unresolved.
The logical peer column describes required connectivity only.

### Host connections

| NIC | Link | Physical endpoints | Inter-room run |
| --- | --- | --- | --- |
| eno1 | server | icx.server ↔ hvn-hyp1.eno1 | — |
| eno2 | primary-lan | mikrotik.primary ↔ hvn-hyp1.eno2 | fiber1 |

### Switch ports

These are logical names. Verify the socket labels and management interfaces on each device.
A dash means the model assigns no value. On a tagged-only trunk, drop untagged traffic.
Keep the WAN and out-of-band networks isolated even where the plan has no numeric PVID.

| Port | Socket | Physical peer | Logical peer | Inter-room run | Untagged network | PVID | Tagged VLANs |
| --- | --- | --- | --- | --- | --- | ---: | --- |
| icx.mgmt | — | netgear.icx | netgear.icx | — | oob | — |  |
| icx.office | — | omada.garage | omada.garage | fiber2 | — | — | 20, 40, 50, 10, 30, 60 |
| icx.server | — | hvn-hyp1.eno1 | hvn-hyp1.eno1 | — | — | — | 10, 30, 60 |
| mikrotik.backup | — | t730.quad1 | t730.quad1 | — | — | — | 20, 40, 50, 10, 30, 60, 90, 3900 |
| mikrotik.ether1 | — | netgear.office | netgear.office | copper | oob | — |  |
| mikrotik.lan | — | omada.primary | omada.primary | — | — | — | 20, 40, 50, 10, 30, 60 |
| mikrotik.ont | — | frontier.ont | frontier.ont | — | wan | 3900 |  |
| mikrotik.primary | — | hvn-hyp1.eno2 | edge.trunk | fiber1 | — | — | 20, 40, 50, 10, 30, 60, 90, 3900 |
| netgear.backup | — | t730.onboard | t730.onboard | fiber4 | oob | — |  |
| netgear.icx | — | icx.mgmt | icx.mgmt | — | oob | — |  |
| netgear.office | — | mikrotik.ether1 | mikrotik.ether1 | copper | oob | — |  |
| netgear.rescue | — | rescue.nic | rescue.nic | — | oob | — |  |
| netgear.server | — | hvn-hyp1.idrac | hvn-hyp1.idrac | — | oob | — |  |
| omada.ap | — | wifi.uplink | wifi.uplink | kitchen-ap | infra | 10 | 20, 40, 50 |
| omada.ap2 | — | wifi2.uplink | wifi2.uplink | hallway-ap | infra | 10 | 20, 40, 50 |
| omada.garage | — | icx.office | icx.office | fiber2 | — | — | 20, 40, 50, 10, 30, 60 |
| omada.primary | — | mikrotik.lan | mikrotik.lan | — | — | — | 20, 40, 50, 10, 30, 60 |

[Wiring](../modules/den/infrastructure/cabling.nix) · [Devices](../modules/den/infrastructure/equipment.nix) · [Segments](../modules/den/network/segments.nix) · [Links and port profiles](../modules/den/network/links.nix)
