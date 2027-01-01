{ config, lib, ... }:
let
  layout = config.flake.homeNetwork;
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
            inherit (config.den.network) ups;
          }
        ))
      ]
      (builtins.readFile ./atlas.html);
  endpoint = p: builtins.head (lib.splitString "." p);
  data = lib.filterAttrs (_: l: l.native != "oob") layout.links;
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
      l = layout.links.${link};
    in
    "| ${nic} | ${link} | ${l.a} ↔ ${l.b} | ${display l.run} |"
  );
  segments = rows layout.segments (
    id: s:
    "| ${id} | ${toString s.vlan} | ${s.ipv4} | ${display s.ssid} | ${
      if s.clients then "Yes" else "No"
    } | ${if s.internet then "Yes" else "No"} |"
  );
  switchPorts = rows layout.switches (
    device: ports:
    rows ports (
      port: p:
      "| ${device}.${port} | ${p.peer} | ${display p.run} | ${display p.native} | ${display p.pvid} | ${
        lib.concatMapStringsSep ", " toString p.tagged
      } |"
    )
  );
  reference = ''
    <!-- Generated from den.network. Regenerate with nix run .#write-files. -->
    # Home network

    [Offline wiring and failure map](home-network.html) · [Cutover and recovery](home-network-cutover.md) · [Isolated tests](../modules/tests/home-network/README.md)

    This is the target architecture. The physical port labels and switch models still need confirmation.

    ## Segments

    | Segment | VLAN | IPv4 | SSID | Client DHCP | Internet |
    | --- | ---: | --- | --- | --- | --- |
    ${segments}

    ## Office and garage

    ```mermaid
    flowchart LR
        subgraph office[Office]
    ${group "office"}
        end
        subgraph garage[Garage]
    ${group "garage"}
        end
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

    ### Host connections

    | NIC | Link | Logical endpoints | Inter-room run |
    | --- | --- | --- | --- |
    ${hostBindings}

    ### Switch ports

    These are logical names. Verify the socket labels and management interfaces on each device.
    A dash means the model assigns no value. On a tagged-only trunk, drop untagged traffic.
    Keep the WAN and out-of-band networks isolated even where the plan has no numeric PVID.

    | Port | Peer | Inter-room run | Untagged network | PVID | Tagged VLANs |
    | --- | --- | --- | --- | ---: | --- |
    ${switchPorts}

    [Devices](../modules/den/network/devices.nix) · [Segments](../modules/den/network/segments.nix) · [Links and port profiles](../modules/den/network/links.nix)
  '';
in
{
  flake.homeNetworkDocs = { inherit atlas reference; };
  perSystem = { ... }: {
    files.file."docs/home-network.html".text = atlas;
    files.file."docs/home-network.md".text = reference;
  };
}
