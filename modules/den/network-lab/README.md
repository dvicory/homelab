# Home network rehearsal

Use this lab to review a wiring change, compare switch port intent and rehearse router loss. Everything in it is a candidate, including port names and addresses. It has no deployment target, vendor credentials, controller calls or dependency on a running homelab. The production host inventory and current OpenSpec contracts remain separate.

Start with the [migration and topology guide](../../../docs/home-network.md) or open the [interactive HTML](../../../docs/home-network.html) in a browser. Both are checked in and work without a running lab. The HTML supports links ending in `#fencing`, `#migration`, `#household`, `#wiring` or `#verification`. The wiring view represents the proposed end state. The current T730 still runs VyOS.

Edit [household.nix](household.nix) for the migration gates and proposed device placements. The network inventory supplies VLANs, links and assumed UPS feeds. Keep an offline copy of the generated guide on the recovery laptop. No private exports, backup keys or credentials belong in these files.

Run these commands from the workspace root. Explicit path references keep Nix in this workspace when an enclosing directory is a Git repository.

```sh
nix eval --json "path:$PWD#homeNetworkLab.checks" | jq -es 'length == 1 and (.[0] | length > 0 and all)'
nix eval --json "path:$PWD#homeNetworkLab.layouts.paired.scenarios" | jq
nix eval --json "path:$PWD#homeNetworkLab.layouts.paired.switches.omada" | jq
nix eval --json "path:$PWD#homeNetworkLab.routers" | jq
```

For a change review, save `nix eval --json "path:$PWD#homeNetworkLab.layouts.paired" | jq -S` before and after editing [candidate.nix](candidate.nix), then compare with `diff -u`. Use the same approach for `routers`. With inputs cached, add `--offline` to the Nix commands.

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
nix eval --json "path:$PWD#homeNetworkLab.layouts.paired" | jq '.hostPorts, .scenarios.lanBreak'
```

[The layout definitions](layouts.nix) use the host's checked-in Facter inventory for NIC type and nominal speed. The assignments are proposed. Nothing queries live link status during evaluation.

| Layout | eno1 · 10 Gb | eno2 · 10 Gb | eno3 · 1 Gb |
| --- | --- | --- | --- |
| Paired trunks (fencing candidate) | Application trunk to ICX | Fiber 1 to MikroTik, tagged WAN and LAN | Spare |
| Separate WAN | Fiber 3 to Omada, filtered LAN bridge for VM and host | Fiber 1 to MikroTik, WAN only | Spare |
| Router on a stick | Application trunk to ICX | Fiber 1 to MikroTik, tagged WAN and LAN | Spare |
| Dedicated router ports | Fiber 3 to Omada for VM LAN | Fiber 1 to MikroTik, WAN only | Application trunk to ICX |

Paired trunks put each router on its own MikroTik port, so a single switch can block both the WAN identity and all LAN gateways for either peer. VLAN 3900 is local to this simulation. Never send it to Frontier, the Omada or the application host. Both routers share WAN and LAN bandwidth within their own trunk. The T730 uses one quad GbE port. The application host retains a 10 Gb link, but losing the ICX now loses the app path. The MikroTik and its local Omada uplink are shared failure points. Do not assume that switch power recovery restores safe port membership.

The separate WAN layout places the app host and VM on separate ports of a virtual switch. Only the router port takes the full LAN trunk. The host takes the server VLAN subset. LAN and application traffic share the physical port. Garage traffic from the ICX to that host consumes both inter-room LAN fibers. The stick variant instead needs a local LAN trunk between the MikroTik and Omada, plus a local transit tag on the VM trunk. That tag does not describe ISP tagging. The WAN reaches neither the AP nor the Omada. The dedicated layout caps external application traffic at 1 Gb. All four keep eno4 spare.

`plan` is the original two-router-port fixture. `layouts` adds port assignments and alternatives. The crash test uses separate interfaces. The fencing test uses paired tagged trunks and a Linux bridge. Neither exercises physical switch firmware. The HTML template supplies diagram positions and labels. Nix owns wiring, VLANs, host attachment, failure scenarios and paths. If adding a device or run, update its display placement too.

The amber warning marks loss of peer contact while both routers retain a physical path to the handoff. Absence of a warning never authorizes failover. A path to the service network does not imply that DNS, firewall policy, ingress, application or storage works. The host OS can stop while iDRAC stays powered.

## What the model means

- [The Den option](schema.nix) holds a typed lab fixture. Names identify devices and their logical ports. A link declares both ends once. A VM endpoint stands for a dedicated connection through its host. No passthrough, bridge, NIC or actual port assignment is implied.
- [The plan](plan.nix) produces versioned JSON. Each switch port has a peer, plane, cable run, native segment, PVID and tagged VLAN IDs. On LAN trunks, null native means discard untagged data. The base layout keeps WAN and OOB on separate untagged networks. The MikroTik needs explicit separation between its WAN ports and management CPU. Never translate null PVID to a vendor default automatically.
- Each scenario traces paths from either AP to the handoff through each router, between the peers, and from a garage laptop to management ports. A path says the relevant links exist. It says nothing about service health, ownership, throughput, actual optics or power negotiation. A stopped host leaves its management controller powered. Losing garage power also removes that controller. All inter-room runs share one failure domain.
- In the paired layout Fiber 1 carries the router trunk, 2 carries the Omada uplink to the ICX, 3 is spare, and 4 reaches the standby management NIC through suitable conversion. The copper carries OOB data and a proposed independent feed through a garage injector. Confirm actual support before energizing. Quad ports 3 and 4 remain free. Sync shares the LAN trunk on its own VLAN.
- The [SG3218XP-M2 V2](https://www.omadanetworks.com/us/business-networking/omada-switch-access-pro/sg3218xp-m2/v2/) would use both SFP+ slots and two PoE++ ports. Both [EAP787s](https://www.omadanetworks.com/us/business-networking/omada-wifi-ceiling-mount/eap787/) cable to it at 2.5 Gb. The 58 W figure is combined maximum AP draw. Check negotiated power, cable losses, actual UPS runtime and roaming separately. The office label means the APs depend on the office switch and UPS.
- The ONT, VM trunk, T730 copper transceiver and Omada trunk occupy all four cages on a [CRS305](https://mikrotik.com/product/crs305_1g_4s_in) or four of eight on a [CRS309](https://mikrotik.com/product/crs309_1g_8s_in). Confirm the model and gigabit module compatibility. Keep ether1 for independent power and OOB. No second OOB switch is assumed.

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

[The driver](test.nix) creates one guest per client segment, two routers, an application, a fresh household client and a fake ISP. The current fixture peaks at eight guests when the primary returns. The ISP also runs the DNS and web probes. Two isolated virtual networks represent the ISP handoff and the VLAN trunk. Get the actual list with `nix eval --json "path:$PWD#homeNetworkLab.guests"`.

### What is shared with a future router

Both guests import [the home-router Den aspect](router.nix) as a NixOS module. It owns networkd, VLANs, forwarding, nftables NAT, DNS, LAN DHCP pools, conntrackd and Keepalived. The test supplies the peer name, evaluated plan, WAN and trunk NICs, upstream resolver and a synthetic MAC. `homeNetworkLab.routers` projects selected settings from the merged NixOS guests. The graph check compares effective VLANs and client service bindings against the plan and checks both peers for matching policy.

No production host selects the role yet. When adding real hosts, use the same role with their own bindings. Run their complete profiles with virtual hardware substitutions and review any effective policy differences before cutover. Boot, persistence, switch configuration, physical interface mapping, NIC offload and the hypervisor bridge need separate validation. The fencing test binds the WAN VLAN to a subinterface on each router.

### What failover means here

- **Upstream.** The ISP offers one dynamic IPv4 address. The standby first tries its own MAC and must receive no offer while the pool is occupied. The driver checks the server's refusal and its lease table. The second router later requests the same lease with the same MAC and DHCP client ID. The test also forces a renewal. The synthetic address and short lifetime are [fixture inputs](candidate.nix).
- **Ownership.** Both peers start with WAN activation set to manual. Dropping traffic on the sync VLAN must leave the active gateway in place. Starting Keepalived without a WAN grant must fail. The driver observes the primary VM stop, then starts the standby WAN, checks DHCP and starts the LAN gateways. The old primary boots passive. The driver supplies proof of shutdown. There is no real arbiter or automatic fencing.
- **TCP.** A client sends numbered requests over one HTTP/1.1 socket. The driver checks the source tuple in the standby's external cache, and the translated address and port in the active kernel before and after takeover. The server reports the same remote port, connection ID and increasing request number. The test disables loose TCP pickup and randomizes NAT ports. A pause can pass. A reconnect cannot.
- **Policy.** Every client proves DHCP, DNS and outbound NAT before isolation probes count. The router reaches each client and the application. Clients must have routes before testing blocked traffic. The driver repeats the checks after takeover and obtains a new LAN lease. There are no application exceptions or same-VLAN isolation guarantees.

**Keep the guests disconnected from Frontier.** Residential reports describe [two WAN IPs with connection resets during failover](https://www.reddit.com/r/frontierfios/comments/11bq114/) and [loss of a previously working second lease](https://www.reddit.com/r/frontierfios/comments/1j79g0j/). The simulation requires only one address. It assumes immediate reissue to the same identity without a release. Neither behavior is guaranteed on this circuit. Separate LAN pools do not synchronize existing DHCP leases. IPv6 is outside the fixture.

## Fence a live router

Run the separate five-guest check with `nix build --no-link -L "path:$PWD#checks.x86_64-linux.home-network-fencing"`. It uses the shared router role and the [paired layout](layouts.nix). The ISP, one household client, two routers and an [independent bridge VM](fence.nix) exercise the data path. All control comes through the test console.

The [switch controller](fence.py) starts with no router admitted. A file lock serializes writers. Each change requires a fresh revision. Isolation disables both router ports and removes both peers from all VLANs. Preparation writes the intended VLANs while both ports stay down. Admission requires the new revision and a second check of effective membership and administrative state. Each operation invalidates its input revision before changing ports. Interrupted writes require isolation again. A port table mismatch blocks a grant. The lock assumes one authority and no concurrent out-of-band configuration.

The test races two preparation requests, discards a successful reply, removes a staged VLAN and replays stale requests. During the TCP transfer it leaves the former owner alive with valid routes and its gateway addresses. The new owner must reach both client and ISP while the former owner can reach neither. The driver restores the broken peer path while the old port remains isolated. It stops the old WAN and checks passive state before explicitly reconnecting sync.

Finally, the bridge VM loses power while the standby owns the gateway. After reboot the switch must reject the old revision, keep both router ports down and block an upstream request from the live gateway. This last test checks isolation only.

The driver still decides **when** to transfer and whether a peer is safe to rejoin. An arbiter restart, unexpected switch reset, stuck firmware, an alternative physical path or another writer can invalidate this design. A production controller needs exclusive write access, a local recovery procedure and independently verified cold boot behavior. Do not automate promotion from missed VRRP messages.

### RouterOS boundary

Start with read-only observations. If the exact CRS model runs RouterOS, use [Netwatch](https://manual.mikrotik.com/docs/diagnostics-monitoring-and-troubleshooting/netwatch/) for alerts only. A missed probe cannot distinguish a dead router from a broken probe path. Keep one decision maker on office UPS power with local switch access independent of both routers and the garage bundle. If it loses contact, freeze ownership.

A small switch-side executor could eventually enforce a revisioned request. First prove on an isolated bench that it can serialize changes, reject replay across restarts and read back effective forwarding. Check [bridge membership](https://manual.mikrotik.com/docs/bridging-and-switching/), dynamic PVID entries and CPU access. Send traffic continuously from both trunks while power cycling after each step. A [startup task](https://manual.mikrotik.com/docs/system-information-and-utilities/scheduler/) alone gives no evidence that hardware blocked traffic before the task ran. If the switch restores a previous grant before isolation, keep takeover manual and reconsider the enforcement device.

## Next experiments

1. Test the decision policy, process death during individual port writes, delayed DHCP, an address change and simultaneous boot. Refuse promotion without proof the previous owner cannot serve the LAN or transmit on the WAN.
2. Measure a controlled handback, multiple busy and idle sessions, expired state and application timeouts. Exercise loss of sync during flow creation, a cold standby and boot while the hypervisor waits for unlock.
3. Give each vendor a read-only adapter that maps verified physical ports into this plan's vocabulary. Reject unknown switch revisions and unsupported operations. Compare an exported snapshot, review a minimal diff, back up running and startup configuration, and rehearse rollback on a spare port. Choose OpenTofu or a small adapter per device after those tests. Keep one writer per field. NetBox can initially consume the same IDs through a one-way export.
4. Before promotion, settle the household access and recovery guarantees through OpenSpec. Prove laptop recovery without DHCP, DNS, the controller or either router. Preserve the existing hypervisor gateway, initrd unlock path and application ingress until a separate migration test passes. Rehearse a timed local rollback before changing management access.
