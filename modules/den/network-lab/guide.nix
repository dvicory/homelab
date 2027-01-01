_: {
  den.lib.networkLab.guide =
    {
      lib,
      network,
      layouts,
      coverage,
      guests,
    }:
    let
      layout = layouts.split;
      layoutNames = {
        split = "Separate WAN";
        stick = "Router on a stick";
        dedicated = "1 Gb app uplink";
      };
      stages = lib.imap1 (
        step: phase:
        phase
        // {
          inherit step;
          owner =
            {
              vyos = "T730 · VyOS";
              vm = "Router VM";
              elected = "One elected peer";
            }
            .${phase.wan};
          fallback =
            {
              live = "VyOS in service";
              isolated = "VyOS intact";
              install = "Restore required";
              standby = if phase.wan == "elected" then "Fenced failover" else "Manual only";
            }
            .${phase.t730};
        }
      ) network.migration;
      devices = lib.mapAttrsToList (
        id: item:
        item
        // {
          inherit id;
          vlan = if item.segment == null then null else layout.segments.${item.segment}.vlan;
        }
      ) network.household;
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
      lines = f: lib.concatMapStringsSep "\n" f;
      rows = attrs: f: lib.concatStringsSep "\n" (lib.mapAttrsToList f attrs);
      display = x: if x == null then "—" else toString x;
      hostBindings = rows layouts (
        name: variant:
        rows variant.hostPorts (
          nic: link:
          let
            l = variant.links.${link};
          in
          "| ${layoutNames.${name}} | ${nic} | ${link} | ${l.a} ↔ ${l.b} | ${display l.run} |"
        )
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
    in
    {
      inherit stages devices layoutNames;
      markdown = ''
        <!-- Generated from den.networkLabs.home by guide.nix. Regenerate with nix run .#write-files. -->
        # Home network

        **Current gateway — HP T730 running VyOS.** The diagram shows the proposed end state.
        [Download the offline interactive guide](home-network.html) and open it locally to compare
        wiring, recovery paths, VLANs and outages. Keep a copy on a laptop before cutover.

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

        The diagram shows **${layoutNames.split}**. The router VM (${layout.primary}) and VLAN
        bridge run on ${layout.devices.${layout.primary}.host}. The bridge shares the LAN between the
        router and host applications. Assumed UPS coverage includes ${lib.concatStringsSep " and " network.ups}.
        A utility outage and an exhausted UPS are separate scenarios. Runtime is unknown.

        ### Proposed host connections

        | Layout | NIC | Link | Logical endpoints | Inter-room run |
        | --- | --- | --- | --- | --- |
        ${hostBindings}

        ### Switch ports for ${layoutNames.split}

        These are logical names. Verify the socket labels and management interfaces on each device.
        A dash means the model assigns no value. On a tagged-only trunk, drop untagged traffic.
        Keep the WAN and out-of-band networks isolated even where the plan has no numeric PVID.

        | Port | Peer | Inter-room run | Untagged network | PVID | Tagged VLANs |
        | --- | --- | --- | --- | ---: | --- |
        ${switchPorts}

        ## Graph verification

        Every layout is checked against declared endpoint groups. The sweep removes each
        modeled link and device individually. For each permitted pair it compares reachability
        in both directions with the paths left after that failure.

        | Layout | Connected pairs | Isolated pairs | Single failures | Directional checks after cuts |
        | --- | ---: | ---: | ---: | ---: |
        ${lines (
          name:
          let
            c = coverage.${name};
          in
          "| ${layoutNames.${name}} | ${toString c.connected} | ${toString c.isolated} | ${toString c.failures} | ${toString c.pathChecks} |"
        ) (lib.attrNames coverage)}

        | Layout | Single failures that cut both Internet paths from Wi-Fi | Single failures that leave two WAN paths without peer contact |
        | --- | --- | --- |
        ${lines (
          name:
          let
            c = coverage.${name};
          in
          "| ${layoutNames.${name}} | ${lib.concatStringsSep ", " c.lost} | ${lib.concatStringsSep ", " c.warnings} |"
        ) (lib.attrNames coverage)}

        These counts cover the layer-2 model. They do not report a VM run.

        ## Isolated router rehearsal

        The [NixOS test](../modules/den/network-lab/test.nix) runs up to **${toString (builtins.length guests)} VMs**
        (${lib.concatStringsSep ", " guests}). The ISP guest offers just `${network.handoff.address}`
        for ${toString network.handoff.leaseSeconds} seconds. This is a conservative simulation.
        The number and lifetime of leases on the live Frontier circuit are unknown.

        The test checks DHCP, DNS, NAT and isolation before and after the primary crashes.
        The driver confirms the old VM has stopped before granting the standby the shared DHCP
        identity. The standby restores replicated TCP state before taking the LAN gateways.
        One numbered HTTP stream must continue on its original socket through takeover and
        the primary’s return. A pause is allowed. Reconnecting fails the test.

        Real deployment still needs independent fencing, ISP validation and a controlled handback.

        ## Migration

        Only one gateway owns the Frontier handoff at a time. Complete each gate before advancing.

        | Stage | WAN owner | Recovery |
        | --- | --- | --- |
        ${lines (s: "| ${toString s.step}. ${s.title} | ${s.owner} | ${s.fallback} |") stages}

        ${lib.concatMapStringsSep "\n\n" (
          s: "### ${toString s.step}. ${s.title}\n\n${s.gate}\n\n**Rollback** — ${s.rollback}"
        ) stages}

        ## Household access

        These are proposed placements and acceptance tests. The current router lab blocks application forwarding.

        | Device or service | Target | Intent |
        | --- | --- | --- |
        ${lines (
          d:
          "| ${d.label} | ${
            if d.vlan == null then "Future" else "${d.segment} · VLAN ${toString d.vlan}"
          } | ${d.intent} |"
        ) devices}

        [Lab commands and limitations](../modules/den/network-lab/README.md) · [Network inventory](../modules/den/network-lab/candidate.nix) · [Household and migration inputs](../modules/den/network-lab/household.nix)
      '';
    };
}
