<!-- Generated from den.networkLabs.home by guide.nix. Regenerate with nix run .#write-files. -->
# Home network

**Current gateway — HP T730 running VyOS.** The diagram shows the proposed end state.
[Download the offline interactive guide](home-network.html) and open it locally to compare
wiring, recovery paths, VLANs and outages. Keep a copy on a laptop before cutover.

## Office and garage

```mermaid
flowchart LR
    subgraph office[Office]
      mikrotik["mikrotik"]
      t730["t730"]
      omada["omada"]
      frontier["frontier"]
      wifi["wifi"]
      wifi2["wifi2"]
    end
    subgraph garage[Garage]
      icx["icx"]
      edge["edge"]
      hvn-hyp1["hvn-hyp1"]
    end
    mikrotik ---|backup-lan| t730
    omada ---|fiber2| icx
    frontier ---|handoff| mikrotik
    mikrotik ---|office-trunk| omada
    mikrotik ---|fiber1| edge
    icx ---|server| hvn-hyp1
    omada ---|wireless| wifi
    omada ---|wireless2| wifi2
```

The **Paired trunks** layout gives each router one trunk to the MikroTik. The application
host keeps its own ICX connection. Fiber 3 stays spare. Office and garage assume UPS
coverage. Runtime and wireless coverage after losing an AP remain unmeasured.

The proposed Omada SG3218XP-M2 V2 uses 2 of 2 SFP+
uplinks and 2 of 4 PoE++ ports for Omada EAP787 APs.
Each AP gets a 2500 Mb/s link. Combined maximum AP draw is
58 W against a 240 W switch budget, before cable losses and other loads.

### Can the MikroTik isolate one live router?

The graph removes each router’s direct MikroTik links. A complete cut must isolate
that router from all data endpoints while preserving the other router’s service paths.

| Layout | Cut the VM | Cut the T730 |
| --- | --- | --- |
| 1 Gb app uplink | Still reaches guest, home, infra, iot, lab, services | Still reaches guest, home, infra, iot, lab, services |
| Paired trunks | Isolated | Isolated |
| Separate WAN | Still reaches guest, home, infra, iot, lab, services | Still reaches guest, home, infra, iot, lab, services |
| Router on a stick | Isolated | Still reaches guest, home, infra, iot, lab, services |

On paired trunks the switch port schedule below shows **eligible** VLANs. Only the active
router may carry WAN and LAN. Both ports must start closed after a cold switch boot.

- **Normal** — The VM holds the DHCP identity. The T730 receives TCP state over the sync VLAN.
- **Peer loss** — Both routers are alive. Missing heartbeats alone leave the VM in charge. An independent decision is required.
- **Isolate** — Disable both router ports. Remove WAN, LAN and sync membership. Read back the port state and VLAN table. If it differs, stop here. Traffic pauses.
- **Prepare** — Stage the T730 VLANs with both ports still down. Check the revision and read back membership before opening a port. If the reply is lost, read the current state before deciding what to do.
- **Take over** — Admit only the T730. Acquire the same DHCP identity, restore TCP state, then start the LAN gateways. The old VM may still think it owns them.
- **Rejoin** — Stop the old VM’s WAN and gateway services. Verify it is passive before reconnecting sync. Returning the primary to service is a separate decision.

### Should the MikroTik run scripts?

Start with monitoring only. A lost probe can mean a broken management path while
the primary still forwards traffic. One independent office controller should decide
when to transfer. It needs a local path to the switch even if the garage goes dark.

Before allowing a switch script to apply a grant, prove that forwarding stays blocked
through a power cycle until a fresh decision. Test both router ports with traffic
already present at boot. Inspect effective VLANs, including dynamic entries and the
switch CPU. Keep takeover manual if those checks fail.

### Proposed host connections

| Layout | NIC | Link | Logical endpoints | Inter-room run |
| --- | --- | --- | --- | --- |
| 1 Gb app uplink | eno1 | primary-lan | omada.primary ↔ edge.lan | fiber3 |
| 1 Gb app uplink | eno2 | primary-wan | mikrotik.primary ↔ edge.wan | fiber1 |
| 1 Gb app uplink | eno3 | server | icx.server ↔ hvn-hyp1.trunk | — |
| Paired trunks | eno1 | server | icx.server ↔ hvn-hyp1.trunk | — |
| Paired trunks | eno2 | primary-lan | mikrotik.primary ↔ edge.trunk | fiber1 |
| Separate WAN | eno1 | uplink | omada.primary ↔ bridge.uplink | fiber3 |
| Separate WAN | eno2 | primary-wan | mikrotik.primary ↔ edge.wan | fiber1 |
| Router on a stick | eno1 | server | icx.server ↔ hvn-hyp1.trunk | — |
| Router on a stick | eno2 | primary-lan | mikrotik.primary ↔ edge.trunk | fiber1 |

### Switch ports for Paired trunks

These are logical names. Verify the socket labels and management interfaces on each device.
A dash means the model assigns no value. On a tagged-only trunk, drop untagged traffic.
Keep the WAN and out-of-band networks isolated even where the plan has no numeric PVID.

| Port | Peer | Inter-room run | Untagged network | PVID | Tagged VLANs |
| --- | --- | --- | --- | ---: | --- |
| icx.mgmt | netgear.icx | — | oob | — |  |
| icx.office | omada.garage | fiber2 | — | — | 20, 40, 50, 10, 30, 60 |
| icx.server | hvn-hyp1.trunk | — | — | — | 10, 30, 60 |
| mikrotik.backup | t730.quad1 | — | — | — | 20, 40, 50, 10, 30, 60, 90, 3900 |
| mikrotik.ether1 | netgear.office | copper | oob | — |  |
| mikrotik.lan | omada.primary | — | — | — | 20, 40, 50, 10, 30, 60 |
| mikrotik.ont | frontier.ont | — | wan | 3900 |  |
| mikrotik.primary | edge.trunk | fiber1 | — | — | 20, 40, 50, 10, 30, 60, 90, 3900 |
| netgear.backup | t730.onboard | fiber4 | oob | — |  |
| netgear.icx | icx.mgmt | — | oob | — |  |
| netgear.office | mikrotik.ether1 | copper | oob | — |  |
| netgear.rescue | rescue.nic | — | oob | — |  |
| netgear.server | hvn-hyp1.idrac | — | oob | — |  |
| omada.ap | wifi.uplink | — | infra | 10 | 20, 40, 50 |
| omada.ap2 | wifi2.uplink | — | infra | 10 | 20, 40, 50 |
| omada.garage | icx.office | fiber2 | — | — | 20, 40, 50, 10, 30, 60 |
| omada.primary | mikrotik.lan | — | — | — | 20, 40, 50, 10, 30, 60 |

## Graph verification

Every layout is checked against declared endpoint groups. The sweep removes each
modeled link and device individually. For each permitted pair it compares reachability
in both directions with the paths left after that failure.

| Layout | Connected pairs | Isolated pairs | Single failures | Directional checks after cuts |
| --- | ---: | ---: | ---: | ---: |
| 1 Gb app uplink | 48 | 156 | 25 | 2400 |
| Paired trunks | 48 | 156 | 24 | 2304 |
| Separate WAN | 48 | 156 | 27 | 2592 |
| Router on a stick | 48 | 156 | 25 | 2400 |

| Layout | Single failures that cut both Internet paths from Wi-Fi | Single failures that leave two WAN paths without peer contact |
| --- | --- | --- |
| 1 Gb app uplink | device/frontier, device/mikrotik, device/omada, link/handoff | device/omada, link/backup-lan, link/primary-lan |
| Paired trunks | device/frontier, device/mikrotik, device/omada, link/handoff, link/office-trunk |  |
| Separate WAN | device/frontier, device/mikrotik, device/omada, link/handoff | device/bridge, device/omada, link/backup-lan, link/primary-lan, link/uplink |
| Router on a stick | device/frontier, device/mikrotik, device/omada, link/handoff | device/omada, link/backup-lan, link/office-trunk |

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

The separate fencing test uses **5 VMs**
(arbiter, client20, isp, primary, standby). A Linux VLAN bridge isolates the live old
owner. The test checks stale requests, competing writers and forwarding through the new
owner. The driver chooses when to transfer. A physical switch and automatic decision
policy still require validation.

## From rehearsal to a working home network

| Priority | Investment | Evidence to collect |
| --- | --- | --- |
| 1 | Independent recovery | Use the one Netgear and a static laptop to reach iDRAC, ICX, MikroTik and the T730 with both routers off. Test the copper power feed and each UPS separately. Preserve the host unlock path. |
| 2 | Real switch enforcement | On an isolated port, verify exact model, firmware, tagging, cold boot, exclusive control, readback and rollback. No persistent configuration may admit the old owner after an outage. |
| 3 | Independent takeover decision | Test a controller in the office power domain. It must reach the fence without the garage, router DNS, Omada controller or Kubernetes. Rehearse no controller, lost acknowledgements, stale observations and both routers booting together. |
| 4 | Household autonomy | Give each peer local public resolution and a copy of approved private names. Limit access to the application ingress. Test DHCP renewal, printing, AirPlay, IoT isolation, AP roaming and guest access with the lab off. |
| 5 | Router operations | Review the effective network diff, apply with timed rollback, confirm locally and keep an offline restore. Record the owner, switch readback, lease, sync age and TCP gaps outside the application cluster. |
| 6 | Real hosts and handoff | Exercise complete Den profiles, host boot and unlock, a single trial SSID, address changes, IPv6 availability, 2 Gb throughput, crowded and idle flows and deliberate handback. Preserve VyOS through the trial. |
| 7 | Fleet integration | Normalize read-only ICX, Omada, MikroTik and Netgear exports before adding writers. Keep one writer per field. Project stable IDs into NetBox. Plan separate compute and recovery for Home Assistant and camera storage. |

The migration below is a proposal. Physical activation and recovery guarantees still need review.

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
