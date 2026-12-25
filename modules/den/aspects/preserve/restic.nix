{ lib, ... }:
{
  options.fleet.preserve.restic = lib.mkOption {
    type = lib.types.raw;
    readOnly = true;
  };

  config.fleet.preserve.restic =
    { pkgs }:
    let
      name =
        job:
        "preserve-${
          builtins.substring 0 20 (
            builtins.hashString "sha256" (
              builtins.toJSON [
                job.state
                job.copy
                job.target
              ]
            )
          )
        }";
      unit = job: "restic-backups-${name job}";
      scope =
        job:
        let
          subpath =
            job.source.subpath or (if job.consistency == "live" then job.settings.subpath or null else null);
        in
        job.source.path + lib.optionalString (subpath != null) "/${subpath}";
      labels = job: [
        "state=${job.state}"
        "copy=${job.copy}"
        "target=${job.target}"
        "consistency=${job.consistency}"
      ];
      validate =
        job:
        let
          inherit (job) settings destination consistency;
          # The native module passes paths via Restic's glob-aware --files-from.
          literal =
            path:
            builtins.match "/[a-zA-Z0-9._+/-]+" path != null
            && lib.all (
              part:
              !builtins.elem part [
                ""
                "."
                ".."
              ]
            ) (lib.tail (lib.splitString "/" path));
        in
        if
          job.backend == "restic"
          && literal (scope job)
          && literal destination.path
          && literal destination.passwordFile
          && lib.all (tag: builtins.match "[a-zA-Z0-9._+/:=-]+" tag != null) (labels job)
          && lib.all (tag: tag != "complete" && builtins.match "[a-zA-Z0-9._+/-]+" tag != null) (
            destination.tags or [ ]
          )
          && (
            consistency == "live"
            || (
              settings ? prepare
              && (
                (
                  consistency == "application"
                  && (job.source.export or null) == "kanidm"
                  && builtins.match "[a-zA-Z0-9._+-]+" job.version != null
                )
                || (
                  consistency == "filesystem"
                  && settings ? guidFile
                  && settings ? capturedAtFile
                  && settings ? cleanup
                )
              )
            )
          )
        then
          job
        else
          throw "${job.state}/${job.copy}: unsupported Restic source, credential, labels or capture";
    in
    {
      inherit name;
      module =
        input:
        let
          job = validate input;
          inherit (job) destination settings consistency;
          path = scope job;
          runtime = "/run/${unit job}";
          summary = "/run/restic-results/${name job}.jsonl";
          application = consistency == "application";
          shared = consistency == "filesystem";
          capture = if shared then settings.capturedAtFile else "${path}/capturedAt";
        in
        {
          # systemd opens StandardOutput before creating RuntimeDirectory.
          systemd.tmpfiles.rules = [ "d /run/restic-results 0700 root root -" ];
          services.restic.backups.${name job} = {
            repository = destination.path;
            inherit (destination) passwordFile;
            paths = [ path ];
            timerConfig = {
              OnCalendar = destination.schedule;
              Persistent = true;
            };
            createWrapper = false;
            noCache = true;
            extraBackupArgs = [
              "--one-file-system"
              "--json"
            ]
            ++ map (tag: "--tag=${tag}") (labels job ++ (destination.tags or [ ]));
            backupPrepareCommand = ''
              set -euo pipefail
              exec >/dev/null
              : > ${summary}
              ${lib.optionalString (settings ? prepare) ''
                ${pkgs.writeShellScript "prepare-restic-source" ''
                  set -euo pipefail
                  ${settings.prepare}
                ''}
              ''}
              test -d ${path}
              test "$(realpath -e -- ${path})" = ${path}
              # --one-file-system alone would silently skip children, and follow bind mounts.
              ${pkgs.gawk}/bin/awk '
                index($5, "${path}/") == 1 { exit 1 }
                index($5, "${job.source.path}/") == 1 && index("${path}/", $5 "/") == 1 { exit 1 }
              ' /proc/self/mountinfo
              ${lib.optionalString (shared || application) ''
                captured=$(cat ${lib.escapeShellArg capture})
                [[ $captured =~ ^[0-9]+$ ]]
                echo "capturedAt=$captured" >${runtime}/capture
              ''}
              ${lib.optionalString shared ''
                guid=$(cat ${lib.escapeShellArg settings.guidFile})
                [[ $guid =~ ^[0-9]+$ ]]
                echo ",guid=$guid" >>${runtime}/capture
              ''}
            '';
            backupCleanupCommand = settings.cleanup or null;
          };
          systemd.services.${unit job} = {
            serviceConfig = {
              RuntimeDirectoryMode = "0700";
              StandardOutput = "append:${summary}";
              StandardError = "null";
              PrivateTmp = lib.mkForce (consistency == "live");
            };
            # Restic exit 3 still writes a snapshot. Publish only this invocation's
            # full ID after successful ExecStart, never an inferred latest point.
            postStart = ''
              set -euo pipefail
              ${lib.optionalString shared settings.validateView}
              id=$(tail -1 ${summary} | ${lib.getExe pkgs.jq} -er 'select(.message_type == "summary") | .snapshot_id')
              [[ $id =~ ^[0-9a-f]{64}$ ]]
              tags="complete,completedAt=$(date +%s),scope=${job.recoveryScope}"
              ${lib.optionalString (shared || application) ''
                tags+=",$(tr -d '\n' <${runtime}/capture)"
              ''}
              ${lib.optionalString application ''
                tags+=${lib.escapeShellArg ",version=${job.version}"}
              ''}
              ${lib.getExe pkgs.restic} --no-cache --retry-lock 90s tag --json --add "$tags" "$id" |
                ${lib.getExe pkgs.jq} -es --arg id "$id" '
                  any(.[]; .message_type == "changed" and .old_snapshot_id == $id and
                    (.new_snapshot_id | test("^[0-9a-f]{64}$"))) and
                  any(.[]; .message_type == "summary" and .changed_snapshots == 1)
                ' >/dev/null
            '';
          };
        };
      operations =
        input:
        let
          job = validate input;
          config = pkgs.writeText "restic-job.json" (
            builtins.toJSON {
              inherit (job)
                state
                copy
                target
                consistency
                ;
              inherit (job.destination) passwordFile;
              repository = job.destination.path;
              tags = labels job;
              service = "${unit job}.service";
              restic = lib.getExe pkgs.restic;
              systemctl = "${pkgs.systemd}/bin/systemctl";
            }
          );
        in
        lib.genAttrs [ "points" "status" "backup" "restore" "verify" ] (
          op:
          toString (
            pkgs.writeShellScript "restic-${op}" ''
              ${lib.optionalString (op != "backup") ''
                # Read native catalogs and content in a private mount namespace.
                exec ${pkgs.util-linux}/bin/unshare -m --propagation private ${pkgs.writeShellScript "read-restic" ''
                  set -eu
                  ${pkgs.util-linux}/bin/mount --bind ${job.destination.path} ${job.destination.path}
                  ${pkgs.util-linux}/bin/mount -o remount,bind,ro ${job.destination.path}
                  exec ${pkgs.python3}/bin/python3 -I ${./restic.py} ${config} ${op}
                ''}
              ''}
              exec ${pkgs.python3}/bin/python3 -I ${./restic.py} ${config} ${op}
            ''
          )
        );
    };
}
