# nix eval --impure --json --file modules/tests/_verification-impact.nix report \
#   --argstr base <flake-ref> --argstr head <flake-ref> [--arg observe true]
# Research only. Both refs must contain the projection. No execution receipts.
{
  base,
  head,
  system ? "x86_64-linux",
  observe ? false,
}:
let
  before = builtins.getFlake base;
  after = builtins.getFlake head;
  old = before.verificationInputs.${system};
  new = after.verificationInputs.${system};
  membership = snapshot: builtins.mapAttrs (_: check: check.paths) snapshot.checks;
  # A change to the graph, the set of files, or anything unclassified
  # invalidates the entire prediction, including newly added checks.
  fallback = old.shared != new.shared || membership old != membership new;
  names = builtins.attrNames new.checks;
  predicted = builtins.filter (
    name: !fallback && old.checks.${name}.source == new.checks.${name}.source
  ) names;
  artifacts = flake: flake.hostedCiArtifacts.${system}.checks;
  changed = builtins.filter (
    name:
    !(builtins.hasAttr name (artifacts before))
    || (artifacts before).${name} != (artifacts after).${name}
  ) names;
  plan = flake: builtins.toJSON flake.hostedCiPlan;
  samePlan = plan before == plan after;
in
{
  report = {
    inherit system fallback predicted;
    modeled = names;
  }
  // (
    if observe then
      {
        inherit changed samePlan;
        falseHits = builtins.filter (name: !samePlan || builtins.elem name changed) predicted;
      }
    else
      { }
  );
}
