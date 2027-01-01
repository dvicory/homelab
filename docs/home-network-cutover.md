# Home network cutover

The T730 still runs VyOS. This checklist covers a possible migration to the [target network](home-network.md).
Keep the checklist, [offline map](home-network.html) and restore media available without the network.
The [isolated tests](../modules/tests/home-network/README.md) do not authorize a live transfer.

## Before changing the live network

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

These are proposed placements and acceptance tests. The isolated router tests block application forwarding.

| Device or service | Target | Intent |
| --- | --- | --- |
| Private applications | services | Give both routers local copies of approved DNS records. Allow household HTTPS only to the intended ingress. Application access can stop during host loss. |
| Home Assistant | Future | Plan a second compute location, recoverable state and radio access. Test a restore before choosing automatic failover. Keep routing and DNS independent. |
| Scheduled backup | Future | Connect a future backup box to the garage ICX. Measure the two inter-room LAN links during backup before changing the router layout. |
| PoE cameras | Future | Reserve a separate camera network at the garage ICX. Verify PoE capacity. Plan recorder access and block general Internet access by default. |
| Visitors | guest | Internet only. Keep private DNS answers, printers and receivers out of the guest view. |
| AirPlay | home | Keep trusted receivers with senders initially. Test discovery, playback and reconnection. Avoid forwarding discovery into guest or camera networks. |
| Brother printer | home | Start on the trusted household LAN. Test discovery and a print job from a phone and a laptop. Confirm the exact model’s AirPrint support. |
| IoT devices | iot | Allow Internet access. Add selected discovery and control flows only after identifying a device that needs them. |

## Router ownership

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
