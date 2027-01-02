_:
let
  aps = [
    "wifi"
    "wifi2"
  ];
  broadcast = network: {
    inherit network;
    accessPoints = aps;
  };
in
{
  # This is a placement requirement, not a deployed Den host or an active binding.
  den.infrastructure.guests.edge = {
    host = "hvn-hyp1";
    interfaces.trunk.requiresPort = "eno2";
  };

  den.sites.home = {
    label = "Home";
    gateways.internet = {
      # Preference order says nothing about which member currently owns the lease.
      members = [
        "edge"
        "t730"
      ];
      networks = [
        "home"
        "iot"
        "guest"
        "infra"
        "services"
        "lab"
      ];
      upstream = {
        network = "wan";
        endpoint = "frontier";
      };
      sync = "sync";
    };

    wireless = {
      household = broadcast "home";
      things = broadcast "iot";
      visitors = broadcast "guest";
    };

    # Connections with no corresponding gateway or SSID declaration.
    attachments = {
      infra = aps ++ [ "hvn-hyp1" ];
      services = [ "hvn-hyp1" ];
      lab = [ "hvn-hyp1" ];
      oob = [
        "rescue"
        "hvn-hyp1"
        "icx"
        "mikrotik"
        "t730"
      ];
    };
  };

  # Host identity only. No route, exit, ACL or enrollment changes.
  den.overlays.personal = {
    provider = "tailscale";
    members.hvn-hyp1 = { };
  };
}
