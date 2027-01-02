{ inputs, lib, ... }:
{
  den.aspects.virtualization.compute-credentials.nixos =
    {
      host,
      pkgs,
      ...
    }:
    let
      cfg = host.settings.virtualization.compute;
      runtime = pkgs.callPackage (inputs.self + "/pkgs/by-name/compute-runtime/package.nix") { };
      key = "${cfg.identityPath}/ssh_host_ed25519_key";
      commit = "/run/homelab-compute/secrets/runtime-secrets.commit";
    in
    lib.mkIf (cfg.backend == "virtual-machine") {
      systemd.paths.compute-vm-credentials = {
        wantedBy = [ "multi-user.target" ];
        after = [ "compute-stage-secrets.service" ];
        # Watch the mounted publication directory, not its hidden mountpoint.
        # The producer starts after basic.target, itself after paths.target.
        unitConfig.DefaultDependencies = false;
        before = [ "shutdown.target" ];
        conflicts = [ "shutdown.target" ];
        pathConfig.PathChanged = [
          "${key}.pub"
          commit
        ];
      };

      # An independent guest boot loses both tmpfs mounts without changing
      # either host file. A timer also catches rotations during a lifecycle lock.
      systemd.timers.compute-vm-credentials = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "15s";
          OnUnitInactiveSec = "2min";
          AccuracySec = "2s";
        };
      };

      systemd.services.compute-vm-credentials = {
        description = "Deliver staged compute VM credentials over the local Incus agent";
        after = [
          "incus-preseed.service"
          "incus.service"
          "compute-stage-identity.service"
          "compute-stage-secrets.service"
        ];
        unitConfig.Requisite = "incus.service";
        serviceConfig = {
          Type = "oneshot";
          TimeoutStartSec = "7min";
          UMask = "0077";
        };
        script = ''
          exec ${runtime}/bin/household-bootstrap-host --deliver-vm-credentials \
            /etc/homelab/compute.json --confirm ${lib.escapeShellArg cfg.instance}
        '';
      };
    };
}
