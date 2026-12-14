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
      text = builtins.readFile path;
      matches =
        key:
        let
          line = builtins.match ".*\n${key}: ([[:alnum:].-]+)\n.*" text;
        in
        value: line == null || builtins.head line == value;
      kind = matches "kind";
    in
    lib.hasSuffix ".yaml" (baseNameOf path)
    && (
      lib.hasInfix "\n---" text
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
