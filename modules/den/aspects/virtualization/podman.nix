{
  den,
  inputs,
  lib,
  ...
}:
let
  # Multiple resolved accounts on one host share one runtime.
  runtime = {
    key = "homelab-podman-runtime";
    imports = [ inputs.quadlet-nix.nixosModules.quadlet ];

    virtualisation = {
      podman = {
        enable = true;
        dockerCompat = false;
        defaultNetwork.settings.dns_enabled = true;
      };
      quadlet.enable = true;
    };
  };
in
{
  flake-file.inputs.quadlet-nix.url = "github:SEIAROTg/quadlet-nix";

  # Host-side capability for an account that is allowed to build and activate
  # its standalone profile. This grants ordinary daemon access, never trust.
  den.policies.podman-user =
    { host, user, home ? null, ... }:
    lib.optional (home == null && host ? class && host.class == "nixos") (
      den.lib.policy.provide {
        class = "nixos";
        receiver = host;
        module =
          { pkgs, ... }:
          {
            imports = [ runtime ];
            users.users.${user.userName}.packages = [ pkgs.home-manager ];
            nix.settings.allowed-users = [ user.userName ];
          };
      }
    );

  # Standalone-home capability. Keeping it separate from podman-user prevents
  # workload Quadlets from being spliced into a host rebuild through P-edges.
  den.aspects.virtualization.quadlet-home =
    { home, ... }:
    {
      name = "quadlet-home/${home.userName}";
      homeManager = {
        imports = [ inputs.quadlet-nix.homeManagerModules.quadlet ];
        programs.home-manager.enable = true;
      };
    };
}
