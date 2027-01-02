{
  config,
  den,
  lib,
  ...
}:
let
  inherit (den.lib.infrastructure) inventory hosts fleet;
  inherit (inventory) cables equipment locations;
  inherit (lib) concatMapAttrs mapAttrs' nameValuePair;
  site = config.den.sites.home;
  network = config.flake.homeNetwork;
  inherit (config.den.infrastructure) guests;
  owner = end: builtins.head (lib.splitString "." end);
  asset = id: "device:${id}";
  port = id: nic: "port:${id}.${nic}";
  node = kind: label: source: facts: {
    inherit
      kind
      label
      source
      facts
      ;
  };
  relation = kind: from: to: label: {
    inherit
      kind
      from
      to
      label
      ;
  };
  source = "modules/den/infrastructure";
  hostPath = name: "modules/den/hosts/${name}";
  computePath = "modules/den/aspects/virtualization/compute.nix";
  cluster = config.den.clusters.prod-home;
  # The cluster declares its compute host. Resolve that asset instead of
  # maintaining a second guest, address or application route inventory.
  ingressHost = lib.findSingle (
    id: hosts.${id}.name == cluster.hostName
  ) (throw "Missing cluster host") (throw "Ambiguous cluster host") (builtins.attrNames hosts);
  server = hosts.${ingressHost};
  instance =
    config.den.hosts.${cluster.hostSystem}.${cluster.hostName}.settings.virtualization.compute.instance;
  guest = server.guests.${instance};
  uplinks = lib.filterAttrs (_: nic: nic.gateway != null) server.interfaces;
  bridge = "bridge:${ingressHost}.${guest.network}";
  gateway = "gateway:prod-home";
  direct = cluster.ingress.mode == "direct";
  serviceSource = "modules/den/network/services.nix";
  placed = mapAttrs' (
    name: g:
    nameValuePair "guest:${name}" (
      node "virtual machine" name serviceSource {
        inherit (g) host;
        inherit (fleet.machines.${name}) environment site;
      }
    )
  ) guests;
  requested = mapAttrs' (
    key: b:
    nameValuePair "nic:${key}" (
      node "virtual NIC" "${b.guest} · ${b.interface}" serviceSource {
        name = b.interface;
        attachment = b.state;
      }
    )
  ) fleet.bindings;
  devices = mapAttrs' (
    id: d:
    nameValuePair (asset id) (
      node (if hosts ? ${id} then "host" else d.kind) id "${source}/equipment.nix" {
        model = d.label;
        site = locations.${d.location}.site;
        environment = fleet.machines.${id}.environment or null;
        location = locations.${d.location}.label;
        power = lib.concatMapStringsSep " + " (
          input:
          if input ? device then
            "PoE via ${input.device}"
          else
            input.location + lib.optionalString (input ? cable) " (optional PoE)"
        ) d.supplies;
        inherit (d)
          rack
          unit
          height
          serial
          ;
      }
    )
  ) equipment;
  interfaces = concatMapAttrs (
    id: host:
    mapAttrs' (
      nic: hardware:
      nameValuePair (port id nic) (
        node "nic" nic "${hostPath host.name}/facter.json" (
          hardware // (host.interfaces.${nic} or { }) // { host = host.name; }
        )
      )
    ) host.ports
  ) hosts;
  imported = concatMapAttrs (
    id: host:
    concatMapAttrs (
      name: g:
      {
        "guest:${name}" = node g.backend name "${hostPath host.name}/default.nix" {
          inherit (g) address network;
          inherit (fleet.machines.${name}) environment site;
          host = host.name;
        };
        "bridge:${id}.${g.network}" = node "bridge" g.network computePath { host = host.name; };
      }
      // mapAttrs' (
        nic: iface:
        nameValuePair "nic:${name}.${nic}" (
          node "virtual NIC" "${name} · ${iface.name}" "${hostPath host.name}/default.nix" iface
        )
      ) g.interfaces
    ) host.guests
  ) hosts;
  nodes =
    devices
    // interfaces
    // imported
    // placed
    // requested
    // {
      ${gateway} = node "gateway" "prod-home" "modules/den/clusters/home.nix" {
        inherit (cluster.ingress) mode nodePort;
        inherit instance;
      };
    }
    //
      mapAttrs'
        (
          id: l:
          nameValuePair "power:${id}" (node "power" l.label "${source}/equipment.nix" { inherit (l) ups; })
        )
        (
          lib.filterAttrs (
            id: _: lib.any (d: lib.any (s: s.location or null == id) d.supplies) (lib.attrValues equipment)
          ) locations
        )
    // mapAttrs' (
      id: r:
      nameValuePair "route:${id}" (
        node "route" id "modules/den/clusters/home.nix" {
          inherit (r) exposure auth;
        }
      )
    ) cluster.routes;
  wiring = mapAttrs' (
    id: c:
    nameValuePair "cable:${id}" (
      relation "cable" (asset (owner c.a)) (asset (owner c.b)) (if c.run == null then id else c.run)
      // {
        inherit (c) a b run;
        inherit (c) profile native tagged;
        inherit (cables.${id})
          path
          cords
          color
          lengthCm
          ;
        cableLabel = cables.${id}.label;
        site = locations.${equipment.${owner c.a}.location}.site;
      }
    )
  ) (lib.concatMapAttrs (_: s: s.links) fleet.sites);
  compute =
    concatMapAttrs (
      id: host:
      mapAttrs' (
        nic: _: nameValuePair "physical:${id}.${nic}" (relation "interface" (asset id) (port id nic) "NIC")
      ) host.ports
      // concatMapAttrs (
        name: g:
        mapAttrs' (
          nic: iface:
          nameValuePair "virtual:${name}.${nic}" (
            relation "interface" "nic:${name}.${nic}" "guest:${name}" iface.name
          )
        ) g.interfaces
        // mapAttrs' (
          nic: iface:
          nameValuePair "member:${name}.${nic}" (
            relation "member" "bridge:${id}.${iface.network}" "nic:${name}.${nic}" "Incus"
          )
        ) g.interfaces
      ) host.guests
    ) hosts
    // concatMapAttrs (key: b: {
      "virtual:${key}" = relation "interface" "nic:${key}" "guest:${b.guest}" b.interface;
      "attachment:${key}" = relation b.state (port b.host b.port) "nic:${key}" "Undecided";
    }) fleet.bindings
    // {
      "ingress:prod-home" =
        relation "ingress" "guest:${instance}" gateway
          "TCP ${toString cluster.ingress.nodePort}";
    }
    // lib.optionalAttrs direct (
      mapAttrs' (
        nic: _:
        nameValuePair "ingress:${nic}" (relation "forward" (port ingressHost nic) bridge "HTTPS 443")
      ) uplinks
    )
    // mapAttrs' (
      id: _: nameValuePair "serves:${id}" (relation "route" gateway "route:${id}" "Route")
    ) cluster.routes;
  # Dependency edges point from a supplier to its consumer. Any power
  # input suffices. Placement is separate from physical connectivity.
  dependencies =
    concatMapAttrs (
      id: d:
      lib.listToAttrs (
        lib.imap0 (
          i: input:
          let
            via = input ? device;
            extra = i > 0;
          in
          nameValuePair (if extra then "alternate:${id}" else "power:${id}") (
            relation "power" (if via then asset input.device else "power:${input.location}") (asset id) (
              if via then
                "PoE"
              else if extra then
                "PoE option"
              else
                "Local"
            )
            // lib.optionalAttrs (input ? cable) {
              cable = "cable:${input.cable}";
              alternate = extra;
            }
          )
        ) d.supplies
      )
    ) equipment
    // mapAttrs' (
      name: g:
      nameValuePair "placement:${name}" (relation "placement" (asset g.host) "guest:${name}" "Hosts")
    ) guests
    // concatMapAttrs (
      id: host:
      concatMapAttrs (name: g: {
        "placement:${name}" = relation "placement" (asset id) "guest:${name}" "Hosts";
        # The Incus bridge belongs to the host even without a forwarding rule.
        "placement:bridge:${id}.${g.network}" =
          relation "placement" (asset id) "bridge:${id}.${g.network}"
            "Hosts";
      }) host.guests
    ) hosts;
  edges = wiring // compute // dependencies;
  version = 1;
  topology = { inherit version nodes edges; };
  valid =
    assert lib.assertMsg (
      lib.intersectLists (builtins.attrNames edges) (builtins.attrNames nodes) == [ ]
    ) "Duplicate infrastructure ID";
    assert lib.assertMsg (lib.all (e: nodes ? ${e.from} && nodes ? ${e.to} && e.from != e.to) (
      lib.attrValues edges
    )) "Infrastructure edge has missing or identical endpoints";
    assert lib.assertMsg (lib.all (
      id: lib.all (iface: hosts.${id}.ports ? ${iface}) (builtins.attrNames hosts.${id}.interfaces)
    ) (builtins.attrNames hosts)) "Configured host NIC absent from inventory";
    assert lib.assertMsg (
      !direct || builtins.length (builtins.attrNames uplinks) == 1
    ) "Direct ingress needs one gateway NIC";
    assert lib.assertMsg (lib.any (nic: nic.network == guest.network && nic.ipv4 == guest.address) (
      lib.attrValues guest.interfaces
    )) "Incus guest address and NIC disagree";
    true;
  physicalPeers = concatMapAttrs (_: c: {
    ${c.a} = c.b;
    ${c.b} = c.a;
  }) cables;
  # Switch adapters need the cable endpoint even if the logical VLAN
  # terminates in a guest. Never give a writer permission to activate a peer.
  switches = lib.mapAttrs (
    id: ports:
    lib.mapAttrs (
      nic: p:
      p
      // {
        physicalPeer = physicalPeers."${id}.${nic}";
        socket = equipment.${id}.sockets.${nic} or null;
      }
    ) ports
  ) network.switches;
  export = {
    inherit version;
    inventory = inventory // {
      inherit hosts;
    };
    inherit topology dependencies fleet;
    inherit switches;
    portPlans = den.lib.infrastructure.planPorts {
      inherit inventory switches;
      requirements = site.portRequirements;
    };
    network = {
      inherit (network)
        segments
        wireless
        wanTransit
        primary
        standby
        ;
      inherit (site) cableProfiles;
      inherit (den.lib.network.home) terminals;
      paths = den.lib.network.homePaths;
    };
    addressing = {
      subnets = lib.mapAttrs (_: s: s.ipv4) network.segments;
      interfaces = lib.mapAttrs (_: host: host.interfaces) hosts;
      guests = lib.mapAttrs (_: host: lib.mapAttrs (_: g: g.address) host.guests) hosts;
    };
  };
in
{
  flake.infrastructure =
    assert valid;
    export;
}
