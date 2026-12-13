{
  inputs,
  self,
  lib,
  ...
}:
let
  nixosConfigs = lib.filterAttrs (
    _: cfg: cfg.config.deployment.enable or false
  ) self.nixosConfigurations;

  toDeployNodes = lib.mapAttrs (
    name: host:
    let
      cfg = host.config.deployment;
      system = host.pkgs.stdenv.hostPlatform.system;
      knownHostsPath =
        if cfg.knownHostsPath != null then cfg.knownHostsPath else "/etc/ssh/ssh_known_hosts";
    in
    {
      hostname = if cfg.target != null then cfg.target else name;
      profiles.system = {
        sshUser = cfg.sshUser or "root";
        user = "root";
        sshOpts = [
          "-o"
          "StrictHostKeyChecking=yes"
          "-o"
          "UserKnownHostsFile=${knownHostsPath}"
          "-o"
          "Port=${toString (cfg.sshPort or 22)}"
        ];
        remoteBuild = true;
        interactiveSudo = true;
        path = inputs.deploy-rs.lib.${system}.activate.nixos host;
      };
    }
  ) nixosConfigs;
in
{
  flake-file.inputs = {
    deploy-rs.url = "github:serokell/deploy-rs";
    deploy-rs.inputs.nixpkgs.follows = "nixpkgs";
  };

  perSystem =
    { inputs', ... }:
    {
      apps = {
        inherit (inputs'.deploy-rs.apps) deploy-rs;
      };
    };

  flake.deploy.nodes = toDeployNodes;
}
