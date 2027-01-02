# One entry per hardware model. Keep unresolved variants explicit until identified.
{ lib, ... }:
let
  group =
    prefix: n: spec:
    lib.genAttrs (map (i: prefix + toString i) (lib.range 1 n)) (_: spec);
  gigabit = {
    medium = "rj45";
    mbps = 1000;
  };
  cage = {
    medium = "sfp+";
    mbps = 10000;
  };
  crs = label: n: {
    inherit label;
    kind = "switch";
    ports = group "sfp-sfpplus" n cage // {
      ether1 = gigabit // {
        poeIn = true;
      };
    };
    note = "Confirm model, ONT and copper module support. Check the alternate PoE supply separately.";
  };
  icx = suffix: n: poe: {
    label = "ICX 7250-" + suffix;
    kind = "switch";
    ports =
      group "1/1/" n (gigabit // { inherit poe; })
      // {
        mgmt = gigabit // {
          management = true;
        };
      }
      // (
        if suffix == "24G" then
          group "1/2/" 4 {
            medium = "sfp";
            mbps = 1000;
          }
        else
          group "1/2/" 8 cage
      );
    note =
      if suffix == "24G" then
        "This variant has gigabit uplinks only."
      else
        "Check the stack unit number and which uplinks have 10G enabled.";
  };
  netgear = label: n: {
    inherit label;
    kind = "switch";
    ports = group "" n gigabit;
    note = "Copper only in this view. Check the revision for shared or dedicated SFP ports.";
  };
  copper = lib.genAttrs (map toString (lib.range 1 16)) (number: {
    medium = "rj45";
    mbps = 2500;
    poe = if lib.toInt number <= 4 then "bt" else "at";
  });
  omada = copper // {
    A = cage;
    B = cage;
  };
in
{
  den.infrastructure.catalog = {
    frontier-ont = {
      label = "Frontier DHCP / SFP+ ONT";
      kind = "endpoint";
    };
    crs305 = crs "CRS305-1G-4S+IN" 4;
    crs309 = crs "CRS309-1G-8S+IN" 8;
    crs = {
      variants = [
        "crs305"
        "crs309"
      ];
      label = "CRS305 or CRS309";
      kind = "switch";
    };
    sg3218xp-m2-v2 = {
      label = "Omada SG3218XP-M2 V2";
      kind = "switch";
      sfpPlus = lib.count (p: p.medium == "sfp+") (lib.attrValues omada);
      # SG3218XP-M2 V2 copper faceplate. Uplink numbering is still unverified.
      ports = omada;
      note = "A and B identify the two SFP+ cages for planning only. Verify the printed numbers.";
      poePlusPlus = lib.count (p: p.poe == "bt") (lib.attrValues copper);
      poeBudgetW = 240;
      copperMbps = copper."1".mbps;
    };
    eap787 = {
      label = "Omada EAP787";
      kind = "ap";
      maxWatts = 29;
      poeRequired = "at";
    };
    t730 = {
      label = "HP T730, quad GbE + onboard";
      kind = "machine";
    };
    server = {
      label = "Hypervisor / iDRAC";
      kind = "endpoint";
    };
    icx7250-24g = icx "24G" 24 null;
    icx7250-24 = icx "24" 24 null;
    icx7250-24p = icx "24P" 24 "at";
    icx7250-48 = icx "48" 48 null;
    icx7250-48p = icx "48P" 48 "at";
    icx7250 = {
      variants = [
        "icx7250-24"
        "icx7250-24p"
        "icx7250-48"
        "icx7250-48p"
        "icx7250-24g"
      ];
      label = "ICX 7250";
      kind = "switch";
    };
    gs716t = netgear "GS716T" 16;
    gs724t = netgear "GS724T" 24;
    netgear = {
      variants = [
        "gs716t"
        "gs724t"
      ];
      label = "GS716T or GS724T";
      kind = "switch";
    };
    laptop = {
      label = "Static recovery laptop";
      kind = "endpoint";
    };
  };
}
