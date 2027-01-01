{
  lib,
  inputs,
  den,
  ...
}:
let
  inherit (lib) mkOption types;
  field = type: mkOption { inherit type; };
  id = types.strMatching "[a-z][a-z0-9-]*";
  registry = options: field (types.attrsOf (types.submodule { inherit options; }));
in
{
  options.den.networkLabs = inputs.gen-schema.lib.mkInstanceRegistry den.schema.networkLab {
    description = "Network rehearsals with no fleet deployment target";
  };
  config.den.schema.networkLab = {
    isEntity = true;
    imports = [
      {
        options = {
          # Endpoint policy is independent of physical switch and port choices.
          # Each pair in a domain must communicate. Other terminals stay out.
          terminals = field (types.attrsOf (types.nonEmptyListOf id));
          access = field (
            types.submodule {
              options = lib.genAttrs [ "sfpPlus" "poePlusPlus" "poeBudgetW" "apMaxW" "copperMbps" ] (
                _: field types.ints.positive
              );
            }
          );
          handoff = field (
            types.submodule {
              options = {
                mac = field (types.strMatching "02(:[0-9a-f]{2}){5}");
                # Reserve .1 for the simulated ISP. Stay within its /24.
                address = field (
                  types.addCheck (types.strMatching "192[.]0[.]2[.][1-9][0-9]{0,2}") (
                    ip:
                    let
                      host = lib.toInt (lib.last (lib.splitString "." ip));
                    in
                    host >= 2 && host <= 254
                  )
                );
                leaseSeconds = field (types.ints.between 120 86400);
              };
            }
          );
          ups = field (
            types.listOf (
              types.enum [
                "office"
                "garage"
              ]
            )
          );
          household = registry {
            label = field types.str;
            segment = field (types.nullOr id);
            timing = field (
              types.enum [
                "initial"
                "future"
              ]
            );
            intent = field types.str;
          };
          migration = field (
            types.listOf (
              types.submodule {
                options = {
                  title = field types.str;
                  wan = field (
                    types.enum [
                      "vyos"
                      "vm"
                      "elected"
                    ]
                  );
                  t730 = field (
                    types.enum [
                      "live"
                      "isolated"
                      "install"
                      "standby"
                    ]
                  );
                  gate = field types.str;
                  rollback = field types.str;
                };
              }
            )
          );
          segments = registry {
            vlan = field (types.ints.between 1 4094);
            # Lab-only addressing convention, 10.77.<subnet>.0/24.
            subnet = field types.ints.u8;
            clients = field types.bool;
            internet = field types.bool;
          };
          devices = registry {
            location = field (
              types.enum [
                "office"
                "garage"
              ]
            );
            kind = field (
              types.enum [
                "switch"
                "router"
                "ap"
                "endpoint"
              ]
            );
            model = field types.str;
            # Any remaining feed suffices. Power dependencies are explicit, even for PoE.
            feeds = field (
              types.nonEmptyListOf (
                types.enum [
                  "garage"
                  "office"
                  "garage-poe"
                ]
              )
            );
            host = mkOption {
              type = types.nullOr id;
              default = null;
            };
          };
          links = registry {
            a = field (types.strMatching "[a-z][a-z0-9-]*[.][a-z][a-z0-9-]*");
            b = field (types.strMatching "[a-z][a-z0-9-]*[.][a-z][a-z0-9-]*");
            run = mkOption {
              type = types.nullOr (
                types.enum [
                  "fiber1"
                  "fiber2"
                  "fiber3"
                  "fiber4"
                  "copper"
                ]
              );
              default = null;
            };
            native = mkOption {
              type = types.nullOr id;
              default = null;
            };
            tagged = mkOption {
              type = types.listOf id;
              default = [ ];
            };
          };
          ssids = field (types.attrsOf id);
          # Local fabric VLAN for the untagged handoff, never a Frontier setting.
          wanTransit = field (types.ints.between 1 4094);
          primary = field id;
          standby = field id;
        };
      }
    ];
  };
}
