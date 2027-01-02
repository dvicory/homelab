# One entry per hardware model. Keep unresolved variants explicit until identified.
{ lib, ... }:
let
  copper = lib.genAttrs (map toString (lib.range 1 16)) (number: {
    medium = "rj45";
    mbps = 2500;
    poe = if lib.toInt number <= 4 then "bt" else "at";
  });
in
{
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
      # SG3218XP-M2 V2 copper faceplate. Uplink numbering is still unverified.
      ports = copper;
      poePlusPlus = lib.count (p: p.poe == "bt") (lib.attrValues copper);
      poeBudgetW = 240;
      copperMbps = copper."1".mbps;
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
