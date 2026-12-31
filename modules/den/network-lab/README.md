# Home network rehearsal

Use this lab to review a wiring change, compare switch port intent and rehearse router loss. Everything in it is a candidate, including port names and addresses. It has no deployment target, vendor credentials, controller calls or dependency on a running homelab. The production host inventory and current OpenSpec contracts remain separate.

Run these commands from the workspace root. Explicit path references keep Nix in this workspace when an enclosing directory is a Git repository.

```sh
nix eval --json "path:$PWD#homeNetworkLab.checks" | jq -es 'length == 1 and (.[0] | length > 0 and all)'
nix eval --json "path:$PWD#homeNetworkLab.plan.scenarios" | jq
nix eval --json "path:$PWD#homeNetworkLab.plan.switches.omada" | jq
nix eval --json "path:$PWD#homeNetworkLab.routers" | jq
```

For a change review, save `nix eval --json "path:$PWD#homeNetworkLab.plan" | jq -S` before and after editing [_candidate.nix](_candidate.nix), then compare with `diff -u`. Use the same approach for `routers`. With inputs cached, add `--offline` to the Nix commands.

## What the model means

- [The Den option](default.nix) holds a typed lab fixture. Names identify devices and their logical ports. A link declares both ends once. A VM endpoint stands for a dedicated connection through its host. No passthrough, bridge, NIC or actual port assignment is implied.
- [The plan](_plan.nix) produces versioned JSON. Each switch port has a peer, plane, cable run, native segment, PVID and tagged VLAN IDs. On LAN trunks, null native means discard untagged data. WAN and OOB are separate untagged networks with no assigned LAN VLAN ID. The MikroTik needs explicit separation between its WAN ports and management CPU. Never translate null PVID to a vendor default automatically.
- Each scenario traces paths from the office AP to the handoff through each router, between the peers, and from a garage laptop to management ports. A path says the relevant links exist. It says nothing about service health, ownership, throughput, actual optics or power negotiation. A stopped host leaves its management controller powered. Losing garage power also removes that controller. All inter-room runs share one failure domain.
- Fiber 1 carries WAN, 2 carries the access switch uplink to the ICX, 3 carries LAN straight to the VM, and 4 reaches the standby management NIC through suitable conversion. The copper carries OOB data and a proposed independent feed through a garage injector. Confirm actual support before energizing. Quad ports 3 and 4 remain free. Sync shares the LAN trunk on its own VLAN.
- The model assumes an office switch with two suitable fiber uplinks and PoE for the AP. It assumes the host has two suitable router ports in addition to its existing connectivity. The physical AP, managed switches, media conversion and PoE feeds are modeled only. The VM test uses virtual Ethernet.

## What runs in the router test

Run on an x86_64 Linux builder advertising `kvm` and `nixos-test`.

```sh
nix build --no-link -L "path:$PWD#homeNetworkLab.test"
```

[Seven guests](_test.nix) share two isolated virtual networks. The ISP offers two DHCP leases and a DNS/HTTP probe. Both [routers](_router.nix) use networkd with 802.1Q interfaces, nftables forwarding and masquerading, dnsmasq with disjoint client pools, and one unicast Keepalived election for the LAN gateway addresses. The test starts the preferred router first. Both start in BACKUP with preemption disabled. A returning primary needs a controlled handback.

The test checks client DHCP, DNS, source NAT, guest-to-household isolation and blocked access to a working application server. After a primary crash it checks new requests from both clients and a new household lease. Only household, guest and IoT get Internet forwarding. There are no application exceptions yet. The lab covers IPv4 only. It cannot enforce isolation between clients within one VLAN.

**Do not attach these guests to Frontier.** The two WAN identities deliberately expose the difference between restoring connectivity and preserving a TCP connection. The lab does not implement single-lease handoff, fencing, connection tracking replication, shared DHCP leases or WAN health checks. A sync partition can produce two active routers. A lost gateway can leave existing clients waiting for renewal. No production HA claim follows from passing this test.

## Next experiments

1. Run the VM test. Add a fake ISP that permits only one active lease. Test a lost sync link with both routers alive and refuse a second owner until the old owner is fenced. Exercise link loss, renewal and controlled handback separately.
2. Preserve the WAN address and NAT tuple, synchronize conntrack state, and measure an uninterrupted numbered TCP stream across crash and failback. Record outage duration, packet loss, lease transitions and resets. Test a cold standby and a router that boots first while the hypervisor waits for unlock.
3. Give each vendor a read-only adapter that maps verified physical ports into this plan's vocabulary. Reject unknown switch revisions and unsupported operations. Compare an exported snapshot, review a minimal diff, back up running and startup configuration, and rehearse rollback on a spare port. Choose OpenTofu or a small adapter per device after those tests. Keep one writer per field. NetBox can initially consume the same IDs through a one-way export.
4. Before promotion, settle the household access and recovery guarantees through OpenSpec. Prove laptop recovery without DHCP, DNS, the controller or either router. Preserve the existing hypervisor gateway, initrd unlock path and application ingress until a separate migration test passes. Rehearse a timed local rollback before changing management access.
