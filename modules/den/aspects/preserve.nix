{
  config,
  den,
  inputs,
  lib,
  ...
}:
let
  inherit (inputs.gen.lib.roster) merge schema;
  inherit (merge) types;
  field = type: merge.mkOption { inherit type; };
  byName = {
    config._identity.keys = [ "name" ];
  };
  # Keep each evaluation local to the source owner. In particular, a test with
  # the same state name cannot add a copy or a target to the household plan.
  resolve =
    {
      states,
      policies ? { },
      targets ? { },
    }:
    let
      records =
        (merge.evalModuleTree { } [
          {
            options.states = schema.mkInstanceRegistry {
              extraModules = [ byName ];
              refs.policy = records.policies;
            } den.schema.preserve-state;
            options.policies = schema.mkInstanceRegistry {
              extraModules = [
                byName
                {
                  options.copies = field (
                    types.attrsOf (
                      types.submodule {
                        config._module.freeformType = types.attrsOf types.raw;
                        options = {
                          target = field (schema.declarationOf records.targets);
                          maxAge = field types.int;
                          timeout = field types.int;
                        };
                      }
                    )
                  );
                }
              ];
            } den.schema.preserve-policy;
            options.targets = schema.mkInstanceRegistry {
              extraModules = [ byName ];
              strict = false;
            } den.schema.preserve-target;
            config = { inherit states policies targets; };
          }
        ]).config;
      # Project only supplied fields, not gen internals or unset option thunks.
      # An unknown name remains an unresolved obligation for plan diagnostics.
      project = input: record: lib.getAttrs (builtins.attrNames input) record;
      named = input: record: project input record // { inherit (record) id_hash; };
    in
    {
      states = lib.mapAttrs (
        name: state:
        let
          record = records.states.${name};
        in
        named state record
        // lib.optionalAttrs (state ? policy) {
          policy =
            if builtins.isString state.policy && policies ? ${state.policy} then
              record.policy.name
            else
              state.policy;
        }
      ) states;
      policies = lib.mapAttrs (
        name: policy:
        let
          record = records.policies.${name};
        in
        named policy record
        // lib.optionalAttrs (policy ? copies) {
          copies = lib.mapAttrs (
            key: copy:
            let
              resolved = record.copies.${key};
            in
            project copy resolved
            // lib.optionalAttrs (copy ? target) {
              target = if targets ? ${copy.target} then resolved.target.name else copy.target;
            }
          ) policy.copies;
        }
      ) policies;
      targets = lib.mapAttrs (name: target: named target records.targets.${name}) targets;
    };
in
{
  options.fleet.preserve = {
    resolve = lib.mkOption {
      type = lib.types.raw;
      readOnly = true;
      description = "Resolve one scope of named Preserve records through Den's schemas.";
    };
    household = lib.mkOption {
      type = lib.types.raw;
      readOnly = true;
      description = "Household protection inventory and jobs compiled by the storage owner.";
    };
  };
  config = {
    den.schema.preserve-state.imports = [
      {
        options = {
          source = field (types.attrsOf types.raw);
          policy = field (types.nullOr (schema.declarationOf "preserve-policy"));
          enabled = field types.bool;
          consistency = field types.str;
          version = field types.str;
          rehearseAfter = field types.int;
          issues = field (types.listOf types.str);
          sharesSourceWith = field (types.listOf types.str);
        };
      }
    ];
    den.schema.preserve-policy.imports = [
      {
        options = {
          disposable = field types.bool;
          rehearseAfter = field types.int;
        };
      }
    ];
    den.schema.preserve-target.imports = [
      {
        options = {
          backend = field types.str;
          domain = field types.str;
          path = field types.str;
          dataset = field types.str;
          consistencies = field (types.listOf types.str);
        };
      }
    ];
    fleet.preserve.resolve = resolve;
    perSystem = { pkgs, system, ... }: {
      verificationRequirements = {
        preserve-inventory = "fast";
        preserve-operations = "fast";
      }
      // lib.optionalAttrs (system == "x86_64-linux") {
        preserve-zrepl-config = "fast";
        preserve-restic = "vm";
        preserve-zrepl = "vm";
        preserve-kanidm = "vm";
      };
      packages.preserve-inventory = pkgs.writeText "preserve-inventory.json" (
        builtins.toJSON config.fleet.preserve.household.inventory
      );
    };
  };
}
