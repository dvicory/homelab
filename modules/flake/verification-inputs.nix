{
  config,
  lib,
  withSystem,
  ...
}:
{
  perSystem = {
    options.verificationFiles = lib.mkOption {
      type = lib.types.attrsOf lib.types.raw;
      default = { };
      description = "Direct data filesets of checks, for impact experiments only.";
    };
  };

  # Reuse Den's selected obligations and the generated-file registry. Never
  # infer that a check is optional because it has no fileset here.
  flake.verificationInputs = lib.genAttrs config.systems (
    system:
    withSystem system (
      { config, ... }:
      let
        root = ../..;
        selected = builtins.intersectAttrs (
          config.verificationRequirements // config.files.checks
        ) config.verificationFiles;
        fingerprint = fileset: toString (lib.fileset.toSource { inherit root fileset; });
        relative = path: lib.removePrefix "${toString root}/" (toString path);
      in
      {
        shared = fingerprint (lib.fileset.difference root (lib.fileset.unions (lib.attrValues selected)));
        checks = lib.mapAttrs (_: fileset: {
          paths = map relative (lib.fileset.toList fileset);
          source = fingerprint fileset;
        }) selected;
      }
    )
  );
}
