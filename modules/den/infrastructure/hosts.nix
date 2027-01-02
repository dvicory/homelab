{
  config,
  den,
  lib,
  ...
}:
let
  inherit (den.lib.infrastructure.inventory) equipment;
  # Only export reviewed network fields. Never serialize whole Den hosts,
  # Incus device maps, runtime settings or the raw Facter inventory.
  describe =
    _: device:
    let
      name = device.host;
      host = config.den.hosts.x86_64-linux.${name};
      inventory = (builtins.fromJSON (builtins.readFile (../hosts + "/${name}/facter.json"))).hardware;
      controllers = lib.filter (
        nic: lib.hasPrefix "eno" nic.unix_device_name
      ) inventory.network_controller;
      ports = lib.listToAttrs (
        map (
          nic:
          lib.nameValuePair nic.unix_device_name {
            # Nominal link capacity for the two PCI models in this inventory.
            # Unknown hardware stays unlabeled until added to this mapping.
            inherit (nic) driver;
            pci = nic.device.hex;
            gbps =
              {
                "10fb" = 10;
                "1521" = 1;
              }
              .${nic.device.hex} or null;
          }
        ) controllers
      );
      interfaces = lib.mapAttrs (_: iface: {
        inherit (iface) ipv4;
        gateway = iface.gateway or null;
        initrd = iface.initrd.enable or false;
      }) host.networking.interfaces;
      compute = host.settings.virtualization.compute or null;
    in
    {
      inherit name ports interfaces;
      guests = lib.optionalAttrs (compute != null && compute ? instance) {
        ${compute.instance} = {
          inherit (compute) backend network address;
          interfaces = lib.mapAttrs (_: nic: {
            inherit (nic) name network;
            ipv4 = nic."ipv4.address" or null;
          }) (lib.filterAttrs (_: d: d.type == "nic") compute.devices);
        };
      };
    };
in
{
  den.lib.infrastructure.hosts = lib.mapAttrs describe (
    lib.filterAttrs (_: d: d.host != null) equipment
  );
}
