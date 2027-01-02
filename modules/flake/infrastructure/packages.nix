{ config, ... }:
let
  data = config.flake.infrastructure;
in
{
  perSystem =
    { pkgs, ... }:
    let
      bundle = pkgs.writeTextDir "infrastructure.json" (builtins.toJSON data);
      documents = pkgs.linkFarm "infrastructure-data" (
        [
          {
            name = "infrastructure.json";
            path = "${bundle}/infrastructure.json";
          }
        ]
        ++ map (name: {
          name = "${name}.json";
          path = pkgs.writeText "${name}.json" (
            builtins.toJSON {
              inherit (data) version;
              ${name} = data.${name};
            }
          );
        }) (builtins.attrNames (removeAttrs data [ "version" ]))
      );
      explorer = pkgs.callPackage ../../../pkgs/infrastructure-explorer { inherit documents; };
    in
    {
      packages.infrastructure-data = documents;
      packages.infrastructure-explorer = explorer;
      checks.infrastructure-export =
        pkgs.runCommand "infrastructure-export"
          {
            nativeBuildInputs = [ pkgs.nodejs_22 ];
          }
          ''
            node ${../../tests/infrastructure.mjs} ${documents} ${explorer} ${../../../pkgs/infrastructure-explorer/graph.js}
            touch "$out"
          '';
    };
}
