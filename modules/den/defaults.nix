{ den, lib, ... }:
{
  den.reservedKeys = [ "settings" ];
  perSystem.verificationRequirements.den-semantics = "fast";

  # User-owned system modules explicitly name the host that receives them.
  den.migrations.user-host-content.acknowledged = true;

  den.default.includes = [
    den.batteries.define-user
    den.batteries.hostname
    den.batteries.inputs'
    den.batteries.self'
  ];

  den.schema.host.includes = [
    den.aspects.core.nix
    den.aspects.core.nix.stateVersion
    den.aspects.core.localization.time
    den.aspects.core.security.sudo
    den.aspects.core.users.shell
    den.aspects.core.users.home-manager
    den.aspects.core.users.root-user
    den.aspects.core.users.deterministic-uids
    den.aspects.core.users.fleet-groups
    den.aspects.networking.default
    den.aspects.core.network.firewall-collector
    den.aspects.core.secrets.collector
  ];

  den.schema.user.includes = [
    den.aspects.core.users.resolved-user-emitter

    {
      __isPolicy = true;
      name = "user-aspect-auto-include";
      emits = [ "edge" ];
      fn =
        { host, user, ... }:
        lib.optional (den.aspects ? ${host.name} && den.aspects.${host.name} ? ${user.name}) (
          den.lib.policy.include den.aspects.${host.name}.${user.name}
        );
    }
  ];
}
