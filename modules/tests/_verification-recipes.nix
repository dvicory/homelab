# Research only: equal recipes predict equal derivations, not successful runs.
# null means no prediction. In particular, do not approximate modules that
# depend on an evaluated guest, imports, or other nodes.
{
  lib,
  system,
  checks,
  verificationRequirements,
  lock,
}:
let
  selected = lib.filterAttrs (_: kind: kind == "vm" || kind == "container") verificationRequirements;
  lockHash = builtins.hashFile "sha256" lock;

  # A node may contain an opaque package set (e.g. kernelPackages) or
  # callbacks below the top level. Never silently drop those dependencies.
  data =
    value:
    if builtins.isFunction value then
      throw "nested function"
    else if builtins.isList value then
      map data value
    else if !builtins.isAttrs value then
      value
    else if lib.isDerivation value then
      { inherit (value) drvPath outPath; }
    else if value ? __unfix__ || value ? __functor || value ? __toString then
      throw "opaque set"
    else
      builtins.mapAttrs (_: data) value;

  inspect =
    { options, config, ... }:
    let
      args = {
        inherit lib;
        pkgs = config.node.pkgs;
      };
      node =
        module:
        let
          body =
            if builtins.isFunction module then
              if builtins.removeAttrs (builtins.functionArgs module) (builtins.attrNames args) == { } then
                module args
              else
                throw "guest-dependent module"
            else
              module;
        in
        if body ? imports || body ? options || body ? _module then throw "composed module" else data body;
      machines = option: map (builtins.mapAttrs (_: node)) option.definitions;
    in
    {
      passthru.verificationRecipe = {
        inherit (config)
          name
          requiredFeatures
          globalTimeout
          testScriptString
          ;
        nodes = machines options.nodes;
        containers = machines options.containers;
        unsandboxed = (config.rawTestDerivationArg { }).__noChroot or false;
      };
    };

  fingerprint =
    name: kind:
    let
      test = checks.${name} or { };
      recipe = (test.extend { modules = [ inspect ]; }).verificationRecipe;
      json = builtins.toJSON {
        inherit
          system
          kind
          lockHash
          recipe
          ;
      };
      # Preserve references, not just the text of interpolated store paths.
      digest = builtins.hashString "sha256" (
        builtins.toJSON [
          json
          (builtins.getContext json)
        ]
      );
      result = builtins.tryEval digest;
    in
    if test ? extend && result.success then result.value else null;
in
builtins.mapAttrs fingerprint selected
