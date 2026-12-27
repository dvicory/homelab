# Compile the same declarations for native jobs and the operator's inventory.
# Backend settings and credentials belong to the job, never to the inventory.
{ lib, config, ... }:
{
  options.fleet.preserve.compile = lib.mkOption {
    type = lib.types.raw;
    description = "Resolve Den state and policy declarations into native jobs and an operator inventory.";
    readOnly = true;
  };
  config.fleet.preserve.compile =
    {
      states,
      policies ? { },
      targets ? { },
      operations ? _: { },
      scratch ? null,
      receipts ? null,
      protectedPaths ? [ ],
      protectedDatasets ? [ ],
    }:
    let
      resolved = config.fleet.preserve.resolve { inherit states policies targets; };
      validRelative =
        path:
        builtins.isString path
        && builtins.all (
          part:
          !(builtins.elem part [
            ""
            "."
            ".."
          ])
        ) (lib.splitString "/" path);
      validPath =
        path: builtins.isString path && lib.hasPrefix "/" path && validRelative (lib.removePrefix "/" path);
      overlaps = a: b: a == b || lib.hasPrefix "${a}/" b || lib.hasPrefix "${b}/" a;
      positive = n: builtins.isInt n && n > 0;
      publicDeadline = n: if positive n then n else 0;
      safeName = name: builtins.isString name && builtins.match "[a-zA-Z0-9][a-zA-Z0-9_.-]*" name != null;
      forState =
        records: state: declaration:
        let
          source = declaration.source or { };
          path = source.path or null;
          enabled = declaration.enabled or false;
          consistency = declaration.consistency or "live";
          version = declaration.version or "";
          policy = declaration.policy or null;
          selected = if builtins.isString policy then records.policies.${policy} or null else null;
          disposable = selected != null && (selected.disposable or false);
          copies = if selected == null then { } else selected.copies or { };
          scope =
            src: settings:
            let
              subpath = src.subpath or settings.subpath or null;
            in
            if !validPath (src.path or null) then
              null
            else if validRelative subpath then
              "${src.path}/${subpath}"
            else
              src.path;
          conflicts =
            settings:
            lib.filter (
              other:
              let
                sibling = states.${other};
                src = sibling.source or { };
                selectedPath = scope source settings;
                shared =
                  builtins.elem other (declaration.sharesSourceWith or [ ])
                  && builtins.elem state (sibling.sharesSourceWith or [ ]);
              in
              other != state
              && validPath path
              && validPath (src.path or null)
              && (
                if
                  (sibling.enabled or false)
                  && builtins.isString (sibling.policy or null)
                  && (policies.${sibling.policy}.copies or { }) != { }
                then
                  !shared
                  && lib.any (otherCopy: overlaps selectedPath (scope src otherCopy)) (
                    builtins.attrValues policies.${sibling.policy}.copies
                  )
                else
                  # A planned parent outside the selected subtree isn't another
                  # writer. A child inside it needs an explicit recovery decision.
                  lib.hasPrefix "${selectedPath}/" "${scope src { }}/"
                  && !(
                    shared
                    && builtins.isString (sibling.policy or null)
                    && (policies.${sibling.policy}.disposable or false)
                  )
              )
            ) (builtins.attrNames states);
          problems =
            (declaration.issues or [ ])
            ++ lib.optional (!validRelative state) "invalid state identity"
            ++ lib.optional (!validPath path) "missing or invalid source"
            ++ lib.optional (source ? subpath && !validRelative source.subpath) "invalid source subset"
            ++ lib.optional (source ? dataset && !validRelative source.dataset) "invalid source dataset"
            ++ lib.optional (builtins.isList policy) "conflicting policies"
            ++ lib.optional (selected == null) "missing policy"
            ++ lib.optional (selected != null && !disposable && copies == { }) "policy has no copies"
            ++ lib.optional (disposable && copies != { }) "disposable policy has copies"
            ++ lib.optional (
              !(builtins.elem consistency [
                "live"
                "filesystem"
                "application"
              ])
            ) "unknown consistency"
            ++ lib.optional (
              consistency == "application" && (!(source ? export) || version == "")
            ) "application export and producer version required";
          forCopy =
            copy: settings:
            let
              target = settings.target or "";
              destination = removeAttrs (records.targets.${target} or { }) [ "id_hash" ];
              backend = destination.backend or "";
              domain = destination.domain or "";
              maxAge = settings.maxAge or 0;
              timeout = settings.timeout or 180;
              rehearseAfter = settings.rehearseAfter or declaration.rehearseAfter or selected.rehearseAfter or 0;
              overlapping = if enabled then conflicts settings else [ ];
              job = {
                # Moving a source or replacing a target requires a new rehearsal.
                recoveryScope = builtins.hashString "sha256" (
                  builtins.toJSON {
                    inherit domain consistency;
                    source = {
                      inherit path;
                      dataset = source.dataset or null;
                      export = source.export or null;
                    };
                    subpath = source.subpath or settings.subpath or null;
                    path = destination.path or null;
                    dataset = destination.dataset or null;
                  }
                );
                inherit
                  state
                  copy
                  source
                  policy
                  settings
                  target
                  destination
                  backend
                  domain
                  maxAge
                  consistency
                  version
                  rehearseAfter
                  ;
              };
              errors =
                lib.optional (!(safeName copy && safeName target)) "invalid copy or target name"
                ++ lib.optional (!(targets ? ${target})) "missing target"
                ++ lib.optional (
                  !(validPath (destination.path or null)) || domain == "" || backend == ""
                ) "incomplete target"
                ++ lib.optional (
                  destination ? dataset && !validRelative destination.dataset
                ) "invalid target dataset"
                ++ lib.optional (
                  !positive maxAge
                  || !positive timeout
                  || timeout > 86400
                  || !(builtins.isInt rehearseAfter && rehearseAfter >= 0)
                ) "invalid policy deadline"
                ++ lib.optional (
                  (settings ? backend) || (settings ? path) || (settings ? source)
                ) "copy cannot replace source or backend"
                ++ lib.optional (settings ? subpath && !validRelative settings.subpath) "invalid copy subset"
                ++ lib.optional (
                  settings ? subpath && (source ? subpath || source ? export)
                ) "ambiguous source and copy subsets"
                ++ lib.optional (overlapping != [ ]) "overlapping sources: ${lib.concatStringsSep ", " overlapping}"
                ++ lib.optional (
                  !(builtins.elem consistency (
                    destination.consistencies or [
                      "live"
                      "filesystem"
                      "application"
                    ]
                  ))
                ) "unsupported consistency"
                ++ lib.optional (
                  (source.requiredChildren or [ ]) != [ ]
                ) "required children need separate explicit coverage";
              ready = enabled && problems == [ ] && errors == [ ];
              bindings = if ready then operations job else { };
              missingRehearsal =
                ready
                && rehearseAfter > 0
                && !(
                  bindings ? points
                  && bindings ? restore
                  && bindings ? verify
                  && (consistency != "application" || bindings ? rehearse)
                );
            in
            {
              inherit job;
              issues =
                map (reason: "copy ${copy}: ${reason}") errors
                ++ lib.optional missingRehearsal "copy ${copy}: required rehearsal operations missing";
              public = {
                inherit
                  copy
                  target
                  backend
                  domain
                  consistency
                  version
                  ;
                maxAge = publicDeadline maxAge;
                timeout = publicDeadline timeout;
                rehearseAfter = publicDeadline rehearseAfter;
                inherit (job) recoveryScope;
                selection = scope source settings;
                operations = bindings;
              };
            };
          compiled = lib.mapAttrsToList forCopy copies;
          issues = problems ++ lib.concatMap (entry: entry.issues) compiled;
          mode =
            if issues != [ ] then
              "unresolved"
            else if disposable then
              "disposable"
            else if enabled then
              "enabled"
            else
              "planned";
        in
        {
          inherit enabled issues state;
          jobs = lib.optionals (mode == "enabled") (map (entry: entry.job) compiled);
          public = {
            inherit
              state
              mode
              issues
              policy
              ;
            source = lib.getAttrs (builtins.filter (key: source ? ${key}) [
              "path"
              "dataset"
              "subpath"
              "export"
            ]) source;
            copies = map (entry: entry.public) compiled;
          };
        };
      entries = lib.mapAttrsToList (forState resolved) resolved.states;
      raw = lib.mapAttrsToList (forState { inherit policies targets; }) states;
      failures = lib.concatMap (
        entry: lib.optionals entry.enabled (map (reason: "${entry.state}: ${reason}") entry.issues)
      ) raw;
      boundaries =
        map (entry: entry.source or { }) (builtins.attrValues states) ++ builtins.attrValues targets;
      inventory = {
        version = 1;
        inherit scratch receipts;
        states = map (entry: entry.public) entries;
        # An unknown boundary blocks recovery, but must not break inspection
        # of unrelated copies. The operator rejects the empty sentinel.
        protectedPaths = lib.unique (
          map (path: if validPath path then path else "") (
            protectedPaths ++ map (entry: entry.path or "") boundaries
          )
        );
        protectedDatasets = lib.unique (
          map (ds: if validRelative ds then ds else "") (
            protectedDatasets ++ lib.concatMap (entry: lib.optional (entry ? dataset) entry.dataset) boundaries
          )
        );
      };
    in
    if failures != [ ] then
      throw "preserve: ${lib.concatStringsSep "; " failures}"
    else
      {
        inherit inventory;
        jobs = lib.concatMap (entry: entry.jobs) entries;
      };
}
