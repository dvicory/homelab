# A test-only VLAN bridge with a single tagged trunk per router.
_: {
  den.lib.networkTests.fence =
    { pkgs, plan }:
    let
      inherit (pkgs) lib;
      # eth1 is the operator handoff, eth2 the household switch.
      # Each router connects to its own tagged trunk on this bridge.
      cables = {
        primary = 3;
        standby = 4;
      };
      switch = plan.switches.mikrotik;
      controller = pkgs.writeShellApplication {
        name = "lab-switch";
        runtimeInputs = [
          pkgs.iproute2
          pkgs.python3
        ];
        text = "exec python3 ${pkgs.writeText "fence.py" (builtins.readFile ./fence.py)} \"$@\"";
      };
    in
    {
      inherit cables;
      switch = {
        virtualisation.interfaces = lib.genAttrs (map (n: "eth${toString n}") (lib.range 1 4)) (name: {
          vlan = lib.toInt (lib.removePrefix "eth" name);
        });
        environment.systemPackages = [ controller ];
        environment.etc."lab-switch.json".text = builtins.toJSON {
          ports = lib.mapAttrs (_: n: "eth${toString n}") cables;
          lan = switch.lan.tagged;
          wan = switch.ont.pvid;
          sync = plan.segments.sync.vlan;
        };
        systemd.services.lab-switch = {
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${lib.getExe controller} boot";
          };
        };
      };
    };
}
