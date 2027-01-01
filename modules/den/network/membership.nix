# Desired endpoints for each broadcast domain, independent of port profiles.
{ config, ... }:
let
  inherit (config.den.network.routers) primary standby;
  routers = [
    primary
    standby
  ];
  wireless = routers ++ [
    "wifi"
    "wifi2"
  ];
  servers = routers ++ [ "hvn-hyp1" ];
in
{
  den.network.terminals = {
    home = wireless;
    iot = wireless;
    guest = wireless;
    infra = wireless ++ [ "hvn-hyp1" ];
    services = servers;
    lab = servers;
    sync = routers;
    wan = routers ++ [ "frontier" ];
    oob = [
      "rescue"
      "hvn-hyp1"
      "icx"
      "mikrotik"
      standby
    ];
  };
}
