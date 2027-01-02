{ config, lib, ... }:
let
  layout = config.flake.homeNetwork;
  inherit (config.flake.infrastructure.inventory)
    locations
    racks
    equipment
    bundles
    ;
  roomLabel = id: locations.${equipment.${id}.location}.label;
  inherit (layout) access;
  inherit (config.flake.homeNetworkChecks)
    layouts
    ports
    coverage
    guests
    fenceGuests
    ;
  atlas =
    builtins.replaceStrings
      [ "@MODEL@" ]
      [
        (builtins.replaceStrings [ "<" ] [ "\\u003c" ] (
          builtins.toJSON {
            inherit
              layouts
              ports
              coverage
              guests
              fenceGuests
              ;
            inherit (config.den.lib.network.home) ups bundleRuns;
            apRooms = lib.genAttrs access.aps roomLabel;
          }
        ))
      ]
      (builtins.readFile ./atlas.html);
  endpoint = p: builtins.head (lib.splitString "." p);
  home = config.flake.infrastructure.fleet.sites.home;
  cables = home.links;
  pairs = lib.concatLists (lib.attrValues config.flake.infrastructure.network.paths);
  count = status: toString (lib.count (pair: pair.status == status) pairs);
  data = lib.filterAttrs (id: _: layout.links.${id}.native != "oob") cables;
  nodes = lib.unique (
    lib.concatMap (l: [
      (endpoint l.a)
      (endpoint l.b)
    ]) (lib.attrValues data)
  );
  group =
    room:
    lib.concatMapStringsSep "\n" (id: "      ${id}[\"${id}\"]") (
      lib.filter (id: layout.devices.${id}.location == room) nodes
    );
  edges = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      id: l: "    ${endpoint l.a} ---|${if l.run == null then id else l.run}| ${endpoint l.b}"
    ) data
  );
  rows = attrs: f: lib.concatStringsSep "\n" (lib.mapAttrsToList f attrs);
  display = x: if x == null then "—" else toString x;
  hostBindings = rows layout.hostPorts (
    nic: link:
    let
      l = cables.${link};
    in
    "| ${nic} | ${link} | ${l.a} ↔ ${l.b} | ${display l.run} |"
  );
  segments = rows layout.segments (
    id: s:
    "| ${id} | ${toString s.vlan} | ${s.ipv4} | ${display s.ssid} | ${
      if s.clients then "Yes" else "No"
    } | ${if s.internet then "Yes" else "No"} |"
  );
  switchPorts = rows config.flake.infrastructure.switches (
    device: ports:
    rows ports (
      port: p:
      "| ${device}.${port} | ${display p.socket} | ${p.physicalPeer} | ${p.peer} | ${display p.run} | ${display p.native} | ${display p.pvid} | ${
        lib.concatMapStringsSep ", " toString p.tagged
      } |"
    )
  );
  reference = ''
    <!-- Generated from den.sites.home. Regenerate with nix run .#write-files. -->
    # Home network

    [Offline wiring and failure map](home-network.html) · [Cutover and recovery](home-network-cutover.md) · [Isolated tests](../modules/tests/home-network/README.md)

    This revision declares wiring and network intent. It does not report live device state.
    Switch socket labels and some models still need confirmation.
    [Explore the inventory, Incus guest and application paths](../modules/den/infrastructure/README.md).

    ## Segments

    | Segment | VLAN | IPv4 | SSID | Client DHCP | Internet |
    | --- | ---: | --- | --- | --- | --- |
    ${segments}

    ## Required endpoints

    [Gateway, wireless and local attachment declarations](../modules/den/network/services.nix) determine which endpoints need each network. The port profiles determine what the cables carry.

    | Network | Required endpoints |
    | --- | --- |
    ${rows home.requirements (
      id: required: "| ${id} | ${lib.concatStringsSep ", " (builtins.attrNames required)} |"
    )}

    Across these networks, ${count "wired"} endpoint pairs have a declared cable path, ${count "conditional"} require an unresolved guest attachment and ${count "missing"} lack a path even with that assumption. These counts describe the home design before any simulated failure. They do not establish firewall access or live connectivity.

    ## Physical locations

    | Rack | Room | Height in units |
    | --- | --- | --- |
    ${rows racks (id: rack: "| ${id} | ${locations.${rack.location}.label} | ${display rack.units} |")}

    Room assignments do not imply rack mounting. The structured drops plug directly into the APs. Closet patch labels and numbered switch assignments are unconfirmed.

    | AP | Room | Drop | PoE source | Source room |
    | --- | --- | --- | --- | --- |
    ${lib.concatMapStringsSep "\n" (
      id:
      let
        ap = equipment.${id};
      in
      "| ${id} | ${roomLabel id} | ${cables.${ap.poe}.run} | ${ap.poweredBy} | ${roomLabel ap.poweredBy} |"
    ) access.aps}

    The office-to-garage bundle contains ${lib.concatStringsSep ", " bundles.office-garage}. The AP drops are separate.


    ```mermaid
    flowchart LR
    ${lib.concatMapStringsSep "\n" (
      room: "    subgraph ${room}[${locations.${room}.label}]\n${group room}\n    end"
    ) (lib.unique (map (id: layout.devices.${id}.location) nodes))}
    ${edges}
    ```

    Each router has its own trunk to the MikroTik. The application
    host keeps its own ICX connection. Fiber 3 stays spare. Office and garage assume UPS
    coverage. Runtime and wireless coverage after losing an AP remain unmeasured.

    The proposed ${layout.devices.omada.model} uses ${toString (builtins.length access.uplinks)} of ${toString access.sfpPlus} SFP+
    uplinks and ${toString (builtins.length access.aps)} of ${toString access.poePlusPlus} PoE++ ports for ${layout.devices.wifi.model} APs.
    Each AP gets a ${toString access.copperMbps} Mb/s link. Combined maximum AP draw is
    ${toString access.apLoadW} W against a ${toString access.poeBudgetW} W switch budget, before cable losses and other loads.

    ### Router ownership

    The primary is **${layout.primary}** on **${layout.devices.${layout.primary}.host}**.
    The standby is **${layout.standby}**. Only the active router may carry WAN and household
    traffic. The switch table lists eligible VLANs. A passive peer needs only state sync.
    The WAN tag ${toString layout.wanTransit} stays on the router trunks. The ONT receives untagged frames.

    The router uplink ends at the hypervisor. The attachment to the VM is unresolved.
    The logical peer column describes required connectivity only.

    ### Host connections

    | NIC | Link | Physical endpoints | Inter-room run |
    | --- | --- | --- | --- |
    ${hostBindings}

    ### Switch ports

    These are logical names. Verify the socket labels and management interfaces on each device.
    A dash means the model assigns no value. On a tagged-only trunk, drop untagged traffic.
    Keep the WAN and out-of-band networks isolated even where the plan has no numeric PVID.

    | Port | Socket | Physical peer | Logical peer | Inter-room run | Untagged network | PVID | Tagged VLANs |
    | --- | --- | --- | --- | --- | --- | ---: | --- |
    ${switchPorts}

    [Wiring](../modules/den/infrastructure/cabling.nix) · [Devices](../modules/den/infrastructure/equipment.nix) · [Segments](../modules/den/network/segments.nix) · [Links and port profiles](../modules/den/network/links.nix)
  '';
in
{
  flake.homeNetworkDocs = { inherit atlas reference; };
  perSystem = { ... }: {
    files.file."docs/home-network.html".text = atlas;
    files.file."docs/home-network.md".text = reference;
  };
}
