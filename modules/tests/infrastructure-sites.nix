# Exercise the same Den registries and resolver without registering any real hosts.
{
  den,
  inputs,
  lib,
  ...
}:
let
  inherit (inputs.gen-schema.lib) mkInstanceRegistry;
  inherit (den.lib.infrastructure) resolve;
  evaluate =
    data:
    (lib.evalModules {
      modules = [
        {
          options = {
            sites = mkInstanceRegistry den.schema.site { };
            overlays = mkInstanceRegistry den.schema.overlay { };
            guests = mkInstanceRegistry den.schema.guestPlacement { };
          };
        }
        data
      ];
    }).config;
  declarations = {
    sites = {
      home = {
        label = "Home";
        segments.lan.vlan = 20;
        gateways.local = {
          members = [
            "guest"
            "spare"
          ];
          networks = [ "lan" ];
        };
        wireless.household = {
          network = "lan";
          accessPoints = [ "ap" ];
        };
      };
      colo = {
        label = "Colo";
        segments.lan.vlan = 20;
        gateways.local = {
          members = [ "server" ];
          networks = [ "lan" ];
        };
        attachments.lan = [ "provider" ];
        portProfiles.access.native = "lan";
        cableProfiles.patch = "access";
      };
      korea.label = "Korea";
    };
    guests.guest = {
      host = "box";
      interfaces.uplink.requiresPort = "eth1";
    };
    overlays.mesh = {
      provider = "tailscale";
      members = {
        box = { };
        server = { };
        pi.offerExit = true;
      };
    };
  };
  machine = host: location: {
    inherit host location;
    kind = "machine";
  };
  fixture = {
    cables.patch = {
      a = "server.eth0";
      b = "provider.uplink";
      run = null;
    };
    locations = {
      room.site = "home";
      rack.site = "colo";
      remote.site = "korea";
    };
    equipment = {
      provider = {
        location = "rack";
        kind = "endpoint";
        host = null;
      };
      ap = {
        location = "room";
        kind = "ap";
        host = null;
      };
      box = machine "box" "room";
      spare = machine null "room";
      server = machine "server" "rack";
      pi = machine "pi" "remote";
    };
    environments = {
      box = "prod";
      server = "prod";
      pi = "dev";
      guest = "dev";
    };
    hosts.box = {
      ports.eth1 = { };
      guests = { };
    };
  };
  run = data: resolve (fixture // evaluate data);
  result = run declarations;
  changed = patch: run (lib.recursiveUpdate declarations patch);
  rejected = patch: !(builtins.tryEval (changed patch)).success;
  alternate = changed {
    overlays.direct = {
      provider = "wireguard";
      members = {
        box = { };
        server = { };
      };
    };
  };
  moved = resolve (
    fixture
    // {
      hosts = fixture.hosts // {
        server = fixture.hosts.box;
      };
    }
    // evaluate (
      lib.recursiveUpdate declarations {
        sites.home.gateways.local.members = [ "spare" ];
        guests.guest.host = "server";
      }
    )
  );
  # Reusing "lan" and VLAN 20 must not join sites. Losing the colo cable
  # must break that local path even with two VPNs on the server.
  coloPath =
    links:
    let
      plan = {
        inherit links;
        devices = lib.getAttrs [ "server" "provider" ] fixture.equipment;
        terminals = lib.mapAttrs (_: builtins.attrNames) alternate.sites.colo.requirements;
      };
    in
    (builtins.head (den.lib.network.comparePaths plan plan).lan).status;
  checks = {
    cableLoss = coloPath alternate.sites.colo.links == "wired" && coloPath { } == "missing";
    reasons =
      result.sites.home.requirements.lan.ap == [
        {
          kind = "ssid";
          source = "household";
        }
      ]
      &&
        result.sites.home.requirements.lan.guest == [
          {
            kind = "gateway";
            source = "local";
          }
        ];
    distinctSites =
      result.machines.server.environment == result.machines.box.environment
      && result.machines.server.site != result.machines.box.site;
    placed =
      result.machines.guest.site == "home"
      && result.machines.guest.environment == "dev"
      && moved.machines.guest.site == "colo"
      && moved.machines.guest.environment == "dev";
    local =
      builtins.attrNames result.sites.home.requirements.lan == [
        "ap"
        "guest"
        "spare"
      ]
      &&
        builtins.attrNames result.sites.colo.requirements.lan == [
          "provider"
          "server"
        ]
      && result.sites.colo.links.patch.native == "lan"
      && result.sites.home.links == { }
      && result.sites.korea.requirements == { };
    independent =
      result.sites == alternate.sites
      && result.overlays.mesh == alternate.overlays.mesh
      && alternate.overlays.direct.members.server.offerExit == false;
    exit = result.overlays.mesh.members.pi.offerExit && !result.overlays.mesh.members.box.offerExit;
    remoteGateway = rejected { sites.home.gateways.local.members = [ "server" ]; };
    remoteEndpoint = rejected { sites.colo.attachments.lan = [ "box" ]; };
    wrongPort = rejected { sites.colo.portProfiles.access.native = "invalid"; };
    missingMember = rejected { overlays.mesh.members.absent = { }; };
    misplacedInterface = rejected { guests.guest.interfaces.uplink.requiresPort = "eth2"; };
    duplicateVlan = rejected { sites.home.segments.other.vlan = 20; };
    missingNetwork = rejected { sites.home.wireless.household.network = "missing"; };
    duplicateGuest = rejected { guests.server.host = "box"; };
  };
in
{
  perSystem = { pkgs, ... }: {
    checks.infrastructure-sites =
      assert lib.all (name: lib.assertMsg checks.${name} "Failed site check: ${name}") (
        builtins.attrNames checks
      );
      pkgs.writeText "infrastructure-sites.json" (builtins.toJSON result);
  };
}
