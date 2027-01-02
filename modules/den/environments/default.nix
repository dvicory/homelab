# Environment entity registry for fleet grouping and shared context.
{
  den,
  inputs,
  ...
}:
let
  schemaLib = inputs.gen.lib.roster.schema;
in
{
  options.den.environments = schemaLib.mkInstanceRegistry {
    description = "Environment definitions for fleet grouping and shared context";
  } den.schema.environment;
}
