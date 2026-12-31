{
  lib,
  network,
  layouts,
}:
let
  layout = layouts.split;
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
in
{
  inherit stages devices;
  markdown = ''
    <!-- Generated from den.networkLabs.home by _guide.nix. Regenerate with nix run .#write-files. -->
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

    The router VM (edge) and VLAN bridge run on hvn-hyp1. Keep WAN on eno2 and share
    eno1 between the VM’s LAN and host applications. Both rooms assume UPS power.
    A utility outage and an exhausted UPS are separate scenarios. Runtime is unknown.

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

    [Lab commands and limitations](../modules/den/network-lab/README.md) · [Network inventory](../modules/den/network-lab/_candidate.nix) · [Household and migration inputs](../modules/den/network-lab/_household.nix)
  '';
}
