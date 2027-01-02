# Infrastructure explorer

Open a local view of the infrastructure declared in any revision. The explorer needs no credentials, server or running homelab. The build includes D3 and the evaluated data.

```sh
nix build "path:$PWD#infrastructure-explorer" --out-link result-explorer
open result-explorer/index.html  # macOS
```

You can also copy `index.html` to a recovery laptop. It contains network addresses, placement and route names. Treat it like the configuration repository.

**Inside hosts** derives the hierarchy from two relationships. Placement puts a bridge or guest on its host. An interface belongs to the machine at the other end of its interface relationship, whichever way traffic flows. For example, `compute-1` owns `eth0` even though the NIC connects to `incus-compute`. Changing the bridge or patch cable leaves ownership alone.

## Try three paths

1. In **Wiring**, select Fiber 1. Follow the server NIC into **Inside hosts**. The signal path ends at the NIC until a physical or virtual attachment to the router VM is chosen. The logical VLAN graph already describes what the guest needs.
2. In **Inside hosts**, select **Trace jellyfin**. Inspect the gateway-bearing host port, Incus network, guest NIC, container and application gateway. This follows LAN ingress declarations. It cannot prove that a route is deployed or accepting connections.
3. In **Power**, disable the office feed. Disable the alternate feed as well. The difference shows what depends on the copper run and the assumed injector. Reset and try losing just the access switch. The APs depend on its PoE output.

Use **Save JSON** in one revision, then **Compare JSON** in another. The comparison reads the selected file locally. It compares fields across both complete exports, including derived values. One cabling change can therefore appear in multiple places. Neither export is a measurement of live equipment.

## Edit a fact once

| Change | Edit |
| --- | --- |
| Hardware capabilities | [Model catalog](catalog.nix) |
| Room, power source or physical asset | [Equipment](equipment.nix) |
| Patch cable or inter-room run | [Cabling](cabling.nix) |
| Port role and router placement | [Network bindings](../network/links.nix) |
| SSID, subnet and VLAN | [Segments](../network/segments.nix) |
| Which endpoints should share a network | [Endpoint policy](../network/membership.nix) |
| Host addresses and compute devices | [Host configuration](../hosts/hvn-hyp1/default.nix) |
| Container or VM backend | [Guest platform](../hosts/compute-1/default.nix) |
| Application routes and gateway port | [Cluster declarations](../clusters/home.nix) |

The model uses repository keys for identity. Replacing a device model keeps that device's identity. Renaming the key changes it. Switch socket names are logical and some catalog models remain unresolved. A spare run has no cable assignment.

The first host importer reads the registered x86_64 Linux asset's checked-in Facter report and Den settings. It selects onboard Ethernet controllers named `eno*`, host interface settings and the Incus compute guest. Unknown PCI models have no speed estimate. The app trace is scoped to direct LAN ingress for `prod-home`. Unmanaged machines, dynamic pods, live clients and Tailscale ingress are outside this view.

## Reuse the data

```sh
nix build "path:$PWD#infrastructure-data" --out-link result-data
nix eval --json "path:$PWD#infrastructure.inventory.hosts.hvn-hyp1" | jq
nix eval --json "path:$PWD#infrastructure.switches.mikrotik.primary" | jq
system=$(nix eval --impure --raw --expr builtins.currentSystem)
nix build --no-link "path:$PWD#checks.$system.infrastructure-export" "path:$PWD#checks.$system.home-network-graph"
```

The full file is `infrastructure.json`. Each section also has its own JSON file with a version and the named section. The package uses store links. Dereference them when copying outside the store.

| Section | Contents |
| --- | --- |
| inventory | Catalog, locations, equipment, runs, physical cables, host NICs and guests |
| topology | Objects and typed relationships keyed by stable IDs, with source paths on objects |
| dependencies | Power and placement relationships, directed from supplier to consumer |
| network | Segments, SSIDs, gateway roles, port profiles by cable and endpoint policy |
| addressing | Subnets, host interfaces and guest addresses |
| switches | Physical peer, logical peer and eligible VLANs per port |

Only physical cables have two physical socket names. A virtual interface, traffic forwarding, placement and power supply have different meanings. The explorer follows each relationship according to the selected view. Switch membership describes eligibility and grants no router permission to forward.

The [exporter](../../flake/infrastructure/export.nix) selects explicit fields. Keep runtime secrets, private identities, raw hardware reports and full guest profiles out of it. The [viewer](../../../pkgs/infrastructure-explorer) reads versioned JSON without evaluating Nix. The [network tests](../../tests/home-network/README.md) cover alternative layouts, graph cuts and isolated failover.
