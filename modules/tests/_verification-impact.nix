# nix eval --impure --json --file modules/tests/_verification-impact.nix report \
#   --argstr base <flake-ref> --argstr head <flake-ref> [--arg observe true]
# Only the selected VM/container cohort. Not an inventory or execution proof.
{
  base,
  head,
  system ? "x86_64-linux",
  observe ? false,
  # For historical flakes predating Den verification, supply a fixed cohort.
  requirements ? null,
}:
let
  snapshot =
    ref:
    let
      flake = builtins.getFlake ref;
      checks = flake.checks.${system};
      recipes =
        if requirements == null then
          flake.verificationRecipes.${system}
        else
          import ./_verification-recipes.nix {
            inherit system checks;
            inherit (flake.inputs.nixpkgs) lib;
            verificationRequirements = requirements;
            lock = flake.outPath + "/flake.lock";
          };
    in
    {
      inherit recipes;
      actual = builtins.mapAttrs (
        name: _:
        if !(builtins.hasAttr name checks) then
          null
        else
          let
            check = checks.${name};
          in
          {
            inherit (check) drvPath;
            outputs = map (output: check.${output}.outPath) check.outputs;
          }
      ) recipes;
    };
  before = snapshot base;
  after = snapshot head;
  names = builtins.attrNames (before.recipes // after.recipes);
  known = name: before.recipes.${name} or null != null && after.recipes.${name} or null != null;
  same = name: before.recipes.${name} == after.recipes.${name};
  predicted = builtins.filter (name: known name && same name) names;
  different = name: (before.actual.${name} or null) != (after.actual.${name} or null);
in
{
  inherit before after;
  report = {
    inherit predicted;
    changed = builtins.filter (name: known name && !same name) names;
    unknown = builtins.filter (name: !known name) names;
  }
  // (
    if observe then
      {
        actualChanges = builtins.filter different names;
        falseHits = builtins.filter different predicted;
      }
    else
      { }
  );
}
