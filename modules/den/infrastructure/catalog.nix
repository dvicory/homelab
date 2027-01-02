# One entry per hardware model. Keep unresolved variants explicit until identified.
_: {
  den.infrastructure.catalog = {
    frontier-ont = {
      label = "Frontier DHCP / SFP+ ONT";
      kind = "endpoint";
    };
    crs = {
      label = "CRS305 or CRS309";
      kind = "switch";
    };
    sg3218xp-m2-v2 = {
      label = "Omada SG3218XP-M2 V2";
      kind = "switch";
      sfpPlus = 2;
      poePlusPlus = 4;
      poeBudgetW = 240;
      copperMbps = 2500;
    };
    eap787 = {
      label = "Omada EAP787";
      kind = "ap";
      maxWatts = 29;
    };
    t730 = {
      label = "HP T730, quad GbE + onboard";
      kind = "machine";
    };
    server = {
      label = "Hypervisor / iDRAC";
      kind = "endpoint";
    };
    icx7250 = {
      label = "ICX 7250";
      kind = "switch";
    };
    netgear = {
      label = "GS716T or GS724T";
      kind = "switch";
    };
    laptop = {
      label = "Static recovery laptop";
      kind = "endpoint";
    };
  };
}
