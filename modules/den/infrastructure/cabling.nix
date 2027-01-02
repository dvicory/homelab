# Both ends are physical ports. Switch socket names are logical until verified.
_: {
  # Only these five runs share the office to garage route.
  den.infrastructure.bundles.office-garage = [
    "fiber1"
    "fiber2"
    "fiber3"
    "fiber4"
    "copper"
  ];
  den.infrastructure.runs = {
    kitchen-ap = "copper";
    hallway-ap = "copper";
    fiber1 = "fiber";
    fiber2 = "fiber";
    fiber3 = "fiber";
    fiber4 = "fiber";
    copper = "copper";
  };
  den.infrastructure.cables = {
    handoff = {
      a = "frontier.ont";
      b = "mikrotik.ont";
    };

    primary-lan = {
      a = "mikrotik.primary";
      b = "hvn-hyp1.eno2";
      run = "fiber1";
    };

    backup-lan = {
      a = "mikrotik.backup";
      b = "t730.quad1";
    };

    office-trunk = {
      a = "mikrotik.lan";
      b = "omada.primary";
    };

    distribution = {
      a = "omada.garage";
      b = "icx.office";
      run = "fiber2";
    };

    server = {
      a = "icx.server";
      b = "hvn-hyp1.eno1";
    };

    wireless = {
      a = "omada.ap";
      b = "wifi.uplink";
      run = "kitchen-ap";
    };

    wireless2 = {
      a = "omada.ap2";
      b = "wifi2.uplink";
      run = "hallway-ap";
    };

    # Out-of-band wiring. Fiber 3 stays spare.
    recovery = {
      a = "rescue.nic";
      b = "netgear.rescue";
    };
    idrac = {
      a = "netgear.server";
      b = "hvn-hyp1.idrac";
    };
    console = {
      a = "netgear.icx";
      b = "icx.mgmt";
    };
    backup-mgmt = {
      a = "netgear.backup";
      b = "t730.onboard";
      run = "fiber4";
    };
    alternate-power = {
      a = "netgear.office";
      b = "mikrotik.ether1";
      run = "copper";
    };
  };
}
