{
  config,
  extendModules,
  lib,
  self,
  ...
}:
let
  inherit (config.fleet.preserve) compile resolve household;
  owner = config.den.hosts.x86_64-linux.hvn-hyp1;
  compute = owner.settings.virtualization.compute;
  host = self.nixosConfigurations.hvn-hyp1.config;
  pool = owner.zfs.rootPool.name;
  provisioned = host.disko.devices.zpool.${pool}.datasets;
  index =
    plan: lib.listToAttrs (map (entry: lib.nameValuePair entry.state entry) plan.inventory.states);
  real = index household;
  expectedDataset =
    role:
    let
      source = real."household/${role}".source;
    in
    source.dataset == "${pool}/safe/${role}"
    && source.path == provisioned.${lib.removePrefix "${pool}/" source.dataset}.mountpoint;
  paths = map (entry: entry.source.path) household.inventory.states;
  retained = builtins.attrValues compute.retainedPaths;
  newBoundary =
    (extendModules {
      modules = [
        {
          den.hosts.x86_64-linux.hvn-hyp1.settings.virtualization.compute.retainedPaths.new-data = {
            path = "${compute.stateRoot}/new-data";
            guestPath = "${compute.stateGuestPath}/new-data";
            uid = 1000;
            gid = 1000;
            mode = "0700";
          };
        }
      ];
    }).config.fleet.preserve.household;
  # Same application, independent instances. Only the first instance moves.
  example = moved: {
    states = {
      "notes/production" = {
        source =
          if moved then
            {
              path = "/new";
              dataset = "lab/notes";
            }
          else
            { path = "/old"; };
        version = if moved then "2" else "1";
        policy = if moved then "replicate" else "archive";
        consistency = "filesystem";
      };
      "notes/test" = {
        source.path = "/test";
        version = "1";
        policy = "drop";
      };
      "notes/child".source = {
        path = "/new/child";
        dataset = "lab/notes/child";
      };
      "notes/malformed".source = {
        path = 1;
        dataset = 2;
      };
      "notes/incomplete" = {
        source.path = "/inactive";
        policy = "invalid";
      };
    };
    policies = {
      archive.copies.daily = {
        target = "repository";
        maxAge = 86400;
      };
      replicate.copies.hourly = {
        target = "receiver";
        maxAge = 3600;
      };
      replicate.copies.private = {
        target = "repository";
        maxAge = 3600;
        subpath = "docs";
      };
      drop.disposable = true;
      invalid.copies.pending = {
        target = "repository";
        maxAge = -1;
        timeout = -1;
      };
    };
    targets = {
      repository = {
        backend = "restic";
        domain = "lab";
        path = "/repo";
      };
      receiver = {
        backend = "zrepl";
        domain = "lab";
        path = "/archive";
        dataset = "backup/notes";
      };
    };
  };
  before = resolve (example false);
  after = resolve (example true);
  demo = compile (example true);
  production = (index demo)."notes/production";
in
{
  perSystem = { config, pkgs, ... }: {
    checks.preserve-inventory =
      assert household.jobs == [ ];
      assert lib.all (
        entry: entry.mode == "unresolved" && entry.copies == [ ]
      ) household.inventory.states;
      assert expectedDataset "home" && expectedDataset "persist";
      assert builtins.length paths == 2 + builtins.length retained;
      assert host.services.restic.backups == { } && !host.services.zrepl.enable;
      assert lib.all (
        boundary: builtins.elem boundary.path paths && !(builtins.elem boundary.guestPath paths)
      ) retained;
      assert real."identity/kanidm".source.path == compute.retainedPaths.identity-kanidm.path;
      assert !(builtins.elem compute.devices.media.source paths);
      assert builtins.elem owner.settings.services.storage-roots.roots.media.path
        household.inventory.protectedPaths;
      assert newBoundary.jobs == [ ];
      assert (index newBoundary)."retained/new-data".mode == "unresolved";
      assert before.states."notes/production".id_hash == after.states."notes/production".id_hash;
      assert before.states."notes/production".id_hash != before.states."notes/test".id_hash;
      assert
        (builtins.head (index (compile (example false)))."notes/production".copies).backend == "restic";
      assert (index newBoundary)."retained/new-data".source.path == "${compute.stateRoot}/new-data";
      assert production.source.path == "/new" && (builtins.head production.copies).backend == "zrepl";
      assert demo.jobs == [ ];
      assert (index demo)."notes/test".mode == "disposable";
      assert (index demo)."notes/child".mode == "unresolved";
      assert (index demo)."notes/incomplete".mode == "unresolved";
      assert (index demo)."notes/malformed".mode == "unresolved";
      assert
        builtins.elem "" demo.inventory.protectedPaths && builtins.elem "" demo.inventory.protectedDatasets;
      assert production.mode == "planned" && production.policy == "replicate";
      pkgs.runCommand "preserve-inventory"
        {
          nativeBuildInputs = [
            config.packages.preserve
            pkgs.jq
          ];
          household = config.packages.preserve-inventory;
          householdStates = builtins.toJSON (builtins.attrNames real);
          example = pkgs.writeText "example.json" (builtins.toJSON demo.inventory);
        }
        ''
          set -euo pipefail
          jq -e --argjson expected "$householdStates" '(.states | map(.state) | sort) == $expected' "$household"
          for file in "$household" "$example"; do
            preserve --inventory "$file" plan > plan.txt
            preserve --inventory "$file" --json plan > plan.json
            preserve --inventory "$file" --json status > status.json
            jq -e --slurpfile plan plan.json '
              ([.copies[] | [.state, .status]] | sort) == ([$plan[0].states[] | [.state, .mode]] | sort)
            ' status.json
            jq -r '.states[] | "\(.state): \(.mode)"' plan.json | while read -r row; do
              grep -Fx -- "$row" plan.txt
            done
          done
          jq -e '.states[] | select(.state == "notes/production") | .copies |
            map([.copy,.selection]) == [["hourly","/new"],["private","/new/docs"]]' plan.json
          grep -F -- 'private -> repository' plan.txt | grep -F -- '/new/docs'
          jq -e '.copies[] | select(.state == "notes/malformed") |
            .status == "unresolved" and (.issues | index("invalid source dataset") != null)' status.json
          if preserve --inventory "$household" points household/home; then
            echo 'Inventory-only source allowed a data command' >&2
            exit 1
          fi
          touch "$out"
        '';
  };
}
