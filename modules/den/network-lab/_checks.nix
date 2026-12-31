{
  lib,
  network,
  plan,
  routers,
  layouts,
  ports,
  shared,
}:
let
  inherit (plan)
    primary
    standby
    scenarios
    switches
    ;
  both = [
    primary
    standby
  ];
  rejects =
    patch: message:
    let
      changed = lib.recursiveUpdate network patch;
      result = import ./_plan.nix {
        inherit lib;
        network = changed;
      };
    in
    builtins.elem message result.errors;
  a = routers.${primary};
  b = routers.${standby};
  clients = map (s: plan.segments.${s}) [
    "guest"
    "home"
    "iot"
  ];
  forEachRouter =
    f:
    lib.all f [
      a
      b
    ];
  stick = layouts.stick;
  withoutOfficeUPS =
    (import ./_plan.nix {
      inherit lib;
      network = network // {
        ups = [ "garage" ];
      };
    }).plan;
  checks = {
    utilityPower =
      lib.all (layout: layout.scenarios.utilityDown == layout.scenarios.intact) (lib.attrValues layouts)
      && withoutOfficeUPS.scenarios.utilityDown.officeInternetPaths == [ ]
      && withoutOfficeUPS.scenarios.utilityDown.mikrotikPowered;
    migrationOrder =
      (map (s: [
        s.wan
        s.t730
      ]) network.migration) == [
        [
          "vyos"
          "live"
        ]
        [
          "vyos"
          "live"
        ]
        [
          "vm"
          "isolated"
        ]
        [
          "vm"
          "install"
        ]
        [
          "vm"
          "standby"
        ]
        [
          "elected"
          "standby"
        ]
      ];
    householdPlacement =
      lib.all (
        d:
        if d.timing == "initial" then
          d.segment != null && network.segments ? ${d.segment}
        else
          d.segment == null
      ) (lib.attrValues network.household)
      && network.household.printing.segment == network.ssids.household
      && network.household.media.segment == network.ssids.household
      && network.household.things.segment == network.ssids.things;

    availablePorts =
      ports.eno1.gbps == 10 && ports.eno2.gbps == 10 && ports.eno3.gbps == 1 && ports.eno4.gbps == 1;
    sharedTrunk =
      stick.switches.mikrotik.ont.pvid == network.wanTransit
      && stick.switches.mikrotik.backup.pvid == network.wanTransit
      && builtins.elem network.wanTransit stick.switches.mikrotik.primary.tagged
      && !(builtins.elem network.wanTransit stick.switches.mikrotik.lan.tagged)
      && stick.switches.mikrotik.primary.pvid == null;
    noWanLeak =
      let
        result = import ./_plan.nix {
          inherit lib;
          network = lib.recursiveUpdate shared {
            links.office-trunk.tagged = shared.links.office-trunk.tagged ++ [ "wan" ];
          };
        };
      in
      builtins.elem "office-trunk: WAN or OOB boundary" result.errors;
    reservedTransit = rejects { wanTransit = network.segments.home.vlan; } "WAN VLAN reused";
    stickFailures =
      stick.scenarios.intact.officeInternetPaths == both
      && stick.scenarios.primaryLink.wanPeers == [ standby ]
      && stick.scenarios.lanBreak.wanPeers == both
      && !stick.scenarios.lanBreak.sync
      && stick.scenarios.wanSwitchDown.clientPaths == [ standby ]
      && scenarios.wanSwitchDown.clientPaths == both;
    hostPorts = lib.all (
      layout:
      lib.all (name: ports ? ${name} && layout.links ? ${layout.hostPorts.${name}}) (
        lib.attrNames layout.hostPorts
      )
      && lib.allUnique (lib.attrValues layout.hostPorts)
    ) (lib.attrValues layouts);
    bridgeFailure =
      layouts.split.scenarios.lanBreak.servicePaths == [ ]
      && layouts.stick.scenarios.lanBreak.servicePaths == [ standby ]
      && layouts.split.scenarios.lanBreak.officeInternetPaths == [ standby ]
      && layouts.split.scenarios.lanBreak.wanPeers == both;
    commonFailures = lib.all (
      layout:
      let
        s = layout.scenarios;
      in
      s.syncPartition.competingWan
      && s.lanBreak.competingWan
      && !s.vmDown.competingWan
      && !s.intact.competingWan
      && s.syncPartition.wanPeers == both
      && !s.syncPartition.sync
      && s.syncPartition.officeInternetPaths == both
      && s.icxDown.servicePaths == (if layout.links ? uplink then both else [ ])
      && s.icxDown.officeInternetPaths == both
      && s.vmDown.servicePaths == [ standby ]
      && s.hostDown.servicePaths == [ ]
      && s.hostDown.officeInternetPaths == [ standby ]
      && s.bundleCut.officeInternetPaths == [ standby ]
      && s.oobDown.garageRecovery == [ ]
      && s.oobDown.officeInternetPaths == both
    ) (lib.attrValues layouts);
    gateways =
      a.priority > b.priority
      && a.noPreempt
      && b.noPreempt
      && a.virtualIps == b.virtualIps
      && lib.length a.virtualIps == 6
      && a.unicastPeers == [ b.unicastSrcIp ]
      && b.unicastPeers == [ a.unicastSrcIp ];
    pools =
      a.dhcp-option == b.dhcp-option
      && lib.all (
        s:
        lib.any (lib.hasSuffix ",${s.prefix}.100,${s.prefix}.149,255.255.255.0,1h") a.dhcp-range
        && lib.any (lib.hasSuffix ",${s.prefix}.150,${s.prefix}.199,255.255.255.0,1h") b.dhcp-range
        && lib.any (lib.hasSuffix ",option:router,${s.prefix}.1") a.dhcp-option
        && lib.any (lib.hasSuffix ",option:dns-server,${s.prefix}.1") a.dhcp-option
      ) clients;
    forwarding = forEachRouter (
      r:
      r.filterForward
      && r.wan == "ipv4"
      && lib.hasInfix ''oifname "eth1" masquerade'' r.content
      &&
        lib.splitString "\n" r.extraForwardRules
        == map (
          s: ''iifname "v${toString s.vlan}" oifname "eth1" ip saddr ${s.prefix}.0/24 accept''
        ) clients
    );
    trunk = forEachRouter (r: r.trunk == map (s: "v${toString s.vlan}") (lib.attrValues plan.segments));

    baseline = scenarios.intact.officeInternetPaths == both && scenarios.intact.sync;
    standbySurvives = lib.all (s: s.officeInternetPaths == [ standby ] && !s.sync) (
      with scenarios;
      [
        hostDown
        garageDark
        bundleCut
      ]
    );
    independentLan = scenarios.icxDown.officeInternetPaths == both;
    sharedFailures = lib.all (s: s.officeInternetPaths == [ ]) (
      with scenarios;
      [
        ispDown
        omadaDown
        wanSwitchDown
        officeDark
        routersDown
      ]
    );
    recovery =
      scenarios.hostDown.garageRecovery == scenarios.intact.garageRecovery
      &&
        scenarios.bundleCut.garageRecovery == [
          "hvn-hyp1"
          "icx"
        ]
      &&
        scenarios.routersDown.garageRecovery == [
          "hvn-hyp1"
          "icx"
          "mikrotik"
        ];
    alternateFeed =
      scenarios.officeDark.mikrotikPowered && !scenarios.officeDarkBundleCut.mikrotikPowered;
    apTrunk =
      switches.omada.ap.pvid == plan.segments.infra.vlan
      &&
        switches.omada.ap.tagged == map (s: plan.segments.${s}.vlan) [
          "home"
          "iot"
          "guest"
        ];
    apLeak = rejects {
      links.wireless.tagged = network.links.wireless.tagged ++ [ "services" ];
    } "unexpected AP membership";
    wrongFeed = rejects { links.alternate-power.run = "fiber4"; } "alternate feed on wrong run";
    misplacedVM = rejects { devices.edge.host = null; } "unexpected router placement";
    duplicatePort = rejects { links.server.a = "icx.office"; } "port reused";
    duplicateRun = rejects { links.distribution.run = "fiber1"; } "cable run reused";
    unknownDevice = rejects { links.server.a = "missing.socket"; } "server: unknown device";
    duplicateVlan = rejects { segments.guest.vlan = network.segments.home.vlan; } "duplicate VLAN";
    duplicateSubnet = rejects {
      segments.home.subnet = network.segments.guest.subnet;
    } "duplicate subnet";
    wrongSsid = rejects { ssids.visitors = "infra"; } "SSID lacks a tagged client segment";
    wanLeak = rejects { links.handoff.tagged = [ "home" ]; } "handoff: WAN or OOB boundary";
    oobLeak = rejects { links.console.native = "infra"; } "console: WAN or OOB boundary";
    syncLeak = rejects { links.server.tagged = [ "sync" ]; } "server: sync outside router trunks";
    incompleteTrunk = rejects { links.backup-lan.tagged = [ "home" ]; } "router trunk missing a VLAN";
  };
  failed = lib.attrNames (lib.filterAttrs (_: pass: !pass) checks);
in
if failed == [ ] then
  checks
else
  throw "Network lab checks failed: ${lib.concatStringsSep ", " failed}"
