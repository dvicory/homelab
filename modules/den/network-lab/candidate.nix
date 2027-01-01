# Proposed logical ports. No port name here identifies a verified hardware socket.
_:
let
  device = location: kind: model: {
    inherit location kind model;
    feeds = [ location ];
  };
  office = device "office";
  garage = device "garage";
  access = a: b: native: { inherit a b native; };
  trunk = a: b: tagged: { inherit a b tagged; };
  clientVlans = [
    "home"
    "iot"
    "guest"
  ];
  lan = clientVlans ++ [
    "infra"
    "services"
    "lab"
  ];
  router = lan ++ [ "sync" ];
  aps = [
    "wifi"
    "wifi2"
  ];
  ap = office "ap" "Omada EAP787";
  apLink = socket: id: (trunk "omada.${socket}" "${id}.uplink" clientVlans) // { native = "infra"; };
  peers = [
    "edge"
    "t730"
  ];
  segment = vlan: clients: internet: {
    inherit vlan clients internet;
    subnet = vlan;
  };
in
{
  den.networkLabs.home = {
    # Assumes each room's networking equipment is on its local UPS.
    ups = [
      "office"
      "garage"
    ];
    # Synthetic DHCP identity and documentation-only IPv4 address.
    handoff = {
      mac = "02:00:00:00:fa:01";
      address = "192.0.2.100";
      leaseSeconds = 300;
    };
    wanTransit = 3900;
    primary = "edge";
    standby = "t730";

    # Candidate US models. Placement here means the serving switch and UPS.
    access = {
      sfpPlus = 2;
      poePlusPlus = 4;
      poeBudgetW = 240;
      apMaxW = 29;
      copperMbps = 2500;
    };
    terminals = {
      home = peers ++ aps;
      guest = peers ++ aps;
      iot = peers ++ aps;
      services = peers ++ [ "hvn-hyp1" ];
      lab = peers ++ [ "hvn-hyp1" ];
      infra = peers ++ aps ++ [ "hvn-hyp1" ];
      sync = peers;
      wan = peers ++ [ "frontier" ];
      oob = [
        "rescue"
        "hvn-hyp1"
        "icx"
        "mikrotik"
        "t730"
      ];
    };
    segments = {
      infra = segment 10 false false;
      home = segment 20 true true;
      services = segment 30 false false;
      iot = segment 40 true true;
      guest = segment 50 true true;
      lab = segment 60 false false;
      sync = segment 90 false false;
    };
    ssids = {
      household = "home";
      things = "iot";
      visitors = "guest";
    };

    devices = {
      frontier = office "endpoint" "Frontier DHCP / SFP+ ONT";
      mikrotik = (office "switch" "CRS305 or CRS309, verify OS and power") // {
        feeds = [
          "office"
          "garage-poe"
        ];
      };
      omada = office "switch" "Omada SG3218XP-M2 V2";
      wifi = ap;
      wifi2 = ap;
      t730 = office "router" "HP T730, quad GbE + onboard";
      edge = (garage "router" "NixOS VM") // {
        host = "hvn-hyp1";
      };
      hvn-hyp1 = garage "endpoint" "Hypervisor / iDRAC";
      icx = garage "switch" "ICX 7250";
      netgear = garage "switch" "GS716T or GS724T, revision pending";
      rescue = garage "endpoint" "Static recovery laptop";
    };

    links = {
      handoff = access "frontier.ont" "mikrotik.ont" "wan";
      primary-wan = (access "mikrotik.primary" "edge.wan" "wan") // {
        run = "fiber1";
      };
      backup-wan = access "mikrotik.backup" "t730.quad1" "wan";
      distribution = (trunk "omada.garage" "icx.office" lan) // {
        run = "fiber2";
      };
      primary-lan = (trunk "omada.primary" "edge.lan" router) // {
        run = "fiber3";
      };
      backup-lan = trunk "omada.backup" "t730.quad2" router;
      wireless = apLink "ap" "wifi";
      wireless2 = apLink "ap2" "wifi2";
      server = trunk "icx.server" "hvn-hyp1.trunk" [
        "infra"
        "services"
        "lab"
      ];

      # Dedicated management endpoints never bridge into the device data plane.
      recovery = access "rescue.nic" "netgear.rescue" "oob";
      idrac = access "netgear.server" "hvn-hyp1.idrac" "oob";
      console = access "netgear.icx" "icx.mgmt" "oob";
      backup-mgmt = (access "netgear.backup" "t730.onboard" "oob") // {
        run = "fiber4";
      };
      alternate-power = (access "netgear.office" "mikrotik.ether1" "oob") // {
        run = "copper";
      };
    };
  };
}
