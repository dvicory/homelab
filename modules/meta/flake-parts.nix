{ inputs, ... }:
{
  # expose flake-parts options for nixd and nix repl
  debug = true;

  imports = [ inputs.flake-file.flakeModules.default ];

  _module.args.rootPath = ../..;

  flake-file.description = "Homelab3 - Dendritic Architecture";

  flake-file.inputs = {
    flake-parts.url = "github:hercules-ci/flake-parts";
    import-tree.url = "github:vic/import-tree";
    flake-file.url = "github:vic/flake-file";
  };

  flake-file.outputs = ''
    inputs: inputs.flake-parts.lib.mkFlake { inherit inputs; }
    (inputs.import-tree [ ./modules ])
  '';
}
