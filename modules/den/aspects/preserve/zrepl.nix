{ config, lib, ... }:
{
  options.fleet.preserve.zrepl = lib.mkOption {
    type = lib.types.raw;
    readOnly = true;
  };

  config.fleet.preserve.zrepl =
    {
      pkgs,
      scratch,
      scratchDataset,
      protectedDatasets,
    }:
    let
      restic = config.fleet.preserve.restic { inherit pkgs; };
      name = job: "preserve-${builtins.substring 0 20 (builtins.hashString "sha256" job.state)}";
      prefix = job: "${name job}-";
      reader = job: "restic-backups-${restic.name job}";
      tools =
        "${pkgs.zfs}/sbin:"
        + lib.makeBinPath [
          pkgs.zfs
          pkgs.util-linux
          pkgs.coreutils
        ];
      isLocal = job: job.backend == "zrepl" && job.destination.dataset == job.source.dataset;
      validDataset =
        ds: builtins.match "[A-Za-z][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)+" ds != null;
      overlaps = a: b: lib.hasPrefix "${a}/" "${b}/" || lib.hasPrefix "${b}/" "${a}/";
      validate =
        job:
        let
          inherit (job) source destination settings;
          subset = settings.subpath or "";
        in
        if
          job.consistency == "filesystem"
          && validDataset (source.dataset or "")
          && !(source ? subpath || source ? export)
          && validDataset scratchDataset
          && !(lib.any (overlaps scratchDataset) protectedDatasets)
          && (
            if job.backend == "zrepl" then
              subset == ""
              && validDataset (destination.dataset or "")
              && builtins.isInt (destination.keep or null)
              && destination.keep > 0
              && (
                if isLocal job then
                  source.path == destination.path && destination ? schedule
                else
                  !(overlaps source.dataset destination.dataset)
              )
            else
              job.backend == "restic"
              && lib.all (part: builtins.match "[A-Za-z0-9_][A-Za-z0-9_.-]*" part != null) (
                lib.splitString "/" subset
              )
          )
        then
          job
        else
          throw "${job.state}/${job.copy}: incompatible ZFS source, copy, retention or scratch dataset";

      # The snapshot owner hands off one exact name, not a latest selector. The
      # reader holds it until ExecStopPost, including failed or cancelled starts.
      shared =
        job:
        let
          runtime = "/run/${reader job}";
          view = "${runtime}/view";
          guidFile = "${runtime}/guid";
          capturedAtFile = "${runtime}/creation";
          ds = job.source.dataset;
        in
        job
        // {
          source.path = view;
          settings = job.settings // {
            inherit guidFile capturedAtFile;
            prepare = ''
              export PATH=${tools}
              read -r suffix guid </run/${name job}/request
              [[ $suffix =~ ^${prefix job}[0-9a-f]{32}$ ]]
              snap=${ds}@$suffix
              echo "$snap" >${runtime}/owned
              zfs hold "reader-$INVOCATION_ID" "$snap"
              test "$(zfs get -Hp -o value guid "$snap")" = "$guid"
              path=${lib.escapeShellArg job.source.path}/.zfs/snapshot/$suffix/${job.settings.subpath}
              test "$(realpath -e -- "$path")" = "$path"
              test -d "$path"
              mkdir ${view}
              mount --bind "$path" ${view}
              test "$(findmnt -rnM ${view} --nofsroot -o SOURCE)" = "$snap"
              [[ ,$(findmnt -rnM ${view} -o OPTIONS), == *,ro,* ]]
              findmnt -rnM ${view} -o ID >${runtime}/mount-id
              echo "$guid" >${guidFile}
              zfs get -Hp -o value creation "$snap" >${capturedAtFile}
            '';
            validateView = ''
              export PATH=${tools}
              read -r snap <${runtime}/owned
              test "$(findmnt -rnM ${view} -o ID)" = "$(cat ${runtime}/mount-id)"
              test "$(findmnt -rnM ${view} --nofsroot -o SOURCE)" = "$snap"
              [[ ,$(findmnt -rnM ${view} -o OPTIONS), == *,ro,* ]]
              test "$(zfs get -Hp -o value guid "$snap")" = "$(cat ${guidFile})"
            '';
            cleanup = ''
              set -eu
              export PATH=${tools}
              if test -s ${runtime}/owned; then
                read -r snap <${runtime}/owned
                trap 'zfs release "reader-$INVOCATION_ID" "$snap"' EXIT
                if mountpoint -q ${view}; then
                  test "$(findmnt -rnM ${view} --nofsroot -o SOURCE)" = "$snap"
                  umount ${view}
                fi
              fi
            '';
          };
        };
      keep = job: [
        {
          type = "last_n";
          regex = "^${prefix job}[0-9a-f]{32}$";
          count = job.destination.keep;
        }
        {
          type = "regex";
          regex = "^${prefix job}[0-9a-f]{32}$";
          negate = true;
        }
      ];
    in
    {
      inherit name reader;
      module =
        inputs:
        let
          jobs = map validate inputs;
          first = builtins.head jobs;
          local = builtins.filter isLocal jobs;
          pulls = builtins.filter (job: job.backend == "zrepl" && !isLocal job) jobs;
          readers = builtins.filter (job: job.backend == "restic") jobs;
          owner = builtins.head local;
          receiver = builtins.head pulls;
          consumer = builtins.head readers;
          unit = name owner;
          transport = {
            type = "local";
            listener_name = unit;
          };
          ds = owner.source.dataset;
        in
        if
          builtins.length local != 1
          || builtins.length pulls != 1
          || builtins.length readers > 1
          || !lib.all (
            job: job.state == first.state && job.source == first.source && job.domain == first.domain
          ) jobs
        then
          throw "${first.state}/${first.copy}: expected one local and one receiver in a single ZFS capture domain"
        else
          {
            imports = lib.optionals (readers != [ ]) [
              (restic.module (shared consumer))
              { services.restic.backups.${restic.name consumer}.timerConfig = lib.mkForce null; }
            ];
            services.zrepl = {
              enable = true;
              settings.jobs = [
                {
                  name = "${unit}-source";
                  type = "source";
                  filesystems.${ds} = true;
                  snapshotting.type = "manual";
                  serve = transport;
                }
                {
                  name = "${unit}-pull";
                  type = "pull";
                  connect = transport // {
                    client_identity = unit;
                  };
                  interval = "manual";
                  root_fs = receiver.destination.dataset;
                  conflict_resolution.initial_replication = "all";
                  recv = {
                    placeholder.encryption = "inherit";
                    properties.override = {
                      mountpoint = "none";
                      canmount = "off";
                      sharenfs = "off";
                      sharesmb = "off";
                      readonly = "on";
                    };
                  }
                  // lib.optionalAttrs (receiver.destination ? bandwidth) {
                    bandwidth_limit.max = receiver.destination.bandwidth;
                  };
                  pruning = {
                    keep_sender = [ { type = "not_replicated"; } ] ++ keep owner;
                    keep_receiver = keep receiver;
                  };
                }
              ];
            };
            systemd.timers.${unit} = {
              wantedBy = [ "timers.target" ];
              timerConfig = {
                OnCalendar = owner.destination.schedule;
                Persistent = true;
              };
            };
            # zrepl wakeup does not take a snapshot. Dispatch the native pull and
            # the optional reader from the same timer-owned ZFS capture instead.
            systemd.services.${unit} = {
              wants = [ "zrepl.service" ];
              after = [ "zrepl.service" ];
              path = [
                pkgs.zfs
                pkgs.zrepl
                pkgs.util-linux
                pkgs.systemd
              ];
              serviceConfig = {
                Type = "oneshot";
                RuntimeDirectory = unit;
                RuntimeDirectoryMode = "0700";
              };
              script = ''
                set -euo pipefail
                test "$(findmnt -rnM ${lib.escapeShellArg owner.source.path} -o SOURCE)" = ${ds}
                test "$(zfs list -H -o acltype,xattr ${ds})" = $'posix\tsa'
                # zrepl breaks equal creation-second ties by descending name.
                suffix=${prefix owner}$(printf '%032d' "$(date +%s%N)")
                # Fail before capture if the clock regressed behind a retained point.
                existing=$(zfs list -Hpd 1 -t snapshot -o name ${ds})
                while IFS= read -r snap; do
                  prior=''${snap#*@}
                  if [[ $prior =~ ^${prefix owner}[0-9a-f]{32}$ ]]; then
                    [[ $prior < $suffix ]] || exit 1
                  fi
                done <<< "$existing"
                zfs snapshot ${ds}@$suffix
                echo "$suffix" > "$RUNTIME_DIRECTORY/snapshot"
              '';
              # Keep ExecMainStatus specific to the capture. A reader failure
              # must not make a successfully created ZFS snapshot look failed.
              postStart = ''
                set -euo pipefail
                read -r suffix < "$RUNTIME_DIRECTORY/snapshot"
                result=0
                zrepl signal wakeup ${unit}-pull || result=1
                ${lib.optionalString (readers != [ ]) ''
                  guid=$(zfs get -Hp -o value guid ${ds}@$suffix)
                  echo "$suffix $guid" > "$RUNTIME_DIRECTORY/request"
                  systemctl start ${reader consumer}.service
                ''}
                exit "$result"
              '';
            };
          };

      operations =
        input:
        let
          job = validate input;
          source = job.source.dataset;
          dataset =
            if job.backend == "restic" || isLocal job then source else "${job.destination.dataset}/${source}";
          settings = pkgs.writeText "zfs-job.json" (
            builtins.toJSON {
              inherit (job)
                state
                target
                copy
                recoveryScope
                ;
              inherit (job.source) path;
              inherit
                dataset
                source
                scratch
                scratchDataset
                ;
              prefix = prefix job;
              unit = "${name job}.service";
            }
          );
          op =
            operation:
            toString (
              pkgs.writeShellScript "zfs-${operation}" ''
                export PATH=${tools}:${pkgs.systemd}/bin
                exec ${pkgs.python3}/bin/python3 -I ${./zrepl.py} ${operation} ${settings}
              ''
            );
        in
        if input.backend == "restic" then
          (restic.operations (shared job)) // { backup = op "backup"; }
        else
          lib.genAttrs [ "points" "status" "backup" "restore" "verify" ] op;
    };
}
