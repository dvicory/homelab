# Evaluated only by the remote-sites plan. No Den hosts, IPs or policy.
{
  sites = {
    colo = {
      label = "Colocation";
      segments.provider = { };
      attachments.provider = [ "colo-1" ];
    };
    korea = {
      label = "Korea";
      segments.local = { };
      attachments.local = [ "korea-pi" ];
    };
  };

  infrastructure = {
    catalog = {
      colo-server = {
        label = "NixOS server";
        kind = "machine";
      };
      raspberry-pi = {
        label = "Raspberry Pi";
        kind = "machine";
      };
    };
    locations = {
      colo = {
        site = "colo";
        label = "Colocation";
      };
      korea = {
        site = "korea";
        label = "Korea";
      };
    };
    equipment = {
      colo-1 = {
        model = "colo-server";
        location = "colo";
      };
      korea-pi = {
        model = "raspberry-pi";
        location = "korea";
      };
    };
  };

  # Match the existing overlay provider. No subnet advertisements.
  overlays.personal = {
    provider = "tailscale";
    members = {
      colo-1 = { };
      korea-pi.offerExit = true;
    };
  };
}
