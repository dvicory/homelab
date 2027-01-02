{
  config,
  extendModules,
  lib,
  extraAspects ? _: [ ],
}:
let
  inherit (config.den.clusters.prod-home) hostName;
  inherit (config.den.hosts.x86_64-linux.${hostName}.settings.virtualization.compute) instance;
  vmState = {
    volume = "compute-data";
    filesystemUUID = "12345678-1234-1234-1234-123456789abc";
  };
  fixture = extendModules {
    modules = [
      ({ den, ... }: {
        den.hosts.x86_64-linux = {
          ${instance}.aspect = lib.mkForce {
            includes = [
              den.aspects.${instance}
              den.aspects.virtualization.incus-guest.provides.virtual-machine
            ]
            ++ extraAspects den;
          };
          ${hostName}.settings.virtualization.compute = {
            accelerator = lib.mkForce null;
            inherit vmState;
          };
        };
      })
    ];
  };
in
{
  inherit vmState;
  vm = fixture.config.flake.nixosConfigurations.${instance}.config;
}
