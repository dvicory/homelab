# Home network rehearsal

Use this lab to review a wiring change, compare switch port intent and rehearse router loss. Everything in it is a candidate, including port names and addresses. It has no deployment target, vendor credentials, controller calls or dependency on a running homelab. The production host inventory and current OpenSpec contracts remain separate.

Start with the [migration and topology guide](../../../docs/home-network.md) or open the [interactive HTML](../../../docs/home-network.html) in a browser. Both are checked in and work without a running lab. The HTML supports links ending in `#migration`, `#household`, `#wiring` or `#verification`. The wiring view represents the proposed end state. The current T730 still runs VyOS.

Edit [household.nix](household.nix) for the migration gates and proposed device placements. The network inventory supplies VLANs, links and assumed UPS feeds. Keep an offline copy of the generated guide on the recovery laptop. No private exports, backup keys or credentials belong in these files.

Run these commands from the workspace root. Explicit path references keep Nix in this workspace when an enclosing directory is a Git repository.

```sh
nix eval --json "path:$PWD#homeNetworkLab.checks" | jq -es 'length == 1 and (.[0] | length > 0 and all)'
nix eval --json "path:$PWD#homeNetworkLab.plan.scenarios" | jq
nix eval --json "path:$PWD#homeNetworkLab.plan.switches.omada" | jq
nix eval --json "path:$PWD#homeNetworkLab.routers" | jq
```

For a change review, save `nix eval --json "path:$PWD#homeNetworkLab.plan" | jq -S` before and after editing [candidate.nix](candidate.nix), then compare with `diff -u`. Use the same approach for `routers`. With inputs cached, add `--offline` to the Nix commands.

## Refresh the reference

The repository writer owns both files. Use the normal writer after a model change. To refresh just the network pages without evaluating unrelated fleet documentation, run the narrower commands below.

```sh
nix eval --raw "path:$PWD#homeNetworkLab.reference" > docs/home-network.md
nix eval --raw "path:$PWD#homeNetworkLab.atlas" > docs/home-network.html
system=$(nix eval --impure --raw --expr builtins.currentSystem)
nix build --no-link "path:$PWD#checks.$system.\"files/docs/home-network.md\"" "path:$PWD#checks.$system.\"files/docs/home-network.html\""
```

## Compare wiring and failure domains

Generate the standalone interactive map from the flake. Write the result outside the source tree. Open the file locally, switch layouts, and select a failure or the recovery wiring view.

```sh
nix eval --raw "path:$PWD#homeNetworkLab.atlas" > /tmp/home-network-atlas.html
nix eval --json "path:$PWD#homeNetworkLab.layouts.split" | jq '.hostPorts, .scenarios.lanBreak'
```

[The layout definitions](layouts.nix) use the host's checked-in Facter inventory for NIC type and nominal speed. The assignments are proposed. Nothing queries live link status during evaluation.

| Layout | eno1 · 10 Gb | eno2 · 10 Gb | eno3 · 1 Gb |
| --- | --- | --- | --- |
| Separate WAN (preferred) | Fiber 3 to Omada, filtered LAN bridge for VM and host | Fiber 1 to MikroTik, WAN only | Spare |
| Router on a stick | Application trunk to ICX | Fiber 1 to MikroTik, tagged WAN and LAN | Spare |
| Dedicated router ports | Fiber 3 to Omada for VM LAN | Fiber 1 to MikroTik, WAN only | Application trunk to ICX |

The preferred layout places the app host and VM on separate ports of a virtual switch. Only the router port takes the full LAN trunk. The host takes the server VLAN subset. LAN and application traffic share the physical port. Garage traffic from the ICX to that host consumes both inter-room LAN fibers. The stick variant instead needs a local LAN trunk between the MikroTik and Omada, plus a local transit tag on the VM trunk. That tag does not describe ISP tagging. The WAN reaches neither the AP nor the Omada. The dedicated layout caps external application traffic at 1 Gb. All three keep eno4 spare.

`plan` is the original two-router-port fixture. `layouts` adds port assignments and alternatives. The VM test still models two guest interfaces and abstract Ethernet segments. It does not exercise the specific physical bridge, trunk or switch implementation. The HTML template supplies diagram positions and labels. Nix owns wiring, VLANs, host attachment, failure scenarios and paths. If adding a device or run, update its display placement too.

The amber warning marks loss of peer contact while both routers retain a physical path to the handoff. Absence of a warning never authorizes failover. A path to the service network does not imply that DNS, firewall policy, ingress, application or storage works. The host OS can stop while iDRAC stays powered.

## What the model means

- [The Den option](default.nix) holds a typed lab fixture. Names identify devices and their logical ports. A link declares both ends once. A VM endpoint stands for a dedicated connection through its host. No passthrough, bridge, NIC or actual port assignment is implied.
- [The plan](plan.nix) produces versioned JSON. Each switch port has a peer, plane, cable run, native segment, PVID and tagged VLAN IDs. On LAN trunks, null native means discard untagged data. The base layout keeps WAN and OOB on separate untagged networks. The MikroTik needs explicit separation between its WAN ports and management CPU. Never translate null PVID to a vendor default automatically.
- Each scenario traces paths from the office AP to the handoff through each router, between the peers, and from a garage laptop to management ports. A path says the relevant links exist. It says nothing about service health, ownership, throughput, actual optics or power negotiation. A stopped host leaves its management controller powered. Losing garage power also removes that controller. All inter-room runs share one failure domain.
- Fiber 1 carries WAN, 2 carries the access switch uplink to the ICX, 3 carries LAN straight to the VM, and 4 reaches the standby management NIC through suitable conversion. The copper carries OOB data and a proposed independent feed through a garage injector. Confirm actual support before energizing. Quad ports 3 and 4 remain free. Sync shares the LAN trunk on its own VLAN.
- The model assumes an office switch with two suitable fiber uplinks and PoE for the AP. The physical AP, managed switches, media conversion and PoE feeds are modeled only. The VM test uses virtual Ethernet.

## Graph checks

Den registers the lab through [gen-schema](schema.nix). The [gen-scope wiring graph](graph.nix) connects devices through cable vertices so parallel links remain distinct. Only switches can transit a frame. The [verification module](checks.nix) compares the declared terminals in each domain with the paths found by gen-graph. These terminals express intended access independently of switch port assignments.

For each layout the sweep enumerates simple paths once on the intact graph. It removes one device or link at a time and compares the remaining paths to a fresh reachability query in both directions. This is intended for small physical graphs. Path enumeration can grow rapidly in a dense mesh. The graph covers link membership and power assumptions. Vendor firmware, STP convergence and layer-3 policy require separate tests. Two mutation checks remove the services VLAN from the server and add an unwanted guest VLAN. Each must cause endpoint mismatches in the affected domain.

```sh
system=$(nix eval --impure --raw --expr builtins.currentSystem)
nix build --no-link "path:$PWD#checks.$system.home-network-graph"
nix eval --json "path:$PWD#homeNetworkLab.coverage" | jq
```

## What runs in the router test

Run on an x86_64 Linux builder advertising `kvm` and `nixos-test`.

```sh
nix build --no-link -L "path:$PWD#checks.x86_64-linux.home-network-failover"
```

[The test guests](test.nix) share two isolated virtual networks. The ISP offers two DHCP leases and a DNS/HTTP probe. Both [routers](router.nix) use networkd with 802.1Q interfaces, nftables forwarding and masquerading, dnsmasq with disjoint client pools, and one unicast Keepalived election for the LAN gateway addresses. The test starts the preferred router first. Both start in BACKUP with preemption disabled. A returning primary needs a controlled handback.

One guest per client VLAN proves DHCP, DNS and source NAT before negative tests run. The driver checks routes and exact failure codes for all directed client pairs and probes a working application server. After a primary crash it checks new requests from all client segments and a new household lease. It then restarts the primary and verifies the standby retains the gateway. Only household, guest and IoT get Internet forwarding. There are no application exceptions yet. The lab covers IPv4 only. It cannot enforce isolation between clients within one VLAN.

**Do not attach these guests to Frontier.** The two WAN identities deliberately expose the difference between restoring connectivity and preserving a TCP connection. The lab does not implement single-lease handoff, fencing, connection tracking replication, shared DHCP leases or WAN health checks. A sync partition can produce two active routers. A lost gateway can leave existing clients waiting for renewal. No production HA claim follows from passing this test.

## Next experiments

1. Add a fake ISP that permits only one active lease. Test a lost sync link with both routers alive and refuse a second owner until the old owner is fenced. Exercise link loss, renewal and controlled handback separately.
2. Preserve the WAN address and NAT tuple, synchronize conntrack state, and measure an uninterrupted numbered TCP stream across crash and failback. Record outage duration, packet loss, lease transitions and resets. Test a cold standby and a router that boots first while the hypervisor waits for unlock.
3. Give each vendor a read-only adapter that maps verified physical ports into this plan's vocabulary. Reject unknown switch revisions and unsupported operations. Compare an exported snapshot, review a minimal diff, back up running and startup configuration, and rehearse rollback on a spare port. Choose OpenTofu or a small adapter per device after those tests. Keep one writer per field. NetBox can initially consume the same IDs through a one-way export.
4. Before promotion, settle the household access and recovery guarantees through OpenSpec. Prove laptop recovery without DHCP, DNS, the controller or either router. Preserve the existing hypervisor gateway, initrd unlock path and application ingress until a separate migration test passes. Rehearse a timed local rollback before changing management access.
