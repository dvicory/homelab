{
  lib,
  pkgs,
  name,
  select,
  mkInputs,
  extra ? [ ],
}:
let
  root = ../../generated/manifests/prod-home;
  # Nixidy emits one object per file with plain kind and metadata lines.
  # Keep ambiguous candidates. Only the full PyYAML comparison below is
  # authoritative; parsing YAML via Nixidy here would require IFD.
  candidate =
    path:
    let
      # Whole-file .* matches overflow libstdc++'s regex stack on large CRDs.
      lines = lib.splitString "\n" (builtins.readFile path);
      matches =
        key:
        let
          line = lib.findFirst (lib.hasPrefix "${key}: ") null lines;
        in
        value: line == null || line == "${key}: ${value}";
      kind = matches "kind";
    in
    lib.hasSuffix ".yaml" (baseNameOf path)
    && (
      lib.any (lib.hasPrefix "---") lines
      || select {
        inherit kind;
        namespace = matches "  namespace";
        name = matches "  name";
        workload = lib.any kind [
          "Deployment"
          "StatefulSet"
          "Job"
          "CronJob"
        ];
      }
    );
  projected = lib.fileset.toSource {
    inherit root;
    fileset = lib.fileset.unions (
      extra ++ builtins.filter candidate (lib.filesystem.listFilesRecursive root)
    );
  };
  inputs = mkInputs projected;
in
{
  inherit inputs;
  # Keep the full tree off the VM's dependency graph. This separate required
  # check runs the same fixture builder against every committed manifest.
  check = pkgs.runCommand "${name}-inputs-equivalent" { } ''
    ${lib.getExe' pkgs.diffutils "diff"} -r ${mkInputs root} ${inputs}
    touch "$out"
  '';
}
