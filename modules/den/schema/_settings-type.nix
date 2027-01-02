{ lib, den }:
let
  inherit (lib) mkOption types;
  inherit (den.lib.aspects.fx.keyClassification) isStructuralKey;
  reserved = key: (den.classes or { }) ? ${key} || (den.attributes or { }) ? ${key};

  # Inspect only the class's own settings. Imported functions can declare
  # options, but we cannot call them here without their module arguments.
  hasOptions =
    value:
    if builtins.isList value then
      lib.any hasOptions value
    else
      builtins.isAttrs value
      && (
        lib.isOption value
        || (builtins.isList (value.imports or null) && lib.any builtins.isFunction value.imports)
        || lib.any hasOptions (builtins.attrValues value)
      );

  # Compute declares bare options alongside imports. Reshape each definition
  # separately so the module system merges it with the other contributors.
  reshapeSettings = raw: {
    imports = raw.imports or [ ];
    config = raw.config or { };
    options = raw.options or (removeAttrs raw [
      "imports"
      "config"
    ]);
  };

  hasSettingsDeep =
    path: key: node:
    let
      childPath = path ++ [ key ];
    in
    !isStructuralKey key
    && (path == [ ] || key != "settings")
    && builtins.isAttrs node
    && (
      if path != [ ] && reserved key then
        if hasOptions (node.settings or { }) then
          throw "den settings: aspect `${lib.concatStringsSep "." childPath}` declares settings, but `${key}` is a registered class or Den attribute. Rename the aspect or the registration."
        else
          false
      else
        node ? settings
        || lib.any (name: hasSettingsDeep childPath name node.${name}) (builtins.attrNames node)
    );

  nodeModule =
    path: node:
    let
      ownSettings = lib.optionals (path != [ ] && node ? settings) (
        map reshapeSettings (den.lib.aspects.fx.contentUtil.unwrapContentValuesAll node.settings)
      );
      settingChildren = lib.filterAttrs (hasSettingsDeep path) node;
      childOptions = lib.mapAttrs (
        name: child:
        mkOption {
          type = types.submodule (nodeModule (path ++ [ name ]) child);
          default = { };
          description = "Settings under ${name}";
        }
      ) settingChildren;
    in
    {
      imports = ownSettings;
      options = childOptions;
    };
in
types.submodule (nodeModule [ ] (den.aspects or { }))
