{
  config,
  den,
  lib,
  ...
}:
let
  inherit (den.lib.infrastructure) extendSites planPorts;
  inherit (config.flake.infrastructure)
    fleet
    inventory
    switches
    portPlans
    ;
  example = import ../../examples/infrastructure/remote-sites.nix;
  inherit (config.flake.infrastructurePlans.remote-sites) combined added;
  rejects = patch: !(builtins.tryEval (extendSites (lib.recursiveUpdate example patch))).success;
  requirements = config.den.sites.home.portRequirements;
  simulate =
    patch:
    let
      args = lib.recursiveUpdate { inherit inventory switches requirements; } patch;
    in
    (planPorts args).omada.candidates.sg3218xp-m2-v2;
  assign =
    socket:
    simulate {
      inventory.equipment.omada.sockets.ap = socket;
      switches.omada.ap = { inherit socket; };
    };
  scarce = simulate {
    inventory.catalog.sg3218xp-m2-v2.ports = lib.genAttrs [ "2" "3" "4" ] (_: {
      poe = "at";
    });
  };
  cases = {
    isolated =
      lib.all (id: !(fleet.sites ? ${id})) (builtins.attrNames added.sites)
      && lib.all (id: !(inventory.equipment ? ${id}) && !(fleet.machines ? ${id})) (
        builtins.attrNames added.machines
      )
      && !(inventory.catalog ? raspberry-pi);
    preserves =
      removeAttrs combined.sites (builtins.attrNames added.sites) == fleet.sites
      && removeAttrs combined.machines (builtins.attrNames added.machines) == fleet.machines
      &&
        removeAttrs combined.overlays.personal.members (builtins.attrNames added.machines)
        == fleet.overlays.personal.members;
    exit =
      combined.machines.korea-pi.site == "korea"
      && combined.overlays.personal.members.korea-pi.offerExit
      && !(combined.overlays.personal.members.colo-1.offerExit)
      && combined.sites.colo.requirements.provider ? colo-1;
    siteCollision = rejects { sites.home.label = "Other"; };
    equipmentCollision = rejects {
      infrastructure.equipment.icx = example.infrastructure.equipment.colo-1;
    };
    binding = rejects { infrastructure.equipment.colo-1.host = "hvn-hyp1"; };
    provider = rejects { overlays.personal.provider = "wireguard"; };
    existingMember = rejects { overlays.personal.members.hvn-hyp1.offerExit = true; };
    crossSite = rejects { sites.colo.attachments.provider = [ "korea-pi" ]; };
    power =
      portPlans.omada.watts == 58
      && !(simulate { inventory.catalog.sg3218xp-m2-v2.poeBudgetW = 57; }).powerFits;
    pinned = (assign "2").eligible.ap == [ "2" ] && !(lib.elem "2" (assign "2").eligible.ap2);
    acceptsPlus =
      lib.elem "7"
        (simulate { requirements."omada.ap".reservePoePlusPlus = false; }).eligible.ap;
    wrongPoe = !(assign "7").socketsFit;
    wrongMedium = !(assign "A").socketsFit;
    contention = scarce.eligible.ap == [ "1" ] && scarce.eligible.ap2 == [ "1" ] && !scarce.socketsFit;
    management = lib.all (c: c.eligible.mgmt == [ "mgmt" ]) (lib.attrValues portPlans.icx.candidates);
    uplinks =
      !portPlans.icx.candidates.icx7250-24g.socketsFit && portPlans.icx.candidates.icx7250-24.socketsFit;
    fits = lib.all (
      p: lib.any (c: c.socketsFit && c.powerFits != false) (lib.attrValues p.candidates)
    ) (lib.attrValues portPlans);
  };
in
{
  perSystem = { pkgs, ... }: {
    checks.infrastructure-planning =
      assert lib.all (name: lib.assertMsg cases.${name} "Failed planning check: ${name}") (
        lib.attrNames cases
      );
      pkgs.writeText "infrastructure-planning.json" (builtins.toJSON cases);
  };
}
