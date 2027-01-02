# Infrastructure explorer

Open a local view of the infrastructure declared in any revision. The explorer needs no credentials, server or running homelab. The build includes D3 and the evaluated data.

```sh
nix build "path:$PWD#infrastructure-explorer" --out-link result-explorer
open result-explorer/index.html  # macOS
```

You can also copy `index.html` to a recovery laptop. It contains network addresses, placement and route names. Treat it like the configuration repository.

**Inside hosts** derives the hierarchy from two relationships. Placement puts a bridge or guest on its host. An interface belongs to the machine at the other end of its interface relationship, whichever way traffic flows. For example, `compute-1` owns `eth0` even though the NIC connects to `incus-compute`. Changing the bridge or patch cable leaves ownership alone.

## Fleet and connectivity

Use **Fleet** to group the same machines by site, environment or VPN. A location belongs to a site. A guest takes its site from its host. Den supplies each managed machine’s own environment. An empty environment means there is no matching managed host declaration. The ordered providers of a gateway express preference only.

In **Segments**, choose a network to see why each endpoint needs it. The [membership calculation](../network/membership.nix) reads gateway providers, upstream and sync requirements, SSID assignments and explicit local attachments. It never reads port profiles. The [path calculation](../network/paths.nix) separately walks the cable graph and the conditional design. A conditional path depends on a guest interface whose physical attachment is still undecided.

The [fleet resolver](fleet.nix) accepts independent sites, local VLAN numbers and multiple overlays. VPN membership and an exit offer are inventory facts. They cannot approve a route, grant access or change a client’s default gateway. The personal overlay currently records only the host identity included by the hypervisor configuration. It excludes boot and workload identities. Switch plans, application traces and the failover checks remain specific to home.

The [isolated sites check](../../tests/infrastructure-sites.nix) uses the same schemas for a three-site example. It exercises shared Tailscale membership, an optional second VPN, and an exit offer. The fixture never enters the fleet export. It tests declarations only.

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
| Cable profile and port VLANs | [Links](../network/links.nix) |
| Subnet and VLAN number | [Segments](../network/segments.nix) |
| Gateway providers, SSIDs, local attachments, guest placement and VPN participants | [Services](../network/services.nix) |
| Host addresses and compute devices | [Host configuration](../hosts/hvn-hyp1/default.nix) |
| Container or VM backend | [Guest platform](../hosts/compute-1/default.nix) |
| Application routes and gateway port | [Cluster declarations](../clusters/home.nix) |

The model uses repository keys for identity. Replacing a device model keeps that device's identity. Renaming the key changes it. Switch socket names are logical and some catalog models remain unresolved. A spare run has no cable assignment.

The host importer looks up each registered host across Den systems. It reads Ethernet interfaces named `en*` and `eth*` from checked-in Facter reports, host network settings and the Incus compute guest. Physical port checks require a report. Unknown PCI models have no speed estimate. The app trace is scoped to direct LAN ingress for `prod-home`. Unmanaged machines, dynamic pods, live clients and Tailscale ingress are outside this view.

## Reuse the data

```sh
nix build "path:$PWD#infrastructure-data" --out-link result-data
nix eval --json "path:$PWD#infrastructure.fleet.sites.home.requirements" | jq
nix eval --json "path:$PWD#infrastructure.inventory.hosts.hvn-hyp1" | jq
nix eval --json "path:$PWD#infrastructure.switches.mikrotik.primary" | jq
system=$(nix eval --impure --raw --expr builtins.currentSystem)
nix build --no-link "path:$PWD#checks.$system.infrastructure-sites" "path:$PWD#checks.$system.infrastructure-export" "path:$PWD#checks.$system.home-network-graph"
```

The full file is `infrastructure.json`. Each section also has its own JSON file with a version and the named section. The package uses store links. Dereference them when copying outside the store.

| Section | Contents |
| --- | --- |
| fleet | Sites, machines, guest interface requirements, gateway providers and overlay participants |
| inventory | Catalog, locations, equipment, runs, physical cables, host NICs and guests |
| topology | Objects and typed relationships keyed by stable IDs, with source paths on objects |
| dependencies | Power and placement relationships, directed from supplier to consumer |
| network | Segments, SSIDs, gateway roles, port profiles by cable and endpoint policy |
| addressing | Subnets, host interfaces and guest addresses |
| switches | Physical peer, logical peer and eligible VLANs per port |

Only physical cables have two physical socket names. A virtual interface, traffic forwarding, placement and power supply have different meanings. The explorer follows each relationship according to the selected view. Switch membership describes eligibility and grants no router permission to forward.

The [exporter](../../flake/infrastructure/export.nix) selects explicit fields. Keep runtime secrets, private identities, raw hardware reports and full guest profiles out of it. The [viewer](../../../pkgs/infrastructure-explorer) reads versioned JSON without evaluating Nix. The [network tests](../../tests/home-network/README.md) cover alternative layouts, graph cuts and isolated failover.
