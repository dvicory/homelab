_: {
  # Local tag between the MikroTik and the routers. The ONT is untagged.
  den.network.wanTransit = 3900;

  den.network.segments = {
    infra = {
      vlan = 10;
      ipv4 = "10.77.10.0/24";
    };

    home = {
      vlan = 20;
      ipv4 = "10.77.20.0/24";
      ssid = "household";
      clients = true;
      internet = true;
    };

    services = {
      vlan = 30;
      ipv4 = "10.77.30.0/24";
    };

    iot = {
      vlan = 40;
      ipv4 = "10.77.40.0/24";
      ssid = "things";
      clients = true;
      internet = true;
    };

    guest = {
      vlan = 50;
      ipv4 = "10.77.50.0/24";
      ssid = "visitors";
      clients = true;
      internet = true;
    };

    lab = {
      vlan = 60;
      ipv4 = "10.77.60.0/24";
    };

    sync = {
      vlan = 90;
      ipv4 = "10.77.90.0/24";
    };
  };

}
