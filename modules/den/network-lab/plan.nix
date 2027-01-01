{ den, ... }: {
  den.lib.networkLab.compile =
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
      shared = links ? office-trunk;
      bridged = links ? uplink;
      primaryTag = name: shared && name == "primary-lan";
      isolated = {
        wan = [
          "frontier.ont"
          "mikrotik.ont"
          "mikrotik.backup"
          "${standby}.quad1"
        ]
        ++ lib.optionals (!shared) [
          "mikrotik.primary"
          "${primary}.wan"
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
          if primaryTag name then
            elem end [
              "mikrotik.primary"
              "${primary}.trunk"
            ]
            && link.native == null
            && elem "wan" link.tagged
          else if plane == null then
            !(elem "wan" carries || elem "oob" carries)
          else
            link.native == plane && link.tagged == [ ]
        ) both) "${name}: WAN or OOB boundary"
        ++ require (
          !(elem "sync" carries)
          || (
            elem "sync" link.tagged
            && (
              (
                name == "primary-lan"
                && elem primary (nodes link)
                && elem (
                  if shared then
                    "mikrotik"
                  else if bridged then
                    "bridge"
                  else
                    "omada"
                ) (nodes link)
              )
              || (bridged && name == "uplink" && elem "omada" (nodes link) && elem "bridge" (nodes link))
              || (name == "backup-lan" && elem standby (nodes link) && elem "omada" (nodes link))
              || (shared && name == "office-trunk" && elem "mikrotik" (nodes link) && elem "omada" (nodes link))
            )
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
        ++ require (
          !shared
          || (
            !(links ? primary-wan)
            && links.office-trunk.native == null
            && lib.sort builtins.lessThan links.office-trunk.tagged == names
          )
        ) "invalid office trunk"
        ++ require (!(elem network.wanTransit (map (s: s.vlan) (attrValues segments)))) "WAN VLAN reused"
        ++ require (
          !bridged || (links.uplink.native == null && lib.sort builtins.lessThan links.uplink.tagged == names)
        ) "invalid bridge uplink"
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
          (
            name:
            links.${name}.native == null
            &&
              lib.sort builtins.lessThan links.${name}.tagged
              == lib.sort builtins.lessThan (names ++ lib.optional (primaryTag name) "wan")
          )
          [
            "primary-lan"
            "backup-lan"
          ]
        ) "router trunk missing a VLAN"
        ++ lib.concatLists (mapAttrsToList validateLink links);

      # Each link defines both ends. LAN trunks with no native segment drop
      # untagged frames. WAN access ports map to the local transit VLAN on the shared layout.
      vlan =
        s:
        if s == null then
          null
        else if s == "wan" && shared then
          network.wanTransit
        else
          segments.${s}.vlan or null;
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
                if elem "wan" link.tagged then
                  "mixed"
                else if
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

      graph = den.lib.networkLab.graph network;
      scenario =
        {
          down ? [ ],
          stoppedHosts ? [ ],
          bundle ? false,
          lostFeeds ? [ ],
          utilityLoss ? [ ],
          broken ? [ ],
          syncLost ? false,
        }:
        let
          unavailable = lostFeeds ++ lib.subtractLists network.ups utilityLoss;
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
              !(elem feed unavailable)
              && !(
                feed == "garage-poe"
                && (bundle || elem "garage" unavailable || links.alternate-power.run != "copper")
              )
            ) d.feeds;
          failedLinks = attrNames (
            filterAttrs (
              name: l: elem name broken || (bundle && l.run != null) || !(lib.all alive (nodes l))
            ) links
          );
          path = graph.reachable failedLinks;
          sync = !syncLost && path "sync" primary standby;
          wanPeers = filter (r: path "wan" r "frontier") routers;
        in
        {
          officeInternetPaths = filter (
            r: segments.home.internet && path "home" "wifi" r && path "wan" r "frontier"
          ) routers;
          inherit failedLinks stoppedHosts;
          offline = filter (d: !(alive d)) (attrNames devices);
          inherit sync wanPeers;
          # A sufficient warning condition, never a decision to promote a peer.
          competingWan = !sync && wanPeers == routers;
          clientPaths = filter (r: path "home" "wifi" r) routers;
          # Physical path to the proposed ingress only. Host OS and application
          # availability are separate from a powered iDRAC.
          servicePaths = filter (
            r: !(elem "hvn-hyp1" stoppedHosts) && path "home" "wifi" r && path "services" r "hvn-hyp1"
          ) routers;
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
      inherit errors scenario graph;
      plan =
        if errors != [ ] then
          throw (lib.concatStringsSep "\n" errors)
        else
          {
            schemaVersion = 2;
            inherit (network) handoff;
            inherit shared;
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
              utilityDown.utilityLoss = [
                "office"
                "garage"
              ];
              syncPartition.syncLost = true;
              vmDown.down = [ primary ];
              standbyDown.down = [ standby ];
              primaryLink.broken = [ (if shared then "primary-lan" else "primary-wan") ];
              lanBreak.broken = [
                (
                  if shared then
                    "office-trunk"
                  else if bridged then
                    "uplink"
                  else
                    "primary-lan"
                )
              ];
              oobDown.down = [ "netgear" ];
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
    };
}
