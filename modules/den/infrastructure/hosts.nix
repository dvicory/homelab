{
  config,
  den,
  lib,
  ...
}:
let
  inherit (den.lib.infrastructure.inventory) equipment;
  # A physical machine can belong to any Den system, including aarch64-linux.
  byName = lib.zipAttrs (lib.attrValues config.den.hosts);
  hostByName = lib.mapAttrs (
    name: instances:
    assert lib.assertMsg (builtins.length instances == 1) "Ambiguous Den host ${name}";
    builtins.head instances
  ) byName;
  # Only export reviewed network fields. Never serialize whole Den hosts,
  # Incus device maps, runtime settings or the raw Facter inventory.
  describe =
    _: device:
    let
      name = device.host;
      host = hostByName.${name};
      report = ../hosts + "/${name}/facter.json";
      inventory =
        if builtins.pathExists report then (builtins.fromJSON (builtins.readFile report)).hardware else { };
      controllers = lib.filter (
        nic: builtins.match "(en|eth)[a-zA-Z0-9_-]+" (nic.unix_device_name or "") != null
      ) (inventory.network_controller or [ ]);
      ports = lib.listToAttrs (
        map (
          nic:
          lib.nameValuePair nic.unix_device_name {
            # Nominal link capacity for the two PCI models in this inventory.
            # Unknown hardware stays unlabeled until added to this mapping.
            driver = nic.driver or null;
            pci = nic.device.hex or null;
            gbps =
              {
                "10fb" = 10;
                "1521" = 1;
              }
              .${nic.device.hex or ""} or null;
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
  den.lib.infrastructure.environments = lib.mapAttrs (_: host: host.environment) hostByName;
  den.lib.infrastructure.hosts = lib.mapAttrs describe (
    lib.filterAttrs (_: d: d.host != null) equipment
  );
}
