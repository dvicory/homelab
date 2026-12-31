{ lib, network }:
let
  inherit (network)
    devices
    segments
    links
    primary
    standby
    ssids
    ;
  inherit (builtins)
    attrNames
    attrValues
    elem
    filter
    mapAttrs
    ;
  inherit (lib)
    concatMap
    concatMapAttrs
    filterAttrs
    mapAttrsToList
    unique
    ;
  names = attrNames segments;
  routers = [
    primary
    standby
  ];
  deviceOf = end: builtins.head (lib.splitString "." end);
  portOf = end: builtins.elemAt (lib.splitString "." end) 1;
  members = link: link.tagged ++ lib.optional (link.native != null) link.native;
  ends = link: [
    link.a
    link.b
  ];
  nodes = link: map deviceOf (ends link);
  endpoints = concatMap ends (attrValues links);
  runs = filter (r: r != null) (map (l: l.run) (attrValues links));
  distinct = xs: builtins.length xs == builtins.length (unique xs);
  require = condition: message: lib.optional (!condition) message;
  isolated = {
    wan = [
      "frontier.ont"
      "mikrotik.ont"
      "mikrotik.primary"
      "mikrotik.backup"
      "${primary}.wan"
      "${standby}.quad1"
    ];
    oob = [
      "rescue.nic"
      "hvn-hyp1.idrac"
      "icx.mgmt"
      "${standby}.onboard"
      "mikrotik.ether1"
    ];
  };
  validateLink =
    name: link:
    let
      both = ends link;
      known = lib.all (d: devices ? ${d}) (nodes link);
      carries = members link;
      crossing = devices.${deviceOf link.a}.location != devices.${deviceOf link.b}.location;
      special =
        end:
        if deviceOf end == "netgear" || elem end isolated.oob then
          "oob"
        else if elem end isolated.wan then
          "wan"
        else
          null;
    in
    require known "${name}: unknown device"
    ++ require (distinct (nodes link)) "${name}: self link"
    ++ require (!known || crossing == (link.run != null)) "${name}: inconsistent cable run"
    ++ require (carries != [ ] && distinct carries) "${name}: empty or duplicate membership"
    ++ require (lib.all (
      s:
      elem s (
        names
        ++ [
          "wan"
          "oob"
        ]
      )
    ) carries) "${name}: unknown segment"
    ++ require (lib.all (
      end:
      let
        plane = special end;
      in
      if plane == null then
        !(elem "wan" carries || elem "oob" carries)
      else
        link.native == plane && link.tagged == [ ]
    ) both) "${name}: WAN or OOB boundary"
    ++ require (
      !(elem "sync" carries)
      || (
        elem "omada" (nodes link) && lib.any (d: elem d routers) (nodes link) && elem "sync" link.tagged
      )
    ) "${name}: sync outside router trunks";

  errors =
    require (
      devices.${primary}.host or null == "hvn-hyp1" && standby == "t730"
    ) "unexpected router placement"
    ++ require (
      links.alternate-power.run == "copper" && elem "mikrotik.ether1" (ends links.alternate-power)
    ) "alternate feed on wrong run"
    ++ require (lib.all (id: builtins.match "[a-z][a-z0-9-]*" id != null) (
      names ++ attrNames devices
    )) "invalid logical ID"
    ++ require (distinct endpoints) "port reused"
    ++ require (distinct runs) "cable run reused"
    ++ require (distinct (map (s: s.vlan) (attrValues segments))) "duplicate VLAN"
    ++ require (distinct (map (s: s.subnet) (attrValues segments))) "duplicate subnet"
    ++ require (lib.all (
      s:
      !(elem s [
        "wan"
        "oob"
      ])
    ) names) "reserved segment"
    ++ require (
      segments ? sync && !segments.sync.clients && !segments.sync.internet
    ) "invalid sync segment"
    ++ require (
      distinct routers && lib.all (r: devices.${r}.kind or null == "router") routers
    ) "invalid router pair"
    ++ require (lib.all (
      d: d.host == null || (devices ? ${d.host} && devices.${d.host}.location == d.location)
    ) (attrValues devices)) "unknown or misplaced host"
    ++ require (lib.all (s: segments.${s}.clients or false && elem s links.wireless.tagged) (
      attrValues ssids
    )) "SSID lacks a tagged client segment"
    ++ require (
      lib.all (s: segments.${s}.clients or false) links.wireless.tagged
      && links.wireless.native == "infra"
    ) "unexpected AP membership"
    ++ require (lib.all (p: elem p endpoints) (isolated.oob ++ isolated.wan)) "missing isolated port"
    ++ require (lib.all
      (name: links.${name}.native == null && lib.sort builtins.lessThan links.${name}.tagged == names)
      [
        "primary-lan"
        "backup-lan"
      ]
    ) "router trunk missing a VLAN"
    ++ lib.concatLists (mapAttrsToList validateLink links);

  # Each link defines both ends. LAN trunks with no native segment drop
  # untagged frames. Dedicated WAN and OOB links have no lab VLAN number.
  vlan = s: if s == null then null else segments.${s}.vlan or null;
  ports =
    device:
    concatMapAttrs (
      _: link:
      let
        here = if deviceOf link.a == device then link.a else link.b;
        peer = if here == link.a then link.b else link.a;
      in
      lib.optionalAttrs (elem device (nodes link)) {
        ${portOf here} = {
          inherit peer;
          inherit (link) run native;
          pvid = vlan link.native;
          tagged = map vlan link.tagged;
          plane =
            if
              elem link.native [
                "oob"
                "wan"
              ]
            then
              link.native
            else
              "lan";
        };
      }
    ) links;

  # Walk one broadcast domain. Only switches forward between their ports.
  scenario =
    {
      down ? [ ],
      stoppedHosts ? [ ],
      bundle ? false,
      lostFeeds ? [ ],
    }:
    let
      alive =
        name:
        let
          d = devices.${name};
        in
        !(elem name down)
        && !(elem d.host down)
        && !(elem d.host stoppedHosts)
        && lib.any (
          feed:
          !(elem feed lostFeeds)
          && !(
            feed == "garage-poe" && (bundle || elem "garage" lostFeeds || links.alternate-power.run != "copper")
          )
        ) d.feeds;
      path =
        segment: src: dst:
        let
          adjacent =
            key:
            concatMap (
              l:
              lib.optionals (!(bundle && l.run != null) && elem segment (members l) && elem key (nodes l)) (
                filter (d: d != key && alive d) (nodes l)
              )
            ) (attrValues links);
          reachable = builtins.genericClosure {
            startSet = lib.optional (alive src) { key = src; };
            operator =
              { key }:
              if key == src || devices.${key}.kind == "switch" then map (d: { key = d; }) (adjacent key) else [ ];
          };
        in
        lib.any (n: n.key == dst) reachable;
    in
    {
      officeInternetPaths = filter (
        r: segments.home.internet && path "home" "wifi" r && path "wan" r "frontier"
      ) routers;
      sync = path "sync" primary standby;
      garageRecovery = filter (d: path "oob" "rescue" d) [
        "hvn-hyp1"
        "icx"
        "mikrotik"
        standby
      ];
      mikrotikPowered = alive "mikrotik";
    };
in
{
  inherit errors;
  plan =
    if errors != [ ] then
      throw (lib.concatStringsSep "\n" errors)
    else
      {
        schemaVersion = 1;
        status = "simulation";
        inherit
          devices
          links
          primary
          standby
          ;
        segments = mapAttrs (
          _: s:
          s
          // {
            prefix = "10.77.${toString s.subnet}";
          }
        ) segments;
        switches = mapAttrs (d: _: ports d) (filterAttrs (_: d: d.kind == "switch") devices);
        wireless = mapAttrs (_: vlan) ssids;
        scenarios = mapAttrs (_: scenario) {
          intact = { };
          hostDown.stoppedHosts = [ "hvn-hyp1" ];
          icxDown.down = [ "icx" ];
          omadaDown.down = [ "omada" ];
          wanSwitchDown.down = [ "mikrotik" ];
          ispDown.down = [ "frontier" ];
          bundleCut.bundle = true;
          officeDarkBundleCut = {
            lostFeeds = [ "office" ];
            bundle = true;
          };
          garageDark.lostFeeds = [ "garage" ];
          officeDark.lostFeeds = [ "office" ];
          routersDown.down = routers;
        };
      };
}
