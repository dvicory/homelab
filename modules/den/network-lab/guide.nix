_: {
  den.lib.networkLab.guide =
    {
      lib,
      network,
      layouts,
      coverage,
      guests,
      fenceGuests,
    }:
    let
      layout = layouts.paired;
      inherit (layout) access primary standby;
      # These steps explain permissions in the isolated switch test. They
      # never instruct a real switch or decide when a failure is genuine.
      phase = label: owner: paired: explanation: {
        inherit
          label
          owner
          paired
          explanation
          ;
      };
      transfer = [
        (phase "Normal" primary true
          "The VM holds the DHCP identity. The T730 receives TCP state over the sync VLAN."
        )
        (phase "Peer loss" primary false
          "Both routers are alive. Missing heartbeats alone leave the VM in charge. An independent decision is required."
        )
        (phase "Isolate" null false
          "Disable both router ports. Remove WAN, LAN and sync membership. Read back the port state and VLAN table. If it differs, stop here. Traffic pauses."
        )
        (phase "Prepare" null false
          "Stage the T730 VLANs with both ports still down. Check the revision and read back membership before opening a port. If the reply is lost, read the current state before deciding what to do."
        )
        (phase "Take over" standby false
          "Admit only the T730. Acquire the same DHCP identity, restore TCP state, then start the LAN gateways. The old VM may still think it owns them."
        )
        (phase "Rejoin" standby true
          "Stop the old VM’s WAN and gateway services. Verify it is passive before reconnecting sync. Returning the primary to service is a separate decision."
        )
      ];
      layoutNames = {
        paired = "Paired trunks";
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
      inherit
        stages
        devices
        layoutNames
        transfer
        ;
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

        The **${layoutNames.paired}** layout gives each router one trunk to the MikroTik. The application
        host keeps its own ICX connection. Fiber 3 stays spare. Office and garage assume UPS
        coverage. Runtime and wireless coverage after losing an AP remain unmeasured.

        The proposed ${layout.devices.omada.model} uses ${toString (builtins.length access.uplinks)} of ${toString access.sfpPlus} SFP+
        uplinks and ${toString (builtins.length access.aps)} of ${toString access.poePlusPlus} PoE++ ports for ${layout.devices.wifi.model} APs.
        Each AP gets a ${toString access.copperMbps} Mb/s link. Combined maximum AP draw is
        ${toString access.apLoadW} W against a ${toString access.poeBudgetW} W switch budget, before cable losses and other loads.

        ### Can the MikroTik isolate one live router?

        The graph removes each router’s direct MikroTik links. A complete cut must isolate
        that router from all data endpoints while preserving the other router’s service paths.

        | Layout | Cut the VM | Cut the T730 |
        | --- | --- | --- |
        ${rows layouts (
          name: l:
          let
            verdict =
              r:
              if r.safe then
                "Isolated"
              else if r.exposed != [ ] then
                "Still reaches " + lib.concatStringsSep ", " r.exposed
              else
                "Other paths lost";
          in
          "| ${layoutNames.${name}} | ${verdict l.fencing.${primary}} | ${verdict l.fencing.${standby}} |"
        )}

        On paired trunks the switch port schedule below shows **eligible** VLANs. Only the active
        router may carry WAN and LAN. Both ports must start closed after a cold switch boot.

        ${lines (step: "- **${step.label}** — ${step.explanation}") transfer}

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
        ${hostBindings}

        ### Switch ports for ${layoutNames.paired}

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

        The separate fencing test uses **${toString (builtins.length fenceGuests)} VMs**
        (${lib.concatStringsSep ", " fenceGuests}). A Linux VLAN bridge isolates the live old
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
