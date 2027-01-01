# Logical ports are stable names. Confirm the switch models and socket numbers on site.
_: {
  den.network = {
    ups = [
      "office"
      "garage"
    ];

    routers = {
      primary = "edge";
      standby = "t730";
    };

    devices = {
      frontier = {
        location = "office";
        kind = "endpoint";
        model = "Frontier DHCP / SFP+ ONT";
      };

      mikrotik = {
        location = "office";
        kind = "switch";
        model = "CRS305 or CRS309";
        feeds = [
          "office"
          "garage-poe"
        ];
      };

      omada = {
        location = "office";
        kind = "switch";
        model = "Omada SG3218XP-M2 V2";
      };

      wifi = {
        location = "office";
        kind = "ap";
        model = "Omada EAP787";
      };

      wifi2 = {
        location = "office";
        kind = "ap";
        model = "Omada EAP787";
      };

      t730 = {
        location = "office";
        kind = "router";
        model = "HP T730, quad GbE + onboard";
      };

      edge = {
        location = "garage";
        kind = "router";
        model = "NixOS VM";
        host = "hvn-hyp1";
      };

      hvn-hyp1 = {
        location = "garage";
        kind = "endpoint";
        model = "Hypervisor / iDRAC";
      };

      icx = {
        location = "garage";
        kind = "switch";
        model = "ICX 7250";
      };

      netgear = {
        location = "garage";
        kind = "switch";
        model = "GS716T or GS724T";
      };

      rescue = {
        location = "garage";
        kind = "endpoint";
        model = "Static recovery laptop";
      };
    };

    # Office switch limits and per-AP power reservation.
    access = {
      sfpPlus = 2;
      poePlusPlus = 4;
      poeBudgetW = 240;
      apMaxW = 29;
      copperMbps = 2500;
    };
  };
}
