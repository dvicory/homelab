# Enrich define-user's account on the owning host, not in the user's class.
{
  den,
  lib,
  self,
  config,
  ...
}:
let
  userEnrichBranches =
    { host, user }:
    let
      inherit (user) userName;
      # ACL membership follows the registry identity, not the host's login alias.
      aclUser = config.fleet.acl.get "host:${host.name}" "resolveUser" user.name;
      uid = user.system.uid or null;
      gid = if user.system.gid or null != null then user.system.gid else uid;
      subUidStart = if uid != null then 100000 + ((uid - 1000) * 65536) else null;

      passwordPath = self + "/.secrets/users/${userName}/user-${userName}-password.age";
      materializeSecrets = host.settings.core.users.secrets.enable or true;
      hasPasswordFile = materializeSecrets && builtins.pathExists passwordPath;
    in
    {
      darwin =
        { pkgs, ... }:
        lib.mkIf (user.system.shell != null) {
          users.users.${userName}.shell = pkgs.${user.system.shell};
        };

      nixos =
        { pkgs, ... }:
        (
          {
            users.deterministicIds.${userName} = lib.optionalAttrs (uid != null) {
              inherit uid gid;
              subUidRanges = lib.optional (subUidStart != null) {
                startUid = subUidStart;
                count = 65536;
              };
              subGidRanges = lib.optional (subUidStart != null) {
                startGid = subUidStart;
                count = 65536;
              };
            };

            users.groups.${userName} = lib.optionalAttrs (gid != null) { inherit gid; };

            users.users.${userName} = {
              openssh.authorizedKeys.keys = map (k: k.key) (user.identity.sshKeys or [ ]);
              extraGroups = aclUser.systemGroups;
              useDefaultShell = user.system.shell == null;
              shell = lib.mkIf (user.system.shell != null) pkgs.${user.system.shell};
              description = lib.mkDefault (user.identity.displayName or "");
              linger = user.system.linger or false;
            }
            // lib.optionalAttrs (uid != null) { inherit uid; }
            // lib.optionalAttrs (gid != null) { group = userName; }
            // lib.optionalAttrs hasPasswordFile {
              hashedPasswordFile = "/run/agenix/user-${userName}-password";
            };

          }
          // lib.optionalAttrs hasPasswordFile {
            age.secrets."user-${userName}-password".rekeyFile = passwordPath;
          }
        );
    };
in
{
  den.policies.user-enrich =
    { host, user, home ? null, ... }:
    lib.optional (home == null && host ? class && builtins.elem host.class [ "nixos" "darwin" ]) (
      den.lib.policy.provide {
        inherit (host) class;
        receiver = host;
        module = (userEnrichBranches { inherit host user; }).${host.class};
      }
    );
  den.schema.user.includes = [ den.policies.user-enrich ];

  # Host-level mutableUsers setting
  den.aspects.core.users = {
    settings.secrets.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Deliver per-user private secrets on this host.";
    };
    nixos = {
      users.mutableUsers = false;
    };
  };
}
