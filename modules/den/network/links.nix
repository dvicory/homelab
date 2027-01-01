_: {
  den.network.portProfiles = {
    handoff.native = "wan";
    management.native = "oob";

    router.tagged = [
      "home"
      "iot"
      "guest"
      "infra"
      "services"
      "lab"
      "sync"
      "wan"
    ];
    distribution.tagged = [
      "home"
      "iot"
      "guest"
      "infra"
      "services"
      "lab"
    ];
    server.tagged = [
      "infra"
      "services"
      "lab"
    ];

    wireless = {
      native = "infra";
      tagged = [
        "home"
        "iot"
        "guest"
      ];
    };
  };

  den.network.hostPorts.hvn-hyp1 = {
    eno1 = "server";
    eno2 = "primary-lan";
  };

  den.network.links = {
    handoff = {
      a = "frontier.ont";
      b = "mikrotik.ont";
      profile = "handoff";
    };

    primary-lan = {
      a = "mikrotik.primary";
      b = "edge.trunk";
      profile = "router";
      run = "fiber1";
    };

    backup-lan = {
      a = "mikrotik.backup";
      b = "t730.quad1";
      profile = "router";
    };

    office-trunk = {
      a = "mikrotik.lan";
      b = "omada.primary";
      profile = "distribution";
    };

    distribution = {
      a = "omada.garage";
      b = "icx.office";
      profile = "distribution";
      run = "fiber2";
    };

    server = {
      a = "icx.server";
      b = "hvn-hyp1.trunk";
      profile = "server";
    };

    wireless = {
      a = "omada.ap";
      b = "wifi.uplink";
      profile = "wireless";
    };

    wireless2 = {
      a = "omada.ap2";
      b = "wifi2.uplink";
      profile = "wireless";
    };

    # Out-of-band wiring. Fiber 3 stays spare.
    recovery = {
      a = "rescue.nic";
      b = "netgear.rescue";
      profile = "management";
    };
    idrac = {
      a = "netgear.server";
      b = "hvn-hyp1.idrac";
      profile = "management";
    };
    console = {
      a = "netgear.icx";
      b = "icx.mgmt";
      profile = "management";
    };
    backup-mgmt = {
      a = "netgear.backup";
      b = "t730.onboard";
      profile = "management";
      run = "fiber4";
    };
    alternate-power = {
      a = "netgear.office";
      b = "mikrotik.ether1";
      profile = "management";
      run = "copper";
    };
  };
}
