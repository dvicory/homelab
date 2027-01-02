# Evaluate the same properties on every layout. The policy names endpoints,
# never intermediate switches or a preferred route between two terminals.
{ lib, den, ... }:
let
  inherit (builtins)
    attrNames
    attrValues
    elem
    length
    filter
    ;
  inherit (lib)
    all
    any
    concatMap
    concatMapAttrs
    filterAttrs
    ;
  names = pred: attrs: attrNames (filterAttrs pred attrs);
  pairs = ids: concatMap (src: map (dst: { inherit src dst; }) (filter (dst: src < dst) ids)) ids;
  assertAll =
    family: cases:
    let
      failures = names (_: ok: !ok) cases;
    in
    if cases == { } then
      throw "No network cases for ${family}"
    else if failures == [ ] then
      true
    else
      throw "Network ${family} failed: ${lib.concatStringsSep ", " failures}";

  # Use independent failure inputs: for a device cut, the witness test
  # removes incident paths, including those of its hosted guests.
  sweep =
    layout: network: compiled:
    let
      inherit (network) devices links terminals;
      inherit (compiled) graph scenario;
      domains = attrNames network.segments ++ [
        "wan"
        "oob"
      ];
      ends = names (_: d: d.kind != "switch") devices;
      endpoints = segment: lib.unique (ends ++ terminals.${segment});
      queries = lib.concatMap (
        segment:
        let
          members = terminals.${segment};
        in
        map ({ src, dst }: {
          inherit src dst segment;
          key = "${segment}/${src}/${dst}";
          expected = elem src members && elem dst members;
          witnesses = graph.paths segment src dst;
        }) (pairs (endpoints segment))
      ) domains;
      allowed = filter (q: q.expected) queries;
      cuts =
        concatMapAttrs (id: _: {
          "link/${id}" = {
            failure.broken = [ id ];
            severed = [ id ];
          };
        }) links
        // concatMapAttrs (id: _: {
          "device/${id}" = {
            failure.down = [ id ];
            severed = names (
              _: l:
              any
                (
                  port:
                  let
                    d = builtins.head (lib.splitString "." port);
                  in
                  d == id || devices.${d}.host == id
                )
                [
                  l.a
                  l.b
                ]
            ) links;
          };
        }) devices;
      outcomes = builtins.mapAttrs (_: cut: scenario cut.failure) cuts;
      verifyCut =
        id: cut:
        let
          actual = outcomes.${id}.failedLinks;
        in
        cut.severed != [ ]
        && lib.sort builtins.lessThan cut.severed == actual
        && all (
          q:
          let
            survives = any (route: lib.intersectLists route cut.severed == [ ]) q.witnesses;
          in
          graph.reachable actual q.segment q.src q.dst == survives
          && graph.reachable actual q.segment q.dst q.src == survives
        ) allowed;
      pairTests = lib.listToAttrs (
        map (
          q:
          lib.nameValuePair q.key (
            (q.witnesses != [ ]) == q.expected
            && graph.reachable [ ] q.segment q.src q.dst == q.expected
            && graph.reachable [ ] q.segment q.dst q.src == q.expected
          )
        ) queries
      );
      # Cut every cable and device, including failures with no prewritten scenario.
      lost = names (_: s: s.officeInternetPaths == [ ]) outcomes;
      warnings = names (_: s: s.competingWan) outcomes;
    in
    rec {
      mismatches = names (_: ok: !ok) pairTests;
      checks = {
        policy =
          lib.allUnique domains
          && lib.sort builtins.lessThan domains == attrNames terminals
          && all (ids: length ids >= 2 && lib.allUnique ids && all (id: devices ? ${id}) ids) (
            attrValues terminals
          )
          && allowed != [ ]
          && length allowed < length queries;
        reachability = assertAll "${layout} endpoint pairs" pairTests;
        singleFailures = assertAll "${layout} single failures" (builtins.mapAttrs verifyCut cuts);
        poe = all (
          ap:
          let
            supply = builtins.head devices.${ap}.supplies;
            dropped = outcomes."link/${supply.cable}";
            switchLost = outcomes."device/${supply.device}";
          in
          elem ap dropped.offline
          && elem ap switchLost.offline
          && !(elem ap compiled.plan.scenarios.bundleCut.offline)
          && !(elem ap (scenario { lostFeeds = [ devices.${ap}.location ]; }).offline)
          && all (other: other == ap || !(elem other dropped.offline)) compiled.plan.access.aps
        ) compiled.plan.access.aps;
        apLoss = all (
          id:
          outcomes."device/${id}".officeInternetPaths == compiled.plan.scenarios.intact.officeInternetPaths
          && outcomes."device/${id}".apPaths.${id} == [ ]
        ) compiled.plan.access.aps;
        # Availability goals are independent of which route the graph discovers.
        continuity =
          all (s: s.officeInternetPaths == [ network.standby ]) (
            with compiled.plan.scenarios;
            [
              vmDown
              hostDown
              garageDark
              bundleCut
            ]
          )
          &&
            compiled.plan.scenarios.intact.officeInternetPaths == [
              network.primary
              network.standby
            ]
          && compiled.plan.scenarios.syncPartition.competingWan
          && compiled.plan.scenarios.hostDown.servicePaths == [ ]
          && compiled.plan.scenarios.utilityDown == compiled.plan.scenarios.intact;
      };
      coverage = builtins.seq (assertAll layout checks) {
        connected = length allowed;
        isolated = length queries - length allowed;
        inherit lost warnings;
        failures = length (attrNames cuts);
        pathChecks = 2 * length allowed * length (attrNames cuts);
      };
    };
in
{
  den.lib.networkTests.verify =
    {
      network,
      layouts,
      compiled,
      variants,
      ports,
      routers,
    }:
    let
      results = builtins.mapAttrs (id: sweep id variants.${id}) compiled;
      bindings = builtins.mapAttrs (
        _: layout:
        let
          ids = attrNames layout.hostPorts;
          links = attrValues layout.hostPorts;
        in
        ids != [ ]
        && lib.allUnique links
        && all (id: ports ? ${id}) ids
        && all (id: layout.links ? ${id}) links
      ) layouts;
      reject =
        patch: error:
        let
          changed = den.lib.network.compileHome {
            inherit lib;
            network = lib.recursiveUpdate network patch;
          };
        in
        elem error changed.errors;
      # Ensure actual routing errors are rejected even when the input is
      # structurally valid. These edits leave port/ID validation untouched.
      detects =
        segment: patch:
        let
          changed = lib.recursiveUpdate network patch;
          candidate = den.lib.network.compileHome {
            inherit lib;
            network = changed;
          };
          result = sweep "mutated" changed (
            candidate
            // {
              scenario = den.lib.networkTests.scenario changed candidate.graph;
            }
          );
        in
        candidate.errors == [ ]
        && result.mismatches != [ ]
        && all (lib.hasPrefix "${segment}/") result.mismatches;
      # Inject faults into the declarations too. A graph that accepts
      # arbitrary inputs must not pass merely by agreeing with itself.
      invalid = {
        missingService = detects "services" {
          links.server.tagged = lib.remove "services" network.links.server.tagged;
        };
        guestLeak = detects "guest" { links.server.tagged = network.links.server.tagged ++ [ "guest" ]; };
        ssid = reject { segments.guest.ssid = network.segments.home.ssid; } "duplicate SSID";
        subnet = reject { segments.guest.ipv4 = network.segments.home.ipv4; } "duplicate subnet";
        port = reject { links.server.a = "icx.office"; } "port reused";
        vlan = reject { segments.home.vlan = network.segments.iot.vlan; } "duplicate VLAN";
        oob = reject { links.console.native = "infra"; } "console: WAN or OOB boundary";
        wan = reject { links.handoff.tagged = [ "home" ]; } "handoff: WAN or OOB boundary";
        capacity = reject { access.sfpPlus = 1; } "Omada SFP+ capacity exceeded";
        power = reject { access.poeBudgetW = 1; } "AP power reservation exceeded";
        ap = reject {
          links.wireless.tagged = network.links.wireless.tagged ++ [ "services" ];
        } "unexpected AP membership";
      };
      a = routers.${network.primary};
      b = routers.${network.standby};
      clients = filterAttrs (_: s: s.clients) network.segments;
      # Parse the rendered dnsmasq pools. Different strings can still
      # allocate overlapping addresses on the same client segment.
      disjointPools =
        name:
        let
          prefix = compiled.dedicated.plan.segments.${name}.prefix;
          pool =
            r:
            let
              fields = lib.splitString "," (
                lib.findSingle (lib.hasPrefix "set:${name},") (throw "Missing DHCP pool for ${name}")
                  (throw "Duplicate DHCP pool for ${name}")
                  r.dhcp-range
              );
              host =
                index:
                let
                  ip = builtins.elemAt fields index;
                in
                if lib.hasPrefix "${prefix}." ip then
                  lib.toInt (lib.removePrefix "${prefix}." ip)
                else
                  throw "DHCP pool outside ${name}";
              lo = host 1;
              hi = host 2;
            in
            if lo > 3 && lo <= hi && hi < 255 && builtins.elemAt fields 3 == "255.255.255.0" then
              lib.range lo hi
            else
              throw "Invalid DHCP pool for ${name}";
        in
        lib.intersectLists (pool a) (pool b) == [ ];
      expectedVIPs = map (s: "${s.prefix}.1/24") (
        attrValues (removeAttrs compiled.dedicated.plan.segments [ "sync" ])
      );
      checks =
        concatMapAttrs (id: r: lib.mapAttrs' (name: lib.nameValuePair "${id}-${name}") r.checks) results
        // {
          # A single-switch grant is only viable when either port cut spares
          # all the other router's services. A WAN-only cut must fail this test.
          singleSwitchFence =
            all (r: r.safe) (attrValues layouts.paired.fencing)
            && all (r: !r.safe && elem "home" r.exposed) (attrValues layouts.split.fencing);
          hostPorts = assertAll "host ports" bindings;
          malformed = assertAll "invalid declarations" invalid;
          gateways =
            a.priority > b.priority
            && a.noPreempt
            && b.noPreempt
            && a.virtualIps == b.virtualIps
            && map (vip: vip.addr) a.virtualIps == expectedVIPs
            && a.unicastPeers == [ b.unicastSrcIp ]
            && b.unicastPeers == [ a.unicastSrcIp ];
          # Compare effective peer policy. Physical NIC names may differ on
          # real hardware, so compare policy for this common VM binding only.
          peerPolicy =
            a.extraForwardRules == b.extraForwardRules
            && a.content == b.content
            && a.dhcp-option == b.dhcp-option
            && a.server == b.server
            && all disjointPools (attrNames clients);
          clientPolicy =
            clients != { }
            && all (s: elem s (attrNames clients)) (attrValues network.ssids)
            &&
              all
                (
                  r:
                  let
                    ids = nics: lib.sort builtins.lessThan (map (nic: r.vlanIds.${nic}) nics);
                    wanted = segments: lib.sort builtins.lessThan (map (s: s.vlan) (attrValues segments));
                  in
                  r.filterForward
                  && r.wan == "ipv4"
                  && r.activation == "manual"
                  && r.ClientIdentifier == "mac"
                  && !r.SendRelease
                  && ids r.trunk == wanted network.segments
                  && ids r.interface == wanted clients
                  && length r.dhcp-range == length (attrNames clients)
                )
                [
                  a
                  b
                ];
        };
    in
    {
      checks = builtins.seq (assertAll "home network" checks) checks;
      coverage = builtins.mapAttrs (_: r: r.coverage) results;
    };
}
